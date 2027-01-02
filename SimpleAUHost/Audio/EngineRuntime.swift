@preconcurrency import AudioToolbox
import Foundation

extension MultiTrackAudioHostController {
    /// One run of the engine, from start to stop. Its collections never change while audio runs, so
    /// the callbacks read them without locking.
    ///
    /// All audio is addressed by its input position. The input callback appends to `input`, the
    /// output callback plays position minus the track's fixed delay.
    final class EngineRuntime: AudioIOHandler, @unchecked Sendable {
        let configuration: MultiTrackHostConfiguration
        let format: AudioHardwareFormat
        let tracks: [TrackRuntime]
        let realtimeTracks: [TrackRuntime]
        private let delayedTracks: [TrackRuntime]
        let shards: [BufferedTrackWorkerShard]
        let pool: RealtimeRenderPool?
        let input: AudioTimeline
        private let usedInputChannels: [Int]
        private let recorder: MP3Recorder

        // Shared with other threads.
        let playedThrough: AtomicCounter
        let invalidatedFlag: AtomicCounter
        private let firstFault = AtomicCounter()
        let inputCallbacks = AtomicCounter()
        let outputCallbacks = AtomicCounter()
        let dropoutCounter = AtomicCounter()
        let droppedFrameCounter = AtomicCounter()
        private let resetGaps = AtomicCounter()
        private let resetFrames = AtomicCounter()
        let resyncCounter = AtomicCounter()
        let overloadCounter = AtomicCounter()
        /// See `PlaybackClock.isInputLate`.
        private let isInputLate = AtomicCounter()
        private let isInputTimeUnreliable = AtomicCounter()
        let peakInputFrames = AtomicCounter()
        let peakOutputFrames = AtomicCounter()
        /// Time all Realtime tracks took together, per hardware callback.
        let realtimeTelemetry = RenderTelemetry()
        private let warmupFrames: Int

        // Input callback only.
        private var inputClock = CallbackClock()
        // Output callback only.
        private var clock = PlaybackClock()
        private var outputClock = CallbackClock()

        struct Parts {
            let tracks: [TrackRuntime]
            let shards: [BufferedTrackWorkerShard]
            let pool: RealtimeRenderPool?
            let input: AudioTimeline
            let playedThrough: AtomicCounter
            let invalidatedFlag: AtomicCounter
        }

        init(configuration: MultiTrackHostConfiguration, format: AudioHardwareFormat, parts: Parts, recorder: MP3Recorder, warmupFrames: Int) {
            self.configuration = configuration
            self.format = format
            self.recorder = recorder
            self.warmupFrames = warmupFrames
            tracks = parts.tracks
            realtimeTracks = parts.tracks.filter(\.isRealtime)
            delayedTracks = parts.tracks.filter(\.isBuffered)
            shards = parts.shards
            pool = parts.pool
            input = parts.input
            playedThrough = parts.playedThrough
            invalidatedFlag = parts.invalidatedFlag
            usedInputChannels = Set(parts.tracks.flatMap(\.inputChannelOffsets))
                .filter { (0..<parts.input.channelCount).contains($0) }
                .sorted()
        }

        var isInvalidated: Bool { invalidatedFlag.load() != 0 }
        /// Realtime tracks stay silent for as long as this lasts.
        var lacksRealtimeInput: Bool { isInputLate.load() != 0 && !realtimeTracks.isEmpty }
        var hasExceededCallbackCapacity: Bool { firstFault.load() != 0 }

        /// Outputs silence from now on and lets the workers exit.
        func invalidate() {
            invalidatedFlag.store(1)
            for shard in shards { shard.wake() }
        }

        func startWorkers() {
            for shard in shards { shard.startWorker() }
            pool?.start()
        }

        func requestStop() {
            for shard in shards { shard.requestStop() }
            pool?.requestStop()
        }

        func joinStopped(deadline: DispatchTime) -> Bool {
            var exitedCleanly = pool?.joinStopped(deadline: deadline) ?? true
            for shard in shards where !shard.joinStopped(deadline: deadline) { exitedCleanly = false }
            return exitedCleanly
        }

        // MARK: Hardware callbacks

        func handleInput(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, timeStamp: UnsafePointer<AudioTimeStamp>?) {
            guard !isInvalidated else { return }
            peakInputFrames.storeMax(UInt64(frameCount))
            recorder.input.capture(buffers, frames: UInt32(frameCount))
            fillInputGap(inputClock.gap(before: timeStamp, frameCount: frameCount, sampleRate: format.sampleRate))
            // Stays set until the output callback has seen it.
            if !inputClock.isReliable { isInputTimeUnreliable.store(1) }
            let position = input.end
            for channel in usedInputChannels {
                if channel < buffers.count, let samples = buffers[channel].mData?.assumingMemoryBound(to: Float.self) {
                    input.write(samples, channel: channel, at: position, count: frameCount)
                } else {
                    input.clear(channel: channel, at: position, count: frameCount)
                }
            }
            finishInput(from: position, frameCount: frameCount)
            inputCallbacks.increment()
        }

        /// The timeline still advances, so one failed read does not change any track's delay. It does
        /// not count as a callback, so a device that only fails is noticed as stalled.
        func inputFailed(frameCount: Int) {
            guard !isInvalidated else { return }
            recordDroppedFrames(frameCount)
            inputClock.skip(frameCount: frameCount)
            let position = input.end
            for channel in usedInputChannels { input.clear(channel: channel, at: position, count: frameCount) }
            finishInput(from: position, frameCount: frameCount)
        }

        /// Missed input becomes silence of the same length, so everything after it stays on time. With
        /// Realtime tracks the output counts it, because it misses the same frames.
        private func fillInputGap(_ gap: Int) {
            guard gap > 0 else { return }
            if realtimeTracks.isEmpty { recordDroppedFrames(gap) }
            let position = input.end
            input.appendGap(count: gap, channels: usedInputChannels)
            for shard in shards { shard.inputAdvanced(from: position, to: position + gap) }
        }

        private func finishInput(from position: Int, frameCount: Int) {
            input.publish(from: position, count: frameCount)
            for shard in shards { shard.inputAdvanced(from: position, to: position + frameCount) }
        }

        /// `buffers` arrive cleared, so everything a track does not write stays silent.
        func handleOutput(_ buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, timeStamp: UnsafePointer<AudioTimeStamp>?) {
            guard !isInvalidated else { return }
            peakOutputFrames.storeMax(UInt64(frameCount))
            let gap = outputClock.gap(before: timeStamp, frameCount: frameCount, sampleRate: format.sampleRate)
            if clock.hasStarted { recordDroppedFrames(gap) }
            let capturedFrames = input.end
            guard let slice = clock.advance(
                capturedFrames: capturedFrames, frameCount: frameCount, outputGap: gap,
                isTimeReliable: isInputTimeUnreliable.exchange(0) == 0 && outputClock.isReliable
            ) else {
                outputCallbacks.increment()
                return
            }
            // Delayed tracks do not need input this new.
            if !realtimeTracks.isEmpty { recordDroppedFrames(slice.missingFrames) }
            if slice.correction != 0 {
                resyncCounter.increment()
                // A step back makes up for input that Realtime tracks were missing until now.
                recordDroppedFrames(realtimeTracks.isEmpty ? abs(slice.correction) : slice.correction)
            }
            isInputLate.store(clock.isInputLate ? 1 : 0)
            playedThrough.store(UInt64(slice.position + frameCount))

            renderRealtimeTracks(slice, frameCount: frameCount)
            for track in realtimeTracks { track.deliverRealtimeOutput(into: buffers, frameCount: frameCount) }
            for track in delayedTracks {
                track.deliverBufferedOutput(
                    into: buffers, position: slice.position, frameCount: frameCount, capturedFrames: capturedFrames
                )
            }
            recorder.output.capture(buffers, frames: UInt32(frameCount))
            outputCallbacks.increment()
        }

        func noteOverload() { overloadCounter.increment() }

        func rejectCallback(frameCount: Int) {
            recordDroppedFrames(frameCount)
            if firstFault.exchange(1) == 0 { invalidate() }
        }

        private func renderRealtimeTracks(_ slice: PlaybackClock.Slice, frameCount: Int) {
            guard !realtimeTracks.isEmpty else { return }
            let start = currentUptimeNanoseconds()
            let isWarmedUp = slice.position >= warmupFrames
            for track in realtimeTracks {
                track.queueRealtimeRender(
                    position: slice.position, frameCount: frameCount, measuredFrom: isWarmedUp ? start : nil
                )
            }
            if let pool {
                pool.renderQueuedTracks()
            } else {
                for track in realtimeTracks { track.renderQueuedRealtime(from: input, onAudioThread: true) }
            }
            if isWarmedUp {
                realtimeTelemetry.record(durationNanoseconds: currentUptimeNanoseconds() - start)
            }
        }

        private func recordDroppedFrames(_ frameCount: Int) {
            guard frameCount > 0 else { return }
            dropoutCounter.increment()
            droppedFrameCounter.add(UInt64(frameCount))
        }

        // MARK: Diagnostics

        /// Since the last reset.
        func dropoutCount() -> UInt64 {
            let before = resetGaps.load()
            return tracks.reduce(dropoutCounter.load()) { $0 + $1.audioDropoutCount() } - before
        }

        func droppedFrameCount() -> UInt64 {
            let before = resetFrames.load()
            return tracks.reduce(droppedFrameCounter.load()) { $0 + $1.droppedFrameCount() } - before
        }

        /// The counters themselves keep running, so no gap is lost while audio runs.
        func resetDropoutCount(to gaps: UInt64, frames: UInt64) {
            resetGaps.store(gaps)
            resetFrames.store(frames)
        }

        func resetTelemetry() {
            peakInputFrames.reset()
            peakOutputFrames.reset()
            realtimeTelemetry.reset()
            for track in tracks { track.resetTelemetry() }
            for shard in shards { shard.resetTelemetry() }
        }

        func plan(for latencyClass: TrackLatencyClass) -> TrackLatencyPlan {
            TrackLatencyPlan(
                latencyClass: latencyClass, settings: configuration.latencyBufferSettings, hardwareBufferSize: format.bufferFrames
            )
        }

        func telemetry() -> AudioEngineTelemetrySnapshot {
            AudioEngineTelemetrySnapshot(
                peakInputCallbackFrames: peakInputFrames.load(),
                peakOutputCallbackFrames: peakOutputFrames.load(),
                hardwareBufferFrames: format.bufferFrames,
                realtimeHelperCount: pool?.helperCount ?? 0,
                sampleRate: format.sampleRate,
                realtime: telemetry(for: .realtime),
                buffered: telemetry(for: .buffered),
                broadcast: telemetry(for: .broadcast)
            )
        }

        private func telemetry(for latencyClass: TrackLatencyClass) -> LatencyClassTelemetrySnapshot {
            let tracks = tracks.filter { $0.configuration.latencyClass == latencyClass }
            guard !tracks.isEmpty else { return .zero }
            let shards = shards.filter { $0.latencyClass == latencyClass }
            let plan = plan(for: latencyClass)
            let needed = latencyClass == .realtime
                ? Int((realtimePeakSeconds * format.sampleRate).rounded(.up))
                : shards.map { $0.peakNeeded() }.max() ?? 0
            return LatencyClassTelemetrySnapshot(
                trackCount: tracks.count,
                workerShardCount: shards.count,
                delayFrames: plan.delayFrames,
                renderWindowFrames: plan.renderWindowFrames,
                peakNeededFrames: needed,
                peakTrackRenderDurationMicros: tracks.map { $0.peakRenderDurationMicros() }.max() ?? 0,
                averageTrackRenderDurationMicros: Self.average(tracks.map { $0.averageRenderDurationMicros() }),
                peakShardRenderDurationMicros: shards.map { $0.peakRenderDurationMicros() }.max() ?? 0,
                averageShardRenderDurationMicros: Self.average(shards.map { $0.averageRenderDurationMicros() }),
                peakShardUtilizationPercent: shards.map { $0.peakUtilization() }.max() ?? 0,
                peakWorkerWakeupsPerSecond: shards.map { $0.peakWakeups() }.max() ?? 0,
                recommendation: recommendation(for: latencyClass)
            )
        }

        /// Longest time from a hardware callback to its last finished Realtime track. The audio thread
        /// stops waiting for late tracks, so its own time alone would be too short.
        private var realtimePeakSeconds: Double {
            let peak = realtimeTracks.reduce(realtimeTelemetry.peakDurationNanoseconds()) { max($0, $1.peakCompletionNanoseconds) }
            return Double(peak) / 1_000_000_000
        }

        /// What to change so the audio seen since the engine started would have been on time.
        /// Nil while everything was.
        func recommendation(for latencyClass: TrackLatencyClass) -> BufferRecommendation? {
            if latencyClass == .realtime {
                let period = Double(format.bufferFrames) / format.sampleRate
                let peak = realtimePeakSeconds
                guard peak > period * BufferRecommendation.realtimeShare else { return nil }
                let average = Double(realtimeTelemetry.averageDurationNanoseconds() ?? 0) / 1_000_000_000
                return .forRealtime(
                    hardwareBufferSize: format.bufferFrames, sampleRate: format.sampleRate, peakSeconds: peak, averageSeconds: average
                )
            }
            return shards.filter { $0.latencyClass == latencyClass }.compactMap { shard in
                BufferRecommendation.forWorkers(
                    latencyClass: latencyClass,
                    settings: configuration.latencyBufferSettings,
                    hardwareBufferSize: format.bufferFrames,
                    neededFrames: shard.peakNeeded(),
                    load: shard.load(sampleRate: format.sampleRate)
                )
            }.max { $0.frames < $1.frames }
        }

        private static func average(_ values: [UInt64]) -> UInt64 {
            values.isEmpty ? 0 : values.reduce(0, +) / UInt64(values.count)
        }
    }
}
