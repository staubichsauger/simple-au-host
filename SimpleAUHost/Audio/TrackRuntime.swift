import Accelerate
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

        /// Who may run this track's plugins. Every thread claims the track first, so a plugin is never
        /// entered twice, even after a stuck worker has been replaced.
        private enum RenderState {
            static let idle: UInt64 = 0
            static let queued: UInt64 = 1
            static let rendering: UInt64 = 2
            static let finished: UInt64 = 3
        }

        let configuration: MultiTrackTrackConfiguration
        let plan: TrackLatencyPlan
        let renderFrameCapacity: Int
        let sampleRate: Double
        var processingFrames: Int { plan.blockFrames }

        var plugins: [PluginRuntime] = []
        var cachedWavesTuneStrengthParameterIDs: [UUID: (speed: AudioUnitParameterID, noteTransition: AudioUnitParameterID)] = [:]
        private var wetBufferList: UnsafeMutableAudioBufferListPointer?
        /// Rendered audio of Buffered and Broadcast tracks, addressed by input position.
        private let output: AudioTimeline?
        private var inputScratch1: UnsafeMutablePointer<Float>?
        private var inputScratch2: UnsafeMutablePointer<Float>?
        private var outputScratch1: UnsafeMutablePointer<Float>?
        private var outputScratch2: UnsafeMutablePointer<Float>?
        private var intermediateScratch1: UnsafeMutablePointer<Float>?
        private var intermediateScratch2: UnsafeMutablePointer<Float>?
        private var currentInputSource1: UnsafeMutablePointer<Float>?
        private var currentInputSource2: UnsafeMutablePointer<Float>?
        private var currentInputFrameCount = 0
        private var renderSampleTime: Double = 0
        /// Render thread only. Position that continues the audio the plugins saw last.
        private var nextRenderPosition: Int?
        /// Output frames that still carry look-ahead audio from before a skipped stretch.
        private var staleFrames = 0
        /// Latency of the whole chain as last reported. Plugins are never asked on a render thread.
        private let cachedLatencyFrames = AtomicCounter()
        private let audioDropoutCounter = AtomicCounter()
        private let droppedFrameCounter = AtomicCounter()
        /// Blocks where a plugin returned an error and the track passed its input through.
        let renderFailureCounter = AtomicCounter()
        private let renderState = AtomicCounter()
        /// Written before the state becomes `queued`, read by the thread that claims the track.
        private var queuedPosition = 0
        private var queuedFrames = 0
        private var queuedMeasurementStart: UInt64?
        private let peakCompletion = AtomicCounter()
        /// Written by the rendering thread before the state becomes `finished`.
        private var finishedStaleFrames = 0
        /// Audio thread only. False when this callback's render could not be queued, so a late
        /// result of an earlier callback is never played at the wrong time.
        private var isCurrentRenderQueued = false
        private let health = PluginHealth()
        private let renderTelemetry = RenderTelemetry()
        private let lastRenderDuration = AtomicCounter()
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
            plan: TrackLatencyPlan,
            sampleRate: Double,
            maximumCallbackFrames: Int
        ) throws {
            self.configuration = configuration
            self.sampleRate = sampleRate
            self.plan = plan
            loudness = configuration.latencyClass == .broadcast ? MomentaryLoudness(sampleRate: sampleRate) : nil
            let isRealtime = configuration.latencyClass == .realtime
            renderFrameCapacity = isRealtime ? max(plan.blockFrames, maximumCallbackFrames) : plan.blockFrames
            // Holds the delay, one block being written and the longest hardware callback, twice over.
            output = isRealtime ? nil : AudioTimeline(
                channelCount: configuration.channelCount,
                minimumCapacity: 4 * (plan.delayFrames + plan.blockFrames + maximumCallbackFrames)
            )
            let initialTrimGain = MultiTrackTrackConfiguration.linearGain(forDecibels: configuration.inputTrimDB)
            let initialMuteGain: Float = configuration.isMuted ? 0.0 : 1.0
            self.targetInputTrimGain = AtomicFloat(initialTrimGain)
            self.targetMuteGain = AtomicFloat(initialMuteGain)
            self.inputTrimSmoother = RealtimeGainSmoother(initialGain: initialTrimGain, sampleRate: sampleRate)
            self.muteSmoother = RealtimeGainSmoother(initialGain: initialMuteGain, sampleRate: sampleRate)

            prepareBuffers()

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
            pluginLatencyFrames()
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

        @discardableResult
        func pluginLatencyFrames() -> Int {
            guard !isUnresponsive else { return Int(cachedLatencyFrames.load()) }
            let frames = plugins.reduce(0) { total, pluginRuntime in
                total + Self.latencyFrames(for: pluginRuntime.unit, sampleRate: sampleRate)
            }
            cachedLatencyFrames.store(UInt64(frames))
            return frames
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

        /// Only before audio runs. Without a fade, so a muted microphone is never heard.
        func startMuted(_ isMuted: Bool) {
            setMuted(isMuted)
            muteSmoother = RealtimeGainSmoother(initialGain: isMuted ? 0 : 1, sampleRate: sampleRate)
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

        func resetTelemetry() {
            renderTelemetry.reset()
            peakCompletion.reset()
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

        func estimatedLoadWeight() -> Int {
            let channelWeight = configuration.channelCount
            let pluginWeight = max(1, plugins.count * 4)
            let latencyWeight = configuration.latencyClass == .broadcast ? 2 : 1
            return channelWeight * pluginWeight * latencyWeight
        }

        // MARK: Realtime rendering

        /// Marks the track as ready to render. Does nothing while an earlier render is still running.
        /// `measuredFrom` is when the callback began, or nil if this one should not count.
        func queueRealtimeRender(position: Int, frameCount: Int, measuredFrom start: UInt64?) {
            isCurrentRenderQueued = renderState.load() != RenderState.rendering
            guard isCurrentRenderQueued else { return }
            queuedPosition = position
            queuedFrames = frameCount
            queuedMeasurementStart = start
            renderState.store(RenderState.queued)
        }

        /// Renders the queued callback on the calling thread unless another thread claimed it first.
        func renderQueuedRealtime(from input: AudioTimeline, onAudioThread: Bool) {
            guard renderState.compareExchange(expected: RenderState.queued, desired: RenderState.rendering) else { return }
            guard let inputScratch1 else { return renderState.store(RenderState.idle) }
            let renderStart = currentUptimeNanoseconds()
            health.isOnAudioThread = onAudioThread
            readInput(from: input, channel: inputStartChannelOffset, into: inputScratch1)
            if configuration.channelCount == 2, let inputScratch2 {
                readInput(from: input, channel: inputStartChannelOffset + 1, into: inputScratch2)
            }
            beginRendering(at: queuedPosition, frameCount: queuedFrames)
            let didRenderCleanly = render(frameCount: queuedFrames, input1: inputScratch1, input2: inputScratch2)
            finishedStaleFrames = takeStaleFrames(of: queuedFrames, wasProcessed: didRenderCleanly)
            if let outputScratch1 { clearAudioBuffer(outputScratch1, frameCount: finishedStaleFrames) }
            if let outputScratch2 { clearAudioBuffer(outputScratch2, frameCount: finishedStaleFrames) }
            if !health.endStall() {
                let now = currentUptimeNanoseconds()
                recordRenderDuration(now - renderStart)
                if let queuedMeasurementStart { peakCompletion.storeMax(now - queuedMeasurementStart) }
            }
            renderState.store(RenderState.finished)
        }

        private func readInput(from input: AudioTimeline, channel: Int, into destination: UnsafeMutablePointer<Float>) {
            let received = input.read(into: destination, channel: channel, at: queuedPosition, count: queuedFrames)
            clearAudioBuffer(destination + received, frameCount: queuedFrames - received)
        }

        /// Call before every render. A plugin with look-ahead returns audio from its last calls first.
        /// After a skipped stretch that audio is too late by now.
        private func beginRendering(at position: Int, frameCount: Int) {
            if let nextRenderPosition, nextRenderPosition != position {
                staleFrames = Int(cachedLatencyFrames.load())
                // Plugins see time pass, but never go backwards.
                renderSampleTime += Double(max(0, position - nextRenderPosition))
            }
            nextRenderPosition = position + frameCount
        }

        /// How many frames at the start of this render must stay silent because they are too late.
        /// Unprocessed input after a plugin error never is.
        private func takeStaleFrames(of frameCount: Int, wasProcessed: Bool) -> Int {
            let stale = wasProcessed ? min(staleFrames, frameCount) : 0
            staleFrames -= stale
            return stale
        }

        /// True once the audio thread has nothing left to wait for.
        var isRealtimeRenderSettled: Bool { !isCurrentRenderQueued || renderState.load() == RenderState.finished }

        /// Writes the finished callback to the hardware buffers. A late track stays silent.
        func deliverRealtimeOutput(into buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int) {
            if isCurrentRenderQueued, renderState.compareExchange(expected: RenderState.finished, desired: RenderState.idle) {
                if let destination = outputPointer(0, in: buffers), let outputScratch1 {
                    destination.update(from: outputScratch1, count: frameCount)
                }
                if let destination = outputPointer(1, in: buffers), let outputScratch2 {
                    destination.update(from: outputScratch2, count: frameCount)
                }
                recordDroppedFrames(finishedStaleFrames)
            } else {
                // Nobody claimed it in time, and by the next callback it would be too late.
                _ = renderState.compareExchange(expected: RenderState.queued, desired: RenderState.idle)
                recordDroppedFrames(frameCount)
            }
            applyOutputMuteAndMeter(into: buffers, frameCount: frameCount)
        }

        // MARK: Worker rendering

        /// Renders one block. Its output becomes audible exactly `plan.delayFrames` after its input.
        func renderBlock(
            at position: Int,
            input1: UnsafeMutablePointer<Float>,
            input2: UnsafeMutablePointer<Float>?
        ) {
            guard let output,
                  renderState.compareExchange(expected: RenderState.idle, desired: RenderState.rendering) else { return }
            defer { renderState.store(RenderState.idle) }
            let renderStart = currentUptimeNanoseconds()
            beginRendering(at: position, frameCount: plan.blockFrames)
            let didRenderCleanly = render(
                frameCount: plan.blockFrames,
                input1: input1,
                input2: configuration.channelCount == 2 ? input2 : nil
            )
            guard !health.endStall(), let outputScratch1 else { return }
            recordRenderDuration(currentUptimeNanoseconds() - renderStart, includeInSteadyState: didRenderCleanly)
            let stale = takeStaleFrames(of: plan.blockFrames, wasProcessed: didRenderCleanly)
            output.write(outputScratch1, channel: 0, at: position, count: plan.blockFrames)
            if configuration.channelCount == 2, let outputScratch2 {
                output.write(outputScratch2, channel: 1, at: position, count: plan.blockFrames)
            }
            if position == output.end {
                // Follows a plugin error. The blocks before this one still have to play.
                for channel in 0..<configuration.channelCount { output.clear(channel: channel, at: position, count: stale) }
                output.publish(from: position, count: plan.blockFrames)
                recordDroppedFrames(stale)
            } else if stale < plan.blockFrames {
                // Follows a gap. Unpublished frames count as part of it when their time comes.
                output.publish(from: position + stale, count: plan.blockFrames - stale)
            }
        }

        /// Writes the audio that belongs to this moment. `position` is what Realtime tracks play now.
        func deliverBufferedOutput(
            into buffers: UnsafeMutableAudioBufferListPointer, position: Int, frameCount: Int, capturedFrames: Int
        ) {
            guard let output else { return }
            let start = position - plan.delayFrames
            // Nothing was captured yet for the first `delayFrames`.
            let leadIn = min(frameCount, max(0, -start))
            let wanted = frameCount - leadIn
            if wanted > 0 {
                var received = wanted
                for channel in 0..<configuration.channelCount {
                    guard let destination = outputPointer(channel, in: buffers) else { continue }
                    let count = output.read(into: destination + leadIn, channel: channel, at: start + leadIn, count: wanted)
                    received = min(received, count)
                }
                // The worker may publish between the two reads. Half a stereo signal is worse than none.
                for channel in 0..<configuration.channelCount {
                    guard let destination = outputPointer(channel, in: buffers) else { continue }
                    clearAudioBuffer(destination + leadIn + received, frameCount: wanted - received)
                }
                // Input that never came is the device's gap, not this track's.
                let uncaptured = max(0, start + frameCount - capturedFrames)
                recordDroppedFrames(wanted - received - uncaptured)
            }
            applyOutputMuteAndMeter(into: buffers, frameCount: frameCount)
        }

        private func outputPointer(_ channel: Int, in buffers: UnsafeMutableAudioBufferListPointer) -> UnsafeMutablePointer<Float>? {
            let index = configuration.outputStartChannel - 1 + channel
            guard channel < configuration.channelCount, index >= 0, index < buffers.count else { return nil }
            return buffers[index].mData?.assumingMemoryBound(to: Float.self)
        }

        // MARK: Plugin health

        var isStalled: Bool { health.isStalled }
        /// Check before asking a plugin for anything. One that hangs may hold a lock, and then the
        /// caller, often the main thread, would hang with it.
        var isUnresponsive: Bool { health.isUnresponsive }

        func requireResponsive() throws {
            if isUnresponsive { throw AudioHostError("A plugin on \(configuration.name) is not responding.") }
        }

        /// The plugin that has been rendering for longer than `limit`, if any.
        func stuckPlugin(after limit: Duration) -> (name: String, isOnAudioThread: Bool)? {
            guard !isStalled, let index = health.pluginRendering(forLongerThan: limit), plugins.indices.contains(index) else { return nil }
            return (plugins[index].plugin.name, health.isOnAudioThread)
        }

        /// Gives up on the running render. The track stays silent until its plugin returns.
        func markStalled() { health.markStalled() }

        /// Names of plugins that produced NaN or infinite samples since the last call.
        func consumeInvalidOutputPlugins() -> [String] {
            health.consumeInvalidPlugins(count: plugins.count).map { plugins[$0].plugin.name }
        }

        private func prepareBuffers() {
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

        @discardableResult
        private func render(
            frameCount: Int,
            input1: UnsafeMutablePointer<Float>,
            input2: UnsafeMutablePointer<Float>?
        ) -> Bool {
            guard let outputScratch1 else { return false }

            let originalInput2 = configuration.channelCount == 2 ? input2 : nil
            // Keep an invalid sample from the device out of every plugin's internal state.
            Self.silenceIfInvalid(input1, frameCount: frameCount)
            if let originalInput2 { Self.silenceIfInvalid(originalInput2, frameCount: frameCount) }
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

                health.beginRendering(plugin: index)
                let status = AudioUnitRender(
                    plugin.unit,
                    &renderFlags,
                    &timeStamp,
                    0,
                    UInt32(frameCount),
                    wetBufferList!.unsafeMutablePointer
                )
                health.endRendering()

                if status != noErr {
                    currentInputSource1 = nil
                    currentInputSource2 = nil
                    currentInputFrameCount = 0
                    renderSampleTime += Double(frameCount)
                    renderFailureCounter.increment()
                    // The plugins after this one missed the block, so their look-ahead audio is old now.
                    staleFrames = Int(cachedLatencyFrames.load())
                    outputScratch1.update(from: trimmedInput1, count: frameCount)
                    if configuration.channelCount == 2, let trimmedInput2, let outputScratch2 {
                        outputScratch2.update(from: trimmedInput2, count: frameCount)
                    }
                    return false
                }

                adoptPluginBuffers(destination1, destination2, frameCount: frameCount)
                let isFirstValid = Self.silenceIfInvalid(destination1, frameCount: frameCount)
                let isSecondValid = destination2.map { Self.silenceIfInvalid($0, frameCount: frameCount) } ?? true
                if !isFirstValid || !isSecondValid {
                    // Filters that once held NaN usually stay broken, so clear the plugin's state too.
                    if let destination2 { clearAudioBuffer(destination2, frameCount: frameCount) }
                    clearAudioBuffer(destination1, frameCount: frameCount)
                    if health.noteInvalidOutput(plugin: index) {
                        health.beginRendering(plugin: index)
                        AudioUnitReset(plugin.unit, kAudioUnitScope_Global, 0)
                        health.endRendering()
                    }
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

        /// A plugin may return its own buffers instead of filling the ones it was given.
        private func adoptPluginBuffers(
            _ destination1: UnsafeMutablePointer<Float>,
            _ destination2: UnsafeMutablePointer<Float>?,
            frameCount: Int
        ) {
            guard let wetBufferList else { return }
            if let data = wetBufferList[0].mData?.assumingMemoryBound(to: Float.self), data != destination1 {
                destination1.update(from: data, count: frameCount)
            }
            if let destination2, wetBufferList.count > 1,
               let data = wetBufferList[1].mData?.assumingMemoryBound(to: Float.self), data != destination2 {
                destination2.update(from: data, count: frameCount)
            }
        }

        /// Clears the buffer and returns false if it holds NaN, infinity or an absurdly large value.
        @discardableResult
        private static func silenceIfInvalid(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) -> Bool {
            var sum: Float = 0
            vDSP_svemg(buffer, 1, &sum, vDSP_Length(frameCount))
            if sum.isFinite { return true }
            clearAudioBuffer(buffer, frameCount: frameCount)
            return false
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

        private func recordDroppedFrames(_ frameCount: Int) {
            guard frameCount > 0 else { return }
            audioDropoutCounter.increment()
            droppedFrameCounter.add(UInt64(frameCount))
        }

        /// Longest time from the start of a hardware callback until this track was done, even if too late.
        var peakCompletionNanoseconds: UInt64 { peakCompletion.load() }

        var lastRenderNanoseconds: UInt64 { lastRenderDuration.load() }

        private func recordRenderDuration(_ nanoseconds: UInt64, includeInSteadyState: Bool = true) {
            lastRenderDuration.store(nanoseconds)
            renderTelemetry.record(
                durationNanoseconds: nanoseconds,
                includeInSteadyState: includeInSteadyState
            )
        }

        /// Leaves out plugins that cannot be read now. What the show already knows about them is newer
        /// than the state this run started with.
        func serializedPluginStates() -> [UUID: Data] {
            guard !isUnresponsive else { return [:] }
            var states: [UUID: Data] = [:]
            for plugin in plugins { states[plugin.insert.id] = serializedPluginState(for: plugin.unit) }
            pluginLatencyFrames()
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
                guard !isUnresponsive else {
                    failures[plugin.insert.id] = plugin.plugin.name
                    continue
                }

                markLiveStateMutated()
                do {
                    try applySerializedPluginState(stateData, to: plugin.unit)
                } catch {
                    failures[plugin.insert.id] = plugin.plugin.name
                }
            }

            // Another preset may need another look-ahead.
            pluginLatencyFrames()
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
        guard !isUnresponsive, liveStateMutatedFlag.load() == 0,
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
