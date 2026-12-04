import AudioToolbox
import Foundation

extension MultiTrackAudioHostController {
    final class BufferedTrackWorkerShard: @unchecked Sendable {
        let id: Int
        let latencyClass: TrackLatencyClass
        let processingFrames: Int

        private let tracks: [TrackRuntime]
        private let inputChannelOffsets: [Int]
        private let channelIndexMap: [Int: Int]
        private let recordDroppedFrames: @Sendable (UInt32) -> Void
        private let signalStagedOutput: @Sendable () -> Void
        private let runtimeInvalidatedFlag: AtomicCounter

        private var inputRings: [FloatRingBuffer]
        private var stagedInputs: [UnsafeMutablePointer<Float>]
        private let wakeup = AudioWorkerWakeup()
        private let exitGroup = DispatchGroup()
        private var workerThread: Thread?
        private let shouldRunFlag = AtomicCounter()
        private let waitingForOutputSpaceFlag = AtomicCounter()

        private let peakInputRingOccupancyFrames = AtomicCounter()
        private let renderTelemetry = RenderTelemetry()
        private let peakUtilizationPercent = AtomicCounter()
        private let peakWakeupsPerSecond = AtomicCounter()

        init(
            id: Int,
            latencyClass: TrackLatencyClass,
            tracks: [TrackRuntime],
            recordDroppedFrames: @escaping @Sendable (UInt32) -> Void,
            signalStagedOutput: @escaping @Sendable () -> Void,
            runtimeInvalidatedFlag: AtomicCounter
        ) throws {
            self.id = id
            self.latencyClass = latencyClass
            self.tracks = tracks
            self.recordDroppedFrames = recordDroppedFrames
            self.signalStagedOutput = signalStagedOutput
            self.runtimeInvalidatedFlag = runtimeInvalidatedFlag
            self.processingFrames = tracks.first?.processingFrames ?? 0

            let orderedInputChannels = Set(tracks.flatMap(\.inputChannelOffsets)).sorted()
            self.inputChannelOffsets = orderedInputChannels
            self.channelIndexMap = Dictionary(uniqueKeysWithValues: orderedInputChannels.enumerated().map { ($1, $0) })
            self.inputRings = orderedInputChannels.map { _ in FloatRingBuffer() }
            self.stagedInputs = []

            try prepareBuffers()
        }

        deinit {
            stopWorker()
            for pointer in stagedInputs {
                pointer.deallocate()
            }
        }

        var trackCount: Int {
            tracks.count
        }

        var inputRingCapacityFrames: Int {
            inputRings.reduce(0) { max($0, Int($1.capacity)) }
        }

        func peakInputRingOccupancy() -> UInt64 {
            peakInputRingOccupancyFrames.load()
        }

        func peakRenderDurationMicros() -> UInt64 {
            renderTelemetry.peakDurationMicros()
        }

        func averageRenderDurationMicros() -> UInt64 {
            renderTelemetry.averageDurationMicros()
        }

        func peakUtilization() -> UInt64 {
            peakUtilizationPercent.load()
        }

        func peakWakeups() -> UInt64 {
            peakWakeupsPerSecond.load()
        }

        func resetTelemetry() {
            peakInputRingOccupancyFrames.reset()
            renderTelemetry.reset()
            peakUtilizationPercent.reset()
            peakWakeupsPerSecond.reset()
        }

        @discardableResult
        func enqueueInput(from captureBufferList: UnsafeMutableAudioBufferListPointer, frameCount: UInt32) -> Bool {
            guard processingFrames > 0, !inputRings.isEmpty else { return false }

            // Verify all channels in the shard exist and compute a common writable
            // frame count so channels never skew out of alignment near capacity.
            var writableFrames = frameCount
            for (ringIndex, channelOffset) in inputChannelOffsets.enumerated() {
                guard channelOffset >= 0,
                      channelOffset < captureBufferList.count,
                      captureBufferList[channelOffset].mData != nil else {
                    recordDroppedFrames(frameCount)
                    return false
                }
                writableFrames = min(writableFrames, inputRings[ringIndex].availableWrite())
            }

            var minAvailableAfterWrite = UInt32.max
            var maxAvailableAfterWrite: UInt32 = 0
            if writableFrames > 0 {
                for (ringIndex, channelOffset) in inputChannelOffsets.enumerated() {
                    guard let source = captureBufferList[channelOffset].mData?.assumingMemoryBound(to: Float.self) else {
                        continue
                    }
                    let result = inputRings[ringIndex].writeWithOccupancy(from: source, count: writableFrames)
                    maxAvailableAfterWrite = max(maxAvailableAfterWrite, result.availableRead)
                    minAvailableAfterWrite = min(minAvailableAfterWrite, result.availableRead)
                }
                peakInputRingOccupancyFrames.storeMax(UInt64(maxAvailableAfterWrite))
            } else {
                for ring in inputRings {
                    minAvailableAfterWrite = min(minAvailableAfterWrite, ring.availableRead())
                }
            }

            if writableFrames < frameCount {
                recordDroppedFrames(frameCount - writableFrames)
            }
            return minAvailableAfterWrite >= UInt32(processingFrames)
        }

        func signalWorkAvailable() {
            wakeup.signal()
        }

        func signalOutputSpaceAvailableIfWaiting() {
            if waitingForOutputSpaceFlag.load() != 0 {
                wakeup.signal()
            }
        }

        func startWorker() {
            shouldRunFlag.store(1)
            waitingForOutputSpaceFlag.reset()
            let exitGroup = self.exitGroup
            let workgroup = AudioWorkgroupHandle.makeAudioInterval(
                named: "SimpleAUHost.TrackShard.\(latencyClass.rawValue).\(id)"
            )
            exitGroup.enter()

            let workerThread = Thread { [weak self] in
                defer {
                    exitGroup.leave()
                }
                self?.workerLoop(workgroup: workgroup)
            }
            workerThread.name = "SimpleAUHost.TrackShard.\(latencyClass.rawValue).\(id)"
            workerThread.qualityOfService = .userInteractive
            self.workerThread = workerThread
            workerThread.start()
        }

        func requestStop() {
            shouldRunFlag.store(0)

            // `Thread.cancel()` only sets `isCancelled`; the wakeup signal below is
            // what actually unblocks a worker parked in `wakeup.wait()`. The wakeup
            // latch guarantees the signal is not lost even if it fires before the
            // worker reaches `wait()`, and every wait in `workerLoop` loops back to
            // the `shouldContinue()` check, so shutdown cannot hang in a wait point.
            // Keep those invariants when changing the loop.
            workerThread?.cancel()
            wakeup.signal()
        }

        @discardableResult
        func joinStopped(deadline: DispatchTime = .now() + .seconds(5)) -> Bool {
            var exitedCleanly = true
            if workerThread != nil {
                if exitGroup.wait(timeout: deadline) == .timedOut {
                    NSLog("SimpleAUHost: worker shard \(id) did not exit before deadline; detaching stalled worker.")
                    exitedCleanly = false
                }
            }
            workerThread = nil
            return exitedCleanly
        }

        @discardableResult
        func stopWorker() -> Bool {
            requestStop()
            return joinStopped()
        }

        private func prepareBuffers() throws {
            let ringCapacity = UInt32(max(processingFrames * 32, 4096))
            for ring in inputRings {
                guard ring.initialize(minimumCapacity: ringCapacity) else {
                    throw AudioHostError("Failed to allocate worker shard input buffer.")
                }
            }
            stagedInputs = inputChannelOffsets.map { _ in
                UnsafeMutablePointer<Float>.allocate(capacity: processingFrames)
            }
        }

        private func shouldContinue() -> Bool {
            shouldRunFlag.load() != 0
        }

        private func workerLoop(workgroup: AudioWorkgroupHandle?) {
            guard processingFrames > 0 else { return }
            let sampleRate = tracks.first?.sampleRate ?? 0
            let periodSeconds = sampleRate > 0 ? Double(processingFrames) / sampleRate : 0
            let periodMachTicks = machTicks(forSeconds: periodSeconds)
            promoteCurrentThreadToRealtime(periodSeconds: periodSeconds)
            if let workgroup {
                workgroup.withJoinedThread { joined in
                    runWorkerLoop(workgroup: joined ? workgroup : nil, periodMachTicks: periodMachTicks)
                }
            } else {
                runWorkerLoop(workgroup: nil, periodMachTicks: periodMachTicks)
            }
        }

        private func runWorkerLoop(workgroup: AudioWorkgroupHandle?, periodMachTicks: UInt64) {
            let frames = UInt32(processingFrames)
            var windowStart = currentUptimeNanoseconds()
            var windowWakeups: UInt64 = 0
            var windowActive: UInt64 = 0

            while shouldContinue() && !Thread.current.isCancelled {
                // Permanent exit: a non-zero flag means the engine was
                // invalidated (e.g. device change) and must be restarted.
                if runtimeInvalidatedFlag.load() != 0 {
                    return
                }

                switch processReadiness(frameCount: frames) {
                case .ready:
                    waitingForOutputSpaceFlag.store(0)
                case .waitingForInput:
                    waitingForOutputSpaceFlag.store(0)
                    wakeup.wait()
                    windowWakeups += 1
                    updateTimingWindow(
                        now: currentUptimeNanoseconds(),
                        windowStart: &windowStart,
                        windowWakeups: &windowWakeups,
                        windowActiveNanoseconds: &windowActive
                    )
                    continue
                case .waitingForOutputSpace:
                    waitingForOutputSpaceFlag.store(1)
                    // Re-check after setting the flag so we cannot miss a wakeup
                    // from the consumer freeing output ring space concurrently.
                    if processReadiness(frameCount: frames) == .ready {
                        waitingForOutputSpaceFlag.store(0)
                        break
                    }
                    wakeup.wait()
                    waitingForOutputSpaceFlag.store(0)
                    windowWakeups += 1
                    updateTimingWindow(
                        now: currentUptimeNanoseconds(),
                        windowStart: &windowStart,
                        windowWakeups: &windowWakeups,
                        windowActiveNanoseconds: &windowActive
                    )
                    continue
                }

                let intervalStarted: Bool
                if let workgroup, periodMachTicks > 0 {
                    let nowMach = mach_absolute_time()
                    intervalStarted = workgroup.startInterval(
                        startMach: nowMach,
                        deadlineMach: nowMach &+ periodMachTicks
                    )
                } else {
                    intervalStarted = false
                }
                let roundStart = currentUptimeNanoseconds()
                stageInputRound(frameCount: frames)
                for runtime in tracks {
                    guard let input1 = inputPointer(for: runtime.inputStartChannelOffset) else { continue }
                    let input2 = runtime.configuration.channelCount == 2
                        ? inputPointer(for: runtime.inputStartChannelOffset + 1)
                        : nil
                    runtime.renderBufferedOutput(input1: input1, input2: input2)
                }
                if intervalStarted {
                    workgroup?.finishInterval()
                }
                signalStagedOutput()
                let roundDuration = currentUptimeNanoseconds() - roundStart
                renderTelemetry.record(durationNanoseconds: roundDuration)
                windowActive += roundDuration
                updateTimingWindow(
                    now: currentUptimeNanoseconds(),
                    windowStart: &windowStart,
                    windowWakeups: &windowWakeups,
                    windowActiveNanoseconds: &windowActive
                )
            }
        }

        private enum ProcessReadiness {
            case ready
            case waitingForInput
            case waitingForOutputSpace
        }

        private func processReadiness(frameCount: UInt32) -> ProcessReadiness {
            let hasInput = inputRings.allSatisfy { ring in
                ring.availableRead() >= frameCount
            }
            guard hasInput else { return .waitingForInput }

            let hasOutputSpace = tracks.allSatisfy { $0.canAcceptBufferedInput(frames: processingFrames) }
            return hasOutputSpace ? .ready : .waitingForOutputSpace
        }

        private func stageInputRound(frameCount: UInt32) {
            var droppedFrames: UInt32 = 0
            for index in inputRings.indices {
                let readFrames = inputRings[index].read(into: stagedInputs[index], count: frameCount)
                if readFrames < frameCount {
                    droppedFrames = max(droppedFrames, frameCount - readFrames)
                    stagedInputs[index].advanced(by: Int(readFrames)).update(repeating: 0, count: processingFrames - Int(readFrames))
                }
            }
            if droppedFrames > 0 {
                recordDroppedFrames(droppedFrames)
            }
        }

        private func inputPointer(for channelOffset: Int) -> UnsafeMutablePointer<Float>? {
            guard let index = channelIndexMap[channelOffset], index < stagedInputs.count else {
                return nil
            }
            return stagedInputs[index]
        }

        private func updateTimingWindow(
            now: UInt64,
            windowStart: inout UInt64,
            windowWakeups: inout UInt64,
            windowActiveNanoseconds: inout UInt64
        ) {
            let oneSecond: UInt64 = 1_000_000_000
            guard now >= windowStart + oneSecond else { return }

            let elapsed = max(1, now - windowStart)
            let utilization = min(UInt64(100), (windowActiveNanoseconds * 100) / elapsed)
            peakUtilizationPercent.storeMax(utilization)
            peakWakeupsPerSecond.storeMax(windowWakeups)

            windowStart = now
            windowWakeups = 0
            windowActiveNanoseconds = 0
        }
    }

}
