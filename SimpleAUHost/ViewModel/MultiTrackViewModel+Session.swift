import Foundation

extension MultiTrackViewModel {
    func applyStartupSessionPreferenceIfNeededAsync() async {
        guard !hasAppliedStartupSessionPreference else { return }
        hasAppliedStartupSessionPreference = true

        guard loadsSavedSessionOnStartup else { return }
        let startupURL: URL?
        switch startupSavedSessionSelection {
        case .lastSaved:
            startupURL = lastSavedSessionURL
        case .specific:
            startupURL = startupSpecificSessionURL
        }

        guard let startupURL else {
            statusMessage = "Choose a startup show before enabling automatic show loading."
            return
        }

        guard FileManager.default.fileExists(atPath: startupURL.path) else {
            statusMessage = "Startup show \(sessionDisplayName(for: startupURL)) is unavailable."
            return
        }

        do {
            // Nobody may be there to notice another buffer size, and it would change every delay.
            try await loadSessionAsync(from: startupURL, keepsBufferSize: startsEngineOnLaunch)
            if startupSavedSessionSelection == .specific && opensStartupSpecificSessionAsTemplate {
                openCurrentSessionAsTemplate()
            }
        } catch is CancellationError {
            return
        } catch {
            statusMessage = "Failed to load startup show \(sessionDisplayName(for: startupURL)): \(error.localizedDescription)"
        }
    }

    func retrySessionDeviceResolution() {
        sessionDeviceResolutionAlert = nil
        Task { [weak self] in
            await self?.refreshDevices()
            self?.startEngine()
        }
    }

    func createNewSession() {
        guard !isSetupLocked else { return }
        cancelChurchToolsRefresh()
        churchToolsLastSyncedAt = nil
        sessionLoadAttemptToken &+= 1
        sessionLoadGeneration &+= 1
        cancelRecovery()
        cancelRecordingResume()
        isApplyingSessionState = true
        preferredDevice = nil
        selectedAudioDeviceID = inputDevices.first?.id
        selectedBufferSize = DefaultBufferSizes.preferredHardwareBufferSize(from: availableBufferSizes) ?? DefaultBufferSizes.hardwareFrames
        customBufferSizeText = String(selectedBufferSize)
        latencyBufferSettings = MultiTrackLatencyBufferSettings(hardwareBufferSize: selectedBufferSize)
        bufferedInternalBufferText = String(latencyBufferSettings.bufferedFrames)
        broadcastInternalBufferText = String(latencyBufferSettings.broadcastFrames)
        broadcastPrerollMultiplier = latencyBufferSettings.broadcastPrerollMultiplier
        tracks = []
        addTrack(layout: .mono)
        meterStore.reset()
        tuneState = MultiTrackTuneState()
        currentSessionURL = nil
        isCurrentSessionStartupTemplate = false
        sessionDeviceResolutionAlert = nil
        startFailureAlert = nil
        currentSessionName = "Untitled Show"
        sessionWarnings = []
        statusMessage = "Ready."
        isApplyingSessionState = false
        sessionEditRevision &+= 1
        hasUnsavedChanges = false
        scheduleRecoverySnapshot()
    }

    func sessionDocumentForExport() -> MultiTrackSessionDocument {
        MultiTrackSessionDocument(session: makeSessionFile())
    }

    func suggestedSessionFilename() -> String {
        if isCurrentSessionStartupTemplate {
            return sanitizedSessionFilename(from: "\(currentSessionName)-\(Self.templateDateFormatter.string(from: Date()))")
        }
        return sanitizedSessionFilename(from: currentSessionName)
    }

    /// Synchronous save, kept deliberately: the window/app close flow
    /// (`AppCloseCoordinator`) must know whether the save succeeded before the
    /// close proceeds. All other save paths should use `saveSessionAsync`.
    func saveSession() throws {
        guard let currentSessionURL else {
            throw AudioHostError("Choose Save As to create a session file first.")
        }
        try saveSession(to: currentSessionURL)
    }

    /// Synchronous save for the close flow and Save As panel; see `saveSession()`.
    func saveSession(to url: URL) throws {
        let sessionFile = makeSessionFile()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sessionFile)
        try data.write(to: url, options: .atomic)
        applySavedPluginStates(from: sessionFile.tracks)
        currentSessionURL = url
        isCurrentSessionStartupTemplate = false
        sessionDeviceResolutionAlert = nil
        currentSessionName = sessionDisplayName(for: url)
        recordLastSavedSessionURL(url)
        hasUnsavedChanges = false
        scheduleRecoverySnapshot()
        try? refreshManagedSessions()
        statusMessage = "Saved \(currentSessionName)."
    }

    func saveSessionAsync() async throws {
        guard let currentSessionURL else {
            throw AudioHostError("Choose Save As to create a session file first.")
        }
        try await saveSessionAsync(to: currentSessionURL)
    }

    func saveSessionAsync(to url: URL) async throws {
        let sessionFile = makeSessionFile()
        let savedEditRevision = sessionEditRevision
        let savedLoadGeneration = sessionLoadGeneration
        try await Task.detached(priority: .userInitiated) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(sessionFile)
            try data.write(to: url, options: .atomic)
        }.value

        // If another show was loaded while the write was in flight, do not
        // overwrite the newly loaded show's URL or dirty state.
        guard sessionLoadGeneration == savedLoadGeneration else {
            return
        }

        // Apply the exact plugin states that were persisted to disk so any
        // live knob edits made during the async write remain detectable.
        applySavedPluginStates(from: sessionFile.tracks)
        currentSessionURL = url
        isCurrentSessionStartupTemplate = false
        sessionDeviceResolutionAlert = nil
        currentSessionName = sessionDisplayName(for: url)
        recordLastSavedSessionURL(url)
        if sessionEditRevision == savedEditRevision {
            hasUnsavedChanges = false
        }
        scheduleRecoverySnapshot()
        if let refreshed = try? await Task.detached(priority: .userInitiated, operation: {
            try SAHManagedSessionStore.managedSessions()
        }).value {
            managedSessions = refreshed
        }
        statusMessage = "Saved \(currentSessionName)."
    }

    func rememberExportedSessionURL(_ url: URL) {
        currentSessionURL = url
        isCurrentSessionStartupTemplate = false
        currentSessionName = sessionDisplayName(for: url)
        recordLastSavedSessionURL(url)
        statusMessage = "Saved \(currentSessionName)."
    }

    func loadSessionAsync(from url: URL, keepsBufferSize: Bool = false) async throws {
        sessionLoadAttemptToken &+= 1
        let attemptToken = sessionLoadAttemptToken
        let decodedResult: Result<(MultiTrackSessionFile, [ManagedSessionFile]), Error> = await Task.detached(priority: .userInitiated) {
            do {
                let data = try Data(contentsOf: url)
                let decodedSession: MultiTrackSessionFile
                do {
                    decodedSession = try JSONDecoder().decode(MultiTrackSessionFile.self, from: data)
                } catch {
                    throw AudioHostError("Failed to read the multi-track session file: \(error.localizedDescription)")
                }
                try decodedSession.validateFormatVersion()
                let managed = (try? SAHManagedSessionStore.managedSessions()) ?? []
                return .success((decodedSession, managed))
            } catch {
                return .failure(error)
            }
        }.value

        guard attemptToken == sessionLoadAttemptToken, !isRunning, !isBusy else {
            throw CancellationError()
        }

        let (session, sessions) = try decodedResult.get()
        cancelChurchToolsRefresh()
        churchToolsLastSyncedAt = session.tuneState?.churchToolsEvent?.lastSyncedAt
        sessionLoadGeneration &+= 1
        sessionDeviceResolutionAlert = nil
        applySession(session, sourceURL: url, keepsBufferSize: keepsBufferSize)
        recordLastSavedSessionURL(url)
        managedSessions = sessions
    }

    func refreshManagedSessions() throws {
        managedSessions = try SAHManagedSessionStore.managedSessions()
    }

    func setLoadsSavedSessionOnStartup(_ isEnabled: Bool) {
        loadsSavedSessionOnStartup = isEnabled
        persistStartupPreferences()
    }

    func setLaunchesIntoPerformViewOnStartup(_ isEnabled: Bool) {
        launchesIntoPerformViewOnStartup = isEnabled
        persistStartupPreferences()
    }

    func setStartsEngineOnLaunch(_ isEnabled: Bool) {
        startsEngineOnLaunch = isEnabled
        persistStartupPreferences()
    }

    func setStartupSavedSessionSelection(_ selection: StartupSavedSessionSelection) {
        startupSavedSessionSelection = selection
        persistStartupPreferences()
    }

    func setStartupSpecificSessionURL(_ url: URL?) {
        startupSpecificSessionURL = url
        if url != nil {
            startupSavedSessionSelection = .specific
        }
        persistStartupPreferences()
    }

    func setOpensStartupSpecificSessionAsTemplate(_ isEnabled: Bool) {
        opensStartupSpecificSessionAsTemplate = isEnabled
        persistStartupPreferences()
    }

    func managedSessionsDirectoryURL() throws -> URL {
        try SAHManagedSessionStore.sessionsDirectoryURL()
    }

    /// `keepsBufferSize`: even if the interface does not offer it right now. The show then waits for it.
    func applySession(_ session: MultiTrackSessionFile, sourceURL: URL?, keepsBufferSize: Bool = false) {
        cancelRecovery()
        cancelRecordingResume()
        isApplyingSessionState = true
        preferredDevice = (session.inputDeviceUID ?? session.outputDeviceUID).map { PreferredAudioDevice(uid: $0, name: nil) }
        selectedInputDeviceID = resolvedSessionDeviceID(
            preferredUID: session.inputDeviceUID,
            availableDevices: inputDevices
        )
        if selectedInputDeviceID == nil {
            selectedInputDeviceID = resolvedSessionDeviceID(
                preferredUID: session.outputDeviceUID,
                availableDevices: inputDevices
            )
        }
        selectedOutputDeviceID = selectedInputDeviceID
        let normalizedBufferSize = session.bufferSize > 0
            ? session.bufferSize
            : (DefaultBufferSizes.preferredHardwareBufferSize(from: availableBufferSizes) ?? 64)
        selectedBufferSize = normalizedBufferSize
        customBufferSizeText = String(normalizedBufferSize)
        latencyBufferSettings = session.latencyBufferSettings
        sanitizeLatencyBufferSettings()
        tracks = session.tracks.isEmpty
            ? [MultiTrackTrackConfiguration(name: "Track 1", layout: .mono)]
            : deduplicatedTrackIDs(session.tracks)
        meterStore.reset()

        currentSessionURL = sourceURL
        currentSessionName = sourceURL.map(sessionDisplayName(for:)) ?? session.name
        tuneState = session.tuneState ?? MultiTrackTuneState()
        tuneState.normalize()

        sanitizeTracks(clampTrackRouting: false, keepsBufferSize: keepsBufferSize)
        updateSessionWarnings()

        isApplyingSessionState = false
        sessionEditRevision &+= 1
        hasUnsavedChanges = false
        scheduleRecoverySnapshot()
        statusMessage = "Loaded \(currentSessionName)."
    }

    func sanitizeTracks(clampTrackRouting: Bool = true, keepsBufferSize: Bool = false) {
        if clampTrackRouting {
            for index in tracks.indices {
                tracks[index] = sanitizedTrack(tracks[index])
            }
        }
        if tracks.isEmpty {
            tracks = [MultiTrackTrackConfiguration(name: "Track 1", layout: .mono)]
        }
        // Only somebody at the computer may change a show. Otherwise it waits for its interface.
        if !keepsBufferSize, !isRunning, !isRecovering, !isSelectedBufferSizeValid,
           let preferredBufferSize = DefaultBufferSizes.preferredHardwareBufferSize(from: availableBufferSizes) {
            selectedBufferSize = preferredBufferSize
        }
        customBufferSizeText = String(selectedBufferSize)
        updateSessionWarnings()
    }

    func resolvedSessionDeviceID(
        preferredUID: String?,
        availableDevices: [AudioDeviceInfo]
    ) -> AudioDeviceID? {
        if let preferredUID,
           let matchedDeviceID = availableDevices.first(where: { $0.uid == preferredUID })?.id {
            return matchedDeviceID
        }

        return nil
    }

    func deduplicatedTrackIDs(
        _ tracks: [MultiTrackTrackConfiguration]
    ) -> [MultiTrackTrackConfiguration] {
        var seenTrackIDs = Set<UUID>()
        var seenInsertIDs = Set<UUID>()

        return tracks.map { track in
            let trackID = seenTrackIDs.insert(track.id).inserted ? track.id : UUID()
            let plugins = track.plugins.map { insert -> MultiTrackTrackConfiguration.PluginInsert in
                let insertID = seenInsertIDs.insert(insert.id).inserted ? insert.id : UUID()
                if insertID == insert.id {
                    return insert
                }
                return MultiTrackTrackConfiguration.PluginInsert(
                    id: insertID,
                    pluginID: insert.pluginID,
                    pluginStateData: insert.pluginStateData
                )
            }
            if trackID == track.id && plugins == track.plugins {
                return track
            }
            return MultiTrackTrackConfiguration(
                id: trackID,
                name: track.name,
                layout: track.layout,
                inputStartChannel: track.inputStartChannel,
                outputStartChannel: track.outputStartChannel,
                isOutputAssigned: track.isOutputAssigned,
                latencyClass: track.latencyClass,
                tuneStrength: track.tuneStrength,
                inputTrimDB: track.inputTrimDB,
                isMuted: track.isMuted,
                plugins: plugins,
                isEnabled: track.isEnabled,
                recordingSource: track.recordingSource,
                isRecordArmed: track.isRecordArmed,
                recordingBitrate: track.recordingBitrate
            )
        }
    }

    func sanitizeLatencyBufferSettings() {
        latencyBufferSettings.bufferedFrames = normalizedInternalBufferSize(latencyBufferSettings.bufferedFrames)
        latencyBufferSettings.broadcastFrames = normalizedInternalBufferSize(latencyBufferSettings.broadcastFrames)
        latencyBufferSettings.broadcastPrerollMultiplier = normalizedBroadcastPrerollMultiplier(
            latencyBufferSettings.broadcastPrerollMultiplier
        )
        bufferedInternalBufferText = String(latencyBufferSettings.bufferedFrames)
        broadcastInternalBufferText = String(latencyBufferSettings.broadcastFrames)
        broadcastPrerollMultiplier = latencyBufferSettings.broadcastPrerollMultiplier
    }

    /// Reading live plugin states can make a plugin hold up its audio, so automatic snapshots leave it out.
    func makeSessionFile(includesLivePluginStates: Bool = true) -> MultiTrackSessionFile {
        // Snapshot live plugin states into a local copy without mutating `tracks`
        // so a failed write cannot mask unsaved live plugin edits.
        let snapshotTracks = includesLivePluginStates ? tracksWithLivePluginStates() : tracks
        return MultiTrackSessionFile(
            name: currentSessionURL.map(sessionDisplayName(for:)) ?? currentSessionName,
            inputDeviceUID: selectedInputDevice?.uid ?? preferredDevice?.uid,
            outputDeviceUID: selectedOutputDevice?.uid ?? preferredDevice?.uid,
            bufferSize: selectedBufferSize,
            latencyBufferSettings: latencyBufferSettings,
            tracks: snapshotTracks,
            tuneState: tuneState.normalized
        )
    }

    private func applySavedPluginStates(from savedTracks: [MultiTrackTrackConfiguration]) {
        let savedStatesByTrackID: [UUID: [UUID: Data]] = Dictionary(
            savedTracks.map { track in
                let insertStates = Dictionary(
                    track.plugins.compactMap { insert in
                        insert.pluginStateData.map { (insert.id, $0) }
                    },
                    uniquingKeysWith: { _, latest in latest }
                )
                return (track.id, insertStates)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        var updatedTracks = tracks
        var didChange = false
        for index in updatedTracks.indices {
            guard let insertStates = savedStatesByTrackID[updatedTracks[index].id] else { continue }
            for pluginIndex in updatedTracks[index].plugins.indices {
                let insertID = updatedTracks[index].plugins[pluginIndex].id
                if let savedState = insertStates[insertID],
                   updatedTracks[index].plugins[pluginIndex].pluginStateData != savedState {
                    updatedTracks[index].plugins[pluginIndex].pluginStateData = savedState
                    didChange = true
                }
            }
        }
        guard didChange else { return }
        let previousApplyingState = isApplyingSessionState
        isApplyingSessionState = true
        tracks = updatedTracks
        isApplyingSessionState = previousApplyingState
    }

    private func tracksWithLivePluginStates() -> [MultiTrackTrackConfiguration] {
        guard isRunning else { return tracks }
        let pluginStates = controller.pluginStateSnapshot()
        guard !pluginStates.isEmpty else { return tracks }
        var updatedTracks = tracks
        for index in updatedTracks.indices {
            let trackID = updatedTracks[index].id
            guard let pluginStateMap = pluginStates[trackID] else { continue }
            for pluginIndex in updatedTracks[index].plugins.indices {
                let pluginID = updatedTracks[index].plugins[pluginIndex].id
                if let pluginState = pluginStateMap[pluginID] {
                    updatedTracks[index].plugins[pluginIndex].pluginStateData = pluginState
                }
            }
        }
        return updatedTracks
    }

    func captureLivePluginStates(of trackID: UUID? = nil, marksSessionDirty: Bool = true) {
        guard isRunning else { return }
        let pluginStates = controller.pluginStateSnapshot(of: trackID)
        guard !pluginStates.isEmpty else { return }
        var updatedTracks = tracks
        var didChange = false
        var didModifyExistingState = false
        for index in updatedTracks.indices {
            let trackID = updatedTracks[index].id
            guard let pluginStateMap = pluginStates[trackID] else { continue }
            for pluginIndex in updatedTracks[index].plugins.indices {
                let pluginID = updatedTracks[index].plugins[pluginIndex].id
                if let pluginState = pluginStateMap[pluginID],
                   updatedTracks[index].plugins[pluginIndex].pluginStateData != pluginState {
                    if updatedTracks[index].plugins[pluginIndex].pluginStateData != nil {
                        didModifyExistingState = true
                    }
                    updatedTracks[index].plugins[pluginIndex].pluginStateData = pluginState
                    didChange = true
                }
            }
        }
        guard didChange else { return }
        // Other settings may need another look-ahead.
        refreshTrackPluginLatencyFrames()
        let previousApplyingState = isApplyingSessionState
        isApplyingSessionState = true
        tracks = updatedTracks
        isApplyingSessionState = previousApplyingState
        if marksSessionDirty && didModifyExistingState {
            sessionEditRevision &+= 1
            hasUnsavedChanges = true
        }
        scheduleRecoverySnapshot()
    }

    func updateSessionNameIfNeeded() {
        if let currentSessionURL {
            currentSessionName = sessionDisplayName(for: currentSessionURL)
        }
    }

    func openCurrentSessionAsTemplate() {
        currentSessionURL = nil
        isCurrentSessionStartupTemplate = true
        hasUnsavedChanges = false
        scheduleRecoverySnapshot()
        statusMessage = "Loaded \(currentSessionName) as a startup template."
    }

    func presentSessionDeviceResolutionAlertIfNeeded() -> Bool {
        guard preferredDevice != nil,
              selectedInputDevice == nil || selectedOutputDevice == nil else {
            return false
        }

        let message = "\(preferredDevice?.name ?? "The saved audio device") is not connected. Reconnect it and retry."
        sessionDeviceResolutionAlert = SessionDeviceResolutionAlert(message: message)
        statusMessage = message
        return true
    }

    func sessionDisplayName(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    private func sanitizedSessionFilename(from name: String) -> String {
        sanitizedFilename(from: name, pathExtension: "sahsession")
    }

    func sanitizedFilename(from name: String, pathExtension: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = trimmed.isEmpty ? "MultiTrack Session" : trimmed
        let invalidCharacters = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = String(baseName.unicodeScalars.map { invalidCharacters.contains($0) ? "-" : Character($0) })
        let dottedExtension = ".\(pathExtension)"
        return cleaned.hasSuffix(dottedExtension) ? cleaned : "\(cleaned)\(dottedExtension)"
    }

    func normalizedURL(_ url: URL, pathExtension: String) -> URL {
        if url.pathExtension.caseInsensitiveCompare(pathExtension) == .orderedSame {
            return url
        }
        return url.appendingPathExtension(pathExtension)
    }

    func loadPersistedStartupPreferences() {
        let preferences = startupPreferencesStore.load()
        launchesIntoPerformViewOnStartup = preferences.launchesIntoPerformViewOnStartup
        loadsSavedSessionOnStartup = preferences.loadsSavedSessionOnStartup
        startsEngineOnLaunch = preferences.startsEngineOnLaunch
        startupSavedSessionSelection = preferences.savedSessionSelection
        startupSpecificSessionURL = preferences.specificSessionURL
        opensStartupSpecificSessionAsTemplate = preferences.opensSpecificSessionAsTemplate
        lastSavedSessionURL = preferences.lastSavedSessionURL
    }

    func persistStartupPreferences() {
        startupPreferencesStore.persist(
            StartupPreferences(
                launchesIntoPerformViewOnStartup: launchesIntoPerformViewOnStartup,
                loadsSavedSessionOnStartup: loadsSavedSessionOnStartup,
                startsEngineOnLaunch: startsEngineOnLaunch,
                savedSessionSelection: startupSavedSessionSelection,
                specificSessionURL: startupSpecificSessionURL,
                opensSpecificSessionAsTemplate: opensStartupSpecificSessionAsTemplate,
                lastSavedSessionURL: lastSavedSessionURL
            )
        )
    }

    func recordLastSavedSessionURL(_ url: URL) {
        lastSavedSessionURL = url
        startupPreferencesStore.recordLastSavedSessionURL(url)
    }
}
