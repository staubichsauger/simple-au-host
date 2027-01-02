import AudioToolbox
import Foundation
@testable import SimpleAUHost

/// An audio interface without hardware. It calls the engine the way Core Audio does, and every
/// input sample carries the time and channel it was captured on.
///
/// That makes each output sample proof of its own delay: it either names the exact input frame it
/// came from, or it is silence.
final class SimulatedHardware: AudioHardwareIO, @unchecked Sendable {
    struct Cycle {
        var missesInput = false
        var missesOutput = false
        var failsInput = false
        /// The output callback comes before the input callback.
        var playsFirst = false
        /// Overrides the time stamp, like a driver that restarts its time line.
        var sampleTime: Double?
        var frames: Int?
    }

    static let channelStride = 32
    static let timePeriod = (1 << 24) / channelStride - 1

    let channelCount: Int
    let sampleRate: Double
    /// What the device really uses, if it does not accept the requested size.
    var forcedBufferFrames: Int?
    private(set) var bufferFrames = 0
    /// Frames since the device started, including missed ones.
    private(set) var time = 0
    private(set) var output: [[Float]]
    /// Device time of each recorded output frame.
    private(set) var outputTimes: [Int] = []
    private(set) var isRunning = false
    private(set) var restoredSettings = 0
    var openError: Error?
    var startError: Error?
    private var handler: AudioIOHandler?
    private var onConfigurationChange: (@Sendable () -> Void)?
    /// Runs inside `open()`, before the plugins load.
    var onOpen: (@Sendable () -> Void)?
    /// Runs inside `start()`, when callbacks are possible already.
    var onStart: (@Sendable () -> Void)?
    private(set) var starts = 0
    /// Runs inside `stop()`, for example to keep it from returning.
    var onStop: (@Sendable () -> Void)?
    private let scratch: UnsafeMutableAudioBufferListPointer
    static let maximumFrames = 8192
    /// Replaces the captured signal of a channel, for example with NaN.
    var overrideInput: ((_ channel: Int, _ time: Int) -> Float?)?

    init(channelCount: Int = 16, sampleRate: Double = 48_000) {
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        output = Array(repeating: [], count: channelCount)
        scratch = AudioBufferList.allocate(maximumBuffers: channelCount)
        for index in 0..<channelCount {
            scratch[index] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: 0, mData: .allocate(byteCount: Self.maximumFrames * 4, alignment: 16)
            )
        }
    }

    deinit {
        for buffer in scratch { buffer.mData?.deallocate() }
        scratch.unsafeMutablePointer.deallocate()
    }

    var device: AudioDeviceInfo {
        AudioDeviceInfo(
            id: 9_999, uid: "simulated", name: "Simulated", inputChannelCount: channelCount, outputChannelCount: channelCount,
            nominalSampleRate: sampleRate, currentBufferSize: 32, bufferSizeRange: 16...4096
        )
    }

    // MARK: AudioHardwareIO

    func open(_ configuration: MultiTrackHostConfiguration) throws -> AudioHardwareFormat {
        if let openError { throw openError }
        onOpen?()
        bufferFrames = forcedBufferFrames ?? configuration.bufferSize
        return AudioHardwareFormat(
            sampleRate: sampleRate, bufferFrames: bufferFrames, inputChannelCount: channelCount, outputChannelCount: channelCount,
            maximumCallbackFrames: bufferFrames * 4, workgroup: nil
        )
    }

    func start(_ handler: AudioIOHandler, onConfigurationChange: @escaping @Sendable () -> Void) throws {
        if let startError { throw startError }
        self.handler = handler
        self.onConfigurationChange = onConfigurationChange
        isRunning = true
        starts += 1
        onStart?()
    }

    func stop() {
        onStop?()
        handler = nil
        isRunning = false
    }

    func restoreDeviceSettings() { restoredSettings += 1 }
    func changeConfiguration() { onConfigurationChange?() }

    // MARK: Running

    /// Times repeat after `timePeriod` frames because a `Float` only counts to 2^24 exactly.
    static func sample(channel: Int, time: Int) -> Float { Float((time % timePeriod + 1) * channelStride + channel) }

    static func origin(of sample: Float) -> (channel: Int, time: Int)? {
        guard sample != 0 else { return nil }
        let value = Int(sample)
        return (value % channelStride, value / channelStride - 1)
    }

    /// One hardware period: captures a buffer, then plays one.
    func run(_ cycle: Cycle = Cycle()) {
        let frames = cycle.frames ?? bufferFrames
        var timeStamp = AudioTimeStamp()
        timeStamp.mSampleTime = cycle.sampleTime ?? Double(time)
        timeStamp.mFlags = .sampleTimeValid
        if cycle.playsFirst {
            if !cycle.missesOutput { play(frames, &timeStamp) }
            if !cycle.missesInput { capture(frames, &timeStamp, fails: cycle.failsInput) }
        } else {
            if !cycle.missesInput { capture(frames, &timeStamp, fails: cycle.failsInput) }
            if !cycle.missesOutput { play(frames, &timeStamp) }
        }
        time += frames
    }

    private func capture(_ frames: Int, _ timeStamp: inout AudioTimeStamp, fails: Bool) {
        if fails { return handler?.inputFailed(frameCount: frames) ?? () }
        for channel in 0..<channelCount {
            let samples = pointer(channel)
            for frame in 0..<frames {
                samples[frame] = overrideInput?(channel, time + frame) ?? Self.sample(channel: channel, time: time + frame)
            }
            scratch[channel].mDataByteSize = UInt32(frames * 4)
        }
        handler?.handleInput(scratch, frameCount: frames, timeStamp: &timeStamp)
    }

    private func play(_ frames: Int, _ timeStamp: inout AudioTimeStamp) {
        for channel in 0..<channelCount {
            clearAudioBuffer(pointer(channel), frameCount: frames)
            scratch[channel].mDataByteSize = UInt32(frames * 4)
        }
        handler?.handleOutput(scratch, frameCount: frames, timeStamp: &timeStamp)
        for channel in 0..<channelCount {
            output[channel].append(contentsOf: UnsafeBufferPointer(start: pointer(channel), count: frames))
        }
        outputTimes.append(contentsOf: time..<(time + frames))
    }

    func overload() { handler?.noteOverload() }
    func rejectCallback(frames: Int) { handler?.rejectCallback(frameCount: frames) }

    private func pointer(_ channel: Int) -> UnsafeMutablePointer<Float> {
        guard let data = scratch[channel].mData else { preconditionFailure("No buffer.") }
        return data.assumingMemoryBound(to: Float.self)
    }
}
