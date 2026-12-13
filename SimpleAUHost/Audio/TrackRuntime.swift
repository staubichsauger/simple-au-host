@preconcurrency import AudioToolbox
import CoreAudio
import Foundation

extension MultiTrackAudioHostController {
    final class TrackRuntime: @unchecked Sendable {
        struct PluginRuntime {
            let insert: MultiTrackTrackConfiguration.PluginInsert
            let plugin: AudioUnitPluginInfo
            let unit: AudioUnit
            let onLiveMutation: @Sendable () -> Void
        }

        let configuration: MultiTrackTrackConfiguration
        let processingFrames: Int
        let renderFrameCapacity: Int
        let broadcastPrerollMultiplier: Int
        let sampleRate: Double

        var plugins: [PluginRuntime] = []
        var cachedWavesTuneStrengthParameterIDs: [UUID: (speed: AudioUnitParameterID, noteTransition: AudioUnitParameterID)] = [:]
        private var wetBufferList: UnsafeMutableAudioBufferListPointer?
        private let realtimeInputRing1 = FloatRingBuffer()
        private let realtimeInputRing2 = FloatRingBuffer()
        private let bufferedOutputRing1 = FloatRingBuffer()
        private let bufferedOutputRing2 = FloatRingBuffer()
        private var inputScratch1: UnsafeMutablePointer<Float>?
        private var inputScratch2: UnsafeMutablePointer<Float>?
        private var outputScratch1: UnsafeMutablePointer<Float>?
        private var outputScratch2: UnsafeMutablePointer<Float>?
        private var intermediateScratch1: UnsafeMutablePointer<Float>?
        private var intermediateScratch2: UnsafeMutablePointer<Float>?
        private var currentInputSource1: UnsafeMutablePointer<Float>?
        private var currentInputSource2: UnsafeMutablePointer<Float>?
        private var currentInputFrameCount = 0
        private var bufferedOutputPrimed = false
        private var renderSampleTime: Double = 0
        private let audioDropoutCounter = AtomicCounter()
        private let droppedFrameCounter = AtomicCounter()
        private let peakInputRingOccupancyFrames = AtomicCounter()
        private let peakOutputRingOccupancyFrames = AtomicCounter()
        private let renderTelemetry = RenderTelemetry()
        private let liveStateMutatedFlag = AtomicCounter()
        private var initialPluginStateDigests: [Data]?
        private let loudness: MomentaryLoudness?
        private let targetInputTrimGain: AtomicFloat
        private let targetMuteGain: AtomicFloat
        private var inputTrimSmoother: RealtimeGainSmoother
        private var muteSmoother: RealtimeGainSmoother
        private let inputPeakCh1 = AtomicFloat(0)
        private let inputPeakCh2 = AtomicFloat(0)
        private let outputPeakCh1 = AtomicFloat(0)
        private let outputPeakCh2 = AtomicFloat(0)
        private let inputClipLatched = AtomicCounter()
        private let outputClipLatched = AtomicCounter()

        init(
            configuration: MultiTrackTrackConfiguration,
            plugins: [(MultiTrackTrackConfiguration.PluginInsert, AudioUnitPluginInfo)],
            sampleRate: Double,
            hardwareBufferSize: Int,
            internalBufferFrames: Int,
            broadcastPrerollMultiplier: Int,
            maximumRenderFrames: Int
        ) throws {
            self.configuration = configuration
            self.sampleRate = sampleRate
            loudness = configuration.latencyClass == .broadcast ? MomentaryLoudness(sampleRate: sampleRate) : nil
            self.processingFrames = configuration.latencyClass == .realtime
                ? hardwareBufferSize
                : max(hardwareBufferSize, internalBufferFrames)
            self.renderFrameCapacity = max(self.processingFrames, maximumRenderFrames)
            self.broadcastPrerollMultiplier = max(1, broadcastPrerollMultiplier)
            let initialTrimGain = MultiTrackTrackConfiguration.linearGain(forDecibels: configuration.inputTrimDB)
            let initialMuteGain: Float = configuration.isMuted ? 0.0 : 1.0
            self.targetInputTrimGain = AtomicFloat(initialTrimGain)
            self.targetMuteGain = AtomicFloat(initialMuteGain)
            self.inputTrimSmoother = RealtimeGainSmoother(initialGain: initialTrimGain, sampleRate: sampleRate)
            self.muteSmoother = RealtimeGainSmoother(initialGain: initialMuteGain, sampleRate: sampleRate)

            try prepareBuffers(hardwareBufferSize: hardwareBufferSize)

            for (insert, plugin) in plugins {
                let unit = try Self.createEffectUnit(
                    plugin: plugin,
                    sampleRate: sampleRate,
                    channelCount: configuration.channelCount,
                    maximumFrames: renderFrameCapacity,
                    owner: self
                )
                self.plugins.append(
                    PluginRuntime(
                        insert: insert,
                        plugin: plugin,
                        unit: unit,
                        onLiveMutation: { [weak self] in self?.markLiveStateMutated() }
                    )
                )
            }

            try applySerializedPluginStates()
        }

        deinit {
            for plugin in plugins {
                AudioUnitUninitialize(plugin.unit)
                AudioComponentInstanceDispose(plugin.unit)
            }
            wetBufferList?.unsafeMutablePointer.deallocate()
            inputScratch1?.deallocate()
            inputScratch2?.deallocate()
            outputScratch1?.deallocate()
            outputScratch2?.deallocate()
            intermediateScratch1?.deallocate()
            intermediateScratch2?.deallocate()
        }

        func audioDropoutCount() -> UInt64 {
            audioDropoutCounter.load()
        }

        func droppedFrameCount() -> UInt64 {
            droppedFrameCounter.load()
        }

        func pluginLatencyFrames() -> Int {
            plugins.reduce(0) { total, pluginRuntime in
                total + Self.latencyFrames(for: pluginRuntime.unit, sampleRate: sampleRate)
            }
        }

        func peakInputRingOccupancy() -> UInt64 {
            peakInputRingOccupancyFrames.load()
        }

        func peakOutputRingOccupancy() -> UInt64 {
            peakOutputRingOccupancyFrames.load()
        }

        func peakRenderDurationMicros() -> UInt64 {
            renderTelemetry.peakDurationMicros()
        }

        func averageRenderDurationMicros() -> UInt64 {
            renderTelemetry.averageDurationMicros()
        }

        func markLiveStateMutated() {
            liveStateMutatedFlag.store(1)
        }

        func setInputTrimDB(_ decibels: Double) {
            targetInputTrimGain.store(MultiTrackTrackConfiguration.linearGain(forDecibels: decibels))
        }

        func setMuted(_ isMuted: Bool) {
            targetMuteGain.store(isMuted ? 0.0 : 1.0)
        }

        func clearClipLatch() {
            inputClipLatched.reset()
            outputClipLatched.reset()
        }

        func consumeMeterSample() -> RawTrackMeterSample {
            let isStereo = configuration.channelCount == 2
            return RawTrackMeterSample(
                trackID: configuration.id,
                channelCount: configuration.channelCount,
                inputPeakLeft: inputPeakCh1.exchange(0),
                inputPeakRight: isStereo ? inputPeakCh2.exchange(0) : nil,
                outputPeakLeft: outputPeakCh1.exchange(0),
                outputPeakRight: isStereo ? outputPeakCh2.exchange(0) : nil,
                inputClipped: inputClipLatched.load() != 0,
                outputClipped: outputClipLatched.load() != 0,
                momentaryLUFS: loudness?.value
            )
        }

        func hasBufferedOutput(frames: Int) -> Bool {
            guard configuration.latencyClass != .realtime else { return false }
            let requestedFrames = bufferedOutputPrimed
                ? UInt32(frames)
                : bufferedOutputPrerollFrames(stagingFrames: frames)
            let available1 = bufferedOutputRing1.availableRead()
            let available2 = configuration.channelCount == 1 ? available1 : bufferedOutputRing2.availableRead()
            return available1 >= requestedFrames && available2 >= requestedFrames
        }

        func canAcceptBufferedInput(frames: Int) -> Bool {
            guard configuration.latencyClass != .realtime else { return false }
            let requestedFrames = UInt32(frames)
            let available1 = bufferedOutputRing1.availableWrite()
            let available2 = configuration.channelCount == 1 ? available1 : bufferedOutputRing2.availableWrite()
            return available1 >= requestedFrames && available2 >= requestedFrames
        }

        func resetDropoutCounters() {
            audioDropoutCounter.reset()
            droppedFrameCounter.reset()
        }

        func resetTelemetry() {
            renderTelemetry.reset()
        }

        var isRealtime: Bool {
            configuration.latencyClass == .realtime
        }

        var isBuffered: Bool {
            !isRealtime
        }

        var hasEffect: Bool {
            !plugins.isEmpty
        }

        var hasOpenablePluginEditor: Bool {
            !plugins.isEmpty
        }

        var inputStartChannelOffset: Int {
            configuration.inputStartChannel - 1
        }

        var inputChannelOffsets: [Int] {
            if configuration.channelCount == 2 {
                [inputStartChannelOffset, inputStartChannelOffset + 1]
            } else {
                [inputStartChannelOffset]
            }
        }

        var outputRingCapacityFrames: Int {
            if configuration.latencyClass == .realtime {
                max(Int(realtimeInputRing1.capacity), Int(realtimeInputRing2.capacity))
            } else {
                max(Int(bufferedOutputRing1.capacity), Int(bufferedOutputRing2.capacity))
            }
        }

        func estimatedLoadWeight() -> Int {
            let channelWeight = configuration.channelCount
            let pluginWeight = max(1, plugins.count * 4)
            let latencyWeight = configuration.latencyClass == .broadcast ? 2 : 1
            return channelWeight * pluginWeight * latencyWeight
        }

        func enqueueRealtimeInput(
            source1: UnsafePointer<Float>,
            source2: UnsafePointer<Float>?,
            frameCount: UInt32
        ) {
            guard configuration.latencyClass == .realtime else { return }
            if configuration.channelCount == 2 {
                guard let source2 else {
                    recordDroppedFrames(frameCount)
                    return
                }
                // Reserve a common frame count across both channels so stereo
                // rings stay sample-aligned when near capacity.
                let writableFrames = min(
                    frameCount,
                    min(realtimeInputRing1.availableWrite(), realtimeInputRing2.availableWrite())
                )
                if writableFrames > 0 {
                    let result1 = realtimeInputRing1.writeWithOccupancy(from: source1, count: writableFrames)
                    let result2 = realtimeInputRing2.writeWithOccupancy(from: source2, count: writableFrames)
                    peakInputRingOccupancyFrames.storeMax(UInt64(max(result1.availableRead, result2.availableRead)))
                }
                if writableFrames < frameCount {
                    recordDroppedFrames(frameCount - writableFrames)
                }
                return
            }

            let result1 = realtimeInputRing1.writeWithOccupancy(from: source1, count: frameCount)
            peakInputRingOccupancyFrames.storeMax(UInt64(result1.availableRead))
            if result1.written < frameCount {
                recordDroppedFrames(frameCount - result1.written)
            }
        }

        func mixRealtimeOutput(into outputBuffers: UnsafeMutableAudioBufferListPointer, hardwareFrames: Int) {
            guard configuration.isEnabled, configuration.latencyClass == .realtime else { return }
            let renderStart = currentUptimeNanoseconds()
            renderRealtime(frames: hardwareFrames)
            recordRenderDuration(currentUptimeNanoseconds() - renderStart)

            let outputChannelOffset = configuration.outputStartChannel - 1
            guard outputChannelOffset >= 0, outputChannelOffset < outputBuffers.count else { return }
            if let destination = outputBuffers[outputChannelOffset].mData?.assumingMemoryBound(to: Float.self),
               let source = outputScratch1 {
                destination.update(from: source, count: hardwareFrames)
            }

            if configuration.channelCount == 2,
               outputChannelOffset + 1 < outputBuffers.count,
               let destination = outputBuffers[outputChannelOffset + 1].mData?.assumingMemoryBound(to: Float.self),
               let source = outputScratch2 {
                destination.update(from: source, count: hardwareFrames)
            }

            applyOutputMuteAndMeter(into: outputBuffers, frameCount: hardwareFrames)
        }

        func renderBufferedOutput(
            input1: UnsafeMutablePointer<Float>,
            input2: UnsafeMutablePointer<Float>?
        ) {
            guard configuration.isEnabled, configuration.latencyClass != .realtime else { return }
            let renderStart = currentUptimeNanoseconds()
            let didRenderCleanly = render(
                frameCount: processingFrames,
                input1: input1,
                input2: configuration.channelCount == 2 ? input2 : nil
            )
            recordRenderDuration(
                currentUptimeNanoseconds() - renderStart,
                includeInSteadyState: didRenderCleanly
            )

            guard let outputScratch1 else { return }
            let frames = UInt32(processingFrames)
            let result1 = bufferedOutputRing1.writeWithOccupancy(from: outputScratch1, count: frames)
            var peakOccupancy = result1.availableRead
            var droppedFrames = frames - result1.written
            if configuration.channelCount == 2, let outputScratch2 {
                let result2 = bufferedOutputRing2.writeWithOccupancy(from: outputScratch2, count: frames)
                peakOccupancy = max(peakOccupancy, result2.availableRead)
                droppedFrames = max(droppedFrames, frames - result2.written)
            }
            peakOutputRingOccupancyFrames.storeMax(UInt64(peakOccupancy))
            if droppedFrames > 0 {
                recordDroppedFrames(droppedFrames)
            }
        }

        func stageBufferedOutput(
            destination1: UnsafeMutablePointer<Float>,
            destination2: UnsafeMutablePointer<Float>?,
            frames: Int
        ) {
            guard configuration.isEnabled, configuration.latencyClass != .realtime else { return }
            drainBufferedOutput(frames: frames, destination1: destination1, destination2: destination2)
        }

        private func prepareBuffers(hardwareBufferSize: Int) throws {
            let ringCapacity = UInt32(max(processingFrames * 32, 4096))

            if configuration.latencyClass == .realtime {
                let inputRingCapacity = UInt32(max(renderFrameCapacity * 32, 4096))
                guard realtimeInputRing1.initialize(minimumCapacity: inputRingCapacity) else {
                    throw AudioHostError("Failed to allocate multi-track realtime input buffer.")
                }
                if configuration.channelCount == 2 {
                    guard realtimeInputRing2.initialize(minimumCapacity: inputRingCapacity) else {
                        throw AudioHostError("Failed to allocate stereo realtime input buffer.")
                    }
                }
            } else {
                guard bufferedOutputRing1.initialize(minimumCapacity: ringCapacity) else {
                    throw AudioHostError("Failed to allocate multi-track output buffer.")
                }
                if configuration.channelCount == 2 {
                    guard bufferedOutputRing2.initialize(minimumCapacity: ringCapacity) else {
                        throw AudioHostError("Failed to allocate stereo output buffer.")
                    }
                }
            }

            inputScratch1 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)
            outputScratch1 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)
            intermediateScratch1 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)

            if configuration.channelCount == 2 {
                inputScratch2 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)
                outputScratch2 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)
                intermediateScratch2 = UnsafeMutablePointer<Float>.allocate(capacity: renderFrameCapacity)
            }

            wetBufferList = AudioBufferList.allocate(maximumBuffers: configuration.channelCount)
            wetBufferList?.count = configuration.channelCount

            wetBufferList?[0].mNumberChannels = 1
            wetBufferList?[0].mDataByteSize = UInt32(renderFrameCapacity * MemoryLayout<Float>.size)
            wetBufferList?[0].mData = UnsafeMutableRawPointer(outputScratch1)

            if configuration.channelCount == 2 {
                wetBufferList?[1].mNumberChannels = 1
                wetBufferList?[1].mDataByteSize = UInt32(renderFrameCapacity * MemoryLayout<Float>.size)
                wetBufferList?[1].mData = UnsafeMutableRawPointer(outputScratch2)
            }
        }

        private func renderRealtime(frames: Int) {
            guard let inputScratch1, let outputScratch1 else { return }

            let requestedFrames = UInt32(frames)
            if configuration.channelCount == 2, let inputScratch2 {
                // Read a common frame count across both channels so stereo rings
                // stay phase-aligned even if the output callback runs mid-write.
                let commonAvailable = min(realtimeInputRing1.availableRead(), realtimeInputRing2.availableRead())
                let readableFrames = min(requestedFrames, commonAvailable)
                let receivedFrames1 = readableFrames > 0 ? realtimeInputRing1.read(into: inputScratch1, count: readableFrames) : 0
                let receivedFrames2 = readableFrames > 0 ? realtimeInputRing2.read(into: inputScratch2, count: readableFrames) : 0
                let droppedFrames = max(requestedFrames - receivedFrames1, requestedFrames - receivedFrames2)
                if Int(receivedFrames1) < frames {
                    inputScratch1.advanced(by: Int(receivedFrames1)).update(repeating: 0, count: frames - Int(receivedFrames1))
                }
                if Int(receivedFrames2) < frames {
                    inputScratch2.advanced(by: Int(receivedFrames2)).update(repeating: 0, count: frames - Int(receivedFrames2))
                }
                if droppedFrames > 0 {
                    recordDroppedFrames(droppedFrames)
                }
            } else {
                let receivedFrames1 = realtimeInputRing1.read(into: inputScratch1, count: requestedFrames)
                if Int(receivedFrames1) < frames {
                    inputScratch1.advanced(by: Int(receivedFrames1)).update(repeating: 0, count: frames - Int(receivedFrames1))
                    recordDroppedFrames(requestedFrames - receivedFrames1)
                }
            }

            _ = render(
                frameCount: frames,
                input1: inputScratch1,
                input2: configuration.channelCount == 2 ? inputScratch2 : nil
            )

            if configuration.channelCount == 1 {
                outputScratch1.advanced(by: frames).update(repeating: 0, count: max(0, processingFrames - frames))
            }
        }

        private func drainBufferedOutput(
            frames: Int,
            destination1: UnsafeMutablePointer<Float>,
            destination2: UnsafeMutablePointer<Float>?
        ) {
            let prerollFrames = bufferedOutputPrerollFrames(stagingFrames: frames)
            let availableFrames1 = bufferedOutputRing1.availableRead()
            let availableFrames2 = configuration.channelCount == 1
                ? availableFrames1
                : bufferedOutputRing2.availableRead()
            let availableFrames = min(availableFrames1, availableFrames2)

            if !bufferedOutputPrimed {
                guard availableFrames1 >= prerollFrames, availableFrames2 >= prerollFrames else {
                    fillBufferedDestinationWithSilence(
                        frames: frames,
                        destination1: destination1,
                        destination2: destination2
                    )
                    return
                }
                bufferedOutputPrimed = true
            }
            let requestedFrames = UInt32(frames)
            guard availableFrames >= requestedFrames else {
                bufferedOutputPrimed = false
                fillBufferedDestinationWithSilence(
                    frames: frames,
                    destination1: destination1,
                    destination2: destination2
                )
                recordDroppedFrames(requestedFrames - availableFrames)
                return
            }

            let receivedFrames1 = bufferedOutputRing1.read(into: destination1, count: requestedFrames)
            var droppedFrames = requestedFrames - receivedFrames1
            if Int(receivedFrames1) < frames {
                destination1.advanced(by: Int(receivedFrames1)).update(repeating: 0, count: frames - Int(receivedFrames1))
            }

            if configuration.channelCount == 2, let destination2 {
                let receivedFrames2 = bufferedOutputRing2.read(into: destination2, count: requestedFrames)
                droppedFrames = max(droppedFrames, requestedFrames - receivedFrames2)
                if Int(receivedFrames2) < frames {
                    destination2.advanced(by: Int(receivedFrames2)).update(repeating: 0, count: frames - Int(receivedFrames2))
                }
            }

            if droppedFrames > 0 {
                bufferedOutputPrimed = false
                recordDroppedFrames(droppedFrames)
            }
        }

        private func bufferedOutputPrerollFrames(stagingFrames: Int) -> UInt32 {
            let processingPrerollFrames = configuration.latencyClass == .broadcast
                ? processingFrames * broadcastPrerollMultiplier
                : processingFrames
            return UInt32(max(processingPrerollFrames, stagingFrames * 2))
        }

        private func fillBufferedDestinationWithSilence(
            frames: Int,
            destination1: UnsafeMutablePointer<Float>,
            destination2: UnsafeMutablePointer<Float>?
        ) {
            clearAudioBuffer(destination1, frameCount: frames)
            if let destination2 {
                clearAudioBuffer(destination2, frameCount: frames)
            }
        }

        @discardableResult
        private func render(
            frameCount: Int,
            input1: UnsafeMutablePointer<Float>,
            input2: UnsafeMutablePointer<Float>?
        ) -> Bool {
            guard let outputScratch1 else { return false }

            let originalInput2 = configuration.channelCount == 2 ? input2 : nil
            let (trimmedInput1, trimmedInput2) = applyInputTrimAndMeter(
                frameCount: frameCount,
                input1: input1,
                input2: originalInput2
            )

            if plugins.isEmpty {
                outputScratch1.update(from: trimmedInput1, count: frameCount)
                if configuration.channelCount == 2, let trimmedInput2, let outputScratch2 {
                    outputScratch2.update(from: trimmedInput2, count: frameCount)
                }
                renderSampleTime += Double(frameCount)
                return true
            }

            var source1 = trimmedInput1
            var source2 = trimmedInput2
            var destination1 = outputScratch1
            var destination2 = configuration.channelCount == 2 ? outputScratch2 : nil
            let bytes = UInt32(frameCount * MemoryLayout<Float>.size)

            for (index, plugin) in plugins.enumerated() {
                currentInputSource1 = source1
                currentInputSource2 = source2
                currentInputFrameCount = frameCount

                if let wetBufferList {
                    wetBufferList[0].mData = UnsafeMutableRawPointer(destination1)
                    wetBufferList[0].mDataByteSize = bytes
                    if configuration.channelCount == 2 {
                        wetBufferList[1].mData = UnsafeMutableRawPointer(destination2)
                        wetBufferList[1].mDataByteSize = bytes
                    }
                }

                var renderFlags: AudioUnitRenderActionFlags = []
                var timeStamp = AudioTimeStamp()
                timeStamp.mSampleTime = renderSampleTime
                timeStamp.mFlags = AudioTimeStampFlags(rawValue: 1 << 0)

                let status = AudioUnitRender(
                    plugin.unit,
                    &renderFlags,
                    &timeStamp,
                    0,
                    UInt32(frameCount),
                    wetBufferList!.unsafeMutablePointer
                )

                if status != noErr {
                    currentInputSource1 = nil
                    currentInputSource2 = nil
                    currentInputFrameCount = 0
                    renderSampleTime += Double(frameCount)
                    recordDroppedFrames(UInt32(frameCount))
                    outputScratch1.update(from: trimmedInput1, count: frameCount)
                    if configuration.channelCount == 2, let trimmedInput2, let outputScratch2 {
                        outputScratch2.update(from: trimmedInput2, count: frameCount)
                    }
                    return false
                }

                if index < plugins.count - 1 {
                    source1 = destination1
                    source2 = destination2
                    if source1 == outputScratch1 {
                        destination1 = intermediateScratch1 ?? outputScratch1
                        destination2 = intermediateScratch2 ?? outputScratch2
                    } else {
                        destination1 = outputScratch1
                        destination2 = outputScratch2
                    }
                }
            }

            currentInputSource1 = nil
            currentInputSource2 = nil
            currentInputFrameCount = 0
            if destination1 != outputScratch1 {
                outputScratch1.update(from: destination1, count: frameCount)
            }
            if configuration.channelCount == 2,
               let destination2,
               let outputScratch2,
               destination2 != outputScratch2 {
                outputScratch2.update(from: destination2, count: frameCount)
            }
            renderSampleTime += Double(frameCount)
            return true
        }

        private func applyInputTrimAndMeter(
            frameCount: Int,
            input1: UnsafeMutablePointer<Float>,
            input2: UnsafeMutablePointer<Float>?
        ) -> (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>?) {
            let isSteady = inputTrimSmoother.prepare(targetGain: targetInputTrimGain.load())
            let isStereo = configuration.channelCount == 2 && input2 != nil
            var peak1: Float = 0
            var peak2: Float = 0
            let effective1: UnsafeMutablePointer<Float>
            let effective2: UnsafeMutablePointer<Float>?

            if isSteady && inputTrimSmoother.currentGain == 1.0 {
                peak1 = Self.peakMagnitude(input1, frameCount: frameCount)
                if isStereo, let input2 {
                    peak2 = Self.peakMagnitude(input2, frameCount: frameCount)
                }
                effective1 = input1
                effective2 = input2
            } else if let scratch1 = inputScratch1 {
                let scratch2 = isStereo ? inputScratch2 : nil
                if isSteady {
                    let gain = inputTrimSmoother.currentGain
                    for frameIndex in 0..<frameCount {
                        let sample1 = input1[frameIndex] * gain
                        scratch1[frameIndex] = sample1
                        peak1 = Self.updatedPeak(peak1, for: sample1)
                        if let input2, let scratch2 {
                            let sample2 = input2[frameIndex] * gain
                            scratch2[frameIndex] = sample2
                            peak2 = Self.updatedPeak(peak2, for: sample2)
                        }
                    }
                } else {
                    for frameIndex in 0..<frameCount {
                        let gain = inputTrimSmoother.nextSampleGain()
                        let sample1 = input1[frameIndex] * gain
                        scratch1[frameIndex] = sample1
                        peak1 = Self.updatedPeak(peak1, for: sample1)
                        if let input2, let scratch2 {
                            let sample2 = input2[frameIndex] * gain
                            scratch2[frameIndex] = sample2
                            peak2 = Self.updatedPeak(peak2, for: sample2)
                        }
                    }
                }
                effective1 = scratch1
                effective2 = scratch2
            } else {
                peak1 = Self.peakMagnitude(input1, frameCount: frameCount)
                if isStereo, let input2 {
                    peak2 = Self.peakMagnitude(input2, frameCount: frameCount)
                }
                effective1 = input1
                effective2 = input2
            }

            if peak1 > 0 {
                inputPeakCh1.storeMax(peak1)
            }
            if isStereo && peak2 > 0 {
                inputPeakCh2.storeMax(peak2)
            }
            if peak1 >= 1.0 || peak2 >= 1.0 {
                inputClipLatched.store(1)
            }
            return (effective1, effective2)
        }

        /// Applies the smoothed mute gain and measures output peak directly on
        /// the track's exclusive hardware output span so mute takes effect on
        /// the next hardware callback even for queued buffered/broadcast audio.
        func applyOutputMuteAndMeter(
            into outputBuffers: UnsafeMutableAudioBufferListPointer,
            frameCount: Int
        ) {
            guard configuration.isEnabled else { return }
            let outputChannelOffset = configuration.outputStartChannel - 1
            guard outputChannelOffset >= 0,
                  outputChannelOffset < outputBuffers.count,
                  let channel1 = outputBuffers[outputChannelOffset].mData?.assumingMemoryBound(to: Float.self) else {
                return
            }
            let channel2: UnsafeMutablePointer<Float>? = if configuration.channelCount == 2,
                outputChannelOffset + 1 < outputBuffers.count,
                let pointer = outputBuffers[outputChannelOffset + 1].mData?.assumingMemoryBound(to: Float.self) {
                pointer
            } else {
                nil
            }

            let isStereo = channel2 != nil
            defer { loudness?.process(channel1, channel2, count: frameCount) }
            let isSteady = muteSmoother.prepare(targetGain: targetMuteGain.load())
            var peak1: Float = 0
            var peak2: Float = 0

            if isSteady {
                let gain = muteSmoother.currentGain
                if gain == 0.0 {
                    clearAudioBuffer(channel1, frameCount: frameCount)
                    if let channel2 {
                        clearAudioBuffer(channel2, frameCount: frameCount)
                    }
                    return
                }
                if gain == 1.0 {
                    peak1 = Self.peakMagnitude(channel1, frameCount: frameCount)
                    if let channel2 {
                        peak2 = Self.peakMagnitude(channel2, frameCount: frameCount)
                    }
                } else {
                    for frameIndex in 0..<frameCount {
                        let sample1 = channel1[frameIndex] * gain
                        channel1[frameIndex] = sample1
                        peak1 = Self.updatedPeak(peak1, for: sample1)
                        if let channel2 {
                            let sample2 = channel2[frameIndex] * gain
                            channel2[frameIndex] = sample2
                            peak2 = Self.updatedPeak(peak2, for: sample2)
                        }
                    }
                }
            } else {
                for frameIndex in 0..<frameCount {
                    let gain = muteSmoother.nextSampleGain()
                    if gain == 0.0 {
                        channel1[frameIndex] = 0.0
                        if let channel2 {
                            channel2[frameIndex] = 0.0
                        }
                    } else {
                        let sample1 = channel1[frameIndex] * gain
                        channel1[frameIndex] = sample1
                        peak1 = Self.updatedPeak(peak1, for: sample1)
                        if let channel2 {
                            let sample2 = channel2[frameIndex] * gain
                            channel2[frameIndex] = sample2
                            peak2 = Self.updatedPeak(peak2, for: sample2)
                        }
                    }
                }
            }

            if peak1 > 0 {
                outputPeakCh1.storeMax(peak1)
            }
            if isStereo && peak2 > 0 {
                outputPeakCh2.storeMax(peak2)
            }
            if peak1 >= 1.0 || peak2 >= 1.0 {
                outputClipLatched.store(1)
            }
        }

        @inline(__always)
        private static func updatedPeak(_ currentPeak: Float, for sample: Float) -> Float {
            guard sample.isFinite else {
                return max(currentPeak, 2.0)
            }
            let magnitude = abs(sample)
            return magnitude > currentPeak ? magnitude : currentPeak
        }

        @inline(__always)
        private static func peakMagnitude(_ buffer: UnsafePointer<Float>, frameCount: Int) -> Float {
            var peak: Float = 0
            for frameIndex in 0..<frameCount {
                peak = updatedPeak(peak, for: buffer[frameIndex])
            }
            return peak
        }

        private func recordDroppedFrames(_ frameCount: UInt32) {
            guard frameCount > 0 else { return }
            audioDropoutCounter.increment()
            droppedFrameCounter.add(UInt64(frameCount))
        }

        private func recordRenderDuration(_ nanoseconds: UInt64, includeInSteadyState: Bool = true) {
            renderTelemetry.record(
                durationNanoseconds: nanoseconds,
                includeInSteadyState: includeInSteadyState
            )
        }

        func serializedPluginStates() -> [UUID: Data] {
            var states: [UUID: Data] = [:]
            for insert in configuration.plugins {
                if let plugin = plugins.first(where: { $0.insert.id == insert.id }),
                   let data = serializedPluginState(for: plugin.unit) {
                    states[insert.id] = data
                } else if let data = insert.pluginStateData {
                    states[insert.id] = data
                }
            }
            return states
        }

        func applySerializedPluginStates() throws {
            for plugin in plugins {
                try applySerializedPluginState(plugin.insert.pluginStateData, to: plugin.unit)
            }
        }

        func applySerializedPluginStates(
            _ statesByInsertID: [UUID: Data]
        ) -> [UUID: String] {
            var failures: [UUID: String] = [:]

            for plugin in plugins {
                guard let stateData = statesByInsertID[plugin.insert.id] else {
                    continue
                }

                markLiveStateMutated()
                do {
                    try applySerializedPluginState(stateData, to: plugin.unit)
                } catch {
                    failures[plugin.insert.id] = plugin.plugin.name
                }
            }

            return failures
        }

        private func livePluginClassInfo(for unit: AudioUnit) -> CFPropertyList? {
            var classInfo: Unmanaged<CFPropertyList>?
            var propertySize = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
            let status = AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_ClassInfo,
                kAudioUnitScope_Global,
                0,
                &classInfo,
                &propertySize
            )

            guard status == noErr, let classInfo else {
                return nil
            }

            return classInfo.takeRetainedValue()
        }

        private func serializedPluginState(for unit: AudioUnit) -> Data? {
            guard let classInfo = livePluginClassInfo(for: unit) else {
                return nil
            }

            return try? PropertyListSerialization.data(
                fromPropertyList: classInfo,
                format: .binary,
                options: 0
            )
        }

        private func applySerializedPluginState(_ data: Data?, to unit: AudioUnit) throws {
            guard let data else { return }
            let propertyList = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard propertyList is [String: Any] else {
                throw AudioHostError("Saved Audio Unit state is not a property-list dictionary.")
            }
            let cfPropertyList = propertyList as CFPropertyList
            var unmanagedPropertyList = Unmanaged.passUnretained(cfPropertyList)
            _ = try withExtendedLifetime(cfPropertyList) {
                try checkStatus(
                    AudioUnitSetProperty(
                        unit,
                        kAudioUnitProperty_ClassInfo,
                        kAudioUnitScope_Global,
                        0,
                        &unmanagedPropertyList,
                        UInt32(MemoryLayout<Unmanaged<CFPropertyList>>.size)
                    ),
                    "Failed to restore saved Audio Unit state"
                )
            }
        }

        private func provideEffectInput(
            ioData: UnsafeMutablePointer<AudioBufferList>?,
            frameCount: UInt32
        ) -> OSStatus {
            guard let ioData else { return noErr }

            let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
            let frames = Int(frameCount)
            guard frames >= 0, frames <= currentInputFrameCount else {
                return kAudioUnitErr_TooManyFramesToProcess
            }
            guard !bufferList.isEmpty else { return noErr }

            let byteSize = UInt32(frames * MemoryLayout<Float>.size)

            if let currentInputSource1 {
                if let destination = bufferList[0].mData?.assumingMemoryBound(to: Float.self) {
                    guard bufferList[0].mDataByteSize >= byteSize else {
                        return kAudioUnitErr_TooManyFramesToProcess
                    }
                    destination.update(from: currentInputSource1, count: frames)
                } else {
                    bufferList[0].mData = UnsafeMutableRawPointer(currentInputSource1)
                }
                bufferList[0].mDataByteSize = byteSize
            }

            if configuration.channelCount == 2,
               let currentInputSource2,
               bufferList.count > 1 {
                if let destination = bufferList[1].mData?.assumingMemoryBound(to: Float.self) {
                    guard bufferList[1].mDataByteSize >= byteSize else {
                        return kAudioUnitErr_TooManyFramesToProcess
                    }
                    destination.update(from: currentInputSource2, count: frames)
                } else {
                    bufferList[1].mData = UnsafeMutableRawPointer(currentInputSource2)
                }
                bufferList[1].mDataByteSize = byteSize
            }

            return noErr
        }

        private static let effectInputCallback: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
            let runtime = Unmanaged<TrackRuntime>.fromOpaque(inRefCon).takeUnretainedValue()
            return runtime.provideEffectInput(ioData: ioData, frameCount: inNumberFrames)
        }

        private static func createEffectUnit(
            plugin: AudioUnitPluginInfo,
            sampleRate: Double,
            channelCount: Int,
            maximumFrames: Int,
            owner: TrackRuntime
        ) throws -> AudioUnit {
            var componentDescription = plugin.componentDescription
            guard let component = AudioComponentFindNext(nil, &componentDescription) else {
                throw AudioHostError("The selected Audio Unit could not be found anymore.")
            }

            var createdUnit: AudioComponentInstance?
            try checkStatus(AudioComponentInstanceNew(component, &createdUnit), "Failed to instantiate Audio Unit")

            guard let createdUnit else {
                throw AudioHostError("Audio Unit instantiation returned no instance.")
            }

            do {
                try ensurePlugin(createdUnit, supports: channelCount, pluginName: plugin.name)

                var streamFormat = AudioStreamBasicDescription(
                    mSampleRate: sampleRate,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                    mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
                    mFramesPerPacket: 1,
                    mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
                    mChannelsPerFrame: UInt32(channelCount),
                    mBitsPerChannel: 32,
                    mReserved: 0
                )

                var maxFrames = UInt32(maximumFrames)
                var callback = AURenderCallbackStruct(
                    inputProc: effectInputCallback,
                    inputProcRefCon: Unmanaged.passUnretained(owner).toOpaque()
                )

                try checkStatus(
                    AudioUnitSetProperty(
                        createdUnit,
                        kAudioUnitProperty_SetRenderCallback,
                        kAudioUnitScope_Input,
                        0,
                        &callback,
                        UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                    ),
                    "Failed to install track Audio Unit input callback"
                )
                try checkStatus(
                    AudioUnitSetProperty(
                        createdUnit,
                        kAudioUnitProperty_StreamFormat,
                        kAudioUnitScope_Input,
                        0,
                        &streamFormat,
                        UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    ),
                    "Failed to set track Audio Unit input format"
                )
                try checkStatus(
                    AudioUnitSetProperty(
                        createdUnit,
                        kAudioUnitProperty_StreamFormat,
                        kAudioUnitScope_Output,
                        0,
                        &streamFormat,
                        UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    ),
                    "Failed to set track Audio Unit output format"
                )
                try checkStatus(
                    AudioUnitSetProperty(
                        createdUnit,
                        kAudioUnitProperty_MaximumFramesPerSlice,
                        kAudioUnitScope_Global,
                        0,
                        &maxFrames,
                        UInt32(MemoryLayout<UInt32>.size)
                    ),
                    "Failed to set track Audio Unit maximum frames per slice"
                )
                try checkStatus(AudioUnitInitialize(createdUnit), "Failed to initialize track Audio Unit")

                return createdUnit
            } catch {
                AudioComponentInstanceDispose(createdUnit)
                throw error
            }
        }

        private static func latencyFrames(for unit: AudioUnit, sampleRate: Double) -> Int {
            guard sampleRate > 0 else { return 0 }
            var latencySeconds = Float64(0)
            var size = UInt32(MemoryLayout<Float64>.size)
            let status = AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_Latency,
                kAudioUnitScope_Global,
                0,
                &latencySeconds,
                &size
            )
            guard status == noErr, latencySeconds > 0 else { return 0 }
            return Int(ceil(latencySeconds * sampleRate))
        }

        private static func ensurePlugin(
            _ unit: AudioUnit,
            supports channelCount: Int,
            pluginName: String
        ) throws {
            var size: UInt32 = 0
            var writable: DarwinBoolean = false
            let infoStatus = AudioUnitGetPropertyInfo(
                unit,
                kAudioUnitProperty_SupportedNumChannels,
                kAudioUnitScope_Global,
                0,
                &size,
                &writable
            )

            guard infoStatus == noErr, size > 0 else {
                return
            }

            let infoCount = Int(size) / MemoryLayout<AUChannelInfo>.stride
            var channelInfos = Array(repeating: AUChannelInfo(inChannels: 0, outChannels: 0), count: infoCount)

            try channelInfos.withUnsafeMutableBytes { bytes in
                guard let baseAddress = bytes.baseAddress else {
                    throw AudioHostError("Failed to inspect \(pluginName) channel support.")
                }
                try checkStatus(
                    AudioUnitGetProperty(
                        unit,
                        kAudioUnitProperty_SupportedNumChannels,
                        kAudioUnitScope_Global,
                        0,
                        baseAddress,
                        &size
                    ),
                    "Failed to inspect \(pluginName) channel support"
                )
            }

            let supported = channelInfos.contains { info in
                let input = Int(info.inChannels)
                let output = Int(info.outChannels)
                if input == channelCount && output == channelCount { return true }
                if input == -1 && output == -1 { return true }
                if input == -1 && output == -2 { return true }
                if input == channelCount && output == -1 { return true }
                if input == -1 && output == channelCount { return true }
                return false
            }

            if !supported {
                throw AudioHostError("\(pluginName) does not support \(channelCount)-channel track processing.")
            }
        }
    }

}

extension MultiTrackAudioHostController.TrackRuntime {
    struct LoadSignature: Hashable, Codable {
        let trackID: UUID
        let channelCount: Int
        let pluginIDs: [String]
        let pluginStateDigests: [Data]
        let processingFrames: Int
        let sampleRateHz: Int
        let latencyClass: TrackLatencyClass
    }

    var loadSignature: LoadSignature? {
        guard let initialPluginStateDigests else { return nil }
        return makeLoadSignature(pluginStateDigests: initialPluginStateDigests)
    }

    /// Returns the track's load signature and steady-state render duration in
    /// nanoseconds when every plugin's live state could be verified and stayed
    /// unmutated throughout the run.
    func capturedSteadyStateLoadMeasurement() -> (signature: LoadSignature, averageNanos: UInt64)? {
        guard liveStateMutatedFlag.load() == 0,
              let initialPluginStateDigests,
              let finalDigests = currentLivePluginStateDigests(),
              finalDigests == initialPluginStateDigests,
              let averageNanos = renderTelemetry.steadyStateAverageDurationNanos() else {
            return nil
        }
        return (makeLoadSignature(pluginStateDigests: finalDigests), averageNanos)
    }

    private func makeLoadSignature(pluginStateDigests: [Data]) -> LoadSignature {
        LoadSignature(
            trackID: configuration.id,
            channelCount: configuration.channelCount,
            pluginIDs: plugins.map(\.plugin.id),
            pluginStateDigests: pluginStateDigests,
            processingFrames: processingFrames,
            sampleRateHz: Int(sampleRate.rounded()),
            latencyClass: configuration.latencyClass
        )
    }

    func captureInitialLoadSignatureBaseline() {
        liveStateMutatedFlag.reset()
        initialPluginStateDigests = currentLivePluginStateDigests()
    }

    func currentLivePluginStateDigests() -> [Data]? {
        var digests: [Data] = []
        digests.reserveCapacity(plugins.count)
        for plugin in plugins {
            guard let classInfo = livePluginClassInfo(for: plugin.unit),
                  let digest = canonicalPropertyListDigest(for: classInfo) else {
                return nil
            }
            digests.append(digest)
        }
        return digests
    }
}
