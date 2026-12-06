import SwiftUI

struct TuneControlPane: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let songSummary: String?
    let showMissingInsertHint: Bool
    let showsEditableSongRows: Bool

    /// Song whose key editor is expanded inline; at most one at a time.
    @State private var editingKeySongID: UUID?
    @State private var isShowingChurchToolsImport = false
    @FocusState private var focusedSongTitleID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            keySection
            Hairline()
            setlistSection
        }
        .sheet(isPresented: $isShowingChurchToolsImport) {
            ChurchToolsImportSheet(viewModel: viewModel)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.setTuneEnabled(!viewModel.tuneState.isEnabled)
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(StudioIconButtonStyle(tint: StudioTheme.mutedText, isActive: viewModel.tuneState.isEnabled))
            .help(viewModel.tuneState.isEnabled ? "Turn Tune Off" : "Turn Tune On")

            VStack(alignment: .leading, spacing: 1) {
                Text("Tune")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(viewModel.tuneState.isEnabled ? StudioTheme.strongText : StudioTheme.mutedText)
                tunerCountLabel
            }

            Spacer(minLength: 0)

            Button {
                viewModel.triggerTuneKeyPanic()
            } label: {
                Label("Panic", systemImage: "exclamationmark.octagon.fill")
            }
            .buttonStyle(StudioDestructiveButtonStyle())
            .help("Key Panic: reset all tuners to chromatic immediately")
        }
    }

    @ViewBuilder
    private var tunerCountLabel: some View {
        let count = viewModel.configuredTuneInsertCount
        if count == 0 {
            if showMissingInsertHint {
                Text("No tuner plugins loaded")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.warning)
            }
        } else {
            Text(count == 1 ? "1 tuner" : "\(count) tuners")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.mutedText)
        }
    }

    // MARK: Key

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            keyReadout

            TuneKeyControls(
                key: viewModel.tuneState.stagedKey,
                setScaleMode: { viewModel.setTuneScaleMode($0) },
                setAccidental: { viewModel.setTuneAccidental($0) },
                setNoteLetter: { viewModel.setTuneNoteLetter($0) }
            )
        }
    }

    /// Applied key, and — when it differs — the staged key it will become.
    private var keyReadout: some View {
        let isPending = viewModel.canApplyStagedTuneKey
        return HStack(alignment: .center, spacing: 12) {
            Text(viewModel.appliedTuneKeyTitle)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(isPending ? StudioTheme.secondaryText : StudioTheme.strongText)
                .help("Applied key")

            if isPending {
                Image(systemName: "arrow.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioTheme.mutedText)
                Text(viewModel.stagedTuneKeyTitle)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(StudioTheme.accent)
                    .help("Staged key")
            }

            Spacer(minLength: 0)

            Button {
                viewModel.saveStagedKeyToSelectedTuneSong()
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(StudioIconButtonStyle())
            .help("Store Staged Key in Selected Song")
            .disabled(!viewModel.canSaveStagedKeyToSelectedTuneSong)

            Button("Apply") {
                viewModel.applyStagedTuneKey()
            }
            .buttonStyle(StudioPrimaryButtonStyle())
            .keyboardShortcut(.return, modifiers: .command)
            .help("Apply Staged Key (⌘↩)")
            .disabled(!isPending)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    // MARK: Setlist

    private var setlistSection: some View {
        StudioSection("Setlist") {
            HStack(spacing: 2) {
                if let songSummary {
                    Text(songSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(StudioTheme.mutedText)
                        .lineLimit(1)
                        .padding(.trailing, 6)
                }

                Button {
                    viewModel.stepTuneSong(direction: -1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .help("Previous Song")
                .disabled(!viewModel.canSelectPreviousTuneSong)

                Button {
                    viewModel.stepTuneSong(direction: 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .help("Next Song")
                .disabled(!viewModel.canSelectNextTuneSong)

                Button {
                    isShowingChurchToolsImport = true
                } label: {
                    Image(systemName: "calendar.badge.plus")
                }
                .help("Import Setlist from ChurchTools…")

                Button(action: addSong) {
                    Image(systemName: "plus")
                }
                .help("Add Song with the Staged Key")
            }
            .buttonStyle(StudioIconButtonStyle(size: 24))
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                if let linkedEvent = viewModel.tuneState.churchToolsEvent {
                    churchToolsLinkedEventBar(linkedEvent)
                }

                if viewModel.tuneSongs.isEmpty {
                    HStack(spacing: 4) {
                        Button(action: addSong) {
                            HStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .bold))
                                Text("Add the first song")
                                    .font(.system(size: 12))
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(StudioTheme.mutedText)
                            .padding(.horizontal, 8)
                            .frame(height: 30)
                        }
                        .buttonStyle(StudioRowButtonStyle())

                        Button("Import from ChurchTools…") {
                            isShowingChurchToolsImport = true
                        }
                        .buttonStyle(StudioSecondaryButtonStyle())
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(viewModel.tuneSongs.enumerated()), id: \.element.id) { index, song in
                            TuneSongRow(
                                viewModel: viewModel,
                                song: song,
                                index: index,
                                isEditable: showsEditableSongRows,
                                isEditingKey: editingKeySongID == song.id,
                                focusedTitleID: $focusedSongTitleID,
                                onToggleKeyEditor: {
                                    editingKeySongID = editingKeySongID == song.id ? nil : song.id
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    private func churchToolsLinkedEventBar(_ event: ChurchToolsLinkedEvent) -> some View {
        let syncedAt = viewModel.churchToolsLastSyncedAt ?? event.lastSyncedAt
        return HStack(spacing: 8) {
            Image(systemName: "calendar")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.accent)

            VStack(alignment: .leading, spacing: 1) {
                Text(event.calendarTitle.map { "\(event.title) · \($0)" } ?? event.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
                if let syncedAt {
                    Text("Synced \(syncedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.mutedText)
                } else {
                    Text("Linked to ChurchTools")
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }

            Spacer(minLength: 0)

            Button {
                viewModel.refreshLinkedChurchToolsSetlist()
            } label: {
                if viewModel.isRefreshingChurchToolsSetlist {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(StudioIconButtonStyle(size: 22))
            .disabled(viewModel.isRefreshingChurchToolsSetlist)
            .help("Refresh Setlist from ChurchTools")

            Button {
                viewModel.unlinkChurchToolsEvent()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(StudioIconButtonStyle(size: 22))
            .help("Unlink ChurchTools Event")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(StudioTheme.control.opacity(0.6))
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func addSong() {
        let id = viewModel.appendTuneSong()
        editingKeySongID = id
        if showsEditableSongRows {
            // Focus after the new row exists in the hierarchy.
            DispatchQueue.main.async {
                focusedSongTitleID = id
            }
        }
    }
}

struct TuneKeyControls: View {
    let key: TuneKeySelection
    let setScaleMode: (TuneScaleMode) -> Void
    let setAccidental: (TuneAccidental) -> Void
    let setNoteLetter: (TuneNoteLetter) -> Void
    /// Smaller cells for editing a song's key inside its setlist row.
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: 8) {
                Picker("Scale", selection: Binding(
                    get: { key.scaleMode },
                    set: { setScaleMode($0) }
                )) {
                    ForEach(TuneScaleMode.allCases) { scaleMode in
                        Text(scaleMode.title).tag(scaleMode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(compact ? .small : .regular)
                .fixedSize(horizontal: compact, vertical: false)

                TuneChoiceStrip {
                    ForEach(TuneAccidental.allCases) { accidental in
                        TuneChoiceButton(
                            title: accidental.title,
                            isSelected: key.accidental == accidental,
                            isEnabled: TuneKeySelection.supports(accidental: accidental, for: key.noteLetter),
                            compact: compact
                        ) {
                            setAccidental(accidental)
                        }
                        .frame(width: compact ? 28 : 34)
                    }
                }
                .fixedSize()
            }

            TuneChoiceStrip {
                ForEach(TuneNoteLetter.allCases) { noteLetter in
                    TuneChoiceButton(
                        title: noteLetter.title,
                        isSelected: key.noteLetter == noteLetter,
                        compact: compact
                    ) {
                        setNoteLetter(noteLetter)
                    }
                }
            }
        }
        .opacity(key.scaleMode == .chromatic ? 0.9 : 1)
    }
}

/// One flat track of adjoining choice cells, like a segmented control with larger targets.
private struct TuneChoiceStrip<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 1) {
            content
        }
        .padding(1)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radius + 1, style: .continuous)
                .fill(StudioTheme.control)
        )
    }
}

struct TuneSongRow: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let song: TuneSongEntry
    let index: Int
    let isEditable: Bool
    let isEditingKey: Bool
    var focusedTitleID: FocusState<UUID?>.Binding
    let onToggleKeyEditor: () -> Void

    @State private var isHovering = false
    @FocusState private var isNotesFocused: Bool

    var body: some View {
        let isSelected = viewModel.tuneState.selectedSongID == song.id

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                selectButton(isSelected: isSelected)
                titleAndNotes(isSelected: isSelected)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isHovering && !isEditingKey {
                    rowActions
                }
                keyButton(isSelected: isSelected)
            }
            .frame(minHeight: 32)

            if isEditingKey {
                keyEditor
            }
        }
        .padding(.leading, 2)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(isSelected ? StudioTheme.accent.opacity(0.08) : (isHovering ? StudioTheme.hover : .clear))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isSelected ? StudioTheme.accent : .clear)
                .frame(width: 2)
        }
        .overlay(alignment: .bottom) { Hairline() }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Select") { viewModel.selectTuneSong(song.id) }
            Button("Edit Key") { onToggleKeyEditor() }
            Button("Duplicate") { viewModel.duplicateTuneSong(song.id) }
            Divider()
            Button("Move Up") { viewModel.moveTuneSong(song.id, direction: -1) }.disabled(index == 0)
            Button("Move Down") { viewModel.moveTuneSong(song.id, direction: 1) }
                .disabled(index >= viewModel.tuneSongs.count - 1)
            Divider()
            Button("Remove", role: .destructive) { viewModel.removeTuneSong(song.id) }
        }
    }

    private func selectButton(isSelected: Bool) -> some View {
        Button {
            viewModel.selectTuneSong(song.id)
        } label: {
            ZStack {
                if isSelected {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(StudioTheme.accent)
                } else {
                    Text("\(index + 1)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Select Song and Apply Its Key")
    }

    @ViewBuilder
    private func titleAndNotes(isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if isEditable {
                TextField(
                    "Song \(index + 1)",
                    text: Binding(
                        get: { song.title },
                        set: { viewModel.updateTuneSongTitle(song.id, title: $0) }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(StudioTheme.strongText)
                .focused(focusedTitleID, equals: song.id)

                if isSelected || isHovering || isEditingKey || isNotesFocused || !song.notes.isEmpty {
                    TextField(
                        "Notes",
                        text: Binding(
                            get: { song.notes },
                            set: { viewModel.updateTuneSongNotes(song.id, notes: $0) }
                        ),
                        axis: .vertical
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.mutedText)
                    .lineLimit(1 ... 3)
                    .focused($isNotesFocused)
                }
            } else {
                Text(viewModel.tuneSongDisplayTitle(for: song, index: index))
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
                if !song.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(song.notes)
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.mutedText)
                        .lineLimit(2)
                }
            }
        }
    }

    private var rowActions: some View {
        HStack(spacing: 0) {
            TuneSongIconButton(systemName: "chevron.up", help: "Move Up") {
                viewModel.moveTuneSong(song.id, direction: -1)
            }
            .disabled(index == 0)

            TuneSongIconButton(systemName: "chevron.down", help: "Move Down") {
                viewModel.moveTuneSong(song.id, direction: 1)
            }
            .disabled(index >= viewModel.tuneSongs.count - 1)

            TuneSongIconButton(systemName: "plus.square.on.square", help: "Duplicate") {
                viewModel.duplicateTuneSong(song.id)
            }

            TuneSongIconButton(systemName: "xmark", help: "Remove") {
                viewModel.removeTuneSong(song.id)
            }
        }
    }

    /// The key with a chevron hinting it opens an inline editor (down = closed, up = open).
    private func keyButton(isSelected: Bool) -> some View {
        let isMissingCTKey = song.churchTools?.keySource == ChurchToolsKeyResolutionSource.none &&
            !(song.churchTools?.keyModifiedLocally ?? false) &&
            song.key.scaleMode == .chromatic

        return Button(action: onToggleKeyEditor) {
            HStack(spacing: 4) {
                if isMissingCTKey {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(StudioTheme.warning)
                }
                Text(song.key.title)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                // Always visible so the key reads as editable; brighter on hover and while open.
                Image(systemName: isEditingKey ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .opacity(isHovering || isEditingKey ? 1 : 0.45)
            }
            .foregroundStyle(
                isMissingCTKey
                    ? StudioTheme.warning
                    : (isSelected || isEditingKey ? StudioTheme.accent : StudioTheme.secondaryText)
            )
            .padding(.horizontal, 6)
            .frame(minWidth: 84, minHeight: 22, alignment: .trailing)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                    .fill(isEditingKey ? StudioTheme.accent.opacity(0.14) : (isHovering ? StudioTheme.control : .clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
            isMissingCTKey
                ? "No key found in ChurchTools — click to set key"
                : (isEditingKey ? "Close Key Editor" : "Edit Key")
        )
    }

    private var keyEditor: some View {
        TuneKeyControls(
            key: song.key,
            setScaleMode: { scaleMode in
                var key = song.key
                key.scaleMode = scaleMode
                viewModel.updateTuneSongKey(song.id, key: key)
            },
            setAccidental: { accidental in
                guard TuneKeySelection.supports(accidental: accidental, for: song.key.noteLetter) else { return }
                var key = song.key
                key.accidental = accidental
                viewModel.updateTuneSongKey(song.id, key: key)
            },
            setNoteLetter: { noteLetter in
                var key = song.key
                key.noteLetter = noteLetter
                key.normalize()
                viewModel.updateTuneSongKey(song.id, key: key)
            },
            compact: true
        )
        .frame(maxWidth: 380, alignment: .leading)
        .padding(.leading, 30)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }
}

private struct TuneChoiceButton: View {
    let title: String
    let isSelected: Bool
    let isEnabled: Bool
    let compact: Bool
    let action: () -> Void

    init(
        title: String,
        isSelected: Bool,
        isEnabled: Bool = true,
        compact: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.compact = compact
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 11 : 13, weight: isSelected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .frame(height: compact ? 20 : 28)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                        .fill(isSelected ? StudioTheme.accent : Color.clear)
                )
                .foregroundStyle(isSelected ? Color(red: 0.05, green: 0.07, blue: 0.09) : StudioTheme.strongText)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.3)
    }
}

private struct TuneSongIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .semibold))
        }
        .buttonStyle(StudioIconButtonStyle(size: 22, tint: StudioTheme.mutedText))
        .help(help)
    }
}
