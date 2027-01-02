@preconcurrency import AudioToolbox
import CoreAudio
import Foundation

/// Receives audio from the hardware callbacks. Every method runs on a realtime thread.
protocol AudioIOHandler: AnyObject, Sendable {
    func handleInput(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, timeStamp: UnsafePointer<AudioTimeStamp>?)
    func handleOutput(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, timeStamp: UnsafePointer<AudioTimeStamp>?)
    /// The device asked for more frames than `AudioHardwareFormat.maximumCallbackFrames`.
    func rejectCallback(frameCount: Int)
    func inputFailed(frameCount: Int)
    /// Core Audio missed a deadline.
    func noteOverload()
}

struct AudioHardwareFormat {
    let sampleRate: Double
    let bufferFrames: Int
    let inputChannelCount: Int
    let outputChannelCount: Int
    let maximumCallbackFrames: Int
    let workgroup: AudioWorkgroupHandle?

    /// Every delay follows from the buffer sizes in the show, so another size would change it.
    static func requireBufferSize(_ requested: Int, of device: String, actual: Int) throws {
        guard actual != requested else { return }
        throw AudioHostError(
            "\(device) uses a hardware buffer of \(actual) frames instead of the set \(requested). Choose a buffer size the device supports, or close other apps that use it."
        )
    }
}

/// The engine's connection to an audio device. The verification harness replaces it with a
/// simulated device, so everything above this line is tested exactly as it ships.
protocol AudioHardwareIO: AnyObject, Sendable {
    func open(_ configuration: MultiTrackHostConfiguration) throws -> AudioHardwareFormat
    /// `onConfigurationChange`: disconnected, or its sample rate or buffer size changed.
    func start(_ handler: AudioIOHandler, onConfigurationChange: @escaping @Sendable () -> Void) throws
    /// No callback runs after this returns.
    func stop()
    /// Puts back what `open` changed. Used when the engine fails to start.
    func restoreDeviceSettings()
}

/// Runs one device through a pair of AUHAL units. Calls are serialized by the engine's lifecycle queue.
final class CoreAudioHardwareIO: AudioHardwareIO, @unchecked Sendable {
    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var captureBuffers: UnsafeMutableAudioBufferListPointer?
    private var maximumCallbackFrames = 0
    private var format: AudioHardwareFormat?
    private var deviceIDs: [AudioDeviceID] = []
    private var previousBufferSizes: [(AudioDeviceID, Int)] = []
    private var handler: AudioIOHandler?
    private let observer = AudioHardwareChangeObserver()

    deinit { stop() }

    func open(_ configuration: MultiTrackHostConfiguration) throws -> AudioHardwareFormat {
        previousBufferSizes = []
        let inputRate = Self.sampleRate(of: configuration.inputDevice)
        guard abs(inputRate - Self.sampleRate(of: configuration.outputDevice)) < 0.5 else {
            throw AudioHostError("Input and output sample rates must already match for multi track mode.")
        }
        deviceIDs = [configuration.inputDevice.id]
        if configuration.outputDevice.id != configuration.inputDevice.id { deviceIDs.append(configuration.outputDevice.id) }
        for deviceID in deviceIDs {
            if let current = Self.bufferSize(of: deviceID) { previousBufferSizes.append((deviceID, current)) }
            try Self.applyBufferSize(configuration.bufferSize, to: deviceID)
        }
        let bufferFrames = try deviceIDs.map { try Self.settledBufferSize(of: $0, requested: configuration.bufferSize) }
            .first { $0 != configuration.bufferSize } ?? configuration.bufferSize
        // Checked here too, because the units are created for this size.
        try AudioHardwareFormat.requireBufferSize(configuration.bufferSize, of: configuration.inputDevice.name, actual: bufferFrames)

        let suggestedMaximum = suggestedMaximumFramesPerSlice(for: bufferFrames, nominalBufferSize: bufferFrames)
        try createUnits(for: configuration, sampleRate: inputRate, maximumFrames: UInt32(suggestedMaximum))
        maximumCallbackFrames = allocatedFrameCapacity(
            actualMaximumFrames: max(try Self.maximumFramesPerSlice(of: inputUnit), try Self.maximumFramesPerSlice(of: outputUnit)),
            nominalBufferSize: bufferFrames
        )
        allocateCaptureBuffers(channelCount: configuration.inputDevice.inputChannelCount)

        let format = AudioHardwareFormat(
            sampleRate: inputRate,
            bufferFrames: bufferFrames,
            inputChannelCount: configuration.inputDevice.inputChannelCount,
            outputChannelCount: configuration.outputDevice.outputChannelCount,
            maximumCallbackFrames: maximumCallbackFrames,
            workgroup: AudioWorkgroupHandle.forOutputDevice(configuration.outputDevice.id)
        )
        self.format = format
        return format
    }

    func start(_ handler: AudioIOHandler, onConfigurationChange: @escaping @Sendable () -> Void) throws {
        guard let inputUnit, let outputUnit, let format else { throw AudioHostError("The audio device is not open.") }
        self.handler = handler
        observer.startMonitoring(
            deviceIDs: deviceIDs,
            expectedBufferSize: format.bufferFrames,
            expectedSampleRate: format.sampleRate,
            onOverload: { [handler] in handler.noteOverload() },
            onConfigurationChange: onConfigurationChange
        )
        // From here on the observer reports every change.
        try requireUnchangedDevices(format)
        // Input first, so a new output callback can play what was captured in the same cycle.
        try checkStatus(AudioOutputUnitStart(inputUnit), "Failed to start multi-track input audio")
        try checkStatus(AudioOutputUnitStart(outputUnit), "Failed to start multi-track output audio")
    }

    func stop() {
        observer.stop()
        for unit in [inputUnit, outputUnit].compactMap({ $0 }) { AudioOutputUnitStop(unit) }
        for unit in [inputUnit, outputUnit].compactMap({ $0 }) {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        inputUnit = nil
        outputUnit = nil
        handler = nil
        format = nil
        if let captureBuffers {
            for buffer in captureBuffers { buffer.mData?.deallocate() }
            captureBuffers.unsafeMutablePointer.deallocate()
        }
        captureBuffers = nil
    }

    func restoreDeviceSettings() {
        for (deviceID, size) in previousBufferSizes { try? Self.applyBufferSize(size, to: deviceID) }
        previousBufferSizes = []
    }

    // MARK: Callbacks

    private static let inputCallback: AURenderCallback = { context, flags, timeStamp, _, frameCount, _ in
        Unmanaged<CoreAudioHardwareIO>.fromOpaque(context).takeUnretainedValue()
            .captureInput(flags: flags, timeStamp: timeStamp, frameCount: frameCount)
    }

    private static let outputCallback: AURenderCallback = { context, _, timeStamp, _, frameCount, data in
        guard let data else { return noErr }
        let hardware = Unmanaged<CoreAudioHardwareIO>.fromOpaque(context).takeUnretainedValue()
        return hardware.renderOutput(UnsafeMutableAudioBufferListPointer(data), timeStamp: timeStamp, frameCount: frameCount)
    }

    private func captureInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        frameCount: UInt32
    ) -> OSStatus {
        guard let inputUnit, let captureBuffers, let handler else { return noErr }
        guard Int(frameCount) <= maximumCallbackFrames else {
            handler.rejectCallback(frameCount: Int(frameCount))
            return noErr
        }
        for index in 0..<captureBuffers.count {
            captureBuffers[index].mDataByteSize = frameCount * UInt32(MemoryLayout<Float>.size)
        }
        let status = AudioUnitRender(inputUnit, flags, timeStamp, 1, frameCount, captureBuffers.unsafeMutablePointer)
        guard status == noErr else {
            handler.inputFailed(frameCount: Int(frameCount))
            return status
        }
        handler.handleInput(captureBuffers, frameCount: Int(frameCount), timeStamp: timeStamp)
        return noErr
    }

    private func renderOutput(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        frameCount: UInt32
    ) -> OSStatus {
        let bytes = frameCount * UInt32(MemoryLayout<Float>.size)
        var fits = Int(frameCount) <= maximumCallbackFrames
        for index in 0..<buffers.count {
            guard let data = buffers[index].mData else { continue }
            memset(data, 0, Int(min(bytes, buffers[index].mDataByteSize)))
            if buffers[index].mDataByteSize < bytes { fits = false }
        }
        guard let handler else { return noErr }
        guard fits else {
            handler.rejectCallback(frameCount: Int(frameCount))
            return noErr
        }
        for index in 0..<buffers.count { buffers[index].mDataByteSize = bytes }
        handler.handleOutput(buffers, frameCount: Int(frameCount), timeStamp: timeStamp)
        return noErr
    }

    // MARK: Setup

    private func allocateCaptureBuffers(channelCount: Int) {
        let bytes = maximumCallbackFrames * MemoryLayout<Float>.size
        let buffers = AudioBufferList.allocate(maximumBuffers: max(1, channelCount))
        for index in 0..<buffers.count {
            let data = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
            memset(data, 0, bytes)
            buffers[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes), mData: data)
        }
        captureBuffers = buffers
    }

    private func createUnits(for configuration: MultiTrackHostConfiguration, sampleRate: Double, maximumFrames: UInt32) throws {
        // Stored right away so `stop` disposes a unit that fails halfway through its setup.
        let input = try Self.createHALUnit()
        inputUnit = input
        let output = try Self.createHALUnit()
        outputUnit = output
        let context = Unmanaged.passUnretained(self).toOpaque()

        try Self.set(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "enable multi-track input on AUHAL")
        try Self.set(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0), "disable multi-track output on input AUHAL")
        try Self.set(input, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, configuration.inputDevice.id, "select multi-track input device")
        try Self.set(
            input, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            AURenderCallbackStruct(inputProc: Self.inputCallback, inputProcRefCon: context), "install multi-track input callback"
        )
        try Self.set(
            input, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            Self.streamFormat(channels: configuration.inputDevice.inputChannelCount, sampleRate: sampleRate), "set multi-track input stream format"
        )
        try Self.set(input, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, maximumFrames, "set multi-track input maximum frames")
        try checkStatus(AudioUnitInitialize(input), "Failed to initialize multi-track input AUHAL")

        try Self.set(output, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1), "enable multi-track output on AUHAL")
        try Self.set(output, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(0), "disable multi-track input on output AUHAL")
        try Self.set(output, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, configuration.outputDevice.id, "select multi-track output device")
        try Self.set(
            output, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
            AURenderCallbackStruct(inputProc: Self.outputCallback, inputProcRefCon: context), "install multi-track output callback"
        )
        try Self.set(
            output, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
            Self.streamFormat(channels: configuration.outputDevice.outputChannelCount, sampleRate: sampleRate), "set multi-track output stream format"
        )
        try Self.set(output, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, maximumFrames, "set multi-track output maximum frames")
        try checkStatus(AudioUnitInitialize(output), "Failed to initialize multi-track output AUHAL")
    }

    private static func set<T>(
        _ unit: AudioUnit,
        _ property: AudioUnitPropertyID,
        _ scope: AudioUnitScope,
        _ element: AudioUnitElement,
        _ value: T,
        _ purpose: String
    ) throws {
        var value = value
        try checkStatus(
            AudioUnitSetProperty(unit, property, scope, element, &value, UInt32(MemoryLayout<T>.size)),
            "Failed to \(purpose)"
        )
    }

    private static func createHALUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AudioHostError("Could not find the system AUHAL component.")
        }
        var unit: AudioComponentInstance?
        try checkStatus(AudioComponentInstanceNew(component, &unit), "Failed to create AUHAL instance")
        guard let unit else { throw AudioHostError("AUHAL creation returned no instance.") }
        return unit
    }

    private static func streamFormat(channels: Int, sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private static func maximumFramesPerSlice(of unit: AudioUnit?) throws -> Int {
        guard let unit else { return 0 }
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try checkStatus(
            AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, &size),
            "Failed to query multi-track maximum frames per slice"
        )
        return Int(frames)
    }

    private static func sampleRate(of device: AudioDeviceInfo) -> Double {
        let rate: Float64? = try? getAudioObjectScalarProperty(
            objectID: device.id,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain
        )
        return rate ?? device.nominalSampleRate
    }

    private static func bufferSize(of deviceID: AudioDeviceID) -> Int? {
        let size: UInt32? = try? getAudioObjectScalarProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain
        )
        return size.map(Int.init)
    }

    /// Some drivers accept a new size and apply it a moment later.
    private static func settledBufferSize(of deviceID: AudioDeviceID, requested: Int) throws -> Int {
        for _ in 0..<50 {
            if bufferSize(of: deviceID) == requested { return requested }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let size = bufferSize(of: deviceID) else { throw AudioHostError("The audio device does not report its buffer size.") }
        return size
    }

    /// Plugins load between `open` and `start`. Another app may have changed the device meanwhile.
    private func requireUnchangedDevices(_ format: AudioHardwareFormat) throws {
        for deviceID in deviceIDs {
            let rate: Float64? = try? getAudioObjectScalarProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            )
            guard let rate, abs(rate - format.sampleRate) < 0.5, Self.bufferSize(of: deviceID) == format.bufferFrames else {
                throw AudioHostError("The audio device's sample rate or buffer size changed while the engine was starting.")
            }
        }
    }

    private static func applyBufferSize(_ bufferSize: Int, to deviceID: AudioDeviceID) throws {
        var size = UInt32(bufferSize)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        try checkStatus(
            AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &size),
            "Failed to apply the requested multi-track buffer size"
        )
    }
}
