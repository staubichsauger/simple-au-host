import Foundation

/// Keeps a snapshot of the open show and continues with it after a crash.
extension MultiTrackViewModel {
    private static let relaunchesAfterCrashKey = "startup.relaunchesAfterCrash"

    func loadRecoveryPreferences() {
        relaunchesAfterCrash = companionUserDefaults.object(forKey: Self.relaunchesAfterCrashKey) as? Bool ?? true
    }

    func setRelaunchesAfterCrash(_ isEnabled: Bool) {
        relaunchesAfterCrash = isEnabled
        companionUserDefaults.set(isEnabled, forKey: Self.relaunchesAfterCrashKey)
        if isEnabled { crashRelauncher?.arm() } else { crashRelauncher?.disarm() }
    }

    // MARK: Snapshot

    /// Writes at most once a second, no matter how much changes.
    func scheduleRecoverySnapshot() {
        guard let recoveryStore, hasCheckedLastExit, recoverySnapshotTask == nil else { return }
        recoverySnapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            self.recoverySnapshotTask = nil
            recoveryStore.save(self.makeRecoverySnapshot())
        }
    }

    func makeRecoverySnapshot() -> SessionRecoverySnapshot {
        SessionRecoverySnapshot(
            savedAt: Date(),
            session: makeSessionFile(includesLivePluginStates: false),
            name: currentSessionName,
            sourcePath: currentSessionURL?.path,
            isTemplate: isCurrentSessionStartupTemplate,
            hasUnsavedChanges: hasUnsavedChanges,
            wasRunning: isRunning || isRecovering,
            wasRecording: isRecordingForOperator
        )
    }

    // MARK: Launch

    /// Call before anything else, so a crash while the plugins load is covered as well.
    func checkLastExit() {
        guard !hasCheckedLastExit else { return }
        hasCheckedLastExit = true
        lastExit = recoveryStore?.takeUncleanExit()
        launch = crashRelauncher?.noteLaunch() ?? .normal
        // After too many crashes only the operator may try again.
        if relaunchesAfterCrash, launch != .tooManyCrashes { crashRelauncher?.arm() }
    }

    /// Returns true if the show from before the crash is open again, which replaces the normal start.
    func resumeAfterCrash() -> Bool {
        defer { lastExit = nil }
        if launch == .normal {
            if let lastExit, lastExit.hasUnsavedChanges { recoveredSession = lastExit }
            return false
        }
        if let lastExit { apply(lastExit, resumes: launch == .resume && lastExit.wasRunning) }
        if launch == .tooManyCrashes {
            // Also if the app crashed before it could write down what was open.
            hasAppliedStartupEnginePreference = true
            controller.eventLog.record(.error, "The app crashed several times in a row. The engine stays off.")
            presentStartFailureAlert(messages: [
                "SimpleAUHost crashed \(RelaunchHistory.limit) times within 10 minutes, most likely because of a plugin. "
                + "The engine stayed off so you can check your plugins before starting it again."
            ])
            return lastExit != nil
        }
        guard let lastExit else { return false }
        controller.eventLog.record(.error, "The app crashed and was relaunched.")
        statusMessage = "Reopened \(currentSessionName) after a crash."
        if lastExit.wasRunning { startEngineUnattended(resumesRecording: lastExit.wasRecording) }
        return true
    }

    /// The operator wants the unsaved changes back. The engine pauses for it if it already runs.
    func restoreRecoveredSession() async {
        guard let snapshot = recoveredSession else { return }
        let wasRunning = isRunning || isRecovering
        stopEngine()
        while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
        // The startup show may still be loading, and would replace this one.
        sessionLoadAttemptToken &+= 1
        apply(snapshot, resumes: wasRunning)
        recoveredSession = nil
        if wasRunning { startEngineUnattended(resumesRecording: false) }
    }

    func discardRecoveredSession() {
        recoveredSession = nil
        recoveryStore?.resolve()
    }

    /// `resumes`: the engine starts next. A crash before it runs must not forget that.
    private func apply(_ snapshot: SessionRecoverySnapshot, resumes: Bool) {
        applySession(snapshot.session, sourceURL: snapshot.sourcePath.map { URL(fileURLWithPath: $0) }, keepsBufferSize: true)
        currentSessionName = snapshot.name
        isCurrentSessionStartupTemplate = snapshot.isTemplate
        hasUnsavedChanges = snapshot.hasUnsavedChanges
        // Only forget the old copy once the new one is on disk.
        var current = makeRecoverySnapshot()
        current.wasRunning = resumes
        current.wasRecording = resumes && launch == .resume && snapshot.wasRecording
        if let recoveryStore, recoveryStore.saveNow(current) { recoveryStore.resolve() }
    }

    // MARK: Exit

    /// Stops the engine, which releases the plugins, and completes a running take. Returns false if
    /// there is nothing to wait for.
    func finishAudioBeforeExit(_ completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard isRunning || recordingPhase != .idle else { return false }
        if recordingPhase != .idle { stopRecordingByOperator() }
        if isRunning { beginStoppingEngine(finalStatusMessage: "Stopped.") }
        Task {
            // A plugin that hangs must not keep the app open.
            let limit = ContinuousClock.now + .seconds(5)
            while isStoppingEngine, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(20)) }
            controller.recorder.finishBeforeExit(completion)
        }
        return true
    }

    func prepareForNormalExit() {
        crashRelauncher?.disarm()
        recoverySnapshotTask?.cancel()
        recoveryStore?.finish()
        // Nothing runs after this, so what is still on its way has to be written now.
        controller.eventLog.flush()
        UserDefaults.standard.synchronize()
    }

    /// For when a plugin blocks the audio thread: a new process is the only way back to audio.
    func relaunch(after fault: EngineFault) -> Bool {
        guard relaunchesAfterCrash, let crashRelauncher, crashRelauncher.isArmed, let recoveryStore else { return false }
        statusMessage = "A plugin stopped responding. Relaunching…"
        controller.eventLog.record(.error, "Relaunching the app to bring the audio back.")
        recoveryStore.saveNow(makeRecoverySnapshot())
        // Give a recording the time to finish its files, but not for long.
        controller.recorder.finishBeforeExit { crashRelauncher.relaunchNow() }
        Task {
            try? await Task.sleep(for: .seconds(3))
            crashRelauncher.relaunchNow()
        }
        return true
    }
}
