import Foundation

/// Polling state for ChurchTools service times.
struct AutoRecordFetchState {
    struct Source: Equatable {
        let baseURL: String
        let token: String
        let filters: [String]
    }

    var source: Source?
    var nextFetch = Date.distantPast
    var hasLoaded = false
    var error: String?
    var task: Task<Void, Never>?
}

extension MultiTrackViewModel {
    var trimmedChurchToolsURL: String {
        churchToolsBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Called when the operator clicks Save or contacts ChurchTools themselves. The background task
    /// sends the saved token, so an unsaved one cannot confirm a server.
    func confirmAutoRecordServer() {
        guard autoRecordSettings.isEnabled, !hasUnsavedChurchToolsToken,
              autoRecordSettings.confirmedServerURL != trimmedChurchToolsURL else { return }
        autoRecordSettings.confirmedServerURL = trimmedChurchToolsURL
    }

    func updateAutoRecordMonitoring() {
        guard autoRecordSettings.isEnabled else {
            autoRecordMonitorTask?.cancel()
            autoRecordMonitorTask = nil
            autoRecordFetch.task?.cancel()
            autoRecordFetch = AutoRecordFetchState()
            // A take in progress continues and now belongs to the operator.
            autoRecordScheduler = AutoRecordScheduler()
            autoRecordStatus = nil
            return
        }
        guard autoRecordMonitorTask == nil else { return }
        // Takes stopped or failed while auto record was off must not affect it.
        autoRecordScheduler = AutoRecordScheduler()
        autoRecordMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.autoRecordTick(now: Date())
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Stops on the operator's behalf, so auto record leaves the current service alone.
    func stopRecordingByOperator() {
        let wasWaiting = resumesRecording
        cancelRecordingResume()
        // A failed take is idle until its retry, which Companion can still cancel.
        guard wasWaiting || recordingPhase != .idle || autoRecordScheduler.retryAfter != nil else { return }
        autoRecordScheduler.dismissCurrentServices(now: Date(), settings: autoRecordSettings)
        stopRecording()
    }

    func autoRecordTick(now: Date) {
        guard autoRecordSettings.isEnabled else { return }
        refreshAutoRecordEventsIfNeeded(now: now)
        let action = autoRecordScheduler.nextAction(
            now: now,
            settings: autoRecordSettings,
            isIdle: recordingPhase == .idle,
            canRecord: isRunning && !isBusy && hasArmedTracks
        )
        switch action {
        case .none:
            break
        case .start(let window):
            // Keep the warning about an incomplete take visible after an automatic retry.
            let previousError = autoRecordScheduler.retryAfter == nil ? nil : recordingError
            do {
                try startRecording()
                recordingError = previousError
                autoRecordScheduler.didStart(window)
            } catch {
                recordingError = error.localizedDescription
                autoRecordScheduler.didFail(now: now)
            }
        case .stop:
            stopRecording()
        }
        let status = makeAutoRecordStatus(now: now)
        if status != autoRecordStatus { autoRecordStatus = status }
    }

    private func refreshAutoRecordEventsIfNeeded(now: Date) {
        // Only the saved token is used, never one that is still being typed.
        let source = AutoRecordFetchState.Source(
            baseURL: trimmedChurchToolsURL,
            token: churchToolsSavedToken,
            filters: churchToolsSettings.calendarFilters
        )
        if source != autoRecordFetch.source {
            // Avoid a request per keystroke while the filter is edited.
            let delay: TimeInterval = autoRecordFetch.source == nil ? 0 : 3
            autoRecordFetch.task?.cancel()
            autoRecordFetch = AutoRecordFetchState(source: source, nextFetch: now.addingTimeInterval(delay))
            // Old times may no longer match. A take in progress keeps its known end.
            autoRecordScheduler.events = []
        }
        guard !source.baseURL.isEmpty, !source.token.isEmpty,
              source.baseURL == autoRecordSettings.confirmedServerURL,
              autoRecordFetch.task == nil, now >= autoRecordFetch.nextFetch else { return }

        let session = churchToolsURLSession
        autoRecordFetch.task = Task { [weak self] in
            let result: Result<[ChurchToolsEventSummary], Error>
            do {
                let client = try ChurchToolsClient(baseURLString: source.baseURL, apiToken: source.token, session: session)
                result = .success(try await client.fetchEvents(
                    // Yesterday covers a service that runs past midnight.
                    from: now.addingTimeInterval(-86_400),
                    to: now.addingTimeInterval(7 * 86_400),
                    calendarFilters: source.filters
                ))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            self.autoRecordFetch.task = nil
            switch result {
            case .success(let events):
                self.autoRecordScheduler.events = events
                self.autoRecordFetch.hasLoaded = true
                self.autoRecordFetch.error = nil
                self.autoRecordFetch.nextFetch = Date().addingTimeInterval(300)
            case .failure(let error):
                // Keep the last known times so a network outage does not affect the service.
                self.autoRecordFetch.error = error.localizedDescription
                self.autoRecordFetch.nextFetch = Date().addingTimeInterval(60)
            }
        }
    }

    private func makeAutoRecordStatus(now: Date) -> AutoRecordStatus {
        if let take = autoRecordScheduler.take {
            return AutoRecordStatus(message: "Recording \(take.title) until \(take.end.formatted(date: .omitted, time: .shortened))")
        }
        guard !trimmedChurchToolsURL.isEmpty, !churchToolsSavedToken.isEmpty else {
            return AutoRecordStatus(message: "Set up and save the ChurchTools connection to load service times.", isWarning: true)
        }
        guard trimmedChurchToolsURL == autoRecordSettings.confirmedServerURL else {
            return AutoRecordStatus(message: "Click Test under ChurchTools to confirm the new server.", isWarning: true)
        }
        let window = autoRecordScheduler.windows(settings: autoRecordSettings).first { $0.end > now }
        if let window, window.contains(now) {
            if recordingPhase != .idle {
                return AutoRecordStatus(message: "This take was started manually and will not stop automatically.")
            }
            if !isRunning {
                return AutoRecordStatus(message: "\(window.title) is not being recorded. Start the audio engine.", isWarning: true)
            }
            if autoRecordScheduler.retryAfter != nil, hasArmedTracks {
                return AutoRecordStatus(message: "Recording \(window.title) failed. Trying again shortly.", isWarning: true)
            }
        }
        if window != nil, !hasArmedTracks {
            return AutoRecordStatus(message: "Arm a track in Rack to record the next service.", isWarning: true)
        }
        if let error = autoRecordFetch.error {
            return AutoRecordStatus(message: "Could not update service times: \(error)", isWarning: true)
        }
        guard let window else {
            return AutoRecordStatus(message: autoRecordFetch.hasLoaded ? "No services in the next 7 days." : "Loading service times…")
        }
        let start = window.start.formatted(.dateTime.weekday().day().month().hour().minute())
        let end = window.end.formatted(date: .omitted, time: .shortened)
        let next = "Next: \(window.title), \(start) to \(end)"
        guard isRunning else { return AutoRecordStatus(message: next + ". Start the audio engine before then.", isWarning: true) }
        return AutoRecordStatus(message: next)
    }
}
