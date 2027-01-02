import XCTest
@testable import SimpleAUHost

/// Proves the app's central promise: a track's delay is what its settings say, sample for sample,
/// whatever the plugins do. See `EngineSimulation` for how the delay is measured.
final class EngineDelayTests: XCTestCase {
    private func settings(_ frames: Int, preroll: Int = 1) -> MultiTrackLatencyBufferSettings {
        .init(bufferedFrames: frames, broadcastFrames: frames, broadcastPrerollMultiplier: preroll)
    }

    /// Runs one setup and checks delay, routing and continuity of each track.
    private func assertExactDelay(
        _ simulation: EngineSimulation,
        cycles: Int = 400,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try simulation.start()
        simulation.run(cycles: cycles)
        for (index, track) in simulation.configuration.tracks.enumerated() {
            // Straight from the settings, so a mistake in `TrackLatencyPlan` cannot hide here.
            let settings = simulation.configuration.latencyBufferSettings
            let delay = switch track.latencyClass {
            case .realtime: 0
            case .buffered: settings.bufferedFrames
            case .broadcast: settings.broadcastFrames * settings.broadcastPrerollMultiplier
            }
            let result = simulation.result(track: index)
            let context = "\(track.latencyClass) hw \(simulation.hardware.bufferFrames) \(simulation.configuration.latencyBufferSettings)"
            XCTAssertEqual(Set(result.delays.keys), [delay], context, file: file, line: line)
            XCTAssertEqual(result.firstSound, delay, context, file: file, line: line)
            XCTAssertEqual(result.gaps, [], context, file: file, line: line)
            XCTAssertEqual(result.misroutedFrames, 0, context, file: file, line: line)
        }
        XCTAssertEqual(simulation.controller.droppedFrameCount(), 0, file: file, line: line)
        simulation.stop()
    }

    func testPlanMeansWhatTheSettingsSay() {
        for hardware in [32, 64, 128] {
            let buffered = TrackLatencyPlan(latencyClass: .buffered, settings: settings(128), hardwareBufferSize: hardware)
            XCTAssertEqual([buffered.delayFrames, buffered.blockFrames, buffered.renderWindowFrames], [128, hardware, 128])
        }
        let broadcast = TrackLatencyPlan(latencyClass: .broadcast, settings: settings(512), hardwareBufferSize: 64)
        XCTAssertEqual([broadcast.delayFrames, broadcast.blockFrames, broadcast.renderWindowFrames], [512, 256, 320])
        let preroll = TrackLatencyPlan(latencyClass: .broadcast, settings: settings(512, preroll: 3), hardwareBufferSize: 64)
        XCTAssertEqual([preroll.delayFrames, preroll.blockFrames, preroll.renderWindowFrames], [1536, 512, 1088])
    }

    /// The regression that started this harness: several Buffered tracks climbed to 88 ms.
    func testManyBufferedTracksKeepTheSetDelay() throws {
        for count in [1, 2, 3, 8, 16] {
            try assertExactDelay(EngineSimulation { clock in
                (0..<count).map { index in
                    .init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { _, frames in Double(index % 4 * frames) * 0.08 }])
                }
            }, cycles: 3_000)
        }
    }

    func testDelayMatchesEverySupportedSetup() throws {
        for hardwareFrames in [16, 32, 48, 64, 100, 128, 256, 512] {
            for multiple in [1, 2, 3, 4, 7, 16] where hardwareFrames * multiple <= 4096 {
                for preroll in [1, 2, 3] {
                    try assertExactDelay(EngineSimulation(
                        hardwareFrames: hardwareFrames, settings: settings(hardwareFrames * multiple, preroll: preroll)
                    ) { _ in
                        [.init(latencyClass: .realtime), .init(latencyClass: .buffered), .init(latencyClass: .broadcast, layout: .stereo)]
                    }, cycles: 80 + multiple * preroll * 2)
                }
            }
        }
    }

    /// The Rack's readout and the Show tab use the same plan as the engine.
    @MainActor
    func testReadoutShowsTheMeasuredDelay() throws {
        let simulation = EngineSimulation { _ in [.init(latencyClass: .buffered), .init(latencyClass: .broadcast)] }
        try simulation.start()
        simulation.run(cycles: 200)
        let telemetry = simulation.controller.telemetrySnapshot()
        for (index, shown) in [telemetry.buffered, telemetry.broadcast].enumerated() {
            XCTAssertEqual(Set(simulation.result(track: index).delays.keys), [shown.delayFrames])
        }
        XCTAssertEqual(EngineTelemetryFormatter.delay(telemetry.buffered.delayFrames, sampleRate: 48_000), "128 fr / \(2.7.formatted()) ms")
        XCTAssertTrue(EngineTelemetryFormatter.strings(for: telemetry).buffered.contains("delay 128 fr / \(2.7.formatted()) ms"))
        simulation.stop()

        let viewModel = MultiTrackViewModel.forTesting()
        viewModel.latencyBufferSettings = simulation.configuration.latencyBufferSettings
        viewModel.selectedBufferSize = simulation.configuration.bufferSize
        XCTAssertEqual(viewModel.latencyReadout(for: simulation.configuration.tracks[0]), "+128 fr")
        XCTAssertEqual(viewModel.latencyReadout(for: simulation.configuration.tracks[1]), "+512 fr")
    }

    func testPluginLookAheadAddsExactlyItsReportedLatency() throws {
        let simulation = EngineSimulation { _ in
            [TrackLatencyClass.realtime, .buffered, .broadcast].map { latencyClass in
                let plugin = TestPluginScript()
                plugin.latencyFrames = 37
                return .init(latencyClass: latencyClass, plugins: [plugin, TestPluginScript()])
            }
        }
        try simulation.start()
        simulation.run(cycles: 200)
        // A preset may change the look-ahead while the engine runs.
        let track = simulation.configuration.tracks[0]
        let slower = TestPluginScript()
        slower.latencyFrames = 50
        let state = try XCTUnwrap(slower.insert.pluginStateData)
        defer { simulation.stop() }
        for (index, snapshot) in simulation.controller.trackPluginLatencySnapshot().enumerated() {
            XCTAssertEqual(snapshot.pluginLatencyFrames, 37)
            let delay = simulation.plan(simulation.configuration.tracks[index].latencyClass).delayFrames
            XCTAssertEqual(Set(simulation.result(track: index).delays.keys), [delay + 37])
        }
        XCTAssertEqual(try simulation.controller.applyPluginStates(for: track.id, statesByInsertID: [track.plugins[0].id: state]), [:])
        simulation.run(cycles: 50)
        simulation.run(cycles: 1) { $1.missesOutput = true }
        let gapEnd = simulation.hardware.time
        simulation.run(cycles: 50)
        XCTAssertEqual(Set(simulation.result(track: 0, from: gapEnd).delays.keys), [50])
    }

    /// Another size would change every delay, so the engine must not run with it.
    func testDeviceWithAnotherBufferSizeIsRefused() throws {
        let simulation = EngineSimulation(hardwareFrames: 32) { _ in [.init(latencyClass: .buffered)] }
        simulation.hardware.forcedBufferFrames = 256
        XCTAssertThrowsError(try simulation.start()) { error in
            XCTAssertTrue(error.localizedDescription.contains("256 frames instead of the set 32"), error.localizedDescription)
        }
        XCTAssertNil(simulation.controller.currentRuntime)
        XCTAssertEqual(simulation.hardware.restoredSettings, 1)
    }

    // MARK: Late audio

    /// A plugin that uses the whole window is fine. One frame more is late.
    func testRenderWindowIsExactlyAsLongAsClaimed() throws {
        for latencyClass in [TrackLatencyClass.buffered, .broadcast] {
            for setting in [settings(128), settings(256), settings(128, preroll: 3)] {
                for (excess, expectsGaps) in [(0.0, false), (1.0, true)] {
                    let window = TrackLatencyPlan(latencyClass: latencyClass, settings: setting, hardwareBufferSize: 32).renderWindowFrames
                    let simulation = EngineSimulation(settings: setting) { clock in
                        // A single slow block, so the worker cannot fall behind for good.
                        [.init(latencyClass: latencyClass, plugins: [TestPluginScript(clock: clock) { call, _ in
                            call == 20 ? Double(window) + excess : 0
                        }])]
                    }
                    try simulation.start()
                    simulation.run(cycles: 400)
                    let result = simulation.result(track: 0)
                    XCTAssertEqual(result.gaps.isEmpty, !expectsGaps, "\(latencyClass) \(setting) \(excess)")
                    XCTAssertEqual(Set(result.delays.keys), [simulation.plan(latencyClass).delayFrames])
                    simulation.stop()
                }
            }
        }
    }

    /// Late audio becomes a gap of the same length in the counter, never extra delay.
    func testLateAudioIsACountedGapAndNeverDelay() throws {
        let simulation = EngineSimulation { clock in
            [
                .init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { call, _ in
                    call % 97 == 50 ? 700 : Double(call * 31 % 40)
                }]),
                .init(
                    latencyClass: .broadcast, plugins: [TestPluginScript(clock: clock) { call, _ in call % 41 == 11 ? 3_000 : 60 }],
                    layout: .stereo
                ),
                .init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { _, _ in 1 }])
            ]
        }
        try simulation.start()
        simulation.run(cycles: 8_000)
        var silentFrames = 0
        for index in 0..<2 {
            let result = simulation.result(track: index)
            XCTAssertEqual(Set(result.delays.keys), [simulation.plan(simulation.configuration.tracks[index].latencyClass).delayFrames])
            XCTAssertFalse(result.gaps.isEmpty)
            silentFrames += result.silentFrames
        }
        XCTAssertEqual(simulation.result(track: 2).gaps, [], "A slow track must not affect one on another worker.")
        XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), silentFrames)
        simulation.stop()
    }

    /// Overload for good: most audio is lost, but what plays is still on time.
    func testPermanentOverloadNeverBecomesDelay() throws {
        let simulation = EngineSimulation { clock in
            [.init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { _, _ in 90 }])]
        }
        try simulation.start()
        simulation.run(cycles: 8_000)
        let result = simulation.result(track: 0)
        XCTAssertTrue(Set(result.delays.keys).isSubset(of: [128]))
        XCTAssertGreaterThan(result.silentFrames, 0)
        XCTAssertEqual(simulation.controller.telemetrySnapshot().buffered.recommendation, .overloaded(latencyClass: .buffered))
        simulation.stop()
    }

    func testRestartGivesTheSameDelay() throws {
        let simulation = EngineSimulation { clock in
            (0..<4).map { index in
                .init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { call, _ in call == 0 ? Double(index) * 300 : 9 }])
            }
        }
        for _ in 0..<5 {
            let begin = simulation.hardware.time
            try simulation.start()
            simulation.run(cycles: 300)
            for index in 0..<4 {
                XCTAssertEqual(Set(simulation.result(track: index, from: begin).delays.keys), [128])
            }
            simulation.stop()
        }
    }

    // MARK: Recommendations

    /// Replays the same load with the buffer the app suggests. There must be no gap left.
    func testRecommendedBufferRemovesTheGaps() throws {
        for (latencyClass, preroll) in [(TrackLatencyClass.buffered, 1), (.broadcast, 1), (.broadcast, 2)] {
            for (average, spike) in [(0.5, 150.0), (0.3, 500), (0.8, 150), (0.1, 2_000)] {
                let cost: @Sendable (Int, Int) -> Double = { call, frames in
                    // Spikes at the same points of the audio, whatever the block size.
                    let spikes = (call * frames + frames + 1_919) / 3_840 - (call * frames + 1_919) / 3_840
                    return Double(frames) * average + Double(spikes) * spike
                }
                let first = EngineSimulation(settings: settings(128, preroll: preroll)) { clock in
                    [.init(latencyClass: latencyClass, plugins: [TestPluginScript(clock: clock, cost: cost)])]
                }
                try first.start()
                first.run(cycles: 6_000)
                XCTAssertGreaterThan(first.controller.droppedFrameCount(), 0)
                let telemetry = first.controller.telemetrySnapshot()
                let recommendation = (latencyClass == .buffered ? telemetry.buffered : telemetry.broadcast).recommendation
                first.stop()
                XCTAssertTrue(first.messages.contains { $0.contains("Try a \(latencyClass.title) buffer of") }, "\(first.messages)")
                guard case .increase(latencyClass, let frames)? = recommendation else {
                    XCTFail("\(latencyClass) \(average) \(spike): \(String(describing: recommendation))")
                    continue
                }
                XCTAssertGreaterThan(frames, 128)

                let second = EngineSimulation(settings: settings(frames, preroll: preroll)) { clock in
                    [.init(latencyClass: latencyClass, plugins: [TestPluginScript(clock: clock, cost: cost)])]
                }
                try second.start()
                second.run(cycles: 6_000)
                XCTAssertEqual(second.controller.droppedFrameCount(), 0, "\(latencyClass) \(average) \(spike) -> \(frames)")
                let replayed = second.controller.telemetrySnapshot()
                XCTAssertNil((latencyClass == .buffered ? replayed.buffered : replayed.broadcast).recommendation)
                second.stop()
            }
        }
    }

    /// Slow first renders are reported, but are no reason to live with a larger delay.
    func testSlowPluginStartGivesNoRecommendation() throws {
        var tuning = EngineSimulation.simulatedTuning
        tuning.warmupSeconds = 1
        let simulation = EngineSimulation(tuning: tuning) { clock in
            [.init(latencyClass: .buffered, plugins: [TestPluginScript(clock: clock) { call, _ in call < 3 ? 2_000 : 10 }])]
        }
        try simulation.start()
        simulation.run(cycles: 3_000)
        XCTAssertGreaterThan(simulation.controller.droppedFrameCount(), 0)
        XCTAssertNil(simulation.controller.telemetrySnapshot().buffered.recommendation)
        simulation.stop()
        XCTAssertTrue(simulation.messages.contains { $0.contains("No buffer change is needed") }, "\(simulation.messages)")
    }

    // MARK: Hardware irregularities

    private func disturbed(
        _ change: @escaping (Int, inout SimulatedHardware.Cycle) -> Void, lookAhead: Int = 0
    ) throws -> (simulation: EngineSimulation, disturbance: Int) {
        let simulation = EngineSimulation { _ in
            TrackLatencyClass.allCases.map { latencyClass in
                let plugin = TestPluginScript()
                plugin.latencyFrames = lookAhead
                return .init(latencyClass: latencyClass, plugins: [plugin])
            }
        }
        try simulation.start()
        simulation.run(cycles: 100)
        let disturbance = simulation.hardware.time
        simulation.run(cycles: 300) { change($0, &$1) }
        XCTAssertNil(simulation.controller.fault)
        return (simulation, disturbance)
    }

    /// Checks every sample, also those during the disturbance. Only the missed time may be silent.
    func testMissedCallbacksNeverChangeTheDelay() throws {
        for count in [1, 2, 3, 40] {
            let changes: [String: (inout SimulatedHardware.Cycle) -> Void] = [
                "both": { ($0.missesInput, $0.missesOutput) = (true, true) },
                "output": { $0.missesOutput = true },
                "input": { $0.missesInput = true },
                "failed input": { $0.failsInput = true }
            ]
            for (name, change) in changes {
                let (simulation, disturbance) = try disturbed({ index, cycle in if index < count { change(&cycle) } })
                let missedFrames = count * 32
                for (index, track) in simulation.configuration.tracks.enumerated() {
                    let context = "\(name) x\(count) \(track.latencyClass)"
                    let delay = simulation.plan(track.latencyClass).delayFrames
                    XCTAssertEqual(Set(simulation.result(track: index).delays.keys), [delay], context)
                    // A block that began before a long gap is complete only after it, which is too late.
                    let unfinishedBlock = missedFrames > delay && name == "input" ? simulation.plan(track.latencyClass).blockFrames : 0
                    XCTAssertLessThanOrEqual(simulation.result(track: index).silentFrames, missedFrames + unfinishedBlock, context)
                    XCTAssertEqual(simulation.result(track: index, from: disturbance + missedFrames + delay).gaps, [], context)
                }
                let telemetry = simulation.controller.telemetrySnapshot()
                XCTAssertEqual([telemetry.buffered, telemetry.broadcast].compactMap(\.recommendation), [], "No buffer can fix the device.")
                XCTAssertGreaterThanOrEqual(Int(simulation.controller.droppedFrameCount()), missedFrames, name)
                if count <= 3 { XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), missedFrames, name) }
                simulation.stop()
            }
        }
    }

    /// Devices rarely skip whole callbacks. Blocks have to line up with the callbacks again afterwards,
    /// or every later block has less time to render until the engine restarts.
    func testRenderTimeIsTheSameAfterAnOddGap() throws {
        for latencyClass in [TrackLatencyClass.buffered, .broadcast] {
            for lostFrames in [5, 18, 178, 1_001] {
                let window = TrackLatencyPlan(latencyClass: latencyClass, settings: settings(128), hardwareBufferSize: 32).renderWindowFrames
                let simulation = EngineSimulation(settings: settings(128)) { clock in
                    [.init(latencyClass: latencyClass, plugins: [TestPluginScript(clock: clock) { call, _ in
                        call % 20 == 10 ? Double(window) : 1
                    }])]
                }
                try simulation.start()
                simulation.run(cycles: 200)
                simulation.run(cycles: 1) { ($1.missesInput, $1.missesOutput, $1.frames) = (true, true, lostFrames) }
                let recovered = simulation.hardware.time + simulation.plan(latencyClass).delayFrames
                simulation.run(cycles: 1_000)
                XCTAssertEqual(Set(simulation.result(track: 0).delays.keys), [128])
                XCTAssertEqual(simulation.result(track: 0, from: recovered).gaps, [], "\(latencyClass) \(lostFrames)")
                simulation.stop()
            }
        }
    }

    /// Without Realtime tracks nobody misses the newest input, so gaps are counted where they happen.
    func testMissedInputIsCountedWithoutRealtimeTracks() throws {
        for latencyClass in [TrackLatencyClass.buffered, .broadcast] {
            let simulation = EngineSimulation { _ in [.init(latencyClass: latencyClass)] }
            try simulation.start()
            simulation.run(cycles: 100)
            simulation.run(cycles: 2) { $1.missesInput = true }
            simulation.run(cycles: 200)
            let result = simulation.result(track: 0)
            XCTAssertEqual(Set(result.delays.keys), [simulation.plan(latencyClass).delayFrames])
            XCTAssertEqual(result.silentFrames, 64)
            XCTAssertEqual(simulation.controller.droppedFrameCount(), 64)
            simulation.stop()
        }
    }

    /// No plugin is slow here, the worker just does not get to run. That needs a larger buffer too.
    func testWorkerThatWakesUpTooLateIsMeasured() throws {
        let plan = TrackLatencyPlan(latencyClass: .buffered, settings: settings(128), hardwareBufferSize: 64)
        let track = try MultiTrackAudioHostController.TrackRuntime(
            configuration: .init(name: "Late", layout: .mono, latencyClass: .buffered), plugins: [], plan: plan,
            sampleRate: 48_000, maximumCallbackFrames: 256
        )
        let (input, played) = (AudioTimeline(channelCount: 1, minimumCapacity: 4_096), AtomicCounter())
        let shard = MultiTrackAudioHostController.BufferedTrackWorkerShard(
            id: 0, latencyClass: .buffered, plan: plan, tracks: [track], input: input, playedThrough: played,
            hardwareFrames: 64, warmupFrames: 0, now: currentUptimeNanoseconds, runtimeInvalidatedFlag: AtomicCounter()
        )
        shard.startWorker()
        while !shard.isIdle { sched_yield() }
        input.publish(from: 0, count: 3 * 64)
        played.store(3 * 64)
        shard.wake()
        let end = ContinuousClock.now + .seconds(10)
        while shard.peakNeeded() == 0, ContinuousClock.now < end { sched_yield() }
        shard.requestStop()
        XCTAssertTrue(shard.joinStopped(deadline: .now() + 10))
        XCTAssertGreaterThan(shard.peakNeeded(), plan.renderWindowFrames)
    }

    /// The output then misses its newest input, but nothing may stay late because of it.
    func testSwappedCallbacksNeverChangeTheDelay() throws {
        for count in [1, 5] {
            let (simulation, _) = try disturbed({ index, cycle in cycle.playsFirst = index < count })
            for (index, track) in simulation.configuration.tracks.enumerated() {
                let delay = simulation.plan(track.latencyClass).delayFrames
                XCTAssertEqual(Set(simulation.result(track: index).delays.keys), [delay])
            }
            XCTAssertEqual(simulation.result(track: 0).silentFrames, count * 32)
            XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), count * 32)
            simulation.stop()
        }
    }

    /// Input that is not there yet cannot be played in time. Only Realtime tracks need it that early.
    /// They stay silent instead of playing later than set.
    func testLastingSwapOnlyAffectsRealtimeTracks() throws {
        let (simulation, _) = try disturbed({ index, cycle in cycle.playsFirst = index < 200 })
        for index in 1..<3 {
            let result = simulation.result(track: index)
            XCTAssertEqual(Set(result.delays.keys), [simulation.plan(simulation.configuration.tracks[index].latencyClass).delayFrames])
            XCTAssertEqual(result.gaps, [])
        }
        let realtime = simulation.result(track: 0)
        XCTAssertEqual(Set(realtime.delays.keys), [0])
        XCTAssertEqual(realtime.silentFrames, 200 * 32)
        XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), 200 * 32)
        simulation.stop()
    }

    /// Without usable time stamps, a lasting offset is found by watching it.
    func testUnreportedGapsAreCorrectedWithinTwoObservations() throws {
        for missesInput in [true, false] {
            let (simulation, disturbance) = try disturbed({ index, cycle in
                cycle.sampleTime = -1
                if index < 2 { (cycle.missesInput, cycle.missesOutput) = (missesInput, !missesInput) }
            })
            for (index, track) in simulation.configuration.tracks.enumerated() {
                let delay = simulation.plan(track.latencyClass).delayFrames
                let recovered = disturbance + (2 * PlaybackClock.observedCallbacks + 2) * 32 + delay
                XCTAssertEqual(Set(simulation.result(track: index, from: recovered).delays.keys), [delay])
                XCTAssertEqual(simulation.result(track: index, from: recovered).gaps, [])
            }
            XCTAssertGreaterThan(simulation.controller.droppedFrameCount(), 0)
            simulation.stop()
        }
    }

    /// A plugin with look-ahead still holds audio from before a gap. That audio is too late.
    func testLookAheadNeverPlaysAudioFromBeforeAGap() throws {
        let (missed, _) = try disturbed({ index, cycle in cycle.missesOutput = index == 0 }, lookAhead: 37)
        for (index, track) in missed.configuration.tracks.enumerated() {
            XCTAssertEqual(Set(missed.result(track: index).delays.keys), [missed.plan(track.latencyClass).delayFrames + 37])
        }
        XCTAssertEqual(missed.result(track: 0).silentFrames, 37)
        XCTAssertEqual(missed.controller.droppedFrameCount(), 32 + 37)
        missed.stop()

        // A plugin that fails once leaves the ones after it without that block.
        let failing = TestPluginScript()
        failing.failsAtCalls = 50..<53
        let second = TestPluginScript()
        second.latencyFrames = 37
        for latencyClass in TrackLatencyClass.allCases {
            failing.restart()
            let failed = EngineSimulation { _ in [.init(latencyClass: latencyClass, plugins: [failing, second])] }
            try failed.start()
            failed.run(cycles: 600)
            let plan = failed.plan(latencyClass)
            // Failed blocks pass through unprocessed, all of them.
            let failedFrom = 50 * plan.blockFrames + plan.delayFrames
            let result = failed.result(track: 0)
            XCTAssertEqual(Set(result.delays.keys), [plan.delayFrames, plan.delayFrames + 37], "\(latencyClass)")
            XCTAssertEqual(result.delays[plan.delayFrames], failedFrom, "\(latencyClass)")
            let processedFrom = failedFrom + 3 * plan.blockFrames
            XCTAssertEqual(Set(failed.result(track: 0, from: processedFrom).delays.keys), [plan.delayFrames + 37], "\(latencyClass)")
            XCTAssertEqual(Int(failed.controller.droppedFrameCount()), result.silentFrames, "\(latencyClass)")
            XCTAssertEqual(result.silentFrames, 37, "\(latencyClass)")
            failed.stop()
        }

        for latency in [37, 100, 300] {
            let simulation = EngineSimulation { clock in
                let slow = TestPluginScript(clock: clock) { call, _ in call % 97 == 50 ? 700 : 5 }
                slow.latencyFrames = latency
                return [.init(latencyClass: .buffered, plugins: [slow])]
            }
            try simulation.start()
            simulation.run(cycles: 4_000)
            let result = simulation.result(track: 0)
            XCTAssertEqual(Set(result.delays.keys), [128 + latency])
            XCTAssertFalse(result.gaps.isEmpty)
            XCTAssertEqual(Int(simulation.controller.droppedFrameCount()), result.silentFrames)
            simulation.stop()
        }
    }

    /// This used to crash the app.
    func testTimeStampJumpIsHarmless() throws {
        let simulation = EngineSimulation { _ in [.init(latencyClass: .realtime), .init(latencyClass: .buffered)] }
        try simulation.start()
        simulation.run(cycles: 50)
        for jump in [5e9, 1e18, .greatestFiniteMagnitude, -1e18, .infinity, .nan] {
            simulation.run(cycles: 1) { $1.sampleTime = jump }
            simulation.run(cycles: 5)
        }
        for (index, delay) in [0, 128].enumerated() {
            let result = simulation.result(track: index)
            XCTAssertEqual(Set(result.delays.keys), [delay])
            XCTAssertEqual(result.gaps, [])
        }
        simulation.stop()
    }

    func testCallbacksOfVaryingSizeKeepTheDelay() throws {
        let simulation = EngineSimulation { _ in [.init(latencyClass: .realtime), .init(latencyClass: .buffered)] }
        try simulation.start()
        simulation.run(cycles: 2_000) { index, cycle in cycle.frames = [32, 16, 64, 7, 32, 48][index % 6] }
        XCTAssertEqual(Set(simulation.result(track: 0).delays.keys), [0])
        XCTAssertEqual(Set(simulation.result(track: 1).delays.keys), [128])
        simulation.stop()
    }
}
