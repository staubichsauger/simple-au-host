import Foundation

enum ChurchToolsClientError: LocalizedError, Equatable {
    case missingBaseURL
    case invalidBaseURL
    case insecureBaseURL
    case missingToken
    case unauthorized
    case forbidden
    case notFound(String)
    case httpStatus(Int, String)
    case invalidResponse
    case serverMismatch(expected: String, current: String)

    var errorDescription: String? {
        switch self {
        case .missingBaseURL:
            "Enter your ChurchTools URL in Setup."
        case .invalidBaseURL:
            "The ChurchTools URL is invalid. Use e.g. https://yourchurch.church.tools."
        case .insecureBaseURL:
            "ChurchTools URL must use https:// so your login token is not sent in plaintext."
        case .missingToken:
            "Enter your ChurchTools login token in Setup."
        case .unauthorized:
            "ChurchTools rejected the login token (HTTP 401). Check your token in Setup."
        case .forbidden:
            "This ChurchTools account does not have permission to read events or agendas (HTTP 403)."
        case let .notFound(detail):
            detail
        case let .httpStatus(code, message):
            message.isEmpty ? "ChurchTools returned HTTP \(code)." : "ChurchTools HTTP \(code): \(message)"
        case .invalidResponse:
            "Unexpected response from ChurchTools."
        case let .serverMismatch(expected, current):
            "This show is linked to \(expected), but Setup is configured for \(current). Re-import the event to switch servers."
        }
    }
}

struct ChurchToolsClient: Sendable {
    let baseAPIURL: URL
    let serverOrigin: String
    let apiToken: String
    private let session: URLSession

    init(baseURLString: String, apiToken: String, session: URLSession = .shared) throws {
        let resolved = try Self.resolveBaseAPIURL(baseURLString)
        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw ChurchToolsClientError.missingToken
        }

        self.baseAPIURL = resolved.apiURL
        self.serverOrigin = resolved.serverOrigin
        self.apiToken = trimmedToken
        self.session = session
    }

    static func resolveBaseAPIURL(_ raw: String) throws -> (apiURL: URL, serverOrigin: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ChurchToolsClientError.missingBaseURL
        }
        if !value.contains("://") {
            value = "https://" + value
        }

        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty else {
            throw ChurchToolsClientError.invalidBaseURL
        }

        guard scheme == "https" else {
            throw ChurchToolsClientError.insecureBaseURL
        }

        // Reject embedded credentials, query strings, or fragments in the base URL.
        guard components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw ChurchToolsClientError.invalidBaseURL
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if !path.lowercased().hasSuffix("/api") {
            path += "/api"
        }
        components.path = path

        guard let apiURL = components.url else {
            throw ChurchToolsClientError.invalidBaseURL
        }

        let normalizedHost = host.lowercased()
        let portSegment = if let port = components.port, port != 443 {
            ":\(port)"
        } else {
            ""
        }
        let canonicalOrigin = "https://\(normalizedHost)\(portSegment)\(path.lowercased())"
        return (apiURL, canonicalOrigin)
    }

    func fetchCurrentUser() async throws -> ChurchToolsUser {
        let response: WhoAmIResponse = try await get(
            "/whoami",
            queryItems: [URLQueryItem(name: "only_allow_authenticated", value: "true")]
        )
        return ChurchToolsUser(
            id: response.data.id,
            firstName: response.data.firstName ?? "",
            lastName: response.data.lastName ?? ""
        )
    }

    func fetchEvents(
        from startDate: Date,
        to endDate: Date,
        calendarFilters: [String] = []
    ) async throws -> [ChurchToolsEventSummary] {
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: startDate)
        let exclusiveUpperBound = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: endDate)
        ) ?? endDate

        let formatter = Self.dayDateFormatter()
        let fromText = formatter.string(from: dayStart)
        let toText = formatter.string(from: exclusiveUpperBound)

        var allEvents: [EventDTO] = []
        var page = 1
        let maxPages = 20
        while page <= maxPages {
            try Task.checkCancellation()
            let response: EventsResponse = try await get(
                "/events",
                queryItems: [
                    URLQueryItem(name: "from", value: fromText),
                    URLQueryItem(name: "to", value: toText),
                    URLQueryItem(name: "limit", value: "100"),
                    URLQueryItem(name: "page", value: String(page))
                ]
            )
            allEvents.append(contentsOf: response.data)
            let lastPage = response.meta?.pagination?.lastPage ?? 1
            if page >= lastPage {
                break
            }
            page += 1
        }

        let normalizedFilters = calendarFilters
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        let isoFormatterWithFractional = ISO8601DateFormatter()
        isoFormatterWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        let summaries: [ChurchToolsEventSummary] = allEvents.compactMap { event in
            if event.isCanceled == true {
                return nil
            }

            let parsedDate = isoFormatterWithFractional.date(from: event.startDate)
                ?? isoFormatter.date(from: event.startDate)

            // Exclude events starting at or after the exclusive next-day midnight boundary.
            if let parsedDate, parsedDate >= exclusiveUpperBound {
                return nil
            }

            let calendarTitle = event.calendar?.title
            let calendarID = event.calendar?.resolvedID
            let eventTitle = event.name ?? "Event #\(event.id)"

            if !normalizedFilters.isEmpty {
                let loweredCalendar = (calendarTitle ?? "").lowercased()
                let loweredEvent = eventTitle.lowercased()
                let idString = calendarID.map(String.init)
                let matches = normalizedFilters.contains { filter in
                    if let idString, filter == idString {
                        return true
                    }
                    return loweredCalendar.contains(filter) || loweredEvent.contains(filter)
                }
                if !matches {
                    return nil
                }
            }

            return ChurchToolsEventSummary(
                id: event.id,
                title: eventTitle,
                startDate: event.startDate,
                parsedStartDate: parsedDate,
                calendarId: calendarID,
                calendarTitle: calendarTitle,
                parsedEndDate: event.endDate.flatMap {
                    isoFormatterWithFractional.date(from: $0) ?? isoFormatter.date(from: $0)
                }
            )
        }

        return summaries.sorted { lhs, rhs in
            switch (lhs.parsedStartDate, rhs.parsedStartDate) {
            case let (left?, right?):
                if left != right {
                    left < right
                } else {
                    lhs.id < rhs.id
                }
            case (_?, nil):
                true
            case (nil, _?):
                false
            case (nil, nil):
                if lhs.startDate != rhs.startDate {
                    lhs.startDate < rhs.startDate
                } else {
                    lhs.id < rhs.id
                }
            }
        }
    }

    func fetchAgendaSongs(
        eventId: Int,
        excludeTerms: [String] = []
    ) async throws -> [ChurchToolsAgendaSongItem] {
        let response: AgendaResponse
        do {
            response = try await get("/events/\(eventId)/agenda")
        } catch ChurchToolsClientError.notFound {
            throw ChurchToolsClientError.notFound("This event does not have an agenda in ChurchTools yet.")
        }

        // Require `items` to exist so a malformed payload cannot masquerade as an empty setlist.
        guard let rawItems = response.data.items else {
            throw ChurchToolsClientError.invalidResponse
        }

        let normalizedExcludes = excludeTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        let eventKey = String(eventId)
        var results: [ChurchToolsAgendaSongItem] = []

        for wrapper in rawItems {
            guard let item = wrapper.value else {
                // If an item failed to decode at all, reject rather than silently dropping songs.
                throw ChurchToolsClientError.invalidResponse
            }
            guard item.type == "song" else {
                continue
            }
            guard let song = item.song,
                  let songId = song.songId,
                  let songTitle = song.title else {
                continue
            }

            // In shared agendas, startTimes[eventId] == null means hidden for this event.
            if let startTimes = item.startTimes?.values,
               let startTimeForEvent = startTimes[eventKey],
               startTimeForEvent == nil {
                continue
            }

            let loweredTitle = songTitle.lowercased()
            if normalizedExcludes.contains(where: { loweredTitle.contains($0) }) {
                continue
            }

            results.append(
                ChurchToolsAgendaSongItem(
                    agendaItemId: item.id,
                    itemTitle: item.title ?? "",
                    note: item.note ?? "",
                    songId: songId,
                    songTitle: songTitle,
                    arrangementId: song.arrangementId,
                    arrangementName: song.arrangement,
                    rawKey: song.key,
                    bpm: song.bpm?.intValue
                )
            )
        }

        return results
    }

    static func buildPreviews(from items: [ChurchToolsAgendaSongItem]) -> [ChurchToolsParsedSongPreview] {
        items.map { item in
            let resolution = ChurchToolsKeyParser.resolve(
                rawKey: item.rawKey,
                arrangementName: item.arrangementName,
                note: item.note
            )
            let formattedNotes = ChurchToolsKeyParser.formatAgendaNotes(
                itemTitle: item.itemTitle,
                songTitle: item.songTitle,
                note: item.note,
                bpm: item.bpm
            )
            return ChurchToolsParsedSongPreview(
                agendaItemId: item.agendaItemId,
                songId: item.songId,
                arrangementId: item.arrangementId,
                title: item.songTitle,
                arrangementName: item.arrangementName,
                rawKey: item.rawKey,
                formattedNotes: formattedNotes,
                baseKey: resolution.baseKey,
                baseSource: resolution.baseSource,
                noteOverrideKey: resolution.noteOverrideKey,
                noteOverrideSnippet: resolution.noteOverrideSnippet,
                useNoteOverride: resolution.noteOverrideKey != nil
            )
        }
    }

    // MARK: - HTTP helper

    private func get<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = []) async throws -> T {
        let normalizedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let endpointURL = baseAPIURL.appendingPathComponent(normalizedPath)
        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false) else {
            throw ChurchToolsClientError.invalidBaseURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw ChurchToolsClientError.invalidBaseURL
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Login \(apiToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ChurchToolsClientError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200 ... 299:
            break
        case 401:
            throw ChurchToolsClientError.unauthorized
        case 403:
            throw ChurchToolsClientError.forbidden
        case 404:
            throw ChurchToolsClientError.notFound("Resource not found in ChurchTools (HTTP 404).")
        default:
            let message = Self.extractErrorMessage(from: data)
            throw ChurchToolsClientError.httpStatus(httpResponse.statusCode, message)
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            #if DEBUG
            print("ChurchTools decode error for \(path): \(error)")
            #endif
            throw ChurchToolsClientError.invalidResponse
        }
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let decoded = try? JSONDecoder().decode(ErrorBody.self, from: data),
           let message = decoded.message,
           !message.isEmpty {
            return message
        }
        return ""
    }

    private static func dayDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
}

// MARK: - Wire DTOs

private struct ErrorBody: Decodable {
    let message: String?
}

private struct WhoAmIResponse: Decodable {
    struct UserDTO: Decodable {
        let id: Int
        let firstName: String?
        let lastName: String?
    }

    let data: UserDTO
}

private struct EventsResponse: Decodable {
    struct Meta: Decodable {
        struct Pagination: Decodable {
            let lastPage: Int?
        }

        let pagination: Pagination?
    }

    let data: [EventDTO]
    let meta: Meta?
}

private struct EventDTO: Decodable {
    struct CalendarRef: Decodable {
        let id: Int?
        let domainIdentifier: String?
        let title: String?

        var resolvedID: Int? {
            if let id { return id }
            if let domainIdentifier, let parsed = Int(domainIdentifier) {
                return parsed
            }
            return nil
        }
    }

    let id: Int
    let name: String?
    let startDate: String
    let endDate: String?
    let isCanceled: Bool?
    let calendar: CalendarRef?
}

private struct LossyDecodable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private struct FlexibleInt: Decodable {
    let intValue: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            intValue = nil
        } else if let int = try? container.decode(Int.self) {
            intValue = int
        } else if let string = try? container.decode(String.self) {
            intValue = Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let double = try? container.decode(Double.self), double.isFinite {
            intValue = Int(exactly: double.rounded())
        } else {
            intValue = nil
        }
    }
}

private struct FlexibleStartTimes: Decodable {
    let values: [String: String?]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let dict = try? container.decode([String: String?].self) {
            values = dict
        } else {
            // PHP backends occasionally serialize empty maps as `[]`.
            values = [:]
        }
    }
}

private struct AgendaResponse: Decodable {
    struct AgendaDTO: Decodable {
        let id: Int?
        let items: [LossyDecodable<AgendaItemDTO>]?
    }

    struct AgendaItemDTO: Decodable {
        struct SongDTO: Decodable {
            let songId: Int?
            let title: String?
            let arrangementId: Int?
            let arrangement: String?
            let key: String?
            let bpm: FlexibleInt?
        }

        let id: Int
        let type: String?
        let title: String?
        let note: String?
        let startTimes: FlexibleStartTimes?
        let song: SongDTO?
    }

    let data: AgendaDTO
}
