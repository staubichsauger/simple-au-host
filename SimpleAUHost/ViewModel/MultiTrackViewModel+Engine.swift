import AVFoundation
import Foundation

enum MicrophoneAccess {
    @Sendable static func request() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}

/// Starting, stopping and watching the engine.
extension MultiTrackViewModel {
    private static let usesParallelRealtimeKey = "engine.usesParallelRealtime"

    func loadEnginePreferences() {
        guard let isEnabled = companionUserDefaults.object(forKey: Self.usesParallelRealtimeKey) as? Bool else { return }
        usesParallelRealtime = isEnabled
        controller.setUsesParallelRealtime(isEnabled)
    }

    /// Applies from the next start.
    func setUsesParallelRealtime(_ isEnabled: Bool) {
        usesParallelRealtime = isEnabled
        companionUserDefaults.set(isEnabled, forKey: Self.usesParallelRealtimeKey)
        controller.setUsesParallelRealtime(isEnabled)
    }

    func toggleStartStop() {
        if isRunning || isRecovering {
            stopEngine()
        } else {
            startEngine()
        }
    }

    /// Starts for somebody who is looking, so problems become an alert.
    func startEngine() {
        guard !isRunning, !isRecovering else { return }
        guard canStart else {
            if presentSessionDeviceResolutionAlertIfNeeded() {
                return
            }
            presentStartFailureAlert(messages: startValidationFailureMessages())
            return
        }

        isBusy = true
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.launchEngine()
            } catch {
                self.presentStartFailureAlert(messages: [error.localizedDescription])
            }
        }
    }

    /// Starts the engine with the current settings. If that fails, everything is stopped again.
    func launchEngine() async throws {
        sessionLoadAttemptToken &+= 1
        isBusy = true
        let request = EngineStart()
        engineStart = request
        defer {
            isBusy = false
            engineStart = nil
        }

        statusMessage = "Requesting microphone access..."
        guard await requestMicrophoneAccess() else { throw AudioHostError("Microphone access was not granted.") }
        guard !request.isCancelled else { throw CancellationError() }

        let configuration = try makeConfiguration()
        let initialTuneBypassed = !tuneState.isEnabled
        let initialTuneKey = tuneState.appliedKey.normalized
        statusMessage = "Starting audio engine..."
        let controller = controller
        do {
            try await Task.detached(priority: .userInitiated) {
                try controller.start(
                    configuration: configuration,
                    initialTuneBypassed: initialTuneBypassed,
                    initialTuneKey: initialTuneKey,
                    request: request
                )
            }.value
            guard !request.isCancelled else { throw CancellationError() }
            let currentTuneBypassed = !tuneState.isEnabled
            if currentTuneBypassed != initialTuneBypassed {
                _ = try controller.setTuneBypassed(currentTuneBypassed)
            }
            let currentTuneKey = tuneState.appliedKey.normalized
            if currentTuneKey != initialTuneKey {
                _ = try controller.applyTuneKeySelection(currentTuneKey)
            }
        } catch {
            stopTrackMeterPolling(resetMeters: true)
            audioDropoutMonitorTask?.cancel()
            audioDropoutMonitorTask = nil
            refreshPublishedTelemetry()
            clearEmbeddedPluginEditor()
            await Task.detached(priority: .userInitiated) { controller.stop() }.value
            isRunning = false
            trackPluginLatencyFrames = [:]
            throw error
        }

        syncTrackSignalControlsToRunningEngine()
        syncTuneStrengthSelectionsFromRunningEngine()
        isRunning = true
        engineStartedAt = .now
        // After repeated crashes this waits for the operator, who just started the engine.
        if relaunchesAfterCrash, hasCheckedLastExit { crashRelauncher?.arm() }
        // Capture baseline state for untouched inserts without marking dirty so
        // subsequent live knob edits can be accurately detected on Stop or Quit.
        captureLivePluginStates(marksSessionDirty: false)
        refreshPublishedTelemetry()
        startTrackMeterPolling()
        startEngineMonitoring()
        statusMessage = "Running."
    }

    /// Stops on the operator's behalf, which also ends any attempt to bring the audio back.
    func stopEngine() {
        let wasRecovering = isRecovering
        cancelRecovery()
        cancelRecordingResume()
        guard isRunning else {
            if wasRecovering {
                saveStoppedSnapshot()
                statusMessage = "Stopped."
            }
            return
        }
        beginStoppingEngine(finalStatusMessage: "Stopped.")
    }

    func beginStoppingEngine(
        finalStatusMessage: String,
        interimStatusMessage: String = "Stopping...",
        then completion: (@MainActor () -> Void)? = nil
    ) {
        guard !isStoppingEngine else { return }
        isStoppingEngine = true
        saveStoppedSnapshot()
        stopRecording()
        clearEmbeddedPluginEditor()
        controller.closePluginEditorWindows()
        stopTrackMeterPolling(resetMeters: true)
        audioDropoutMonitorTask?.cancel()
        audioDropoutMonitorTask = nil
        refreshPublishedTelemetry()
        captureLivePluginStates()
        isRunning = false
        isBusy = true
        trackPluginLatencyFrames = [:]
        statusMessage = interimStatusMessage

        let controller = self.controller
        // Once more with what the plugins just returned.
        let recoveryStore = hasCheckedLastExit ? recoveryStore : nil
        let snapshot = recoveryStore.map { _ in makeRecoverySnapshot() }
        Task { [weak self, controller] in
            await Task.detached(priority: .userInitiated) {
                if let snapshot { recoveryStore?.saveNow(snapshot) }
                controller.beginStop()
                controller.joinStopped()
            }.value

            guard let self else { return }
            self.refreshPublishedTelemetry()
            self.isStoppingEngine = false
            self.isBusy = false
            self.statusMessage = controller.fault?.message ?? finalStatusMessage
            completion?()
        }
    }

    /// Plugins sometimes crash while they are read or removed. The app must then not start the engine
    /// again if the operator stopped it.
    private func saveStoppedSnapshot() {
        guard let recoveryStore, hasCheckedLastExit else { return }
        var snapshot = makeRecoverySnapshot()
        snapshot.wasRunning = isRecovering
        snapshot.wasRecording = isRecovering && snapshot.wasRecording
        recoveryStore.saveNow(snapshot)
    }

    private func startEngineMonitoring() {
        audioDropoutMonitorTask?.cancel()
        let controller = self.controller
        let telemetryFlag = self.telemetryPublishingEnabledFlag
        audioDropoutMonitorTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let fault = controller.fault
                if fault != nil || telemetryFlag.load() != 0 {
                    let dropoutCount = controller.audioDropoutCount()
                    let droppedFrameCount = controller.droppedFrameCount()
                    let telemetry = controller.telemetrySnapshot()
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, fault != nil || self.telemetryPublishingEnabled else { return }
                        self.applyTelemetrySnapshot(
                            dropoutCount: dropoutCount,
                            droppedFrameCount: droppedFrameCount,
                            telemetry: telemetry
                        )
                        if let fault { self.engineDidFail(fault) }
                    }
                }
                if fault != nil { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
