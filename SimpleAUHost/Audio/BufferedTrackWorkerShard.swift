import AudioToolbox
import Foundation

extension MultiTrackAudioHostController {
    /// Renders a group of Buffered or Broadcast tracks on one thread.
    ///
    /// Block boundaries only depend on the input, so all workers of a class process the same blocks and
    /// their tracks stay aligned no matter which worker finishes first. After the hardware skipped part
    /// of a callback, one shorter block lines them up with the callbacks again.
    final class BufferedTrackWorkerShard: @unchecked Sendable {
        let id: Int
        let latencyClass: TrackLatencyClass
        let plan: TrackLatencyPlan
        let tracks: [TrackRuntime]
        private var blockFrames: Int { plan.blockFrames }

        private let input: AudioTimeline
        /// Position up to which the hardware has played Realtime audio. Delayed tracks play
        /// `plan.delayFrames` before it.
        private let playedThrough: AtomicCounter
        private let hardwareFrames: Int
        private let warmupFrames: Int
        private let now: @Sendable () -> UInt64
        private let runtimeInvalidatedFlag: AtomicCounter
        private let inputChannelOffsets: [Int]
        private let channelIndexMap: [Int: Int]

        private let wakeup = AudioWorkerWakeup()
        /// The running thread's number. A replaced thread sees a newer one and exits.
        private let generation = AtomicCounter()
        private var exitGroup: DispatchGroup?
        private let shouldRunFlag = AtomicCounter()

        private let peakNeededFrames = AtomicCounter()
        private let renderTelemetry = RenderTelemetry()
        private let peakUtilizationPercent = AtomicCounter()
        private let peakWakeupsPerSecond = AtomicCounter()

        init(
            id: Int,
            latencyClass: TrackLatencyClass,
            plan: TrackLatencyPlan,
            tracks: [TrackRuntime],
            input: AudioTimeline,
            playedThrough: AtomicCounter,
            hardwareFrames: Int,
            warmupFrames: Int,
            now: @escaping @Sendable () -> UInt64,
            runtimeInvalidatedFlag: AtomicCounter
        ) {
            self.id = id
            self.latencyClass = latencyClass
            self.plan = plan
            self.tracks = tracks
            self.input = input
            self.playedThrough = playedThrough
            self.hardwareFrames = hardwareFrames
            self.warmupFrames = warmupFrames
            self.now = now
            self.runtimeInvalidatedFlag = runtimeInvalidatedFlag
            inputChannelOffsets = Set(tracks.flatMap(\.inputChannelOffsets)).sorted()
            channelIndexMap = Dictionary(uniqueKeysWithValues: inputChannelOffsets.enumerated().map { ($1, $0) })
        }

        /// True while the worker has rendered everything that was captured. Used by the test harness.
        var isIdle: Bool { wakeup.isWaiting }

        /// Longest time from a block being captured to all its tracks being rendered, in frames.
        /// Anything above `plan.renderWindowFrames` was audible as a gap. Leaves out the warm-up.
        func peakNeeded() -> Int { Int(peakNeededFrames.load()) }
        func peakRenderDurationMicros() -> UInt64 { renderTelemetry.peakDurationMicros() }
        func averageRenderDurationMicros() -> UInt64 { renderTelemetry.averageDurationMicros() }
        func peakUtilization() -> UInt64 { peakUtilizationPercent.load() }
        func peakWakeups() -> UInt64 { peakWakeupsPerSecond.load() }

        /// Share of real time the worker spends rendering.
        func load(sampleRate: Double) -> Double {
            guard let average = renderTelemetry.averageDurationNanoseconds(), blockFrames > 0 else { return 0 }
            return Double(average) / 1_000_000_000 * sampleRate / Double(blockFrames)
        }

        func resetTelemetry() {
            peakNeededFrames.reset()
            renderTelemetry.reset()
            peakUtilizationPercent.reset()
            peakWakeupsPerSecond.reset()
        }

        /// Called by the input callback. Wakes the worker only when a block became complete.
        func inputAdvanced(from previous: Int, to current: Int) {
            if blockStart(at: current) != blockStart(at: previous) { wakeup.signal() }
        }

        /// Start of the block that contains `position`.
        private func blockStart(at position: Int) -> Int {
            let offset = (position - input.gapEnd % hardwareFrames) % blockFrames
            return position - (offset < 0 ? offset + blockFrames : offset)
        }

        func wake() { wakeup.signal() }

        // MARK: Lifecycle

        func startWorker() {
            shouldRunFlag.store(1)
            startThread()
        }

        /// Starts a fresh thread for the remaining tracks after a plugin got stuck. The old thread
        /// keeps its resources alive and exits if the plugin ever returns.
        func replaceStuckWorker() {
            guard shouldRunFlag.load() != 0 else { return }
            startThread()
            wakeup.signal()
        }

        private func startThread() {
            generation.increment()
            let current = generation.load()
            let exitGroup = DispatchGroup()
            exitGroup.enter()
            self.exitGroup = exitGroup
            let thread = Thread { [weak self] in
                defer { exitGroup.leave() }
                self?.workerLoop(generation: current)
            }
            thread.name = "SimpleAUHost.TrackShard.\(latencyClass.rawValue).\(id)"
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        /// The wakeup latch guarantees that a worker about to wait still sees the signal, and the loop
        /// checks the run flag after every wait, so shutdown cannot hang in `wait()`.
        func requestStop() {
            shouldRunFlag.store(0)
            wakeup.signal()
        }

        @discardableResult
        func joinStopped(deadline: DispatchTime) -> Bool {
            guard let exitGroup else { return true }
            self.exitGroup = nil
            guard exitGroup.wait(timeout: deadline) == .timedOut else { return true }
            NSLog("SimpleAUHost: worker shard \(id) did not exit before deadline; detaching stalled worker.")
            return false
        }

        // MARK: Rendering

        private func workerLoop(generation current: UInt64) {
            guard blockFrames > 0, let sampleRate = tracks.first?.sampleRate, sampleRate > 0 else { return }
            // Promote shard workers to Mach real-time scheduling without an
            // isolated AudioWorkInterval: benchmarked on multi-instance AI/ML
            // plugins, per-shard work intervals starve plugins' own internal
            // helper threads once performance cores saturate.
            promoteCurrentThreadToRealtime(periodSeconds: Double(blockFrames) / sampleRate)

            // Owned by this thread, so a stuck plugin never shares buffers with the replacement worker.
            let staged = inputChannelOffsets.map { _ in UnsafeMutablePointer<Float>.allocate(capacity: blockFrames) }
            defer { staged.forEach { $0.deallocate() } }

            var usage = UsageWindow(start: now())
            // A replacement worker joins at the newest block.
            var position = max(0, blockStart(at: input.end))
            /// Missed input arrives all at once. How long that takes to work off says nothing about
            /// the plugins, so it is not measured until this worker has caught up.
            var settledGapEnd = 0

            while shouldRunFlag.load() != 0, generation.load() == current, runtimeInvalidatedFlag.load() == 0 {
                var blockEnd = blockStart(at: position) + blockFrames
                // Blocks whose playback time has passed are not worth rendering. Dropping them lets a
                // worker that fell behind return to schedule right away.
                let firstUsefulFrame = Int(playedThrough.load()) - plan.delayFrames
                if blockEnd <= firstUsefulFrame {
                    // The worker itself woke up too late. That needs a larger buffer just like a slow plugin.
                    recordNeededFrames(blockEnd: blockEnd, settledGapEnd: settledGapEnd)
                    position = max(position, blockStart(at: firstUsefulFrame))
                    blockEnd = blockStart(at: position) + blockFrames
                }
                let frameCount = blockEnd - position
                let captured = input.end
                guard captured >= blockEnd else {
                    let gapEnd = input.gapEnd
                    if captured >= gapEnd { settledGapEnd = gapEnd }
                    wakeup.wait()
                    usage.wakeups += 1
                    publish(&usage)
                    continue
                }

                let start = now()
                for (index, channel) in inputChannelOffsets.enumerated() {
                    let received = input.read(into: staged[index], channel: channel, at: position, count: frameCount)
                    clearAudioBuffer(staged[index] + received, frameCount: frameCount - received)
                }
                for track in tracks where generation.load() == current {
                    guard let input1 = channelIndexMap[track.inputStartChannelOffset] else { continue }
                    let input2 = channelIndexMap[track.inputStartChannelOffset + 1]
                    track.renderBlock(at: position, frameCount: frameCount, input1: staged[input1], input2: input2.map { staged[$0] })
                }
                let duration = now() - start
                guard generation.load() == current else { return }
                renderTelemetry.record(durationNanoseconds: duration)
                position = blockEnd
                recordNeededFrames(blockEnd: position, settledGapEnd: settledGapEnd)
                usage.activeNanoseconds += duration
                publish(&usage)
            }
        }

        /// How long a block took from being captured until now.
        private func recordNeededFrames(blockEnd: Int, settledGapEnd: Int) {
            guard blockEnd > warmupFrames, input.gapEnd == settledGapEnd else { return }
            peakNeededFrames.storeMax(UInt64(max(0, input.end - blockEnd + hardwareFrames)))
        }

        private struct UsageWindow {
            var start: UInt64
            var wakeups: UInt64 = 0
            var activeNanoseconds: UInt64 = 0
        }

        private func publish(_ usage: inout UsageWindow) {
            let now = now()
            guard now >= usage.start + 1_000_000_000 else { return }
            peakUtilizationPercent.storeMax(min(100, usage.activeNanoseconds * 100 / (now - usage.start)))
            peakWakeupsPerSecond.storeMax(usage.wakeups)
            usage = UsageWindow(start: now)
        }
    }
}
