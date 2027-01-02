import XCTest
@testable import SimpleAUHost

/// Runs the engine in real time on real threads with plugins that burn CPU time. Timing depends on
/// the Mac, so this only runs through `make soak`, in a release build.
final class EngineSoakTests: XCTestCase {
    private var seconds = 0.0

    override func setUpWithError() throws {
        guard let text = ProcessInfo.processInfo.environment["SAH_SOAK_SECONDS"], let value = Double(text) else {
            throw XCTSkip("Run `make soak`.")
        }
        seconds = value
    }

    /// Calls the hardware from a realtime thread at exact intervals, like Core Audio's I/O thread.
    private func play(_ simulation: EngineSimulation, seconds: Double) throws {
        let hardware = simulation.hardware
        try simulation.start()
        let period = Double(hardware.bufferFrames) / hardware.sampleRate
        let cycles = Int(seconds / period)
        let finished = expectation(description: "played")
        nonisolated(unsafe) let unsafeHardware = hardware
        let thread = Thread {
            promoteCurrentThreadToRealtime(periodSeconds: period)
            let start = mach_absolute_time()
            for cycle in 1...cycles {
                mach_wait_until(start + machTicks(forSeconds: Double(cycle) * period))
                unsafeHardware.run()
            }
            finished.fulfill()
        }
        thread.start()
        wait(for: [finished], timeout: seconds * 3 + 10)
    }

    private func report(_ title: String, _ simulation: EngineSimulation) {
        let strings = EngineTelemetryFormatter.strings(for: simulation.controller.telemetrySnapshot())
        let runtime = simulation.controller.currentRuntime
        print("""
        SOAK \(title)
          dropouts \(simulation.controller.audioDropoutCount()), frames \(simulation.controller.droppedFrameCount())
          realtime: \(strings.realtime), average \((runtime?.realtimeTelemetry.averageDurationNanoseconds() ?? 0) / 1_000) µs
          buffered: \(strings.buffered)
          broadcast: \(strings.broadcast)
        """)
    }

    private func assertDelays(_ simulation: EngineSimulation, file: StaticString = #filePath, line: UInt = #line) {
        for (index, track) in simulation.configuration.tracks.enumerated() {
            XCTAssertEqual(
                Set(simulation.result(track: index).delays.keys), [simulation.plan(track.latencyClass).delayFrames],
                "\(track.latencyClass) track \(index)", file: file, line: line
            )
        }
    }

    func testMixedLoadKeepsEveryDelay() throws {
        var tuning = EngineTuning()
        tuning.reportInterval = .seconds(1)
        let simulation = EngineSimulation(tuning: tuning, measuresRealLoad: true) { _ in
            (0..<3).map { _ in EngineSimulation.Track(latencyClass: .realtime, plugins: [TestPluginScript { _, _ in 0.000_08 }]) }
                + (0..<6).map { index in
                    EngineSimulation.Track(latencyClass: .buffered, plugins: [TestPluginScript { call, _ in
                        call % 500 == 100 + index ? 0.000_6 : 0.000_15
                    }])
                }
                + (0..<4).map { _ in EngineSimulation.Track(latencyClass: .broadcast, plugins: [TestPluginScript { _, _ in 0.000_8 }]) }
        }
        try play(simulation, seconds: seconds)
        report("mixed load", simulation)
        assertDelays(simulation)
        simulation.stop()
        print(simulation.messages.joined(separator: "\n"))
    }

    /// The reason parallel rendering exists: chains that do not fit one core fit several.
    func testParallelRealtimeFitsMoreThanOneCoreAllows() throws {
        var dropouts: [Bool: UInt64] = [:]
        for isParallel in [false, true] {
            var tuning = EngineTuning()
            tuning.usesParallelRealtime = isParallel
            let simulation = EngineSimulation(hardwareFrames: 64, tuning: tuning, measuresRealLoad: true) { _ in
                (0..<6).map { _ in .init(latencyClass: .realtime, plugins: [TestPluginScript { _, _ in 0.000_15 }]) }
            }
            try play(simulation, seconds: min(seconds, 5))
            report("6 realtime tracks, 150 µs each, of 1333 µs, \(isParallel ? "parallel" : "serial")", simulation)
            assertDelays(simulation)
            dropouts[isParallel] = simulation.controller.audioDropoutCount()
            let peak = try XCTUnwrap(simulation.controller.currentRuntime?.realtimeTelemetry.averageDurationNanoseconds())
            if isParallel { XCTAssertLessThan(peak, 700_000) } else { XCTAssertGreaterThan(peak, 880_000) }
            simulation.stop()
        }
    }

    /// What waking other cores costs when there is next to nothing to do.
    func testParallelOverhead() throws {
        for isParallel in [false, true] {
            for cost in [0, 0.000_005, 0.000_02, 0.000_05] {
                var tuning = EngineTuning()
                tuning.usesParallelRealtime = isParallel
                let simulation = EngineSimulation(hardwareFrames: 32, tuning: tuning, measuresRealLoad: true) { _ in
                    (0..<4).map { _ in .init(latencyClass: .realtime, plugins: [TestPluginScript { _, _ in cost }]) }
                }
                try play(simulation, seconds: min(seconds, 3))
                report("4 realtime tracks, \(Int(cost * 1e6)) µs each, \(isParallel ? "parallel" : "serial")", simulation)
                simulation.stop()
            }
        }
    }
}
