import Foundation

@MainActor
private enum CompanionControlTimestampFormatter {
    static let iso8601Formatter = ISO8601DateFormatter()
}

extension MultiTrackViewModel {
    func companionControlStateSnapshot() -> CompanionControlStateSnapshot {
        CompanionControlStateSnapshot(
            apiVersion: 2,
            appMode: "multiTrack",
            timestamp: CompanionControlTimestampFormatter.iso8601Formatter.string(from: Date()),
            sessionName: currentSessionDisplayName,
            statusMessage: statusMessage,
            isRunning: isRunning,
            recording: recordingSnapshot,
            tune: CompanionControlTuneSnapshot(
                isEnabled: tuneState.isEnabled,
                configuredInsertCount: configuredTuneInsertCount,
                canApplyStagedKey: canApplyStagedTuneKey,
                stagedKey: CompanionControlKeySnapshot(selection: tuneState.stagedKey),
                appliedKey: CompanionControlKeySnapshot(selection: tuneState.appliedKey),
                selectedSongTitle: selectedTuneSongIndex.map {
                    tuneSongDisplayTitle(for: tuneState.songs[$0], index: $0)
                },
                selectedSongIndex: selectedTuneSongIndex,
                songCount: tuneState.songs.count,
                previousSongKey: previousTuneSongIndex.map {
                    CompanionControlKeySnapshot(selection: tuneState.songs[$0].key)
                },
                nextSongKey: nextTuneSongIndex.map {
                    CompanionControlKeySnapshot(selection: tuneState.songs[$0].key)
                },
                canSelectPreviousSong: canSelectPreviousTuneSong,
                canSelectNextSong: canSelectNextTuneSong
            ),
            tracks: tracks.enumerated().map { index, track in
                let meter = meterStore.meterState(for: track.id, channelCount: track.channelCount)
                return CompanionControlTrackSnapshot(
                    id: track.id.uuidString,
                    index: index + 1,
                    name: track.name,
                    layout: track.layout.rawValue,
                    isEnabled: track.isEnabled,
                    isMuted: track.isMuted,
                    inputTrimDB: track.inputTrimDB,
                    inputPeakDB: TrackMeterState.roundedDB(meter.inputPeakDB),
                    outputPeakDB: TrackMeterState.roundedDB(meter.outputPeakDB),
                    inputChannelPeaksDB: meter.inputChannelPeaksDB,
                    outputChannelPeaksDB: meter.outputChannelPeaksDB,
                    hasSignal: meter.hasSignal,
                    isClipped: meter.isClipped,
                    inputClipped: meter.inputClipped,
                    outputClipped: meter.outputClipped
                )
            }
        )
    }

    func companionControlHTTPResponse(for request: CompanionControlHTTPRequest) -> CompanionControlHTTPResponse {
        if let validationResponse = companionControlValidationErrorHTTPResponse(for: request) {
            return validationResponse
        }

        switch (request.method, request.path) {
        case ("GET", "/health"), ("GET", "/api/v1/health"):
            return .json(
                statusCode: 200,
                value: CompanionControlHealthResponse(
                    ok: true,
                    apiVersion: 2,
                    appMode: "multiTrack"
                )
            )

        case ("GET", "/api/v1/state"):
            return .json(statusCode: 200, value: companionControlStateSnapshot())

        case ("POST", "/api/v1/actions/recording/start"):
            do {
                try startRecording()
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/recording/stop"):
            stopRecordingByOperator()
            return companionControlCommandHTTPResponse()

        case ("POST", "/api/v1/actions/tune/enabled"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlSetEnabledRequest.self, from: request.body)
                setTuneEnabled(payload.enabled)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/tune/toggle-enabled"):
            setTuneEnabled(!tuneState.isEnabled)
            return companionControlCommandHTTPResponse()

        case ("POST", "/api/v1/actions/tune/staged-key"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlSetStagedKeyRequest.self, from: request.body)
                try setCompanionControlStagedTuneKey(root: payload.root, scaleMode: payload.scaleMode)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/tune/scale-mode"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlSetScaleModeRequest.self, from: request.body)
                try setCompanionControlTuneScaleMode(payload.scaleMode)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/tune/note-letter"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlSetNoteLetterRequest.self, from: request.body)
                try setCompanionControlTuneNoteLetter(payload.noteLetter)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/tune/accidental"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlSetAccidentalRequest.self, from: request.body)
                try setCompanionControlTuneAccidental(payload.accidental)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/tune/apply"):
            applyStagedTuneKey()
            return companionControlCommandHTTPResponse()

        case ("POST", "/api/v1/actions/tune/panic"):
            triggerTuneKeyPanic()
            return companionControlCommandHTTPResponse()

        case ("POST", "/api/v1/actions/tune/step-song"):
            do {
                let payload = try decodeCompanionControlRequest(CompanionControlStepSongRequest.self, from: request.body)
                guard payload.direction == -1 || payload.direction == 1 else {
                    throw AudioHostError("Song step direction must be -1 or 1.")
                }
                stepTuneSong(direction: payload.direction)
                return companionControlCommandHTTPResponse()
            } catch {
                return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
            }

        case ("POST", "/api/v1/actions/track/mute"),
             ("POST", "/api/v1/actions/track/trim"),
             ("POST", "/api/v1/actions/track/clear-clip"):
            return companionControlTrackActionHTTPResponse(for: request)

        case ("GET", _), ("POST", _):
            return companionControlErrorHTTPResponse(statusCode: 404, message: "No Companion control route matches \(request.path).")

        default:
            return companionControlErrorHTTPResponse(statusCode: 405, message: "Use GET or POST with the Companion control API.")
        }
    }

    private static let allowsCompanionNetworkAccessKey = "companion.allowsNetworkAccess"
    private static let selectedCompanionInterfacesKey = "companion.selectedInterfaces"

    /// Restores the network setting. The Keychain is read only when access was enabled;
    /// without a usable token the API stays limited to this Mac.
    func loadPersistedCompanionNetworkAccess() {
        selectedCompanionInterfaces = companionUserDefaults
            .dictionary(forKey: Self.selectedCompanionInterfacesKey) as? [String: String] ?? [:]
        guard companionUserDefaults.bool(forKey: Self.allowsCompanionNetworkAccessKey) else { return }
        do {
            let token = try companionTokenStorage.loadToken()
            guard !token.isEmpty else {
                companionNetworkError = "The access token is missing. Turn network access on again to create one."
                return
            }
            companionNetworkToken = token
            allowsCompanionNetworkAccess = true
        } catch {
            companionNetworkError = "Could not read the access token from Keychain. Network access is off."
        }
    }

    func setAllowsCompanionNetworkAccess(_ isAllowed: Bool) {
        guard isAllowed != allowsCompanionNetworkAccess else { return }
        if isAllowed {
            do {
                var token = try companionTokenStorage.loadToken()
                if token.isEmpty {
                    token = try CompanionControlAccess.generateToken()
                    try companionTokenStorage.saveToken(token)
                }
                companionNetworkToken = token
            } catch {
                companionNetworkError = "Could not store the access token in Keychain. Network access is off."
                return
            }
        } else {
            companionNetworkToken = ""
        }
        companionNetworkError = nil
        allowsCompanionNetworkAccess = isAllowed
        companionUserDefaults.set(isAllowed, forKey: Self.allowsCompanionNetworkAccessKey)
        updateCompanionNetworkMonitoring()

        // With a single network there is nothing to choose between.
        if isAllowed, companionNetworkInterfaces.count == 1,
           companionUserDefaults.object(forKey: Self.selectedCompanionInterfacesKey) == nil {
            setCompanionInterface(companionNetworkInterfaces[0].id, isSelected: true)
        }
    }

    func regenerateCompanionNetworkToken() {
        guard allowsCompanionNetworkAccess else { return }
        do {
            let token = try CompanionControlAccess.generateToken()
            try companionTokenStorage.saveToken(token)
            companionNetworkToken = token
            companionNetworkError = nil
            refreshCompanionNetwork()
        } catch {
            companionNetworkError = "Could not store a new access token. The current token still works."
        }
    }

    func companionInterfaceName(_ id: String) -> String {
        guard let name = companionInterfaceNames[id] ?? selectedCompanionInterfaces[id], name != id else { return id }
        // macOS already appends the BSD name to some adapters.
        return name.hasSuffix("(\(id))") ? name : "\(name) (\(id))"
    }

    func setCompanionInterface(_ id: String, isSelected: Bool) {
        selectedCompanionInterfaces[id] = isSelected ? (companionInterfaceNames[id] ?? id) : nil
        companionUserDefaults.set(selectedCompanionInterfaces, forKey: Self.selectedCompanionInterfacesKey)
        refreshCompanionNetwork()
    }

    /// Follows cable, Wi-Fi, and DHCP changes while network access is on. Each pass
    /// also reopens selected addresses whose listener failed.
    func updateCompanionNetworkMonitoring() {
        companionNetworkMonitorTask?.cancel()
        companionNetworkMonitorTask = nil
        refreshCompanionNetwork()
        guard allowsCompanionNetworkAccess else { return }
        companionNetworkMonitorTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.refreshCompanionNetwork()
            }
        }
    }

    func refreshCompanionNetwork() {
        guard allowsCompanionNetworkAccess else {
            companionControlServer.updateNetworkAccess(.localOnly, addresses: [])
            return
        }

        var interfaces = companionInterfaceSource()
        let connected = Set(interfaces.map(\.id))
        interfaces += selectedCompanionInterfaces.keys.sorted()
            .filter { !connected.contains($0) }
            .map { CompanionNetworkInterface(id: $0, addresses: []) }
        if interfaces != companionNetworkInterfaces {
            companionInterfaceNames.merge(CompanionNetworkInterface.displayNames()) { $1 }
            companionNetworkInterfaces = interfaces
        }

        companionControlServer.updateNetworkAccess(
            .network(token: companionNetworkToken),
            addresses: Set(interfaces.filter { selectedCompanionInterfaces[$0.id] != nil }.flatMap(\.addresses))
        )
    }

    func startCompanionControlServer() {
        do {
            try companionControlServer.start(
                requestHandler: { [weak self] request in
                    guard let self else {
                        return CompanionControlHTTPResponse.json(
                            statusCode: 503,
                            value: CompanionControlBasicErrorResponse(
                                ok: false,
                                message: "The multi-track controller is unavailable."
                            )
                        )
                    }
                    return await self.companionControlHTTPResponse(for: request)
                },
                stateHandler: { [weak self] state in
                    Task { @MainActor [weak self] in
                        self?.applyCompanionControlServerLifecycleState(state)
                    }
                },
                networkStateHandler: { [weak self] addresses in
                    Task { @MainActor [weak self] in
                        self?.companionListeningAddresses = addresses
                    }
                }
            )
        } catch {
            companionControlStatus = "Error: \(error.localizedDescription)"
        }
    }

    private func applyCompanionControlServerLifecycleState(_ state: CompanionControlServerLifecycleState) {
        switch state {
        case .starting(let url):
            companionControlEndpointURLString = url
            companionControlStatus = "Starting…"
        case .listening(let url):
            companionControlEndpointURLString = url
            companionControlStatus = "Listening"
        case .failed(let message):
            companionControlStatus = "Error: \(message)"
        case .stopped:
            companionControlStatus = "Stopped"
        }
    }

    private func companionControlCommandHTTPResponse() -> CompanionControlHTTPResponse {
        .json(
            statusCode: 200,
            value: CompanionControlCommandResponse(
                ok: true,
                message: statusMessage,
                state: companionControlStateSnapshot()
            )
        )
    }

    private func companionControlErrorHTTPResponse(
        statusCode: Int,
        message: String
    ) -> CompanionControlHTTPResponse {
        .json(
            statusCode: statusCode,
            value: CompanionControlCommandResponse(
                ok: false,
                message: message,
                state: companionControlStateSnapshot()
            )
        )
    }

    private func companionControlValidationErrorHTTPResponse(
        for request: CompanionControlHTTPRequest
    ) -> CompanionControlHTTPResponse? {
        // The Host check stops DNS rebinding against the token-free loopback API.
        // Token-authenticated clients may use any name or address of this Mac.
        if !request.isTokenAuthenticated,
           let host = request.headers["host"]?.lowercased(),
           !CompanionControlDefaults.allowedHostHeaderValues.contains(host) {
            return companionControlErrorHTTPResponse(
                statusCode: 400,
                message: "Invalid Host header."
            )
        }

        guard request.method == "POST" else {
            return nil
        }

        let contentType = request.headers["content-type"]?.lowercased() ?? ""
        guard contentType.hasPrefix("application/json") else {
            return companionControlErrorHTTPResponse(
                statusCode: 415,
                message: "Use Content-Type: application/json."
            )
        }

        return nil
    }

    private func decodeCompanionControlRequest<T: Decodable>(
        _ type: T.Type,
        from body: Data
    ) throws -> T {
        guard !body.isEmpty else {
            throw AudioHostError("This Companion control action requires a JSON body.")
        }

        do {
            return try JSONDecoder().decode(type, from: body)
        } catch {
            throw AudioHostError("Failed to decode the Companion control request.")
        }
    }

    private func setCompanionControlStagedTuneKey(
        root: String,
        scaleMode: String
    ) throws {
        guard let rootChoice = CompanionControlRootChoice(rawValue: root.lowercased()) else {
            throw AudioHostError("Unsupported tune root: \(root).")
        }
        guard let scaleMode = TuneScaleMode(rawValue: scaleMode.lowercased()) else {
            throw AudioHostError("Unsupported tune scale mode: \(scaleMode).")
        }

        tuneState.stagedKey = TuneKeySelection(
            scaleMode: scaleMode,
            noteLetter: rootChoice.noteLetter,
            accidental: rootChoice.accidental
        ).normalized
        statusMessage = "Staged tune key \(tuneState.stagedKey.title)."
    }

    private func setCompanionControlTuneScaleMode(_ scaleMode: String) throws {
        guard let scaleMode = TuneScaleMode(rawValue: scaleMode.lowercased()) else {
            throw AudioHostError("Unsupported tune scale mode: \(scaleMode).")
        }

        tuneState.stagedKey.scaleMode = scaleMode
        statusMessage = "Staged tune scale \(tuneState.stagedKey.title)."
    }

    private func setCompanionControlTuneNoteLetter(_ noteLetter: String) throws {
        guard let noteLetter = TuneNoteLetter(rawValue: noteLetter.lowercased()) else {
            throw AudioHostError("Unsupported tune note letter: \(noteLetter).")
        }

        tuneState.stagedKey.noteLetter = noteLetter
        tuneState.stagedKey.normalize()
        statusMessage = "Staged tune root \(tuneState.stagedKey.title)."
    }

    private func setCompanionControlTuneAccidental(_ accidental: String) throws {
        guard let accidental = TuneAccidental(rawValue: accidental.lowercased()) else {
            throw AudioHostError("Unsupported tune accidental: \(accidental).")
        }
        guard TuneKeySelection.supports(
            accidental: accidental,
            for: tuneState.stagedKey.noteLetter
        ) else {
            throw AudioHostError(
                "\(tuneState.stagedKey.noteLetter.title) does not support \(accidental.title)."
            )
        }

        tuneState.stagedKey.accidental = accidental
        statusMessage = "Staged tune root \(tuneState.stagedKey.title)."
    }

    private func companionControlTrackActionHTTPResponse(
        for request: CompanionControlHTTPRequest
    ) -> CompanionControlHTTPResponse {
        do {
            switch request.path {
            case "/api/v1/actions/track/mute":
                let payload = try decodeCompanionControlRequest(CompanionControlTrackMuteRequest.self, from: request.body)
                try applyCompanionControlTrackMute(payload)
            case "/api/v1/actions/track/trim":
                let payload = try decodeCompanionControlRequest(CompanionControlTrackTrimRequest.self, from: request.body)
                try applyCompanionControlTrackTrim(payload)
            case "/api/v1/actions/track/clear-clip":
                try applyCompanionControlTrackClearClip(from: request.body)
            default:
                return companionControlErrorHTTPResponse(statusCode: 404, message: "No Companion control route matches \(request.path).")
            }
            return companionControlCommandHTTPResponse()
        } catch {
            return companionControlErrorHTTPResponse(statusCode: 400, message: error.localizedDescription)
        }
    }

    private func resolveCompanionControlTrack(
        trackId: String?,
        trackIndex: Int?,
        trackName: String?
    ) throws -> MultiTrackTrackConfiguration {
        if let trackId, !trackId.isEmpty {
            guard let uuid = UUID(uuidString: trackId),
                  let track = tracks.first(where: { $0.id == uuid }) else {
                throw AudioHostError("Track not found for id \(trackId).")
            }
            return track
        }

        if let trackIndex {
            guard trackIndex >= 1, trackIndex <= tracks.count else {
                throw AudioHostError("Track index \(trackIndex) is out of range.")
            }
            return tracks[trackIndex - 1]
        }

        if let trackName, !trackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = tracks.filter {
                $0.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            guard let track = matches.first else {
                throw AudioHostError("Track not found for name \(trimmed).")
            }
            guard matches.count == 1 else {
                throw AudioHostError("Track name \(trimmed) is ambiguous. Specify trackId or trackIndex.")
            }
            return track
        }

        throw AudioHostError("Specify trackId, trackIndex, or trackName.")
    }

    private func applyCompanionControlTrackMute(_ payload: CompanionControlTrackMuteRequest) throws {
        let track = try resolveCompanionControlTrack(
            trackId: payload.trackId,
            trackIndex: payload.trackIndex,
            trackName: payload.trackName
        )
        let targetMuted: Bool
        if payload.toggle == true {
            targetMuted = !track.isMuted
        } else if let muted = payload.muted {
            targetMuted = muted
        } else {
            throw AudioHostError("Specify muted or set toggle to true.")
        }
        setTrackMuted(targetMuted, for: track.id)
        statusMessage = "\(targetMuted ? "Muted" : "Unmuted") \(track.name)."
    }

    private func applyCompanionControlTrackTrim(_ payload: CompanionControlTrackTrimRequest) throws {
        let track = try resolveCompanionControlTrack(
            trackId: payload.trackId,
            trackIndex: payload.trackIndex,
            trackName: payload.trackName
        )
        if let trimDB = payload.trimDB {
            guard trimDB.isFinite else {
                throw AudioHostError("Track trim must be a finite number.")
            }
            setTrackInputTrimDB(trimDB, for: track.id)
        } else if let deltaDB = payload.deltaDB {
            guard deltaDB.isFinite else {
                throw AudioHostError("Track trim delta must be a finite number.")
            }
            nudgeTrackInputTrimDB(deltaDB, for: track.id)
        } else {
            throw AudioHostError("Specify trimDB or deltaDB.")
        }

        if let updated = tracks.first(where: { $0.id == track.id }) {
            let sign = updated.inputTrimDB > 0 ? "+" : ""
            statusMessage = String(format: "Set %@ trim to %@%.1f dB.", updated.name, sign, updated.inputTrimDB)
        }
    }

    private func applyCompanionControlTrackClearClip(from body: Data) throws {
        if body.isEmpty {
            clearAllTrackClips()
            statusMessage = "Cleared clip indicators."
            return
        }

        let payload = try decodeCompanionControlRequest(CompanionControlTrackClearClipRequest.self, from: body)
        if payload.trackId == nil && (payload.trackIndex == nil || payload.trackIndex == 0) && payload.trackName == nil {
            clearAllTrackClips()
            statusMessage = "Cleared clip indicators."
            return
        }

        let track = try resolveCompanionControlTrack(
            trackId: payload.trackId,
            trackIndex: payload.trackIndex,
            trackName: payload.trackName
        )
        clearTrackClip(for: track.id)
        statusMessage = "Cleared clip indicator on \(track.name)."
    }
}

enum CompanionControlRootChoice: String {
    case c
    case cSharp = "c#"
    case dFlat = "db"
    case d
    case dSharp = "d#"
    case eFlat = "eb"
    case e
    case f
    case fSharp = "f#"
    case gFlat = "gb"
    case g
    case gSharp = "g#"
    case aFlat = "ab"
    case a
    case aSharp = "a#"
    case bFlat = "bb"
    case b

    var noteLetter: TuneNoteLetter {
        switch self {
        case .c, .cSharp:
            .c
        case .dFlat, .d, .dSharp:
            .d
        case .eFlat, .e:
            .e
        case .f, .fSharp:
            .f
        case .gFlat, .g, .gSharp:
            .g
        case .aFlat, .a, .aSharp:
            .a
        case .bFlat, .b:
            .b
        }
    }

    var accidental: TuneAccidental {
        switch self {
        case .c, .d, .e, .f, .g, .a, .b:
            .natural
        case .cSharp, .dSharp, .fSharp, .gSharp, .aSharp:
            .sharp
        case .dFlat, .eFlat, .gFlat, .aFlat, .bFlat:
            .flat
        }
    }
}
