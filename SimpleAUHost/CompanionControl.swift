import Darwin
import Foundation
import Network
import Security
import SystemConfiguration

enum CompanionControlDefaults {
    static let host = "127.0.0.1"
    static let port: UInt16 = 52719

    static var baseURLString: String {
        "http://\(host):\(port)"
    }

    static var allowedHostHeaderValues: Set<String> {
        [
            "\(host):\(port)",
            "localhost:\(port)"
        ]
    }
}

/// Who may reach the control API. Same-Mac (loopback) clients never need a token;
/// clients on other machines must send `Authorization: Bearer <token>`.
enum CompanionControlAccess: Equatable, Sendable {
    case localOnly
    case network(token: String)

    func authorizesRemoteRequest(authorizationHeader: String?) -> Bool {
        guard case .network(let token) = self, !token.isEmpty,
              let parts = authorizationHeader?.split(separator: " ", maxSplits: 1),
              parts.count == 2,
              parts[0].lowercased() == "bearer" else {
            return false
        }
        let candidate = Array(parts[1].trimmingCharacters(in: .whitespaces).utf8)
        let expected = Array(token.utf8)
        guard candidate.count == expected.count else { return false }
        // Compare every byte so timing does not reveal how much of the token matched.
        return zip(candidate, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// 128 random bits as lowercase hex.
    static func generateToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw AudioHostError("Could not generate an access token.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// A network interface the user can expose the control API on.
struct CompanionNetworkInterface: Equatable, Identifiable, Sendable {
    /// BSD name, such as `en0`.
    let id: String
    /// Empty while the interface has no IPv4 connection.
    var addresses: [String]

    /// Active, non-loopback interfaces with an IPv4 address. Link-local addresses
    /// are included because isolated production networks often use them.
    static func current() -> [CompanionNetworkInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }

        var addresses: [String: [String]] = [:]
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            let flags = Int32(bitPattern: interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len),
                &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let text = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            addresses[String(cString: interface.ifa_name), default: []].append(text)
        }
        return addresses
            .map { CompanionNetworkInterface(id: $0.key, addresses: $0.value) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// Names as shown in System Settings, keyed by BSD name.
    static func displayNames() -> [String: String] {
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return interfaces.reduce(into: [:]) { names, interface in
            guard let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? else { return }
            names[bsdName] = name
        }
    }
}

struct CompanionControlKeySnapshot: Codable, Sendable {
    let scaleMode: String
    let noteLetter: String
    let accidental: String
    let title: String
    let rootTitle: String

    init(selection: TuneKeySelection) {
        let normalized = selection.normalized
        scaleMode = normalized.scaleMode.rawValue
        noteLetter = normalized.noteLetter.rawValue
        accidental = normalized.accidental.rawValue
        title = normalized.title
        rootTitle = normalized.rootTitle
    }
}

struct CompanionControlTuneSnapshot: Codable, Sendable {
    let isEnabled: Bool
    let configuredInsertCount: Int
    let canApplyStagedKey: Bool
    let stagedKey: CompanionControlKeySnapshot
    let appliedKey: CompanionControlKeySnapshot
    let selectedSongTitle: String?
    let selectedSongIndex: Int?
    let songCount: Int
    let previousSongKey: CompanionControlKeySnapshot?
    let nextSongKey: CompanionControlKeySnapshot?
    let canSelectPreviousSong: Bool
    let canSelectNextSong: Bool
}

struct CompanionControlTrackSnapshot: Codable, Sendable {
    let id: String
    let index: Int
    let name: String
    let layout: String
    let isEnabled: Bool
    let isMuted: Bool
    let inputTrimDB: Double
    let inputPeakDB: Double
    let outputPeakDB: Double
    let inputChannelPeaksDB: [Double]
    let outputChannelPeaksDB: [Double]
    let hasSignal: Bool
    let isClipped: Bool
    let inputClipped: Bool
    let outputClipped: Bool
}

struct CompanionControlStateSnapshot: Codable, Sendable {
    let apiVersion: Int
    let appMode: String
    let timestamp: String
    let sessionName: String
    let statusMessage: String
    let isRunning: Bool
    let recording: RecordingSnapshot
    let tune: CompanionControlTuneSnapshot
    let tracks: [CompanionControlTrackSnapshot]
}

struct CompanionControlCommandResponse: Codable, Sendable {
    let ok: Bool
    let message: String
    let state: CompanionControlStateSnapshot
}

struct CompanionControlHealthResponse: Codable, Sendable {
    let ok: Bool
    let apiVersion: Int
    let appMode: String
}

struct CompanionControlBasicErrorResponse: Codable, Sendable {
    let ok: Bool
    let message: String
}

struct CompanionControlSetEnabledRequest: Decodable, Sendable {
    let enabled: Bool
}

struct CompanionControlSetStagedKeyRequest: Decodable, Sendable {
    let root: String
    let scaleMode: String
}

struct CompanionControlSetScaleModeRequest: Decodable, Sendable {
    let scaleMode: String
}

struct CompanionControlSetNoteLetterRequest: Decodable, Sendable {
    let noteLetter: String
}

struct CompanionControlSetAccidentalRequest: Decodable, Sendable {
    let accidental: String
}

struct CompanionControlStepSongRequest: Decodable, Sendable {
    let direction: Int
}

struct CompanionControlTrackMuteRequest: Decodable, Sendable {
    let trackId: String?
    let trackIndex: Int?
    let trackName: String?
    let muted: Bool?
    let toggle: Bool?
}

struct CompanionControlTrackTrimRequest: Decodable, Sendable {
    let trackId: String?
    let trackIndex: Int?
    let trackName: String?
    let trimDB: Double?
    let deltaDB: Double?
}

struct CompanionControlTrackClearClipRequest: Decodable, Sendable {
    let trackId: String?
    let trackIndex: Int?
    let trackName: String?
}

struct CompanionControlHTTPRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    /// Set by the server once a remote client's token has been verified.
    var isTokenAuthenticated = false
}

struct CompanionControlHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    static func json<T: Encodable>(statusCode: Int, value: T) -> CompanionControlHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(value)) ?? Data("{\"ok\":false,\"message\":\"Encoding failed.\"}".utf8)
        return CompanionControlHTTPResponse(
            statusCode: statusCode,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: body
        )
    }
}

enum CompanionControlServerLifecycleState: Sendable {
    case starting(url: String)
    case listening(url: String)
    case failed(message: String)
    case stopped
}

final class CompanionControlServer: @unchecked Sendable {
    typealias RequestHandler = @Sendable (CompanionControlHTTPRequest) async -> CompanionControlHTTPResponse
    typealias StateHandler = @Sendable (CompanionControlServerLifecycleState) -> Void
    /// Receives the network addresses that currently accept connections.
    typealias NetworkStateHandler = @Sendable (Set<String>) -> Void

    private let port: UInt16
    private let queue = DispatchQueue(label: "SimpleAUHost.CompanionControlServer")
    private var listener: NWListener?
    private var requestHandler: RequestHandler?
    private var stateHandler: StateHandler?
    private var activeSessions: [ObjectIdentifier: ConnectionSession] = [:]
    private var access = CompanionControlAccess.localOnly
    /// One listener per exposed address, so unselected networks never see an open port.
    private var networkListeners: [String: NWListener] = [:]
    private var readyNetworkAddresses: Set<String> = []
    private var networkStateHandler: NetworkStateHandler?
    private var loopbackRetry: DispatchWorkItem?
    private var loopbackRetryDelay = 1.0
    private static let maximumRetryDelay = 30.0

    init(port: UInt16 = CompanionControlDefaults.port) {
        self.port = port
    }

    func start(
        requestHandler: @escaping RequestHandler,
        stateHandler: @escaping StateHandler,
        networkStateHandler: @escaping NetworkStateHandler
    ) throws {
        // All mutable server state (`listener`, the handlers, `activeSessions`)
        // is confined to `queue`: the connection callbacks and `stop()` mutate
        // it there. Hop onto the queue synchronously so `start()` keeps its
        // throwing signature. Must not be called from `queue` itself.
        try queue.sync {
            guard self.requestHandler == nil else { return }

            self.requestHandler = requestHandler
            self.stateHandler = stateHandler
            self.networkStateHandler = networkStateHandler

            do {
                try openLoopbackListener()
            } catch {
                scheduleLoopbackRetry()
                throw error
            }
        }
    }

    private func openLoopbackListener() throws {
        let listener = try makeListener(address: CompanionControlDefaults.host)
        self.listener = listener

        let url = "http://\(CompanionControlDefaults.host):\(port)"
        stateHandler?(.starting(url: url))

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self.loopbackRetryDelay = 1
                self.stateHandler?(.listening(url: url))
            case .failed(let error), .waiting(let error):
                listener.stateUpdateHandler = nil
                self.listener = nil
                listener.cancel()
                self.stateHandler?(.failed(message: error.localizedDescription))
                self.scheduleLoopbackRetry()
            case .cancelled:
                self.listener = nil
                self.stateHandler?(.stopped)
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.listener === listener else {
                connection.cancel()
                return
            }
            self.accept(connection, on: CompanionControlDefaults.host)
        }

        listener.start(queue: queue)
    }

    /// The port may be taken for a moment, or the system may close the listener during sleep.
    /// Companion must find the app again without anybody restarting it.
    private func scheduleLoopbackRetry() {
        loopbackRetry?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.listener == nil, self.requestHandler != nil else { return }
            do { try self.openLoopbackListener() } catch { self.scheduleLoopbackRetry() }
        }
        loopbackRetry = retry
        queue.asyncAfter(deadline: .now() + loopbackRetryDelay, execute: retry)
        loopbackRetryDelay = min(loopbackRetryDelay * 2, Self.maximumRetryDelay)
    }

    /// Opens and closes network listeners to match `addresses`. Unchanged listeners and
    /// the loopback listener keep running. Call again to retry addresses that failed.
    func updateNetworkAccess(_ access: CompanionControlAccess, addresses: Set<String>) {
        queue.async {
            guard self.requestHandler != nil else { return }
            let hasAccessChanged = self.access != access
            self.access = access
            let wanted = access == .localOnly ? [] : addresses

            for address in Set(self.networkListeners.keys).subtracting(wanted) {
                self.closeNetworkListener(address)
            }
            if hasAccessChanged {
                // Sessions accepted earlier would still honor the previous token.
                self.finishSessions { $0.isRemote }
            }
            for address in wanted where self.networkListeners[address] == nil {
                self.openNetworkListener(address)
            }
        }
    }

    private func makeListener(address: String) throws -> NWListener {
        guard let listenerPort = NWEndpoint.Port(rawValue: port) else {
            throw AudioHostError("The Companion control port is invalid.")
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: listenerPort)
        return try NWListener(using: parameters)
    }

    private func openNetworkListener(_ address: String) {
        guard let listener = try? makeListener(address: address) else { return }
        networkListeners[address] = listener

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.networkListeners[address] === listener else { return }
            switch state {
            case .ready:
                self.readyNetworkAddresses.insert(address)
                self.networkStateHandler?(self.readyNetworkAddresses)
            case .waiting, .failed, .cancelled:
                // Dropped here so the owner's next update opens a fresh listener.
                self.closeNetworkListener(address)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.networkListeners[address] === listener else {
                connection.cancel()
                return
            }
            self.accept(connection, on: address)
        }
        listener.start(queue: queue)
    }

    private func closeNetworkListener(_ address: String) {
        networkListeners.removeValue(forKey: address)?.cancel()
        finishSessions { $0.listenerAddress == address }
        if readyNetworkAddresses.remove(address) != nil {
            networkStateHandler?(readyNetworkAddresses)
        }
    }

    private func finishSessions(where shouldFinish: (ConnectionSession) -> Bool) {
        for session in activeSessions.values.filter(shouldFinish) {
            session.finish()
        }
    }

    private func accept(_ connection: NWConnection, on listenerAddress: String) {
        let isRemote = !Self.isLoopbackConnection(connection)
        if isRemote {
            // Remote clients get only part of the session budget so they
            // cannot starve a Companion running on this Mac.
            let remoteCount = activeSessions.values.filter(\.isRemote).count
            guard access != .localOnly, remoteCount < Self.maximumRemoteSessions else {
                connection.cancel()
                return
            }
        }

        guard let requestHandler, activeSessions.count < Self.maximumActiveSessions else {
            connection.cancel()
            return
        }

        let session = ConnectionSession(
            connection: connection,
            queue: queue,
            listenerAddress: listenerAddress,
            isRemote: isRemote,
            access: access,
            requestHandler: requestHandler,
            onClose: { [weak self] session in
                self?.activeSessions.removeValue(forKey: ObjectIdentifier(session))
            }
        )
        activeSessions[ObjectIdentifier(session)] = session
        session.start()
    }

    func stop() {
        // Teardown runs on `queue` because the connection callbacks mutate the
        // same state there. `self` is captured strongly so the server survives
        // until teardown completes even if the owner releases it right after.
        queue.async {
            self.loopbackRetry?.cancel()
            let sessions = Array(self.activeSessions.values)
            self.activeSessions.removeAll()
            for session in sessions {
                session.finish()
            }
            for address in Array(self.networkListeners.keys) {
                self.closeNetworkListener(address)
            }
            self.access = .localOnly
            self.networkStateHandler = nil
            self.listener?.cancel()
            self.listener = nil
            self.stateHandler?(.stopped)
            // Clearing the handlers after emitting `.stopped` releases the
            // owner's closures; the cancelled listener's late `.cancelled`
            // state update then finds no handler, avoiding a duplicate event.
            self.requestHandler = nil
            self.stateHandler = nil
        }
    }

    private static let maximumActiveSessions = 32
    private static let maximumRemoteSessions = 16

    private static func isLoopbackConnection(_ connection: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = connection.endpoint else {
            return false
        }

        switch host {
        case .ipv4(let address):
            return address.rawValue.first == 127
        case .ipv6(let address):
            return address.rawValue == Data(repeating: 0, count: 15) + Data([1])
        case .name(let name, _):
            return name.caseInsensitiveCompare("localhost") == .orderedSame
                || name == CompanionControlDefaults.host
                || name == "::1"
        @unknown default:
            return false
        }
    }
}

enum ParsedCompanionControlRequest {
    case incomplete
    case malformed(String)
    case tooLarge(String)
    case complete(CompanionControlHTTPRequest)
}

enum CompanionControlRequestParsingLimits {
    static let maximumHeaderBytes = 16 * 1024
    static let maximumBodyBytes = 256 * 1024
}

func parseCompanionControlHTTPRequest(
    from buffer: Data,
    maximumHeaderBytes: Int = CompanionControlRequestParsingLimits.maximumHeaderBytes,
    maximumBodyBytes: Int = CompanionControlRequestParsingLimits.maximumBodyBytes
) -> ParsedCompanionControlRequest {
    let delimiter = Data([13, 10, 13, 10])
    guard let headerRange = buffer.range(of: delimiter) else {
        if buffer.count > maximumHeaderBytes + delimiter.count {
            return .tooLarge("Request headers are too large.")
        }
        return .incomplete
    }

    guard headerRange.lowerBound <= maximumHeaderBytes else {
        return .tooLarge("Request headers are too large.")
    }

    let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
    guard let headerText = String(data: headerData, encoding: .utf8) else {
        return .malformed("Request headers must be UTF-8.")
    }

    let lines = headerText.components(separatedBy: "\r\n")
    guard let requestLine = lines.first, !requestLine.isEmpty else {
        return .malformed("Missing request line.")
    }

    let requestLineParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
    guard requestLineParts.count >= 2 else {
        return .malformed("Malformed request line.")
    }

    var headers: [String: String] = [:]
    for line in lines.dropFirst() where !line.isEmpty {
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .malformed("Malformed header line.")
        }

        let name = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "content-length", let existing = headers[name], existing != value {
            return .malformed("Conflicting Content-Length headers.")
        }
        headers[name] = value
    }

    if headers["transfer-encoding"] != nil {
        return .malformed("Transfer-Encoding is not supported.")
    }

    let bodyOffset = headerRange.upperBound
    let contentLength: Int
    if let rawContentLength = headers["content-length"] {
        guard let parsedContentLength = Int(rawContentLength), parsedContentLength >= 0 else {
            return .malformed("Content-Length must be a non-negative integer.")
        }
        contentLength = parsedContentLength
    } else {
        contentLength = 0
    }

    guard contentLength <= maximumBodyBytes else {
        return .tooLarge("Request body is too large.")
    }

    let totalLength = bodyOffset + contentLength
    guard totalLength <= maximumHeaderBytes + delimiter.count + maximumBodyBytes else {
        return .tooLarge("Request is too large.")
    }

    guard buffer.count >= totalLength else {
        return .incomplete
    }

    let body = buffer.subdata(in: bodyOffset..<totalLength)
    return .complete(
        CompanionControlHTTPRequest(
            method: String(requestLineParts[0]).uppercased(),
            path: String(requestLineParts[1]),
            headers: headers,
            body: body
        )
    )
}

private final class ConnectionSession: @unchecked Sendable {
    private static let requestTimeout: DispatchTimeInterval = .seconds(5)

    private let connection: NWConnection
    private let queue: DispatchQueue
    let listenerAddress: String
    let isRemote: Bool
    private let access: CompanionControlAccess
    private let requestHandler: CompanionControlServer.RequestHandler
    private let onClose: @Sendable (ConnectionSession) -> Void
    private var buffer = Data()
    private var hasStartedSending = false
    private var hasClosed = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var handlerTask: Task<Void, Never>?

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        listenerAddress: String,
        isRemote: Bool,
        access: CompanionControlAccess,
        requestHandler: @escaping CompanionControlServer.RequestHandler,
        onClose: @escaping @Sendable (ConnectionSession) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.listenerAddress = listenerAddress
        self.isRemote = isRemote
        self.access = access
        self.requestHandler = requestHandler
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
        scheduleTimeout()
        receiveNextChunk()
    }

    private func receiveNextChunk() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard !self.hasClosed, !self.hasStartedSending else { return }

            if let data, !data.isEmpty {
                self.buffer.append(data)
            }

            if error != nil {
                self.finish()
                return
            }

            switch parseCompanionControlHTTPRequest(from: self.buffer) {
            case .incomplete:
                if isComplete {
                    self.send(
                        .json(
                            statusCode: 400,
                            value: CompanionControlBasicErrorResponse(
                                ok: false,
                                message: "Incomplete HTTP request."
                            )
                        )
                    )
                } else {
                    self.receiveNextChunk()
                }
            case .malformed(let message):
                self.send(
                    .json(
                        statusCode: 400,
                        value: CompanionControlBasicErrorResponse(
                            ok: false,
                            message: message
                        )
                    )
                )
            case .tooLarge(let message):
                self.send(
                    .json(
                        statusCode: 413,
                        value: CompanionControlBasicErrorResponse(
                            ok: false,
                            message: message
                        )
                    )
                )
            case .complete(var request):
                if self.isRemote {
                    guard self.access.authorizesRemoteRequest(
                        authorizationHeader: request.headers["authorization"]
                    ) else {
                        self.send(
                            .json(
                                statusCode: 401,
                                value: CompanionControlBasicErrorResponse(
                                    ok: false,
                                    message: "A valid access token is required."
                                )
                            )
                        )
                        return
                    }
                    request.isTokenAuthenticated = true
                }
                let authorizedRequest = request
                let requestHandler = self.requestHandler
                let queue = self.queue
                self.handlerTask = Task { [weak self] in
                    let response = await requestHandler(authorizedRequest)
                    guard !Task.isCancelled else { return }
                    queue.async { [weak self] in
                        self?.send(response)
                    }
                }
            }
        }
    }

    private func send(_ response: CompanionControlHTTPResponse) {
        guard !hasClosed, !hasStartedSending else { return }
        hasStartedSending = true
        var headerLines = [
            "HTTP/1.1 \(response.statusCode) \(reasonPhrase(for: response.statusCode))",
            "Content-Length: \(response.body.count)",
            "Connection: close"
        ]
        if response.statusCode == 401 {
            headerLines.append("WWW-Authenticate: Bearer")
        }

        let responseHeaders = response.headers.sorted { $0.key.localizedCaseInsensitiveCompare($1.key) == .orderedAscending }
        for (name, value) in responseHeaders {
            headerLines.append("\(name): \(value)")
        }

        var data = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(response.body)

        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.finish()
        })
    }

    func finish() {
        guard !hasClosed else { return }
        hasClosed = true
        handlerTask?.cancel()
        handlerTask = nil
        cancelTimeout()
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(self)
    }

    private func scheduleTimeout() {
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self, !self.hasClosed else { return }
            self.handlerTask?.cancel()
            self.handlerTask = nil
            if self.hasStartedSending {
                self.finish()
                return
            }
            self.send(
                .json(
                    statusCode: 408,
                    value: CompanionControlBasicErrorResponse(
                        ok: false,
                        message: "Request timed out."
                    )
                )
            )
            // Hard-close if the client stalls reading the 408 response.
            self.queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
                self?.finish()
            }
        }
        self.timeoutWorkItem = timeoutWorkItem
        queue.asyncAfter(deadline: .now() + Self.requestTimeout, execute: timeoutWorkItem)
    }

    private func cancelTimeout() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
    }

    private func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 408: "Request Timeout"
        case 413: "Content Too Large"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        default: "HTTP Response"
        }
    }
}
