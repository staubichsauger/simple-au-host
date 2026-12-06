import SwiftUI

struct ChurchToolsImportSheet: View {
    enum DateWindow: String, CaseIterable, Identifiable {
        case upcoming14
        case around30

        var id: String { rawValue }

        var title: String {
            switch self {
            case .upcoming14: "Next 14 days"
            case .around30: "±30 days"
            }
        }

        var daysBack: Int {
            switch self {
            case .upcoming14: 1
            case .around30: 30
            }
        }

        var daysAhead: Int {
            switch self {
            case .upcoming14: 14
            case .around30: 30
            }
        }
    }

    private struct EventsLoadKey: Equatable {
        let window: DateWindow
        let reloadToken: Int
    }

    private struct AgendaLoadKey: Equatable {
        let eventID: Int?
        let reloadToken: Int
    }

    private static let eventDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "E dd.MM. HH:mm"
        return formatter
    }()

    @ObservedObject var viewModel: MultiTrackViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var dateWindow: DateWindow = .upcoming14
    @State private var eventsReloadToken = 0
    @State private var agendaReloadToken = 0
    @State private var openedSessionGeneration: UInt64 = 0
    @State private var events: [ChurchToolsEventSummary] = []
    @State private var selectedEventID: Int?
    @State private var loadedAgendaEventID: Int?
    @State private var loadedAgendaServerOrigin: String?
    @State private var songPreviews: [ChurchToolsParsedSongPreview] = []
    @State private var isLoadingEvents = false
    @State private var isLoadingAgenda = false
    @State private var eventsError: String?
    @State private var agendaError: String?

    private var selectedEvent: ChurchToolsEventSummary? {
        guard let selectedEventID else { return nil }
        return events.first { $0.id == selectedEventID }
    }

    private var canImport: Bool {
        selectedEvent != nil &&
            loadedAgendaEventID == selectedEventID &&
            !songPreviews.isEmpty &&
            !isLoadingAgenda &&
            !isLoadingEvents
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()

            if !viewModel.isChurchToolsConfigured {
                unconfiguredState
            } else {
                contentSplit
            }

            Hairline()
            footer
        }
        .frame(width: 720, height: 480)
        .background(StudioTheme.background)
        .onAppear {
            openedSessionGeneration = viewModel.sessionLoadGeneration
        }
        .task(id: EventsLoadKey(window: dateWindow, reloadToken: eventsReloadToken)) {
            guard viewModel.isChurchToolsConfigured else { return }
            await loadEvents()
        }
        .task(id: AgendaLoadKey(eventID: selectedEventID, reloadToken: agendaReloadToken)) {
            guard let selectedEventID,
                  let event = events.first(where: { $0.id == selectedEventID }) else {
                songPreviews = []
                loadedAgendaEventID = nil
                loadedAgendaServerOrigin = nil
                agendaError = nil
                isLoadingAgenda = false
                return
            }
            await loadAgenda(for: event)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import Setlist from ChurchTools")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(StudioTheme.strongText)
                if !viewModel.churchToolsBaseURLString.isEmpty {
                    Text(viewModel.churchToolsBaseURLString)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }

            Spacer(minLength: 0)

            if viewModel.isChurchToolsConfigured {
                Picker("Range", selection: $dateWindow) {
                    ForEach(DateWindow.allCases) { window in
                        Text(window.title).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()

                Button {
                    eventsReloadToken &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(StudioIconButtonStyle(size: 24))
                .disabled(isLoadingEvents)
                .help("Reload Events")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(StudioTheme.surface)
    }

    // MARK: - Body

    private var unconfiguredState: some View {
        VStack(spacing: 10) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 26))
                .foregroundStyle(StudioTheme.mutedText)
            Text("ChurchTools is not configured yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(StudioTheme.strongText)
            Text("Open the Setup tab and enter your ChurchTools URL and login token.")
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.mutedText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var contentSplit: some View {
        HSplitView {
            eventsColumn
                .frame(minWidth: 230, idealWidth: 260, maxWidth: 320, maxHeight: .infinity)
            agendaColumn
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var eventsColumn: some View {
        VStack(spacing: 0) {
            if isLoadingEvents {
                ProgressView("Loading events…")
                    .controlSize(.small)
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let eventsError {
                VStack(spacing: 8) {
                    Text(eventsError)
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.danger)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        eventsReloadToken &+= 1
                    }
                    .buttonStyle(StudioSecondaryButtonStyle())
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if events.isEmpty {
                Text("No events found in this range.")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(events) { event in
                            eventRow(event)
                        }
                    }
                }
            }
        }
        .background(StudioTheme.background)
    }

    private func eventRow(_ event: ChurchToolsEventSummary) -> some View {
        let isSelected = selectedEventID == event.id
        return Button {
            selectedEventID = event.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(Self.formatEventDate(event))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(isSelected ? StudioTheme.accent : StudioTheme.mutedText)
                    Spacer(minLength: 0)
                    if let calendarTitle = event.calendarTitle, !calendarTitle.isEmpty {
                        Text(calendarTitle)
                            .font(.system(size: 10))
                            .foregroundStyle(StudioTheme.mutedText)
                            .lineLimit(1)
                    }
                }
                Text(event.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? StudioTheme.accent.opacity(0.12) : .clear)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isSelected ? StudioTheme.accent : .clear)
                    .frame(width: 2)
            }
            .overlay(alignment: .bottom) { Hairline() }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var agendaColumn: some View {
        VStack(spacing: 0) {
            if selectedEvent == nil {
                Text("Select an event to preview its songs.")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoadingAgenda {
                ProgressView("Loading agenda…")
                    .controlSize(.small)
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let agendaError {
                Text(agendaError)
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.warning)
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if songPreviews.isEmpty {
                Text("No songs found in this event's agenda.")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(songPreviews.enumerated()), id: \.element.id) { index, song in
                            songPreviewRow(song, index: index)
                        }
                    }
                }
            }
        }
        .background(StudioTheme.surface)
    }

    private func songPreviewRow(_ song: ChurchToolsParsedSongPreview, index: Int) -> some View {
        let isMissingKey = song.resolvedSource == .none
        let agendaItemID = song.agendaItemId

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Text("\(index + 1)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(StudioTheme.mutedText)
                    .frame(width: 18, alignment: .trailing)

                VStack(alignment: .leading, spacing: 1) {
                    Text(song.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(StudioTheme.strongText)
                        .lineLimit(1)
                    if !song.formattedNotes.isEmpty {
                        Text(song.formattedNotes)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.mutedText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        if isMissingKey {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(StudioTheme.warning)
                        }
                        Text(song.resolvedKey.title)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(isMissingKey ? StudioTheme.warning : StudioTheme.accent)
                    }

                    Text(sourceSummary(for: song))
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }

            if let overrideKey = song.noteOverrideKey, let snippet = song.noteOverrideSnippet {
                HStack(spacing: 6) {
                    Toggle(
                        isOn: Binding(
                            get: {
                                songPreviews.first(where: { $0.agendaItemId == agendaItemID })?.useNoteOverride ?? false
                            },
                            set: { newValue in
                                guard let targetIndex = songPreviews.firstIndex(where: { $0.agendaItemId == agendaItemID }) else {
                                    return
                                }
                                songPreviews[targetIndex].useNoteOverride = newValue
                            }
                        )
                    ) {
                        Text("Use note override \"\(snippet)\" → \(overrideKey.title) (arrangement: \(song.baseKey.title))")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.secondaryText)
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }
                .padding(.leading, 26)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func sourceSummary(for song: ChurchToolsParsedSongPreview) -> String {
        switch song.resolvedSource {
        case .noteOverride:
            "from note"
        case .songKey:
            song.arrangementName.map { "CT key · \($0)" } ?? "CT key"
        case .arrangementName:
            song.arrangementName.map { "from \"\($0)\"" } ?? "from arrangement"
        case .none:
            "no key in CT"
        }
    }

    // MARK: - Footer

    private var footer: some View {
        let existingCount = viewModel.tuneSongs.count
        let primaryLabel = existingCount > 0 ? "Replace Setlist" : "Import Setlist"

        return HStack(spacing: 10) {
            if canImport {
                let missingCount = songPreviews.filter { $0.resolvedSource == .none }.count
                let baseSummary = songPreviews.count == 1 ? "1 song" : "\(songPreviews.count) songs"
                let replaceNote = existingCount > 0 ? " · replaces \(existingCount) existing" : ""
                let missingNote = missingCount > 0 ? " · \(missingCount) without key" : ""
                Text("\(baseSummary)\(missingNote)\(replaceNote)")
                    .font(.system(size: 11))
                    .foregroundStyle(missingCount > 0 ? StudioTheme.warning : StudioTheme.mutedText)
            }

            Spacer(minLength: 0)

            Button("Cancel") {
                dismiss()
            }
            .buttonStyle(StudioSecondaryButtonStyle())
            .keyboardShortcut(.cancelAction)

            Button(primaryLabel) {
                guard let selectedEvent, loadedAgendaEventID == selectedEvent.id else { return }
                viewModel.importChurchToolsSetlist(
                    event: selectedEvent,
                    songs: songPreviews,
                    sourceServerOrigin: loadedAgendaServerOrigin,
                    expectedSessionGeneration: openedSessionGeneration
                )
                dismiss()
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .disabled(!canImport)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(StudioTheme.surface)
    }

    // MARK: - Loading

    private func loadEvents() async {
        isLoadingEvents = true
        eventsError = nil
        do {
            let fetched = try await viewModel.fetchUpcomingChurchToolsEvents(
                daysBack: dateWindow.daysBack,
                daysAhead: dateWindow.daysAhead
            )
            guard !Task.isCancelled else { return }
            events = fetched
            isLoadingEvents = false

            if let current = selectedEventID, fetched.contains(where: { $0.id == current }) {
                if loadedAgendaEventID != current {
                    agendaReloadToken &+= 1
                }
            } else if let linkedId = viewModel.tuneState.churchToolsEvent?.eventId,
                      fetched.contains(where: { $0.id == linkedId }) {
                selectedEventID = linkedId
            } else {
                selectedEventID = fetched.first?.id
            }
        } catch {
            guard !Self.isCancellation(error) else { return }
            events = []
            selectedEventID = nil
            loadedAgendaEventID = nil
            loadedAgendaServerOrigin = nil
            songPreviews = []
            eventsError = error.localizedDescription
            isLoadingEvents = false
        }
    }

    private func loadAgenda(for event: ChurchToolsEventSummary) async {
        let targetEventID = event.id
        isLoadingAgenda = true
        agendaError = nil
        loadedAgendaEventID = nil
        loadedAgendaServerOrigin = nil
        songPreviews = []

        do {
            let result = try await viewModel.fetchChurchToolsAgendaPreview(for: event)
            guard !Task.isCancelled, selectedEventID == targetEventID else { return }
            songPreviews = result.previews
            loadedAgendaEventID = targetEventID
            loadedAgendaServerOrigin = result.serverOrigin
            isLoadingAgenda = false
        } catch {
            guard !Self.isCancellation(error), selectedEventID == targetEventID else { return }
            songPreviews = []
            loadedAgendaEventID = nil
            loadedAgendaServerOrigin = nil
            agendaError = error.localizedDescription
            isLoadingAgenda = false
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return false
    }

    private static func formatEventDate(_ event: ChurchToolsEventSummary) -> String {
        guard let date = event.parsedStartDate else {
            return String(event.startDate.prefix(16))
        }
        return eventDateFormatter.string(from: date)
    }
}
