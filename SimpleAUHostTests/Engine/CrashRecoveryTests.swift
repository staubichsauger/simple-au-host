import XCTest
@testable import SimpleAUHost

/// Unsaved changes and the running show survive an unexpected end of the app.
@MainActor
final class CrashRecoveryTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private var store: SessionRecoveryStore { SessionRecoveryStore(directory: directory) }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func wait(_ description: String, until condition: () throws -> Bool) async throws {
        for _ in 0..<250 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting until \(description).")
    }

    private func snapshotOnDisk() -> SessionRecoverySnapshot? {
        (try? Data(contentsOf: directory.appendingPathComponent("current.json")))
            .flatMap { try? JSONDecoder().decode(SessionRecoverySnapshot.self, from: $0) }
    }

    /// Runs an app until it "crashes" with a running engine and an edit that was never saved.
    private func crash(editing name: String = "Edited") async throws {
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        try await studio.start()
        studio.viewModel.tracks[0].name = name
        try await wait("the snapshot is written") { snapshotOnDisk()?.wasRunning == true }
        try await studio.stop()
        // Stopping would only happen in a normal exit, so put back what the crash left behind.
        var snapshot = studio.viewModel.makeRecoverySnapshot()
        snapshot.wasRunning = true
        studio.viewModel.recoverySnapshotTask?.cancel()
        store.saveNow(snapshot)
    }

    func testShowAndEngineComeBackAfterARelaunch() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        studio.viewModel.launch = .resume
        await studio.viewModel.loadAsync()
        XCTAssertTrue(studio.viewModel.resumeAfterCrash())
        XCTAssertEqual(studio.viewModel.tracks[0].name, "Edited")
        XCTAssertTrue(studio.viewModel.hasUnsavedChanges)
        try await studio.wait("the engine runs") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertNil(studio.viewModel.recoveredSession)
        try await studio.stop()
    }

    /// The interface may still start up when the app comes back. Another size would change every delay.
    func testRelaunchWaitsForTheBufferSizeOfTheShow() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.devices.withLock { $0 = [SimulatedStudio.interface(id: 50, buffers: 128...1024)] }
        studio.viewModel.checkLastExit()
        studio.viewModel.launch = .resume
        await studio.viewModel.loadAsync()
        XCTAssertTrue(studio.viewModel.resumeAfterCrash())
        XCTAssertEqual(snapshotOnDisk()?.wasRunning, true, "A crash before the engine runs must not end the recovery.")
        try await studio.wait("it explains why it waits") { studio.viewModel.statusMessage.hasPrefix("Cannot restart yet") }
        XCTAssertEqual(studio.viewModel.selectedBufferSize, 64)
        studio.connect([SimulatedStudio.interface(id: 50)])
        try await studio.wait("the engine runs") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertEqual(studio.viewModel.controller.currentRuntime?.format.bufferFrames, 64)
        try await studio.stop()
    }

    func testStopDuringRecoveryIsSavedAtOnce() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.hardware.openError = AudioHostError("Driver not ready.")
        studio.viewModel.checkLastExit()
        studio.viewModel.launch = .resume
        await studio.viewModel.loadAsync()
        XCTAssertTrue(studio.viewModel.resumeAfterCrash())
        try await studio.wait("an attempt failed") { studio.viewModel.statusMessage.contains("Driver not ready.") }
        studio.viewModel.stopEngine()
        XCTAssertEqual(snapshotOnDisk()?.wasRunning, false)
        studio.viewModel.prepareForNormalExit()
    }

    /// Plugins have to be released before the process ends, but a hanging one must not keep the app open.
    func testQuittingStopsTheEngineFirst() async throws {
        for hangs in [false, true] {
            let studio = SimulatedStudio()
            XCTAssertFalse(studio.viewModel.finishAudioBeforeExit {}, "Nothing to wait for.")
            let plugin = TestPluginScript()
            if hangs { plugin.hangsAtCall = 2 }
            try await studio.start(with: plugin)
            for _ in 0..<20 { studio.hardware.run() }
            if hangs { try await studio.wait("the plugin hangs") { plugin.blockSizes.count > 2 } }
            let (mayExit, begin) = (Locked(false), ContinuousClock.now)
            XCTAssertTrue(studio.viewModel.finishAudioBeforeExit { mayExit.withLock { $0 = true } })
            try await studio.wait("the app may exit") { mayExit.withLock { $0 } }
            if !hangs { XCTAssertNil(studio.viewModel.controller.currentRuntime) }
            XCTAssertLessThan(ContinuousClock.now - begin, .seconds(hangs ? 7 : 2))
            plugin.releaseHang()
            try await studio.wait("the engine stopped") { !studio.viewModel.isStoppingEngine }
        }
    }

    /// A plugin may crash before the first snapshot is written.
    func testEngineStaysOffAfterRepeatedCrashesWithoutASnapshot() async throws {
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        studio.viewModel.launch = .tooManyCrashes
        await studio.viewModel.loadAsync()
        studio.viewModel.selectedAudioDeviceID = 50
        studio.viewModel.startsEngineOnLaunch = true
        XCTAssertFalse(studio.viewModel.resumeAfterCrash())
        studio.viewModel.applyStartupEnginePreferenceIfNeeded()
        XCTAssertNotNil(studio.viewModel.startFailureAlert)
        XCTAssertFalse(studio.viewModel.isRecovering || studio.viewModel.isBusy || studio.viewModel.isRunning)
        studio.viewModel.prepareForNormalExit()
    }

    func testEngineStaysOffAfterRepeatedCrashes() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        studio.viewModel.launch = .tooManyCrashes
        await studio.viewModel.loadAsync()
        XCTAssertTrue(studio.viewModel.resumeAfterCrash())
        XCTAssertEqual(studio.viewModel.tracks[0].name, "Edited")
        XCTAssertNotNil(studio.viewModel.startFailureAlert)
        XCTAssertFalse(studio.viewModel.isRecovering)
        XCTAssertFalse(studio.viewModel.isRunning)
    }

    func testUnsavedChangesAreOfferedAfterAForceQuit() async throws {
        try await crash()
        // Nobody answers the question during this launch.
        let ignored = SimulatedStudio(recoveryStore: store)
        ignored.viewModel.checkLastExit()
        await ignored.viewModel.loadAsync()
        XCTAssertFalse(ignored.viewModel.resumeAfterCrash())
        XCTAssertNotNil(ignored.viewModel.recoveredSession)
        ignored.viewModel.prepareForNormalExit()

        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        await studio.viewModel.loadAsync()
        XCTAssertFalse(studio.viewModel.resumeAfterCrash())
        XCTAssertNotEqual(studio.viewModel.tracks[0].name, "Edited")
        await studio.viewModel.restoreRecoveredSession()
        XCTAssertEqual(studio.viewModel.tracks[0].name, "Edited")
        XCTAssertNil(studio.viewModel.recoveredSession)
        XCTAssertFalse(studio.viewModel.isRunning)
        studio.viewModel.prepareForNormalExit()
        XCTAssertNil(store.takeUncleanExit())
    }

    /// The only copy of unsaved work must survive until the next one is written.
    func testRestoredChangesStayOnDiskWhenTheyCannotBeSaved() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        await studio.viewModel.loadAsync()
        XCTAssertFalse(studio.viewModel.resumeAfterCrash())
        // A folder in place of the file makes every write fail, like a full disk.
        let file = directory.appendingPathComponent("current.json")
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        await studio.viewModel.restoreRecoveredSession()
        XCTAssertEqual(studio.viewModel.tracks[0].name, "Edited")
        studio.viewModel.recoverySnapshotTask?.cancel()
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(store.takeUncleanExit()?.session.tracks.first?.name, "Edited")
    }

    func testRestoredShowIsNotReplacedByTheStartupShow() async throws {
        try await crash()
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        await studio.viewModel.loadAsync()
        XCTAssertFalse(studio.viewModel.resumeAfterCrash())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sahsession")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(studio.viewModel.makeSessionFile()).write(to: file)
        let load = Task { try await studio.viewModel.loadSessionAsync(from: file) }
        // The load begins, and can only finish once this test waits again.
        let before = studio.viewModel.sessionLoadAttemptToken
        while studio.viewModel.sessionLoadAttemptToken == before { await Task.yield() }
        await studio.viewModel.restoreRecoveredSession()
        _ = await load.result
        XCTAssertEqual(studio.viewModel.tracks[0].name, "Edited")
        studio.viewModel.prepareForNormalExit()
    }

    /// Plugins may crash while the engine stops. Only the operator's own Stop is final.
    func testCrashWhileStoppingKnowsWhoStopped() async throws {
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        let plugin = TestPluginScript()
        try await studio.start(with: plugin)
        try await wait("the snapshot is written") { snapshotOnDisk()?.wasRunning == true }
        let wasRunning = Locked<[Bool]>([])
        let wasRunningAtRead = Locked<[Bool]>([])
        let file = directory.appendingPathComponent("current.json")
        studio.hardware.onStop = {
            guard let data = try? Data(contentsOf: file),
                  let snapshot = try? JSONDecoder().decode(SessionRecoverySnapshot.self, from: data) else { return }
            wasRunning.withLock { $0.append(snapshot.wasRunning) }
        }
        studio.hardware.changeConfiguration()
        try await studio.wait("recovery begins") { studio.viewModel.isRecovering }
        try await studio.wait("the engine is back") { studio.viewModel.isRunning && !studio.viewModel.isRecovering }
        XCTAssertEqual(wasRunning.withLock { $0 }, [true])
        plugin.onStateRead = {
            guard let data = try? Data(contentsOf: file),
                  let snapshot = try? JSONDecoder().decode(SessionRecoverySnapshot.self, from: data) else { return }
            wasRunningAtRead.withLock { $0.append(snapshot.wasRunning) }
        }
        try await studio.stop()
        XCTAssertEqual(wasRunning.withLock { $0 }, [true, false])
        XCTAssertEqual(Set(wasRunningAtRead.withLock { $0 }), [false], "Reading a plugin may crash as well.")
        studio.viewModel.prepareForNormalExit()
    }

    func testNormalExitLeavesNothingBehind() async throws {
        let studio = SimulatedStudio(recoveryStore: store)
        studio.viewModel.checkLastExit()
        await studio.viewModel.loadAsync()
        studio.viewModel.tracks[0].name = "Edited"
        try await wait("the snapshot is written") { snapshotOnDisk() != nil }
        studio.viewModel.tracks[0].name = "Edited again"
        studio.viewModel.prepareForNormalExit()
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertNil(store.takeUncleanExit())
    }

    func testDamagedSnapshotIsIgnored() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: directory.appendingPathComponent("current.json"))
        XCTAssertNil(store.takeUncleanExit())
    }

    // MARK: Relaunch

    private func launch(_ relauncher: CrashRelauncher, at seconds: TimeInterval) -> CrashRelauncher.Launch {
        relauncher.noteLaunch(arguments: ["app", CrashRelauncher.argument], now: Date(timeIntervalSinceReferenceDate: seconds))
    }

    func testThreeCrashesInTenMinutesEndTheLoop() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SimpleAUHostTests.\(UUID().uuidString)"))
        let relauncher = CrashRelauncher(command: [], defaults: defaults)
        XCTAssertEqual(relauncher.noteLaunch(arguments: ["app"]), .normal)
        XCTAssertEqual(launch(relauncher, at: 0), .resume)
        XCTAssertEqual(launch(relauncher, at: 60), .resume)
        XCTAssertEqual(launch(relauncher, at: 120), .tooManyCrashes)
        XCTAssertEqual(launch(relauncher, at: 5_000), .resume)
    }

    func testWatcherOnlyActsOnAMarkedExit() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func makeRelauncher(_ name: String) -> (CrashRelauncher, String) {
            let path = directory.appendingPathComponent(name).path
            return (CrashRelauncher(command: ["/usr/bin/touch", path], pause: 0), path)
        }
        let (crashed, crashedPath) = makeRelauncher("it's a crash")
        crashed.arm(handlesSignals: false)
        XCTAssertTrue(crashed.isArmed)
        crashed.markForRelaunch()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: crashedPath), "It waits for the process to end.")
        crashed.disarm()
        try await wait("the app was opened") { FileManager.default.fileExists(atPath: crashedPath) }

        let (quit, quitPath) = makeRelauncher("quit")
        quit.arm(handlesSignals: false)
        quit.disarm()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: quitPath))
    }
}
