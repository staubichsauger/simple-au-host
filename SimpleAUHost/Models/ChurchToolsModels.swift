import Foundation

enum ChurchToolsKeyResolutionSource: String, Codable, Hashable, Sendable {
    case noteOverride
    case songKey
    case arrangementName
    case none

    var displayLabel: String {
        switch self {
        case .noteOverride:
            "Note override"
        case .songKey:
            "Song key"
        case .arrangementName:
            "Arrangement"
        case .none:
            "No key in CT"
        }
    }
}

struct ChurchToolsLinkedEvent: Codable, Hashable, Sendable {
    var eventId: Int
    var title: String
    var calendarTitle: String?
    var startDate: String
    var serverOrigin: String?
    var lastSyncedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case eventId
        case title
        case calendarTitle
        case startDate
        case serverOrigin
        case lastSyncedAt
    }

    init(
        eventId: Int,
        title: String,
        calendarTitle: String? = nil,
        startDate: String,
        serverOrigin: String? = nil,
        lastSyncedAt: Date? = nil
    ) {
        self.eventId = eventId
        self.title = title
        self.calendarTitle = calendarTitle
        self.startDate = startDate
        self.serverOrigin = serverOrigin
        self.lastSyncedAt = lastSyncedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try container.decode(Int.self, forKey: .eventId)
        title = try container.decode(String.self, forKey: .title)
        calendarTitle = try container.decodeIfPresent(String.self, forKey: .calendarTitle)
        startDate = try container.decode(String.self, forKey: .startDate)
        serverOrigin = try container.decodeIfPresent(String.self, forKey: .serverOrigin)
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
    }
}

struct ChurchToolsSongMetadata: Codable, Hashable, Sendable {
    var agendaItemId: Int
    var songId: Int
    var arrangementId: Int?
    var rawKey: String?
    var arrangementName: String?
    var keySource: ChurchToolsKeyResolutionSource
    var keyModifiedLocally: Bool = false
    var noteOverrideDeclined: Bool = false
    var titleModifiedLocally: Bool = false
    var notesModifiedLocally: Bool = false

    private enum CodingKeys: String, CodingKey {
        case agendaItemId
        case songId
        case arrangementId
        case rawKey
        case arrangementName
        case keySource
        case keyModifiedLocally
        case noteOverrideDeclined
        case titleModifiedLocally
        case notesModifiedLocally
    }

    init(
        agendaItemId: Int,
        songId: Int,
        arrangementId: Int? = nil,
        rawKey: String? = nil,
        arrangementName: String? = nil,
        keySource: ChurchToolsKeyResolutionSource = .none,
        keyModifiedLocally: Bool = false,
        noteOverrideDeclined: Bool = false,
        titleModifiedLocally: Bool = false,
        notesModifiedLocally: Bool = false
    ) {
        self.agendaItemId = agendaItemId
        self.songId = songId
        self.arrangementId = arrangementId
        self.rawKey = rawKey
        self.arrangementName = arrangementName
        self.keySource = keySource
        self.keyModifiedLocally = keyModifiedLocally
        self.noteOverrideDeclined = noteOverrideDeclined
        self.titleModifiedLocally = titleModifiedLocally
        self.notesModifiedLocally = notesModifiedLocally
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agendaItemId = try container.decode(Int.self, forKey: .agendaItemId)
        songId = try container.decode(Int.self, forKey: .songId)
        arrangementId = try container.decodeIfPresent(Int.self, forKey: .arrangementId)
        rawKey = try container.decodeIfPresent(String.self, forKey: .rawKey)
        arrangementName = try container.decodeIfPresent(String.self, forKey: .arrangementName)
        keySource = try container.decodeIfPresent(ChurchToolsKeyResolutionSource.self, forKey: .keySource) ?? .none
        keyModifiedLocally = try container.decodeIfPresent(Bool.self, forKey: .keyModifiedLocally) ?? false
        noteOverrideDeclined = try container.decodeIfPresent(Bool.self, forKey: .noteOverrideDeclined) ?? false
        titleModifiedLocally = try container.decodeIfPresent(Bool.self, forKey: .titleModifiedLocally) ?? false
        notesModifiedLocally = try container.decodeIfPresent(Bool.self, forKey: .notesModifiedLocally) ?? false
    }
}

struct ChurchToolsSettings: Equatable, Sendable {
    var baseURLString: String
    var calendarFilterText: String
    var excludeTermsText: String

    static let defaultExcludeTermsText = "Platzhalter, Jingle"

    var calendarFilters: [String] {
        Self.splitCommaList(calendarFilterText)
    }

    var excludeTerms: [String] {
        Self.splitCommaList(excludeTermsText)
    }

    private static func splitCommaList(_ text: String) -> [String] {
        text
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

struct ChurchToolsUser: Equatable, Sendable {
    let id: Int
    let firstName: String
    let lastName: String

    var displayName: String {
        let full = [firstName, lastName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return full.isEmpty ? "User #\(id)" : full
    }
}

struct ChurchToolsEventSummary: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let startDate: String
    let parsedStartDate: Date?
    let calendarId: Int?
    let calendarTitle: String?
    var parsedEndDate: Date?
}

struct ChurchToolsAgendaSongItem: Hashable, Sendable {
    let agendaItemId: Int
    let itemTitle: String
    let note: String
    let songId: Int
    let songTitle: String
    let arrangementId: Int?
    let arrangementName: String?
    let rawKey: String?
    let bpm: Int?
}

struct ChurchToolsKeyResolution: Equatable, Sendable {
    let baseKey: TuneKeySelection
    let baseSource: ChurchToolsKeyResolutionSource
    let noteOverrideKey: TuneKeySelection?
    let noteOverrideSnippet: String?

    var effectiveKey: TuneKeySelection {
        noteOverrideKey ?? baseKey
    }

    var effectiveSource: ChurchToolsKeyResolutionSource {
        noteOverrideKey != nil ? .noteOverride : baseSource
    }
}

struct ChurchToolsParsedSongPreview: Identifiable, Hashable, Sendable {
    var id: Int { agendaItemId }
    let agendaItemId: Int
    let songId: Int
    let arrangementId: Int?
    let title: String
    let arrangementName: String?
    let rawKey: String?
    let formattedNotes: String
    let baseKey: TuneKeySelection
    let baseSource: ChurchToolsKeyResolutionSource
    let noteOverrideKey: TuneKeySelection?
    let noteOverrideSnippet: String?
    var useNoteOverride: Bool

    var resolvedKey: TuneKeySelection {
        if useNoteOverride, let noteOverrideKey {
            return noteOverrideKey
        }
        return baseKey
    }

    var resolvedSource: ChurchToolsKeyResolutionSource {
        if useNoteOverride, noteOverrideKey != nil {
            return .noteOverride
        }
        return baseSource
    }
}
