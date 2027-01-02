import XCTest
@testable import SimpleAUHost

/// Proves that a broken plugin or device stays contained, and that the app finds out about it.
final class EngineFaultTests: XCTestCase {
    /// Short limits so the tests do not wait for seconds.
    private var quickTuning: EngineTuning {
        var tuning = EngineSimulation.simulatedTuning
        tuning.hangTimeout = .milliseconds(150)
        tuning.audioThreadHangTimeout = .milliseconds(400)
        tuning.monitorInterval = .milliseconds(20)
        return tuning
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    // MARK: Plugins with threads of their own

    /// Without this, audio waits for plugin threads that compete with every other app on the Mac.
    func testThreadsOfPluginsRunAboveOtherAppsButBelowTheAudio() throws {
        let end = DispatchSemaphore(value: 0)
        defer { for _ in 0..<3 { end.signal() } }
        /// A thread that lives until the test ends.
        func thread(_ start: (@escaping @Sendable () -> Void) -> Void) -> thread_t {
            let port = AtomicCounter()
            start {
                port.store(UInt64(pthread_mach_thread_np(pthread_self())))
                end.wait()
            }
            XCTAssertTrue(waitUntil { port.load() != 0 })
            return thread_t(port.load())
        }
        let early = thread { Thread(block: $0).start() }
        let pooled = thread { DispatchQueue.global(qos: .default).async(execute: $0) }
        let pooledPriority = threadPriority(pooled)
        func isFixed(_ thread: thread_t) -> Bool { threadInfo(thread)?.pth_policy != POLICY_TIMESHARE }
        XCTAssertEqual(threadPriority(early), 31)

        let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .buffered)] }
        try simulation.start()
        XCTAssertEqual(threadPriority(early), pluginHelperPriority)
        let late = thread { Thread(block: $0).start() }
        XCTAssertTrue(waitUntil { threadPriority(late) == pluginHelperPriority })
        XCTAssertEqual(threadPriority(pooled), pooledPriority)
        // macOS would lower busy helpers again if their priority was not fixed.
        XCTAssertEqual([early, late, pooled].map(isFixed), [true, true, false])
        simulation.stop()
    }

    // MARK: Hanging plugins

    func testHungPluginOnlySilencesItsOwnTrackAndComesBack() throws {
        let hanging = TestPluginScript()
        hanging.hangsAtCall = 5
        // More tracks than workers, so the hanging one shares its worker.
        let simulation = EngineSimulation(hardwareFrames: 64, channelCount: 24, tuning: quickTuning) { _ in
            (0..<24).map { .init(latencyClass: .buffered, plugins: [$0 == 3 ? hanging : TestPluginScript()]) }
        }
        try simulation.start()
        XCTAssertTrue(simulation.runPaced(until: { simulation.messages.contains { $0.contains("stopped responding") } }))
        XCTAssertTrue(simulation.messages.contains { $0.contains("Test Plugin on Track 4 stopped responding") }, "\(simulation.messages)")
        simulation.runPaced(cycles: 100)
        let replacedAt = simulation.hardware.time
        simulation.runPaced(cycles: 100)
        XCTAssertNil(simulation.controller.fault)
        for index in 0..<24 where index != 3 {
            let result = simulation.result(track: index, from: replacedAt)
            XCTAssertEqual(Set(result.delays.keys), [128], "track \(index)")
        }
        XCTAssertNil(simulation.result(track: 3, from: replacedAt).firstSound)

        hanging.releaseHang()
        XCTAssertTrue(simulation.runPaced(until: { simulation.messages.contains { $0.contains("is responding again") } }))
        let returnedAt = simulation.hardware.time
        simulation.runPaced(cycles: 50)
        XCTAssertEqual(Set(simulation.result(track: 3, from: returnedAt).delays.keys), [128])
        XCTAssertFalse(hanging.wasEnteredTwice)
        simulation.stop()
        XCTAssertNil(simulation.controller.fault)
    }

    func testStoppingWithAHungPluginReturnsAndSaysSo() throws {
        let hanging = TestPluginScript()
        hanging.hangsAtCall = 0
        let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .buffered, plugins: [hanging])] }
        try simulation.start()
        simulation.runPaced(cycles: 10)
        // The replacement worker exits, only the abandoned thread stays behind.
        XCTAssertTrue(simulation.runPaced(until: { simulation.messages.contains { $0.contains("stopped responding") } }))
        let begin = ContinuousClock.now
        simulation.stop()
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(2))
        hanging.releaseHang()
    }

    /// A plugin may hold its lock while it hangs. The app must not wait for it, or its window freezes too.
    func testNobodyAsksAHungPluginForAnything() throws {
        let hanging = TestPluginScript()
        hanging.hangsAtCall = 5
        hanging.latencyFrames = 37
        var tuning = quickTuning
        tuning.hangTimeout = .seconds(600)
        let simulation = EngineSimulation(tuning: tuning) { _ in
            [.init(latencyClass: .buffered, plugins: [hanging]), .init(latencyClass: .buffered, plugins: [TestPluginScript()])]
        }
        try simulation.start()
        simulation.runPaced(cycles: 50)
        let answered = expectation(description: "The app got its answers")
        nonisolated(unsafe) let (controller, tracks) = (simulation.controller, simulation.configuration.tracks)
        Thread.detachNewThread {
            let states = controller.pluginStateSnapshot()
            XCTAssertNil(states[tracks[0].id], "The state from the start may be older than what the show knows.")
            XCTAssertNotNil(states[tracks[1].id])
            XCTAssertEqual(controller.trackPluginLatencySnapshot().map(\.pluginLatencyFrames), [37, 0])
            let insert = tracks[0].plugins[0]
            let failures = try? controller.applyPluginStates(for: tracks[0].id, statesByInsertID: [insert.id: Data()])
            XCTAssertEqual(failures?.count, 1)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        hanging.releaseHang()
        simulation.stop()
    }

    func testTheNextPluginOfTheChainMayBeTheOneThatHangs() {
        let health = PluginHealth()
        XCTAssertFalse(health.isUnresponsive)
        health.beginRendering(plugin: 0)
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.05)
            health.beginRendering(plugin: 1)
        }
        XCTAssertTrue(health.isUnresponsive)
        health.endRendering()
        XCTAssertFalse(health.isUnresponsive)
    }

    func testPluginBlockingTheAudioThreadIsReportedAsFatal() throws {
        let hanging = TestPluginScript()
        hanging.hangsAtCall = 3
        let simulation = EngineSimulation(tuning: quickTuning) { _ in
            [.init(latencyClass: .realtime, plugins: [hanging], name: "Vocal")]
        }
        try simulation.start()
        let finished = expectation(description: "audio thread returned")
        nonisolated(unsafe) let hardware = simulation.hardware
        Thread.detachNewThread {
            for _ in 0..<10 { hardware.run() }
            finished.fulfill()
        }
        XCTAssertTrue(waitUntil { simulation.controller.fault != nil })
        let fault = try XCTUnwrap(simulation.controller.fault)
        guard case .audioThreadBlocked(track: "Vocal", let plugin) = fault else { return XCTFail("\(fault)") }
        XCTAssertTrue(plugin.contains("Test Plugin"))
        XCTAssertFalse(fault.canRestartEngine)
        hanging.releaseHang()
        wait(for: [finished], timeout: 5)
        simulation.stop()
    }

    func testHungRealtimePluginOnAHelperLeavesTheOthersPlaying() throws {
        var tuning = quickTuning
        tuning.usesParallelRealtime = true
        tuning.realtimeHelperCount = 2
        let scripts = (0..<4).map { _ in TestPluginScript() }
        // Long enough that the helpers get some of the tracks.
        for script in scripts { script.cost = { _, _ in 0.000_5 } }
        let simulation = EngineSimulation(hardwareFrames: 512, tuning: tuning) { _ in
            scripts.map { .init(latencyClass: .realtime, plugins: [$0]) }
        }
        try simulation.start()
        let audioThread = ObjectIdentifier(Thread.current)
        let hungTrack = Locked<Int?>(nil)
        let gate = DispatchSemaphore(value: 0)
        for (index, script) in scripts.enumerated() {
            script.cost = { call, _ in
                let hangs = call > 20 && ObjectIdentifier(Thread.current) != audioThread && hungTrack.withLock { current in
                    guard current == nil else { return false }
                    current = index
                    return true
                }
                if hangs { gate.wait() }
                return 0.000_5
            }
        }
        XCTAssertTrue(simulation.runPaced(until: { simulation.messages.contains { $0.contains("stopped responding") } }))
        let hung = try XCTUnwrap(hungTrack.withLock { $0 })
        simulation.runPaced(cycles: 5)
        let replacedAt = simulation.hardware.time
        simulation.runPaced(cycles: 40)
        XCTAssertNil(simulation.controller.fault)
        for index in 0..<4 {
            let result = simulation.result(track: index, from: replacedAt)
            if index == hung {
                XCTAssertNil(result.firstSound)
            } else {
                XCTAssertEqual(Set(result.delays.keys), [0])
            }
        }
        gate.signal()
        XCTAssertTrue(simulation.runPaced(until: { simulation.messages.contains { $0.contains("is responding again") } }))
        let returnedAt = simulation.hardware.time
        simulation.runPaced(cycles: 20)
        XCTAssertEqual(Set(simulation.result(track: hung, from: returnedAt).delays.keys), [0])
        XCTAssertFalse(scripts[hung].wasEnteredTwice)
        simulation.stop()
    }

    // MARK: Invalid audio

    func testInvalidAudioNeverReachesTheOutputs() throws {
        for latencyClass in TrackLatencyClass.allCases {
            let broken = TestPluginScript()
            broken.producesInvalidAudio = { (10..<14).contains($0) }
            let simulation = EngineSimulation(tuning: quickTuning) { _ in
                [.init(latencyClass: latencyClass, plugins: [broken, TestPluginScript()]), .init(latencyClass: latencyClass)]
            }
            try simulation.start()
            simulation.run(cycles: 400)
            XCTAssertTrue(simulation.hardware.output.allSatisfy { $0.allSatisfy(\.isFinite) })
            let result = simulation.result(track: 0)
            XCTAssertEqual(result.silentFrames, 4 * simulation.plan(latencyClass).blockFrames, "\(latencyClass)")
            XCTAssertEqual(Set(result.delays.keys), [simulation.plan(latencyClass).delayFrames])
            XCTAssertEqual(simulation.result(track: 1).gaps, [])
            XCTAssertEqual(broken.resets, 1, "A plugin that broke once is reset once.")
            XCTAssertTrue(waitUntil { simulation.messages.contains { $0.contains("produced invalid audio") } })
            simulation.stop()
        }
    }

    func testInvalidInputFromTheDeviceStaysOutOfThePlugins() throws {
        let plugin = TestPluginScript()
        let simulation = EngineSimulation { _ in [.init(latencyClass: .realtime, plugins: [plugin]), .init(latencyClass: .buffered)] }
        simulation.hardware.overrideInput = { _, time in time == 1_000 ? .nan : (time == 2_000 ? .infinity : nil) }
        try simulation.start()
        simulation.run(cycles: 200)
        XCTAssertTrue(simulation.hardware.output.allSatisfy { $0.allSatisfy(\.isFinite) })
        XCTAssertEqual(plugin.resets, 0)
        simulation.stop()
    }

    // MARK: Device problems

    func testDeviceFaultsStopTheAudioAndAreReported() throws {
        for (fault, cause) in [
            (EngineFault.deviceChanged, { (simulation: EngineSimulation) in simulation.hardware.changeConfiguration() }),
            (.callbackTooLarge, { $0.hardware.rejectCallback(frames: 9_999) })
        ] {
            let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .realtime), .init(latencyClass: .buffered)] }
            try simulation.start()
            simulation.run(cycles: 50)
            cause(simulation)
            XCTAssertTrue(waitUntil { simulation.controller.fault == fault })
            XCTAssertTrue(fault.canRestartEngine)
            let lostAt = simulation.hardware.time
            simulation.runPaced(cycles: 20)
            XCTAssertNil(simulation.result(track: 0, from: lostAt).firstSound)
            simulation.stop()
            XCTAssertNil(simulation.controller.fault)

            let restartedAt = simulation.hardware.time
            try simulation.start()
            simulation.run(cycles: 50)
            XCTAssertEqual(Set(simulation.result(track: 1, from: restartedAt).delays.keys), [128])
            simulation.stop()
        }
    }

    func testSilentDeviceIsNoticed() throws {
        var tuning = quickTuning
        tuning.stallTimeout = .milliseconds(200)
        let simulation = EngineSimulation(tuning: tuning) { _ in [.init(latencyClass: .realtime)] }
        try simulation.start()
        simulation.runPaced(cycles: 600)
        XCTAssertNil(simulation.controller.fault)
        XCTAssertTrue(waitUntil { simulation.controller.fault == .audioStalled })
        simulation.stop()
    }

    /// Only a restart gets the callbacks back in order. Tracks with a buffer do not need it.
    func testInputThatStaysLateIsNoticed() throws {
        var tuning = quickTuning
        tuning.stallTimeout = .milliseconds(200)
        for (latencyClass, fault) in [(TrackLatencyClass.realtime, EngineFault.inputLate), (.buffered, nil)] {
            let simulation = EngineSimulation(tuning: tuning) { _ in [.init(latencyClass: latencyClass)] }
            try simulation.start()
            simulation.runPaced(cycles: 50)
            let end = ContinuousClock.now + .milliseconds(1_000)
            while simulation.controller.fault == nil, ContinuousClock.now < end {
                simulation.hardware.run(.init(playsFirst: true))
                Thread.sleep(forTimeInterval: 0.0005)
            }
            XCTAssertEqual(simulation.controller.fault, fault)
            if latencyClass == .buffered {
                XCTAssertEqual(simulation.result(track: 0).gaps, [])
                XCTAssertEqual(simulation.controller.droppedFrameCount(), 0, "Nothing was missing.")
            }
            simulation.stop()
        }
        XCTAssertTrue(EngineFault.inputLate.canRestartEngine)
    }

    func testInputThatOnlyFailsIsNoticed() throws {
        var tuning = quickTuning
        tuning.stallTimeout = .milliseconds(200)
        let simulation = EngineSimulation(tuning: tuning) { _ in [.init(latencyClass: .realtime)] }
        try simulation.start()
        simulation.runPaced(cycles: 20)
        XCTAssertTrue(waitUntil {
            simulation.hardware.run(.init(failsInput: true))
            return simulation.controller.fault == .audioStalled
        })
        simulation.stop()
    }

    func testRoutingOutsideTheDeviceIsSilentInsteadOfACrash() throws {
        let simulation = EngineSimulation(channelCount: 1) { _ in TrackLatencyClass.allCases.map { .init(latencyClass: $0, layout: .stereo) } }
        try simulation.start()
        simulation.run(cycles: 100)
        XCTAssertEqual(simulation.hardware.output.count, 1)
        simulation.stop()
    }

    func testFailedStartLeavesNothingBehind() throws {
        let simulation = EngineSimulation { _ in [.init(latencyClass: .buffered, plugins: [TestPluginScript()])] }
        simulation.hardware.startError = AudioHostError("No device.")
        XCTAssertThrowsError(try simulation.start())
        XCTAssertNil(simulation.controller.currentRuntime)
        XCTAssertEqual(simulation.hardware.restoredSettings, 1)
        simulation.hardware.startError = nil
        simulation.hardware.openError = AudioHostError("Busy.")
        XCTAssertThrowsError(try simulation.start())
        simulation.hardware.openError = nil
        try simulation.start()
        simulation.run(cycles: 50)
        XCTAssertEqual(Set(simulation.result(track: 0).delays.keys), [128])
        simulation.stop()
    }

    func testOverloadsAreLoggedWithTheirCause() throws {
        let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .realtime)] }
        try simulation.start()
        simulation.run(cycles: 10)
        simulation.hardware.overload()
        simulation.run(cycles: 1) { $1.missesOutput = true }
        simulation.run(cycles: 10)
        simulation.stop()
        XCTAssertTrue(simulation.messages.contains { $0.contains("overload") && $0.contains("the cause is elsewhere") }, "\(simulation.messages)")
    }

    func testGapsAfterAResetAreLoggedToo() throws {
        let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .realtime)] }
        try simulation.start()
        simulation.run(cycles: 10)
        for _ in 0..<2 {
            simulation.run(cycles: 2) { $1.missesOutput = true }
            simulation.run(cycles: 10)
            XCTAssertEqual(simulation.controller.droppedFrameCount(), 64)
            simulation.controller.resetDropoutCounters()
            XCTAssertEqual(simulation.controller.droppedFrameCount(), 0)
        }
        simulation.stop()
        XCTAssertEqual(simulation.messages.filter { $0.contains("missed 64 frames in 1 gap") }.count, 2, "\(simulation.messages)")
    }

    func testAGapDuringAResetCountsAfterIt() throws {
        let simulation = EngineSimulation(tuning: quickTuning) { _ in [.init(latencyClass: .realtime)] }
        try simulation.start()
        simulation.run(cycles: 10)
        simulation.run(cycles: 2) { $1.missesOutput = true }
        simulation.run(cycles: 1)
        // The reset writes its report on another thread while this one waits for it.
        nonisolated(unsafe) let hardware = simulation.hardware
        let hasRun = Locked(false)
        let observer = NotificationCenter.default.addObserver(
            forName: EngineEventLog.didChange, object: simulation.controller.eventLog, queue: nil
        ) { _ in
            let isFirst = hasRun.withLock { ran in
                defer { ran = true }
                return !ran
            }
            guard isFirst else { return }
            hardware.run(.init(missesOutput: true))
            hardware.run()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        simulation.controller.resetDropoutCounters()
        XCTAssertTrue(hasRun.withLock { $0 })
        XCTAssertEqual(simulation.controller.droppedFrameCount(), 32)
        simulation.stop()
        XCTAssertTrue(simulation.messages.contains { $0.contains("missed 32 frames in 1 gap") }, "\(simulation.messages)")
    }

    // MARK: Everything else a track does

    func testTrimMuteAndMetersWorkOnEveryClass() throws {
        for latencyClass in TrackLatencyClass.allCases {
            let simulation = EngineSimulation { _ in
                [.init(latencyClass: latencyClass, layout: .stereo, inputTrimDB: -6), .init(latencyClass: latencyClass, isMuted: true)]
            }
            simulation.hardware.overrideInput = { _, _ in 0.5 }
            try simulation.start()
            simulation.run(cycles: 200)
            let gain = MultiTrackTrackConfiguration.linearGain(forDecibels: -6)
            XCTAssertEqual(try XCTUnwrap(simulation.hardware.output[1].last), 0.5 * gain, accuracy: 1e-6)
            XCTAssertEqual(simulation.hardware.output[2].last, 0)
            let meters = simulation.controller.consumeTrackMeterSamples()
            XCTAssertEqual(try XCTUnwrap(meters[0].outputPeakRight), 0.5 * gain, accuracy: 1e-6)
            XCTAssertEqual(meters[1].inputPeakLeft, 0.5)
            XCTAssertEqual(meters[1].outputPeakLeft, 0)
            XCTAssertEqual(meters[0].momentaryLUFS != nil, latencyClass == .broadcast && simulation.hardware.time > 19_200)

            // Mute acts on the next callback, not after the class's delay.
            simulation.controller.setTrackMuted(false, for: simulation.configuration.tracks[1].id)
            simulation.run(cycles: 1)
            XCTAssertGreaterThan(try XCTUnwrap(simulation.hardware.output[2].last), 0)
            simulation.stop()
        }
    }

    func testPluginsReceiveTheClaimedBlockSize() throws {
        let scripts = [TestPluginScript(), TestPluginScript(), TestPluginScript()]
        let simulation = EngineSimulation { _ in
            zip(TrackLatencyClass.allCases, scripts).map { .init(latencyClass: $0, plugins: [$1]) }
        }
        try simulation.start()
        simulation.run(cycles: 100)
        XCTAssertEqual(scripts.map { Set($0.blockSizes) }, [[32], [32], [256]])
        simulation.stop()
    }
}
