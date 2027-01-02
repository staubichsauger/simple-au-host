import Foundation
import XCTest
@testable import SimpleAUHost

/// Runs the shipping engine against `SimulatedHardware` and reports what came out of each track.
///
/// Time only moves between callbacks, in exact steps, and only after every worker thread has
/// finished or is waiting for its plugin. A run therefore gives the same result on every Mac.
final class EngineSimulation {
    struct Track {
        var latencyClass: TrackLatencyClass
        var plugins: [TestPluginScript] = []
        var layout: TrackChannelLayout = .mono
        var name: String?
        var inputTrimDB = 0.0
        var isMuted = false
        var isRecordArmed = false
        var recordingSource: RecordingSource = .postFX
    }

    struct Result: Equatable {
        /// Every delay that occurred, with the device time it first appeared at.
        var delays: [Int: Int] = [:]
        var gaps: [Range<Int>] = []
        /// Samples that came from a channel the track does not use.
        var misroutedFrames = 0
        var firstSound: Int?
        var silentFrames: Int { gaps.reduce(0) { $0 + $1.count } }
    }

    let clock = VirtualClock()
    let hardware: SimulatedHardware
    let controller: MultiTrackAudioHostController
    let eventLog = EngineEventLog()
    let configuration: MultiTrackHostConfiguration
    /// Worker threads that are stuck in a plugin on purpose.
    var hungWorkers = 0

    init(
        hardwareFrames: Int = 32,
        settings: MultiTrackLatencyBufferSettings = .init(bufferedFrames: 128, broadcastFrames: 512),
        channelCount: Int = 16,
        sampleRate: Double = 48_000,
        tuning: EngineTuning? = nil,
        measuresRealLoad: Bool = false,
        tracks makeTracks: (VirtualClock) -> [Track]
    ) {
        hardware = SimulatedHardware(channelCount: channelCount, sampleRate: sampleRate)
        let hardware = hardware
        var channel = 1
        let clock = clock
        let tracks = makeTracks(clock).enumerated().map { index, track in
            defer { channel += track.layout.channelCount }
            return MultiTrackTrackConfiguration(
                name: track.name ?? "Track \(index + 1)", layout: track.layout, inputStartChannel: channel, outputStartChannel: channel,
                latencyClass: track.latencyClass, inputTrimDB: track.inputTrimDB, isMuted: track.isMuted,
                plugins: track.plugins.map(\.insert), recordingSource: track.recordingSource, isRecordArmed: track.isRecordArmed
            )
        }
        configuration = MultiTrackHostConfiguration(
            inputDevice: hardware.device, outputDevice: hardware.device, bufferSize: hardwareFrames,
            latencyBufferSettings: settings, tracks: tracks
        )
        var tuning = tuning ?? Self.simulatedTuning
        if !measuresRealLoad { tuning.now = { UInt64(clock.frames / sampleRate * 1_000_000_000) } }
        controller = MultiTrackAudioHostController(makeHardware: { hardware }, tuning: tuning, eventLog: eventLog, defaults: nil)
    }

    /// Real time has no meaning here, so nothing may depend on it.
    static var simulatedTuning: EngineTuning {
        var tuning = EngineTuning()
        tuning.usesParallelRealtime = false
        tuning.hangTimeout = .seconds(600)
        tuning.stallTimeout = .seconds(600)
        tuning.warmupSeconds = 0
        return tuning
    }

    func start() throws {
        clock.audioThread = .current
        clock.isReleased = false
        clock.advance(to: Double(hardware.time))
        try controller.start(configuration: configuration)
    }

    func stop() {
        clock.isReleased = true
        controller.stop()
    }

    func plan(_ latencyClass: TrackLatencyClass) -> TrackLatencyPlan {
        TrackLatencyPlan(
            latencyClass: latencyClass, settings: configuration.latencyBufferSettings,
            hardwareBufferSize: hardware.forcedBufferFrames ?? configuration.bufferSize
        )
    }

    /// Runs hardware cycles. `change` can turn each into a faulty one.
    func run(cycles: Int, change: (_ cycle: Int, _ hardware: inout SimulatedHardware.Cycle) -> Void = { _, _ in }) {
        for index in 0..<cycles {
            var cycle = SimulatedHardware.Cycle()
            change(index, &cycle)
            let callbackTime = Double(hardware.time + (cycle.frames ?? hardware.bufferFrames))
            settle()
            while let deadline = clock.nextDeadline(before: callbackTime) {
                clock.advance(to: deadline)
                settle()
            }
            clock.advance(to: callbackTime)
            settle()
            hardware.run(cycle)
        }
        settle()
    }

    /// Runs cycles at the speed of a real device, for behaviour that depends on real time.
    func runPaced(cycles: Int) {
        for _ in 0..<cycles {
            hardware.run()
            Thread.sleep(forTimeInterval: Double(hardware.bufferFrames) / hardware.sampleRate)
        }
    }

    /// Runs at real speed until `condition` holds.
    func runPaced(until condition: () -> Bool, timeout: Duration = .seconds(10)) -> Bool {
        let end = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > end { return false }
            runPaced(cycles: 1)
        }
        return true
    }

    /// Waits until no worker can make progress without time moving on.
    private func settle() {
        guard let shards = controller.currentRuntime?.shards, controller.fault == nil else { return }
        let timeout = ContinuousClock.now + .seconds(20)
        while shards.filter(\.isIdle).count + clock.sleeperCount + hungWorkers < shards.count {
            if ContinuousClock.now > timeout {
                XCTFail("The engine's workers neither finished nor waited.")
                return
            }
            sched_yield()
        }
    }

    // MARK: Results

    /// Compares every output sample of a track with the input it claims to come from. Both channels
    /// of a stereo track have to agree.
    func result(track index: Int, from start: Int = 0, file: StaticString = #filePath, line: UInt = #line) -> Result {
        let track = configuration.tracks[index]
        let channels = (0..<track.channelCount).map {
            result(input: track.inputStartChannel - 1 + $0, output: track.outputStartChannel - 1 + $0, from: start)
        }
        for other in channels.dropFirst() {
            XCTAssertEqual(other, channels[0], "The channels of \(track.name) differ.", file: file, line: line)
        }
        return channels[0]
    }

    private func result(input: Int, output: Int, from start: Int) -> Result {
        var result = Result()
        let samples = hardware.output[output]
        var gapStart: Int?
        for (frame, sample) in samples.enumerated() {
            let time = hardware.outputTimes[frame]
            guard time >= start else { continue }
            if let origin = SimulatedHardware.origin(of: sample) {
                if origin.channel != input { result.misroutedFrames += 1 }
                let period = SimulatedHardware.timePeriod
                let delay = ((time - origin.time) % period + period) % period
                if result.delays[delay] == nil { result.delays[delay] = time }
                if result.firstSound == nil { result.firstSound = time }
                if let start = gapStart { result.gaps.append(start..<frame) }
                gapStart = nil
            } else if result.firstSound != nil, gapStart == nil {
                gapStart = frame
            }
        }
        if let start = gapStart { result.gaps.append(start..<samples.count) }
        return result
    }

    var messages: [String] { eventLog.events.map(\.message) }
}
