import Foundation

extension MultiTrackViewModel {
    var churchToolsSettings: ChurchToolsSettings {
        ChurchToolsSettings(
            baseURLString: churchToolsBaseURLString,
            calendarFilterText: churchToolsCalendarFilterText,
            excludeTermsText: churchToolsExcludeTermsText
        )
    }

    var isChurchToolsConfigured: Bool {
        !churchToolsBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !churchToolsAPIToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasUnsavedChurchToolsToken: Bool {
        churchToolsAPIToken.trimmingCharacters(in: .whitespacesAndNewlines) != churchToolsSavedToken
    }

    func loadPersistedChurchToolsSettings() {
        let settings = churchToolsPreferencesStore.loadSettings()
        churchToolsBaseURLString = settings.baseURLString
        churchToolsCalendarFilterText = settings.calendarFilterText
        churchToolsExcludeTermsText = settings.excludeTermsText

        do {
            let loadedToken = try churchToolsPreferencesStore.loadToken()
            churchToolsAPIToken = loadedToken
            churchToolsSavedToken = loadedToken.trimmingCharacters(in: .whitespacesAndNewlines)
            churchToolsTokenError = nil
        } catch {
            churchToolsAPIToken = ""
            churchToolsSavedToken = ""
            churchToolsTokenError = error.localizedDescription
        }
    }

    /// Persists non-secret ChurchTools preferences (`UserDefaults`) without touching Keychain.
    func persistChurchToolsSettings() {
        churchToolsPreferencesStore.persistSettings(churchToolsSettings)
    }

    func handleChurchToolsCredentialsEdited() {
        churchToolsConnectionTestTask?.cancel()
        churchToolsConnectionTestTask = nil
        isTestingChurchToolsConnection = false
        churchToolsConnectionStatus = nil
        churchToolsConnectionSucceeded = false
    }

    /// Commits the login token to macOS Keychain only when it changed from the last saved value.
    @discardableResult
    func saveChurchToolsTokenIfNeeded() -> Bool {
        let trimmed = churchToolsAPIToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != churchToolsSavedToken else {
            return churchToolsTokenError == nil
        }
        do {
            try churchToolsPreferencesStore.saveToken(trimmed)
            churchToolsSavedToken = trimmed
            churchToolsTokenError = nil
            // Leaving Setup also saves, so a new token needs an explicit confirmation.
            autoRecordSettings.confirmedServerURL = nil
            return true
        } catch {
            churchToolsTokenError = error.localizedDescription
            return false
        }
    }

    func makeChurchToolsClient() throws -> ChurchToolsClient {
        try ChurchToolsClient(
            baseURLString: churchToolsBaseURLString,
            apiToken: churchToolsAPIToken,
            session: churchToolsURLSession
        )
    }

    func testChurchToolsConnection() {
        guard !isTestingChurchToolsConnection else { return }
        persistChurchToolsSettings()
        saveChurchToolsTokenIfNeeded()
        confirmAutoRecordServer()

        let expectedURL = churchToolsBaseURLString
        let expectedToken = churchToolsAPIToken

        churchToolsConnectionTestTask?.cancel()
        isTestingChurchToolsConnection = true
        churchToolsConnectionStatus = "Connecting…"
        churchToolsConnectionSucceeded = false

        churchToolsConnectionTestTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.churchToolsBaseURLString == expectedURL && self.churchToolsAPIToken == expectedToken {
                    self.isTestingChurchToolsConnection = false
                }
            }
            do {
                let client = try self.makeChurchToolsClient()
                let user = try await client.fetchCurrentUser()
                guard !Task.isCancelled,
                      self.churchToolsBaseURLString == expectedURL,
                      self.churchToolsAPIToken == expectedToken else {
                    return
                }
                self.churchToolsConnectionSucceeded = true
                self.churchToolsConnectionStatus = "Connected as \(user.displayName)"
            } catch {
                guard !Task.isCancelled,
                      self.churchToolsBaseURLString == expectedURL,
                      self.churchToolsAPIToken == expectedToken else {
                    return
                }
                self.churchToolsConnectionSucceeded = false
                self.churchToolsConnectionStatus = error.localizedDescription
            }
        }
    }

    func fetchUpcomingChurchToolsEvents(
        daysBack: Int = 1,
        daysAhead: Int = 14
    ) async throws -> [ChurchToolsEventSummary] {
        persistChurchToolsSettings()
        saveChurchToolsTokenIfNeeded()
        confirmAutoRecordServer()
        let client = try makeChurchToolsClient()
        let now = Date()
        let calendar = Calendar.current
        let fromDate = calendar.date(byAdding: .day, value: -daysBack, to: now) ?? now
        let toDate = calendar.date(byAdding: .day, value: daysAhead, to: now) ?? now
        return try await client.fetchEvents(
            from: fromDate,
            to: toDate,
            calendarFilters: churchToolsSettings.calendarFilters
        )
    }

    func fetchChurchToolsAgendaPreview(
        for event: ChurchToolsEventSummary
    ) async throws -> (previews: [ChurchToolsParsedSongPreview], serverOrigin: String) {
        let client = try makeChurchToolsClient()
        let items = try await client.fetchAgendaSongs(
            eventId: event.id,
            excludeTerms: churchToolsSettings.excludeTerms
        )
        return (ChurchToolsClient.buildPreviews(from: items), client.serverOrigin)
    }

    func importChurchToolsSetlist(
        event: ChurchToolsEventSummary,
        songs: [ChurchToolsParsedSongPreview],
        sourceServerOrigin: String? = nil,
        expectedSessionGeneration: UInt64? = nil
    ) {
        if let expectedSessionGeneration, expectedSessionGeneration != sessionLoadGeneration {
            statusMessage = "Import skipped because a different show was loaded."
            return
        }

        let resolvedOrigin = sourceServerOrigin ?? (try? makeChurchToolsClient().serverOrigin)
        if let sourceServerOrigin,
           let currentOrigin = try? makeChurchToolsClient().serverOrigin,
           sourceServerOrigin != currentOrigin {
            statusMessage = "Import skipped because the ChurchTools server changed in Setup."
            return
        }

        cancelChurchToolsRefresh()
        let shouldActivateFirstSong = !isRunning
        let result = ChurchToolsSetlistMerger.replace(
            with: songs,
            selectFirstSong: shouldActivateFirstSong
        )

        let now = Date()
        var nextTuneState = tuneState
        nextTuneState.songs = result.songs
        nextTuneState.selectedSongID = result.selectedSongID
        nextTuneState.churchToolsEvent = ChurchToolsLinkedEvent(
            eventId: event.id,
            title: event.title,
            calendarTitle: event.calendarTitle,
            startDate: event.startDate,
            serverOrigin: resolvedOrigin,
            lastSyncedAt: now
        )
        tuneState = nextTuneState
        churchToolsLastSyncedAt = now

        // When stopped, arm Song 1's key (both staged and applied) so pressing Start uses it.
        // When running, leave selection nil and keep appliedKey/stagedKey untouched until the operator steps.
        if shouldActivateFirstSong, let firstSongID = result.songs.first?.id {
            selectTuneSong(firstSongID)
        }

        let songLabel = result.songs.count == 1 ? "1 song" : "\(result.songs.count) songs"
        statusMessage = "Imported \(songLabel) from ChurchTools (\(event.title))."
    }

    func refreshLinkedChurchToolsSetlist() {
        guard let linkedEvent = tuneState.churchToolsEvent else { return }
        guard !isRefreshingChurchToolsSetlist else { return }

        let expectedGeneration = sessionLoadGeneration
        let expectedEventID = linkedEvent.eventId
        let expectedServerOrigin = linkedEvent.serverOrigin

        churchToolsRefreshTask?.cancel()
        churchToolsRefreshGeneration &+= 1
        let refreshToken = churchToolsRefreshGeneration
        isRefreshingChurchToolsSetlist = true

        churchToolsRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.churchToolsRefreshGeneration == refreshToken {
                    self.isRefreshingChurchToolsSetlist = false
                }
            }
            do {
                let client = try self.makeChurchToolsClient()

                guard let expectedServerOrigin else {
                    self.statusMessage = "This show was linked without a server address. Re-import the event to confirm the ChurchTools server."
                    return
                }
                if expectedServerOrigin != client.serverOrigin {
                    throw ChurchToolsClientError.serverMismatch(
                        expected: expectedServerOrigin,
                        current: client.serverOrigin
                    )
                }

                let items = try await client.fetchAgendaSongs(
                    eventId: expectedEventID,
                    excludeTerms: self.churchToolsSettings.excludeTerms
                )

                // Re-verify session and link identity after the async network hop.
                guard !Task.isCancelled,
                      self.churchToolsRefreshGeneration == refreshToken,
                      self.sessionLoadGeneration == expectedGeneration,
                      self.tuneState.churchToolsEvent?.eventId == expectedEventID,
                      self.tuneState.churchToolsEvent?.serverOrigin == expectedServerOrigin else {
                    return
                }

                let previousSelectedKey = self.selectedTuneSong?.key.normalized
                let hadPendingLocalStaging = self.canApplyStagedTuneKey
                let previews = ChurchToolsClient.buildPreviews(from: items)
                let result = ChurchToolsSetlistMerger.refresh(
                    existingSongs: self.tuneState.songs,
                    selectedSongID: self.tuneState.selectedSongID,
                    incoming: previews,
                    preserveLocalKeyOverrides: true
                )

                var nextTuneState = self.tuneState
                nextTuneState.songs = result.songs
                nextTuneState.selectedSongID = result.selectedSongID

                let updatedSelectedSong = result.selectedSongID.flatMap { id in
                    result.songs.first(where: { $0.id == id })
                }
                let activeSongKeyChanged = updatedSelectedSong != nil &&
                    previousSelectedKey != nil &&
                    updatedSelectedSong?.key.normalized != previousSelectedKey

                if activeSongKeyChanged, let newKey = updatedSelectedSong?.key.normalized {
                    if !self.isRunning && !hadPendingLocalStaging {
                        nextTuneState.stagedKey = newKey
                        nextTuneState.appliedKey = newKey
                    } else if self.isRunning && !hadPendingLocalStaging {
                        nextTuneState.stagedKey = newKey
                    }
                }

                // Only write tuneState when something actually changed so an unchanged refresh
                // does not mark the show dirty.
                let didChangeSetlist = nextTuneState != self.tuneState
                if didChangeSetlist {
                    self.tuneState = nextTuneState
                }
                self.churchToolsLastSyncedAt = Date()

                var details: [String] = []
                if didChangeSetlist {
                    let songLabel = previews.count == 1 ? "1 song" : "\(previews.count) songs"
                    details.append("Refreshed \(songLabel) from ChurchTools")
                } else {
                    details.append("ChurchTools setlist is already up to date")
                }
                if activeSongKeyChanged, let newKey = updatedSelectedSong?.key.normalized {
                    if self.isRunning {
                        details.append("active song key changed to \(newKey.title) (staged)")
                    } else if !hadPendingLocalStaging {
                        details.append("armed \(newKey.title)")
                    }
                }
                if result.selectedSongWasRemoved {
                    details.append("previously selected song was removed")
                }
                if result.preservedLocalKeyOverrideCount > 0 {
                    let count = result.preservedLocalKeyOverrideCount
                    details.append("kept \(count) local key \(count == 1 ? "edit" : "edits")")
                }
                if result.preservedManualSongCount > 0 {
                    let count = result.preservedManualSongCount
                    details.append("kept \(count) manual \(count == 1 ? "song" : "songs")")
                }
                self.statusMessage = details.joined(separator: " · ") + "."
            } catch {
                guard !Task.isCancelled,
                      self.churchToolsRefreshGeneration == refreshToken,
                      self.sessionLoadGeneration == expectedGeneration,
                      self.tuneState.churchToolsEvent?.eventId == expectedEventID else {
                    return
                }
                self.statusMessage = "ChurchTools refresh failed: \(error.localizedDescription)"
            }
        }
    }

    func cancelChurchToolsRefresh() {
        churchToolsRefreshGeneration &+= 1
        churchToolsRefreshTask?.cancel()
        churchToolsRefreshTask = nil
        isRefreshingChurchToolsSetlist = false
    }

    func unlinkChurchToolsEvent() {
        cancelChurchToolsRefresh()
        tuneState.churchToolsEvent = nil
        churchToolsLastSyncedAt = nil
        statusMessage = "Unlinked setlist from ChurchTools."
    }
}
