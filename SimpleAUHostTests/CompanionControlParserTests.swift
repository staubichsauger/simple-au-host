import Network
import XCTest
@testable import SimpleAUHost

final class CompanionControlParserTests: XCTestCase {
    func testParseCompleteGetRequest() {
        let data = Data("GET /api/v1/state HTTP/1.1\r\nHost: 127.0.0.1:52719\r\n\r\n".utf8)

        guard case .complete(let request) = parseCompanionControlHTTPRequest(from: data) else {
            return XCTFail("Expected a complete request.")
        }

        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/api/v1/state")
        XCTAssertEqual(request.headers["host"], "127.0.0.1:52719")
        XCTAssertTrue(request.body.isEmpty)
    }

    func testParseCompletePostRequestWithBody() {
        let body = #"{"enabled":true}"#
        let rawRequest = """
        POST /api/v1/actions/tune/enabled HTTP/1.1\r
        Host: localhost:52719\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(Data(body.utf8).count)\r
        \r
        \(body)
        """

        guard case .complete(let request) = parseCompanionControlHTTPRequest(from: Data(rawRequest.utf8)) else {
            return XCTFail("Expected a complete request.")
        }

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/v1/actions/tune/enabled")
        XCTAssertEqual(request.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(String(data: request.body, encoding: .utf8), body)
    }

    func testParseRequestReturnsIncompleteUntilHeaderDelimiterArrives() {
        let data = Data("GET /health HTTP/1.1\r\nHost: localhost:52719".utf8)

        guard case .incomplete = parseCompanionControlHTTPRequest(from: data) else {
            return XCTFail("Expected an incomplete request.")
        }
    }

    func testParseRequestReturnsIncompleteUntilDeclaredBodyArrives() {
        let body = #"{"enabled":true}"#
        let partialBody = #"{"enabled""#
        let rawRequest = """
        POST /api/v1/actions/tune/enabled HTTP/1.1\r
        Host: localhost:52719\r
        Content-Length: \(Data(body.utf8).count)\r
        \r
        \(partialBody)
        """

        guard case .incomplete = parseCompanionControlHTTPRequest(from: Data(rawRequest.utf8)) else {
            return XCTFail("Expected an incomplete request.")
        }
    }

    func testParseRequestRejectsMalformedHeaderLine() {
        let data = Data("GET /health HTTP/1.1\r\nBad Header\r\n\r\n".utf8)

        guard case .malformed(let message) = parseCompanionControlHTTPRequest(from: data) else {
            return XCTFail("Expected a malformed request.")
        }

        XCTAssertEqual(message, "Malformed header line.")
    }

    func testParseRequestRejectsInvalidContentLength() {
        let data = Data("POST /api/v1/state HTTP/1.1\r\nContent-Length: nope\r\n\r\n".utf8)

        guard case .malformed(let message) = parseCompanionControlHTTPRequest(from: data) else {
            return XCTFail("Expected a malformed request.")
        }

        XCTAssertEqual(message, "Content-Length must be a non-negative integer.")
    }

    func testParseRequestRejectsOversizedHeadersAndBodies() {
        let headerData = Data("GET /health HTTP/1.1\r\nHeader: value\r\n\r\n".utf8)
        guard case .tooLarge(let headerMessage) = parseCompanionControlHTTPRequest(
            from: headerData,
            maximumHeaderBytes: 8,
            maximumBodyBytes: 256
        ) else {
            return XCTFail("Expected oversized headers.")
        }

        XCTAssertEqual(headerMessage, "Request headers are too large.")

        let bodyData = Data(
            """
            POST /api/v1/state HTTP/1.1\r
            Content-Length: 3\r
            \r
            abc
            """.utf8
        )
        guard case .tooLarge(let bodyMessage) = parseCompanionControlHTTPRequest(
            from: bodyData,
            maximumHeaderBytes: 1_024,
            maximumBodyBytes: 2
        ) else {
            return XCTFail("Expected oversized body.")
        }

        XCTAssertEqual(bodyMessage, "Request body is too large.")
    }

    @MainActor
    func testCompanionTrackMuteTrimClearClipAndStateSnapshot() throws {
        let suiteName = "SimpleAUHostTests.CompanionTrack.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let viewModel = MultiTrackViewModel(userDefaults: defaults)
        viewModel.companionControlServer.stop()
        let track = MultiTrackTrackConfiguration(name: "Vocal 1", layout: .mono)
        viewModel.tracks = [track]
        viewModel.meterStore.ingest([
            RawTrackMeterSample(
                trackID: track.id,
                channelCount: 1,
                inputPeakLeft: 1.0,
                inputPeakRight: nil,
                outputPeakLeft: 0.5,
                outputPeakRight: nil,
                inputClipped: true,
                outputClipped: false
            )
        ])

        let stateRequest = CompanionControlHTTPRequest(
            method: "GET",
            path: "/api/v1/state",
            headers: ["host": "127.0.0.1:52719"],
            body: Data()
        )
        let stateResponse = viewModel.companionControlHTTPResponse(for: stateRequest)
        XCTAssertEqual(stateResponse.statusCode, 200)
        let snapshot = try JSONDecoder().decode(CompanionControlStateSnapshot.self, from: stateResponse.body)
        XCTAssertEqual(snapshot.tracks.count, 1)
        XCTAssertEqual(snapshot.tracks[0].name, "Vocal 1")
        XCTAssertFalse(snapshot.tracks[0].isMuted)
        XCTAssertTrue(snapshot.tracks[0].isClipped)
        XCTAssertTrue(snapshot.tracks[0].hasSignal)

        // Toggle mute via trackIndex
        let muteRequest = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/mute",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(#"{"trackIndex":1,"toggle":true}"#.utf8)
        )
        let muteResponse = viewModel.companionControlHTTPResponse(for: muteRequest)
        XCTAssertEqual(muteResponse.statusCode, 200)
        let mutePayload = try JSONDecoder().decode(CompanionControlCommandResponse.self, from: muteResponse.body)
        XCTAssertTrue(mutePayload.ok)
        XCTAssertTrue(mutePayload.state.tracks[0].isMuted)
        XCTAssertTrue(viewModel.tracks[0].isMuted)

        // Nudge trim up by 2.5 dB
        let trimRequest = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/trim",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(#"{"trackIndex":1,"deltaDB":2.5}"#.utf8)
        )
        let trimResponse = viewModel.companionControlHTTPResponse(for: trimRequest)
        XCTAssertEqual(trimResponse.statusCode, 200)
        let trimPayload = try JSONDecoder().decode(CompanionControlCommandResponse.self, from: trimResponse.body)
        XCTAssertTrue(trimPayload.ok)
        XCTAssertEqual(trimPayload.state.tracks[0].inputTrimDB, 2.5, accuracy: 1e-6)

        // Clear clip indicator
        let clearClipRequest = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/clear-clip",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(#"{"trackIndex":1}"#.utf8)
        )
        let clearClipResponse = viewModel.companionControlHTTPResponse(for: clearClipRequest)
        XCTAssertEqual(clearClipResponse.statusCode, 200)
        let clearClipPayload = try JSONDecoder().decode(CompanionControlCommandResponse.self, from: clearClipResponse.body)
        XCTAssertTrue(clearClipPayload.ok)
        XCTAssertFalse(clearClipPayload.state.tracks[0].isClipped)

        // Out-of-range trackIndex (including Int.min) must return HTTP 400 without trapping.
        for badIndex in [Int.min, 0, 2] {
            let badRequest = CompanionControlHTTPRequest(
                method: "POST",
                path: "/api/v1/actions/track/mute",
                headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
                body: Data(#"{"trackIndex":\#(badIndex),"toggle":true}"#.utf8)
            )
            let badResponse = viewModel.companionControlHTTPResponse(for: badRequest)
            XCTAssertEqual(badResponse.statusCode, 400)
        }

        // Mute request without explicit muted or toggle:true must return HTTP 400 and leave mute unchanged.
        let beforeMute = viewModel.tracks[0].isMuted
        let noopMuteRequest = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/mute",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(#"{"trackIndex":1,"toggle":false}"#.utf8)
        )
        XCTAssertEqual(viewModel.companionControlHTTPResponse(for: noopMuteRequest).statusCode, 400)
        XCTAssertEqual(viewModel.tracks[0].isMuted, beforeMute)

        // Ambiguous trackName must return HTTP 400.
        viewModel.tracks.append(MultiTrackTrackConfiguration(name: "Vocal 1", layout: .mono))
        let ambiguousNameRequest = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/mute",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(#"{"trackName":"Vocal 1","toggle":true}"#.utf8)
        )
        XCTAssertEqual(viewModel.companionControlHTTPResponse(for: ambiguousNameRequest).statusCode, 400)
    }
}

@MainActor
final class CompanionTrackActionTests: XCTestCase {
    private func post(_ action: String, _ body: String, to model: MultiTrackViewModel) -> Int {
        let request = CompanionControlHTTPRequest(
            method: "POST",
            path: "/api/v1/actions/track/\(action)",
            headers: ["host": "127.0.0.1:52719", "content-type": "application/json"],
            body: Data(body.utf8)
        )
        return model.companionControlHTTPResponse(for: request).statusCode
    }

    private func makeModel() -> MultiTrackViewModel {
        let suite = "SimpleAUHostTests.TrackActions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let model = MultiTrackViewModel(userDefaults: defaults)
        model.companionControlServer.stop()
        model.tracks = ["First", "Second"].map { MultiTrackTrackConfiguration(name: $0, layout: .mono) }
        return model
    }

    func testAbsoluteTrimByIDAndMissingGain() {
        let model = makeModel()
        let identifier = model.tracks[1].id.uuidString
        for gain in [25.0, -25.0, 0.5] {
            let body = #"{"trackId":"\#(identifier)","trimDB":\#(gain)}"#
            XCTAssertEqual(post("trim", body, to: model), 200)
            XCTAssertEqual(model.tracks[1].inputTrimDB, min(12, max(-12, gain)))
        }
        XCTAssertEqual(post("trim", #"{"trackIndex":2}"#, to: model), 400)
        XCTAssertEqual(model.tracks.map(\.inputTrimDB), [0, 0.5])
    }

    func testClearAllClipSelectors() {
        let model = makeModel()
        for body in ["", "{}", #"{"trackIndex":0}"#] {
            model.meterStore.ingest(model.tracks.map {
                RawTrackMeterSample(trackID: $0.id, channelCount: 1, inputPeakLeft: 1, inputPeakRight: nil,
                                    outputPeakLeft: 1, outputPeakRight: nil, inputClipped: true, outputClipped: true)
            })
            for track in model.tracks {
                XCTAssertTrue(model.meterStore.meterState(for: track.id, channelCount: 1).isClipped)
            }
            XCTAssertEqual(post("clear-clip", body, to: model), 200)
            for track in model.tracks {
                XCTAssertFalse(model.meterStore.meterState(for: track.id, channelCount: 1).isClipped)
            }
        }
    }
}

@MainActor
final class CompanionNetworkAccessTests: XCTestCase {
    private final class TokenStorage: ChurchToolsTokenStorage {
        var token = ""
        var fails = false
        func loadToken() throws -> String {
            if fails { throw AudioHostError("Keychain unavailable") }
            return token
        }
        func saveToken(_ token: String) throws { self.token = token }
    }

    private let port = UInt16.random(in: 53_000...60_000)

    private func makeDefaults() -> UserDefaults {
        let suite = "SimpleAUHostTests.CompanionNetwork.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    private func makeModel(_ defaults: UserDefaults, _ storage: TokenStorage,
                           interfaces: @escaping () -> [CompanionNetworkInterface] = { [] }) -> MultiTrackViewModel {
        let server = CompanionControlServer(port: port)
        addTeardownBlock { server.stop() }
        return MultiTrackViewModel(
            userDefaults: defaults, churchToolsTokenStorage: TokenStorage(),
            companionControlServer: server, companionTokenStorage: storage,
            companionInterfaceSource: interfaces
        )
    }

    private func status(host: String, token: String? = nil, hostHeader: String? = nil) async -> Int? {
        var request = URLRequest(url: URL(string: "http://\(host):\(port)/api/v1/health")!)
        request.timeoutInterval = 2
        if let hostHeader { request.setValue(hostHeader, forHTTPHeaderField: "Host") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        return try? await (session.data(for: request).1 as? HTTPURLResponse)?.statusCode
    }

    /// Companion must find the app again after something else held the port for a while.
    func testLoopbackListenerRetriesUntilThePortIsFree() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
        let blocker = try NWListener(using: parameters)
        blocker.newConnectionHandler = { $0.cancel() }
        let blocked = expectation(description: "port taken")
        blocker.stateUpdateHandler = { if case .ready = $0 { blocked.fulfill() } }
        blocker.start(queue: .global())
        await fulfillment(of: [blocked], timeout: 5)

        let server = CompanionControlServer(port: port)
        addTeardownBlock { server.stop() }
        let failed = expectation(description: "reported as unavailable")
        failed.assertForOverFulfill = false
        let listening = expectation(description: "recovered")
        try server.start(requestHandler: { _ in
            .json(statusCode: 200, value: CompanionControlBasicErrorResponse(ok: true, message: ""))
        }, stateHandler: { state in
            switch state {
            case .failed: failed.fulfill()
            case .listening: listening.fulfill()
            default: break
            }
        }, networkStateHandler: { _ in })
        await fulfillment(of: [failed], timeout: 5)
        blocker.cancel()
        await fulfillment(of: [listening], timeout: 15)
        let code = await status(host: "127.0.0.1")
        XCTAssertEqual(code, 200)
    }

    private func openPartialRequest(host: String, token: String) async throws -> NWConnection {
        let connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        connection.start(queue: .global())
        let head = "GET /api/v1/health HTTP/1.1\r\nAuthorization: Bearer \(token)\r\n"
        connection.send(content: Data(head.utf8), completion: .idempotent)
        // Long enough for the server to accept, well below its 5 s request timeout.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(connection.state, .ready)
        return connection
    }

    /// Completes the request and returns the response, or nil if the server closed the connection.
    private func finishPartialRequest(_ connection: NWConnection) async -> String? {
        try? await Task.sleep(for: .milliseconds(200))
        connection.send(content: Data("\r\n".utf8), completion: .idempotent)
        let data: Data? = await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
        connection.cancel()
        return data.flatMap { $0.isEmpty ? nil : String(data: $0, encoding: .utf8) }
    }

    private func waitForListeners(_ model: MultiTrackViewModel, _ addresses: Set<String>) async throws {
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            if model.companionControlStatus == "Listening", model.companionListeningAddresses == addresses { return }
        }
        XCTFail("\(model.companionControlStatus), \(model.companionListeningAddresses)")
    }

    func testAuthorizationHeader() throws {
        let token = try CompanionControlAccess.generateToken()
        XCTAssertEqual(token.count, 32)
        let access = CompanionControlAccess.network(token: token)
        XCTAssertTrue(access.authorizesRemoteRequest(authorizationHeader: "Bearer \(token)"))
        XCTAssertTrue(access.authorizesRemoteRequest(authorizationHeader: "bearer \(token)"))
        for header in [nil, "", "Bearer", "Bearer ", token, "Basic \(token)", "Bearer \(token)0", "Bearer \(token.dropLast())"] {
            XCTAssertFalse(access.authorizesRemoteRequest(authorizationHeader: header))
        }
        XCTAssertFalse(CompanionControlAccess.localOnly.authorizesRemoteRequest(authorizationHeader: "Bearer \(token)"))
        XCTAssertFalse(CompanionControlAccess.network(token: "").authorizesRemoteRequest(authorizationHeader: "Bearer "))
    }

    func testHostCheckIsSkippedOnlyForAuthenticatedRequests() {
        let model = makeModel(makeDefaults(), TokenStorage())
        var request = CompanionControlHTTPRequest(
            method: "GET", path: "/health", headers: ["host": "attacker.example:52719"], body: Data()
        )
        XCTAssertEqual(model.companionControlHTTPResponse(for: request).statusCode, 400)
        request.isTokenAuthenticated = true
        XCTAssertEqual(model.companionControlHTTPResponse(for: request).statusCode, 200)
    }

    /// Connecting to this Mac's own LAN address makes the peer non-loopback, like a remote client.
    func testNetworkAccessLifecycleOverRealSockets() async throws {
        guard let real = CompanionNetworkInterface.current().first, let address = real.addresses.first else {
            throw XCTSkip("Needs a network interface.")
        }
        let lan = CompanionNetworkInterface(id: "lan0", addresses: [address])
        let audio = CompanionNetworkInterface(id: "audio0", addresses: [])
        var available = [lan, audio]
        let storage = TokenStorage()
        let model = makeModel(makeDefaults(), storage, interfaces: { available })
        try await waitForListeners(model, [])
        var result = await status(host: address)
        XCTAssertNil(result, "Network access must be off by default")

        model.setAllowsCompanionNetworkAccess(true)
        XCTAssertTrue(model.selectedCompanionInterfaces.isEmpty)
        model.setCompanionInterface("audio0", isSelected: true)
        try await waitForListeners(model, [])
        result = await status(host: address, token: storage.token)
        XCTAssertNil(result, "Unselected interfaces must stay closed")

        model.setCompanionInterface("lan0", isSelected: true)
        try await waitForListeners(model, [address])
        let firstToken = storage.token
        result = await status(host: address)
        XCTAssertEqual(result, 401)
        result = await status(host: address, token: firstToken)
        XCTAssertEqual(result, 200)
        result = await status(host: "127.0.0.1", hostHeader: "127.0.0.1:52719")
        XCTAssertEqual(result, 200, "Loopback needs no token")

        // A half-sent request must not survive a token reset or deselection.
        let pending = try await openPartialRequest(host: address, token: firstToken)
        model.regenerateCompanionNetworkToken()
        let closedByReset = await finishPartialRequest(pending)
        XCTAssertNil(closedByReset)
        XCTAssertNotEqual(storage.token, firstToken)
        result = await status(host: address, token: firstToken)
        XCTAssertEqual(result, 401)
        result = await status(host: address, token: storage.token)
        XCTAssertEqual(result, 200)

        let deselected = try await openPartialRequest(host: address, token: storage.token)
        model.setCompanionInterface("lan0", isSelected: false)
        let closedByDeselection = await finishPartialRequest(deselected)
        XCTAssertNil(closedByDeselection)
        model.setCompanionInterface("lan0", isSelected: true)
        try await waitForListeners(model, [address])

        // Unplugging closes the listener but keeps the selection for when it returns.
        available = [audio]
        model.refreshCompanionNetwork()
        try await waitForListeners(model, [])
        XCTAssertTrue(model.companionNetworkInterfaces.contains(.init(id: "lan0", addresses: [])))
        available = [lan, audio]
        model.refreshCompanionNetwork()
        try await waitForListeners(model, [address])

        model.setAllowsCompanionNetworkAccess(false)
        try await waitForListeners(model, [])
        result = await status(host: address, token: storage.token)
        XCTAssertNil(result, "Turning access off must close the network listener")
    }

    func testDisplayNamesComeFromSystemConfiguration() throws {
        let names = CompanionNetworkInterface.displayNames()
        try XCTSkipIf(names.isEmpty && CompanionNetworkInterface.current().isEmpty, "Needs a network interface.")
        XCTAssertFalse(names.isEmpty)
        XCTAssertFalse(names.values.contains(""))
    }

    func testSingleInterfaceIsPreselectedAndSelectionPersists() {
        let defaults = makeDefaults()
        let storage = TokenStorage()
        let only = [CompanionNetworkInterface(id: "test0", addresses: [])]
        let model = makeModel(defaults, storage, interfaces: { only })
        model.setAllowsCompanionNetworkAccess(true)
        XCTAssertEqual(model.selectedCompanionInterfaces, ["test0": "test0"])
        model.setCompanionInterface("test0", isSelected: false)

        // An explicit empty choice is not overridden.
        let restored = makeModel(defaults, storage, interfaces: { only })
        restored.setAllowsCompanionNetworkAccess(false)
        restored.setAllowsCompanionNetworkAccess(true)
        XCTAssertTrue(restored.selectedCompanionInterfaces.isEmpty)
    }

    func testSettingPersistsAndFailsClosedWithoutToken() {
        let defaults = makeDefaults()
        let storage = TokenStorage()
        let model = makeModel(defaults, storage)
        storage.fails = true
        model.setAllowsCompanionNetworkAccess(true)
        XCTAssertFalse(model.allowsCompanionNetworkAccess)
        XCTAssertNotNil(model.companionNetworkError)

        storage.fails = false
        model.setAllowsCompanionNetworkAccess(true)
        model.companionControlServer.stop()
        let restored = makeModel(defaults, storage)
        XCTAssertTrue(restored.allowsCompanionNetworkAccess)
        XCTAssertEqual(restored.companionNetworkToken, storage.token)
        restored.companionControlServer.stop()

        storage.token = ""
        let missing = makeModel(defaults, storage)
        XCTAssertFalse(missing.allowsCompanionNetworkAccess)
        XCTAssertNotNil(missing.companionNetworkError)
    }
}
