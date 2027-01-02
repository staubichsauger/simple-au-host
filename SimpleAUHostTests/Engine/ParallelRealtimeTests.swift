import XCTest
@testable import SimpleAUHost

/// Rendering Realtime tracks on several cores must change nothing but the time it takes.
final class ParallelRealtimeTests: XCTestCase {
    private func makeSimulation(helpers: Int, hardwareFrames: Int = 512, cost: Double, tracks: Int = 6, deadline: Double = 0.8,
                                helpThreshold: Double? = nil) -> EngineSimulation {
        var tuning = EngineSimulation.simulatedTuning
        tuning.usesParallelRealtime = helpers > 0
        tuning.realtimeHelperCount = helpers
        tuning.realtimeDeadlineFraction = deadline
        tuning.realtimeHelpThreshold = helpThreshold
        return EngineSimulation(hardwareFrames: hardwareFrames, tuning: tuning) { _ in
            (0..<tracks).map { _ in .init(latencyClass: .realtime, plugins: [TestPluginScript { _, _ in cost }], inputTrimDB: -3) }
        }
    }

    func testParallelOutputIsIdenticalToSerialOutput() throws {
        // No deadline, so a busy test machine cannot turn a late track into a difference.
        let outputs = try [0, 1, 3].map { helpers in
            let simulation = makeSimulation(helpers: helpers, hardwareFrames: 64, cost: 0.000_02, deadline: 10_000)
            try simulation.start()
            XCTAssertEqual(simulation.controller.telemetrySnapshot().realtimeHelperCount, helpers)
            for _ in 0..<3_000 { simulation.hardware.run() }
            XCTAssertEqual(simulation.controller.droppedFrameCount(), 0)
            simulation.stop()
            return simulation.hardware.output
        }
        XCTAssertEqual(outputs[0], outputs[1])
        XCTAssertEqual(outputs[0], outputs[2])
    }

    func testTrackThatIsLateOnAHelperIsSilentAndDoesNotDelayTheOthers() throws {
        var tuning = EngineSimulation.simulatedTuning
        tuning.usesParallelRealtime = true
        tuning.realtimeHelperCount = 2
        let scripts = (0..<4).map { _ in TestPluginScript() }
        let simulation = EngineSimulation(hardwareFrames: 1024, tuning: tuning) { _ in
            scripts.map { .init(latencyClass: .realtime, plugins: [$0]) }
        }
        let audioThread = ObjectIdentifier(Thread.current)
        let lateTrack = Locked<Int?>(nil)
        for (index, script) in scripts.enumerated() {
            // Enough work that the helpers get some of it. Once, one of them takes two callbacks long.
            script.cost = { call, _ in
                let isLate = call > 20 && ObjectIdentifier(Thread.current) != audioThread && lateTrack.withLock { current in
                    guard current == nil else { return false }
                    current = index
                    return true
                }
                return isLate ? 0.05 : 0.001
            }
        }
        try simulation.start()
        XCTAssertTrue(simulation.runPaced(until: { lateTrack.withLock { $0 } != nil }))
        simulation.runPaced(cycles: 20)
        let late = try XCTUnwrap(lateTrack.withLock { $0 })
        for index in 0..<4 {
            let result = simulation.result(track: index)
            XCTAssertEqual(Set(result.delays.keys), [0])
            XCTAssertEqual(result.silentFrames > 0, index == late, "track \(index), late \(late)")
        }
        XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), simulation.result(track: late).silentFrames)
        // The audio thread gave up after 80% of a callback, but the recommendation must cover all 50 ms.
        let recommendation = try XCTUnwrap(simulation.controller.telemetrySnapshot().realtime.recommendation)
        XCTAssertGreaterThanOrEqual(recommendation.frames, 4096)
        simulation.stop()
    }

    func testWorkerLayoutLeavesACoreForTheAudioThread() {
        for cores in 1...16 {
            for realtime in 0...6 {
                for buffered in 0...6 {
                    for broadcast in 0...6 {
                        let layout = WorkerLayout(
                            heavyRealtimeTracks: realtime, bufferedTracks: buffered, broadcastTracks: broadcast,
                            tuning: EngineTuning(), performanceCores: cores
                        )
                        XCTAssertEqual(layout.bufferedShards > 0, buffered > 0)
                        XCTAssertEqual(layout.broadcastShards > 0, broadcast > 0)
                        XCTAssertEqual(layout.realtimeHelpers > 0, realtime > 1)
                        XCTAssertLessThanOrEqual(layout.realtimeHelpers, max(cores - 1, 1))
                        let minimum = (buffered > 0 ? 1 : 0) + (broadcast > 0 ? 1 : 0)
                        XCTAssertLessThanOrEqual(
                            layout.bufferedShards + layout.broadcastShards, max(cores - 1, minimum), "\(cores) \(buffered) \(broadcast)"
                        )
                    }
                }
            }
        }
    }

    func testHelpersWakeForEveryCallbackUnderLoad() throws {
        let simulation = makeSimulation(helpers: 2, cost: 0.004, helpThreshold: 0.6)
        try simulation.start()
        simulation.runPaced(cycles: 100)
        XCTAssertGreaterThan(try XCTUnwrap(simulation.controller.currentRuntime?.pool?.helpedCallbackCount), 90)
        simulation.stop()
    }

    func testHelpersSleepWhileOneCoreIsEnough() throws {
        // Without optimization, tracks without work already take about a third of a callback.
        let simulation = makeSimulation(helpers: 2, cost: 0, helpThreshold: 0.6)
        try simulation.start()
        let pool = try XCTUnwrap(simulation.controller.currentRuntime?.pool)
        // The first callbacks are slow, and other apps may take the core at any time. So this does not
        // count wakeups, but waits for a stretch in which the helpers did nothing at all.
        let fellAsleep = simulation.runPaced(until: {
            let before = pool.helpedCallbackCount
            simulation.runPaced(cycles: 100)
            return pool.helpedCallbackCount == before
        }, timeout: .seconds(20))
        XCTAssertTrue(fellAsleep)
        simulation.stop()
    }

    func testSwitchTurnsHelpersOff() throws {
        let simulation = makeSimulation(helpers: 2, cost: 0)
        simulation.controller.setUsesParallelRealtime(false)
        try simulation.start()
        XCTAssertEqual(simulation.controller.telemetrySnapshot().realtimeHelperCount, 0)
        simulation.stop()
    }
}
