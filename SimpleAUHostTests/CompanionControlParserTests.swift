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
