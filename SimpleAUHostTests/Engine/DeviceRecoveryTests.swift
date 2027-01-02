import XCTest
@testable import SimpleAUHost

/// The audio comes back on its own, on the interface and with the settings of the show.
@MainActor
final class DeviceRecoveryTests: XCTestCase {
    func testEngineRestartsAfterADeviceChange() async throws {
        let studio = SimulatedStudio()
        try await studio.start()
        studio.hardware.changeConfiguration()
        try await studio.wait("recovery begins") { studio.viewModel.isRecovering }
        try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertNil(studio.viewModel.startFailureAlert)
        XCTAssertEqual(studio.viewModel.controller.currentRuntime?.format.bufferFrames, 64)
        try await studio.stop()
    }

    func testEngineWaitsForItsOwnInterfaceAndFindsItUnderANewID() async throws {
        let studio = SimulatedStudio()
        try await studio.start()
        studio.connect([SimulatedStudio.interface(id: 51, uid: "built-in", name: "Built-in")])
        studio.hardware.changeConfiguration()
        try await studio.wait("it waits") { studio.viewModel.statusMessage == "Waiting for Stage Box…" }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(studio.viewModel.isRecovering)
        XCTAssertFalse(studio.viewModel.isRunning, "It must not move to another interface.")
        XCTAssertEqual(studio.viewModel.makeSessionFile().inputDeviceUID, "stage-box", "Saving now must not lose the interface.")

        studio.connect([SimulatedStudio.interface(id: 77), SimulatedStudio.interface(id: 51, uid: "built-in", name: "Built-in")])
        try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertEqual(studio.viewModel.selectedAudioDeviceID, 77)
        XCTAssertEqual(studio.viewModel.selectedBufferSize, 64)
        try await studio.stop()
    }

    func testEngineKeepsTryingWhileTheDriverRefusesToStart() async throws {
        let studio = SimulatedStudio()
        try await studio.start()
        studio.hardware.openError = AudioHostError("Driver not ready.")
        studio.hardware.changeConfiguration()
        try await studio.wait("an attempt failed") { studio.viewModel.statusMessage.contains("Driver not ready.") }
        try await Task.sleep(for: .milliseconds(300))
        let reports = studio.eventLog.events.filter { $0.message.contains("Driver not ready.") }
        XCTAssertEqual(reports.count, 1, "The same problem is only logged once.")
        studio.hardware.openError = nil
        try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        try await studio.stop()
    }

    func testRecoveryNeverChangesTheBufferSize() async throws {
        let studio = SimulatedStudio()
        try await studio.start()
        studio.connect([SimulatedStudio.interface(id: 77, buffers: 256...1024)])
        studio.hardware.changeConfiguration()
        try await studio.wait("it explains why it waits") { studio.viewModel.statusMessage.hasPrefix("Cannot restart yet") }
        XCTAssertEqual(studio.viewModel.selectedBufferSize, 64)
        // Rescan, or a plugin that was just installed.
        await studio.viewModel.loadAsync()
        XCTAssertEqual(studio.viewModel.selectedBufferSize, 64)
        XCTAssertFalse(studio.viewModel.isRunning)
        studio.viewModel.toggleStartStop()
        XCTAssertFalse(studio.viewModel.isRecovering)
    }

    func testStopEndsTheRecovery() async throws {
        let studio = SimulatedStudio()
        try await studio.start()
        studio.connect([])
        studio.hardware.changeConfiguration()
        try await studio.wait("it waits") { studio.viewModel.statusMessage == "Waiting for Stage Box…" }
        studio.viewModel.toggleStartStop()
        XCTAssertFalse(studio.viewModel.isRecovering)
        XCTAssertEqual(studio.viewModel.statusMessage, "Stopped.")
        studio.connect([SimulatedStudio.interface(id: 77)])
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(studio.viewModel.isRunning)
        XCTAssertEqual(studio.viewModel.selectedAudioDeviceID, 77)
    }

    /// Plugins may take seconds to load. Live microphones must not go on air after Stop.
    func testStopDuringARestartKeepsTheAudioOff() async throws {
        for stopsWhileOpening in [true, false] {
            let studio = SimulatedStudio()
            try await studio.start()
            let (reached, release) = (Locked(false), DispatchSemaphore(value: 0))
            let block: @Sendable () -> Void = {
                reached.withLock { $0 = true }
                release.wait()
            }
            if stopsWhileOpening { studio.hardware.onOpen = block } else { studio.hardware.onStart = block }
            studio.hardware.changeConfiguration()
            try await studio.wait("the engine restarts") { reached.withLock { $0 } }
            studio.viewModel.toggleStartStop()
            let stoppedAt = studio.hardware.output[0].count
            for _ in 0..<20 { studio.hardware.run() }
            XCTAssertTrue(studio.hardware.output.allSatisfy { $0[stoppedAt...].allSatisfy { $0 == 0 } })
            release.signal()
            try await studio.wait("the start ends") { !studio.viewModel.isBusy }
            XCTAssertEqual(studio.hardware.starts, stopsWhileOpening ? 1 : 2)
            XCTAssertFalse(studio.hardware.isRunning)
            XCTAssertFalse(studio.viewModel.isRunning)
            XCTAssertFalse(studio.viewModel.isRecovering)
            XCTAssertEqual(studio.viewModel.statusMessage, "Stopped.")
        }
    }

    /// The engine starts with the show as it was when the plugins began to load.
    func testMuteWhilePluginsLoadAppliesFromTheFirstSample() async throws {
        for isMuted in [true, false] {
            let studio = SimulatedStudio()
            try await studio.start()
            let (reached, release, hardware) = (Locked(false), DispatchSemaphore(value: 0), studio.hardware)
            hardware.onOpen = {
                reached.withLock { $0 = true }
                release.wait()
            }
            // Before the app hears that the engine runs.
            hardware.onStart = { for _ in 0..<50 { hardware.run() } }
            hardware.changeConfiguration()
            try await studio.wait("the engine restarts") { reached.withLock { $0 } }
            let restartedAt = hardware.output[0].count
            XCTAssertTrue(studio.viewModel.isSetupLocked)
            studio.viewModel.setTrackMuted(true, for: studio.viewModel.tracks[0].id)
            studio.viewModel.setTrackMuted(isMuted, for: studio.viewModel.tracks[0].id)
            release.signal()
            try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
            XCTAssertEqual(hardware.output[0][restartedAt...].allSatisfy { $0 == 0 }, isMuted)
            XCTAssertGreaterThan(hardware.output[0].count, restartedAt)
            hardware.onOpen = nil
            try await studio.stop()
            XCTAssertFalse(studio.viewModel.isSetupLocked)
        }
    }

    func testDeviceChangesDoNotMarkTheShowAsEdited() async throws {
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.viewModel.hasUnsavedChanges = false
        studio.connect([])
        try await studio.wait("the interface is gone") { studio.viewModel.selectedInputDevice == nil }
        XCTAssertFalse(studio.viewModel.sessionWarnings.isEmpty)
        studio.connect([SimulatedStudio.interface(id: 60)])
        try await studio.wait("the interface is back") { studio.viewModel.selectedAudioDeviceID == 60 }
        XCTAssertTrue(studio.viewModel.sessionWarnings.isEmpty)
        XCTAssertFalse(studio.viewModel.hasUnsavedChanges)
    }

    func testStartOnLaunchWaitsForTheInterface() async throws {
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.connect([])
        try await studio.wait("the interface is gone") { studio.viewModel.selectedInputDevice == nil }
        studio.viewModel.startsEngineOnLaunch = true
        studio.viewModel.applyStartupEnginePreferenceIfNeeded()
        try await studio.wait("it waits") { studio.viewModel.statusMessage == "Waiting for Stage Box…" }
        XCTAssertNil(studio.viewModel.sessionDeviceResolutionAlert)
        studio.connect([SimulatedStudio.interface(id: 60)])
        try await studio.wait("the engine runs") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        try await studio.stop()
    }

    /// Only one thread is lost with the plugin. A new run does not need it.
    func testEngineRestartsWhenAPluginHangsWhileItStops() async throws {
        var tuning = EngineSimulation.simulatedTuning
        tuning.stopTimeout = .milliseconds(200)
        let studio = SimulatedStudio(tuning: tuning)
        let hanging = TestPluginScript()
        hanging.hangsAtCall = 2
        try await studio.start(with: hanging)
        for _ in 0..<20 { studio.hardware.run() }
        try await studio.wait("the plugin hangs") { hanging.blockSizes.count > 2 }
        studio.hardware.changeConfiguration()
        try await studio.wait("recovery begins") { studio.viewModel.isRecovering }
        try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertTrue(studio.eventLog.events.contains { $0.message.contains("stopped responding while the engine was stopping") })
        hanging.releaseHang()
        try await studio.stop()
    }

    /// The old audio thread is still stuck, so starting another engine next to it is no recovery.
    func testRecoveryEndsWhenTheAudioThreadHangsWhileItStops() async throws {
        var tuning = EngineSimulation.simulatedTuning
        tuning.stopTimeout = .milliseconds(200)
        let studio = SimulatedStudio(tuning: tuning)
        try await studio.start()
        let release = DispatchSemaphore(value: 0)
        studio.hardware.onStop = { release.wait() }
        studio.hardware.changeConfiguration()
        try await studio.wait("recovery begins") { studio.viewModel.isRecovering }
        try await studio.wait("it gives up") { !studio.viewModel.isRecovering && !studio.viewModel.isBusy }
        XCTAssertFalse(studio.viewModel.isRunning)
        XCTAssertTrue(studio.viewModel.statusMessage.contains("Relaunch SimpleAUHost"), studio.viewModel.statusMessage)
        release.signal()
    }

    /// Starting the device may fail halfway, and then stopping it again may hang.
    func testRecoveryEndsWhenAFailedAttemptHangs() async throws {
        var tuning = EngineSimulation.simulatedTuning
        tuning.stopTimeout = .milliseconds(200)
        let studio = SimulatedStudio(tuning: tuning)
        try await studio.start()
        let (stops, release) = (Locked(0), DispatchSemaphore(value: 0))
        studio.hardware.onStop = {
            let isAttempt = stops.withLock { $0 += 1; return $0 == 2 }
            if isAttempt { release.wait() }
        }
        studio.hardware.startError = AudioHostError("Output not ready.")
        studio.hardware.changeConfiguration()
        try await studio.wait("recovery begins") { studio.viewModel.isRecovering }
        try await studio.wait("it gives up") { !studio.viewModel.isRecovering && !studio.viewModel.isBusy }
        XCTAssertTrue(studio.viewModel.statusMessage.contains("Relaunch SimpleAUHost"), studio.viewModel.statusMessage)
        XCTAssertEqual(stops.withLock { $0 }, 2)
        release.signal()
    }

    func testRecordingStoppedDuringAnOutageStaysStopped() async throws {
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.viewModel.tracks[0].isRecordArmed = true
        studio.connect([])
        try await studio.wait("the interface is gone") { studio.viewModel.selectedInputDevice == nil }
        studio.viewModel.startEngineUnattended(resumesRecording: true)
        try await studio.wait("it waits") { studio.viewModel.statusMessage == "Waiting for Stage Box…" }
        XCTAssertTrue(studio.viewModel.makeRecoverySnapshot().wasRecording)
        // During a service, Auto Record must respect the decision too.
        studio.viewModel.autoRecordScheduler.events = [ChurchToolsEventSummary(
            id: 1, title: "Service", startDate: "", parsedStartDate: .now.addingTimeInterval(-600),
            calendarId: nil, calendarTitle: nil, parsedEndDate: .now.addingTimeInterval(600)
        )]
        studio.viewModel.stopRecordingByOperator()
        let next = studio.viewModel.autoRecordScheduler.nextAction(
            now: .now, settings: AutoRecordSettings(), isIdle: true, canRecord: true
        )
        XCTAssertEqual(next, .none)
        XCTAssertFalse(studio.viewModel.makeRecoverySnapshot().wasRecording)
        studio.connect([SimulatedStudio.interface(id: 60)])
        try await studio.wait("the engine runs") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(studio.viewModel.recordingPhase, .idle)
        try await studio.stop()
    }

    func testAnotherShowDoesNotInheritAWaitingRecording() async throws {
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        for replace in [{ studio.viewModel.createNewSession() }, { studio.viewModel.applySession(studio.viewModel.makeSessionFile(), sourceURL: nil) }] {
            studio.viewModel.resumesRecording = true
            replace()
            XCTAssertFalse(studio.viewModel.resumesRecording)
        }
    }

    func testStartOnLaunchKeepsTheBufferSizeOfTheShow() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sahsession")
        defer { try? FileManager.default.removeItem(at: file) }
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.viewModel.selectedBufferSize = 64
        try JSONEncoder().encode(studio.viewModel.makeSessionFile()).write(to: file)
        studio.devices.withLock { $0 = [SimulatedStudio.interface(id: 50, buffers: 128...1024)] }
        await studio.viewModel.loadAsync()
        studio.viewModel.setLoadsSavedSessionOnStartup(true)
        studio.viewModel.setStartupSpecificSessionURL(file)
        studio.viewModel.setStartsEngineOnLaunch(true)
        await studio.viewModel.applyStartupSessionPreferenceIfNeededAsync()
        studio.viewModel.applyStartupEnginePreferenceIfNeeded()
        try await studio.wait("it explains why it waits") { studio.viewModel.statusMessage.hasPrefix("Cannot restart yet") }
        XCTAssertEqual(studio.viewModel.selectedBufferSize, 64)
        studio.viewModel.stopEngine()
    }

    func testStopWhileTheLastTakeClosesCancelsTheNextOne() async throws {
        let studio = SimulatedStudio()
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.viewModel.tracks[0].isRecordArmed = true
        studio.viewModel.recordingPhase = .finishing
        studio.viewModel.startEngineUnattended(resumesRecording: true)
        try await studio.wait("the engine runs") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertTrue(studio.viewModel.isRecordingForOperator, "Another device problem must not forget the recording.")
        studio.viewModel.stopRecordingByOperator()
        studio.viewModel.recordingPhase = .idle
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(studio.viewModel.recordingPhase, .idle)
        try await studio.stop()
    }

    func testRecordingContinuesInANewTake() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let studio = SimulatedStudio()
        try await studio.start()
        studio.viewModel.recordingSettings.directory = folder
        studio.viewModel.tracks[0].isRecordArmed = true
        try studio.viewModel.startRecording()
        try await studio.wait("it records") { studio.viewModel.recordingSnapshot.active }
        let firstTake = studio.viewModel.lastRecordingFolder
        for _ in 0..<50 { studio.hardware.run() }
        studio.hardware.changeConfiguration()
        try await studio.wait("it records again") { studio.viewModel.recordingSnapshot.active && studio.viewModel.lastRecordingFolder != firstTake }
        try await studio.stop()
        try await studio.wait("the take is closed") { studio.viewModel.recordingPhase == .idle }
    }
}
