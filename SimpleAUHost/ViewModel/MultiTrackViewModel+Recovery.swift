import Foundation

/// An interface by its permanent name. Core Audio hands out a new device ID for every connection.
struct PreferredAudioDevice: Equatable {
    let uid: String
    /// Unknown while a show is open whose interface was not connected yet.
    let name: String?
}

/// What the app needs to know while it brings the audio back.
struct EngineRecovery: Equatable {
    let reason: String
    let startedAt = ContinuousClock.now
}

/// Brings the audio back without anybody at the computer. The app keeps trying until the engine
/// runs or somebody presses Stop. The settings of the show never change on the way.
extension MultiTrackViewModel {
    var isRecovering: Bool { recovery != nil }

    /// A take the operator started, running or waiting to continue. Auto record starts its own again.
    var isRecordingForOperator: Bool {
        switch recordingPhase {
        case .starting, .active: autoRecordScheduler.take == nil
        case .idle, .finishing: resumesRecording
        }
    }

    func engineDidFail(_ fault: EngineFault) {
        guard isRunning else { return }
        guard fault.canRestartEngine else {
            if relaunch(after: fault) { return }
            beginStoppingEngine(finalStatusMessage: fault.message, interimStatusMessage: fault.message)
            return
        }
        // An engine that failed right after a restart continues with longer pauses.
        if let engineStartedAt, engineStartedAt.duration(to: .now) > .seconds(60) { recoveryAttempt = 0 }
        let recovery = EngineRecovery(reason: fault.message)
        self.recovery = recovery
        resumesRecording = isRecordingForOperator
        recordingResumeTask?.cancel()
        beginStoppingEngine(finalStatusMessage: fault.message, interimStatusMessage: fault.message) { [weak self] in
            guard let self, self.recovery == recovery else { return }
            if !self.endRecoveryIfAudioThreadHangs() { self.startRecoveryTask(recovery) }
        }
    }

    /// For starts nobody is watching: after login, or after a crash. Waits for a missing interface.
    func startEngineUnattended(resumesRecording: Bool) {
        guard !isRunning, !isRecovering else { return }
        // Only time can solve a missing interface, or one that is not ready yet. Everything else needs somebody to change the show.
        let isWaitingForInterface = selectedInputDevice == nil || !isSelectedBufferSizeValid
        if !isWaitingForInterface || preferredDevice == nil, !canStart, !isBusy {
            startEngine()
            return
        }
        recoveryAttempt = 0
        let recovery = EngineRecovery(reason: "Started automatically on launch.")
        self.recovery = recovery
        self.resumesRecording = resumesRecording
        startRecoveryTask(recovery, startsNow: true)
    }

    func cancelRecovery() {
        // Loading the plugins may take long. Nothing may go on air after that.
        if isRecovering, let engineStart { controller.cancel(engineStart) }
        recoveryTask?.cancel()
        recoveryTask = nil
        recovery = nil
    }

    /// The old audio thread still hangs in a plugin. A second engine next to it would not help.
    private func endRecoveryIfAudioThreadHangs() -> Bool {
        guard let fault = controller.fault, !fault.canRestartEngine else { return false }
        if !relaunch(after: fault) {
            cancelRecovery()
            cancelRecordingResume()
            statusMessage = fault.message
        }
        return true
    }

    private func startRecoveryTask(_ recovery: EngineRecovery, startsNow: Bool = false) {
        guard self.recovery == recovery else { return }
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            await self?.recover(recovery, startsNow: startsNow)
        }
    }

    private func recover(_ recovery: EngineRecovery, startsNow: Bool) async {
        var lastProblem: String?
        var skipsWait = startsNow
        while true {
            if !skipsWait { await waitForNextAttempt() }
            skipsWait = false
            await refreshDevices()
            while isBusy, self.recovery == recovery { try? await Task.sleep(for: .milliseconds(20)) }
            guard self.recovery == recovery, !Task.isCancelled else { return }
            recoveryAttempt += 1

            let problem: String
            if selectedInputDevice == nil {
                problem = "Waiting for \(preferredDevice?.name ?? "the audio device")…"
            } else if let invalid = startValidationFailureMessages().first {
                problem = "Cannot restart yet: \(invalid)"
            } else {
                do {
                    try await launchEngine()
                    finish(recovery)
                    return
                } catch {
                    guard self.recovery == recovery else { return }
                    if endRecoveryIfAudioThreadHangs() { return }
                    problem = "Cannot restart yet: \(error.localizedDescription)"
                }
            }
            guard self.recovery == recovery else { return }
            statusMessage = problem
            if problem != lastProblem { controller.eventLog.record(.warning, problem) }
            lastProblem = problem
        }
    }

    private func finish(_ finished: EngineRecovery) {
        guard recovery == finished else {
            // Somebody pressed Stop while the engine was starting.
            beginStoppingEngine(finalStatusMessage: "Stopped.")
            return
        }
        recovery = nil
        recoveryTask = nil
        let seconds = finished.startedAt.duration(to: .now).seconds.formatted(.number.precision(.fractionLength(1)))
        controller.eventLog.record(.info, "Audio is running after \(seconds) s. \(finished.reason)")
        if resumesRecording { resumeRecording() }
    }

    func cancelRecordingResume() {
        guard resumesRecording else { return }
        resumesRecording = false
        scheduleRecoverySnapshot()
        recordingResumeTask?.cancel()
        recordingResumeTask = nil
    }

    /// Continues in a new take, once the files of the last one are closed.
    private func resumeRecording() {
        recordingResumeTask?.cancel()
        recordingResumeTask = Task { [weak self] in
            // A slow disk may take long. Stop ends the wait, and so does the next device problem.
            while self?.recordingPhase == .finishing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self, !Task.isCancelled else { return }
            self.recordingResumeTask = nil
            self.resumesRecording = false
            guard self.isRunning, self.recordingPhase == .idle else { return }
            do {
                try self.startRecording()
            } catch {
                self.recordingError = "Recording could not resume. \(error.localizedDescription)"
            }
        }
    }

    /// A missing interface cannot be waited out, so its return ends the pause.
    private func waitForNextAttempt() async {
        let revision = deviceListRevision
        let pause = recoveryDelays[min(recoveryAttempt, recoveryDelays.count - 1)]
        let end = ContinuousClock.now + pause
        while ContinuousClock.now < end, !Task.isCancelled {
            try? await Task.sleep(for: min(pause, .milliseconds(100)))
            if revision != deviceListRevision {
                // Drivers often need a moment after they show up.
                recoveryAttempt = 0
                try? await Task.sleep(for: recoveryDelays[0])
                return
            }
        }
    }

    // MARK: Devices

    /// Core Audio reports several changes for one cable.
    func deviceListDidChange() {
        deviceListRevision &+= 1
        deviceRefreshTask?.cancel()
        deviceRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.refreshDevices()
        }
    }

    /// Reads the connected interfaces again. Changes neither the show nor the status line.
    func refreshDevices() async {
        let availableDevices = availableDevices
        let devices = await Task.detached(priority: .userInitiated) { try? availableDevices() }.value
        guard let devices else { return }
        applyDevices(devices)
        updateSessionWarnings()
    }
}
