import AppKit
import SwiftUI

private enum RackTabInspectorMode: String, CaseIterable, Identifiable {
    case plugin = "Plugin"
    case tuning = "Tuning"

    var id: String { rawValue }
}

private struct RackTabPluginSelectionRequest: Identifiable {
    let trackID: UUID
    let insertID: UUID
    let insertTitle: String
    let emptyTitle: String

    var id: String {
        "\(trackID.uuidString)::\(insertID.uuidString)"
    }
}

struct RackTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    @Binding var showsEmbeddedPluginPane: Bool
    let popOutTuningInspector: () -> Void

    @State private var rackInspectorMode: RackTabInspectorMode = .plugin
    @State private var selectedRackTrackID: UUID?
    @State private var selectedRackPluginID: UUID?
    @State private var rackPluginSelectionRequest: RackTabPluginSelectionRequest?

    var body: some View {
        HSplitView {
            rackStripBoard
                .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if showsEmbeddedPluginPane {
                rackInspectorPane
                    .frame(minWidth: 460, idealWidth: 640, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onAppear {
            syncRackSelection()
            refreshEmbeddedPluginPane()
        }
        .onDisappear {
            viewModel.clearEmbeddedPluginEditor()
        }
        .onChange(of: viewModel.tracks) { _, _ in
            syncRackSelection()
            refreshEmbeddedPluginPane()
        }
        .onChange(of: selectedRackTrackID) { _, _ in
            refreshEmbeddedPluginPane()
        }
        .onChange(of: selectedRackPluginID) { _, _ in
            refreshEmbeddedPluginPane()
        }
        .onChange(of: rackInspectorMode) { _, _ in
            refreshEmbeddedPluginPane()
        }
        .onChange(of: showsEmbeddedPluginPane) { _, _ in
            refreshEmbeddedPluginPane()
        }
        .onChange(of: viewModel.isRunning) { _, _ in
            refreshEmbeddedPluginPane()
        }
        .sheet(item: $rackPluginSelectionRequest) { request in
            RackPluginSelectionSheet(
                title: request.insertTitle,
                emptyTitle: request.emptyTitle,
                currentPluginID: currentPluginID(for: request),
                plugins: viewModel.plugins
            ) { newPluginID in
                updatePluginID(
                    trackID: request.trackID,
                    insertID: request.insertID,
                    newValue: newPluginID
                )
            }
        }
    }

    // MARK: Strip board

    private var rackStripBoard: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            HStack(alignment: .top, spacing: 0) {
                ForEach($viewModel.tracks) { $track in
                    rackStrip($track)
                        .frame(width: 188)
                    Hairline(axis: .vertical)
                }

                rackAddTrackColumn
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .background(StudioTheme.background)
    }

    /// Slim ghost strip after the last track: the whole column is the target, and the new
    /// track appears exactly where the button was.
    private var rackAddTrackColumn: some View {
        Button {
            viewModel.addTrack()
            selectedRackTrackID = viewModel.tracks.last?.id
            selectedRackPluginID = nil
        } label: {
            VStack {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(height: 22)
                    .padding(.top, 10)
                Spacer(minLength: 0)
            }
            .frame(width: 40)
            .frame(maxHeight: .infinity)
        }
        .buttonStyle(AddTrackColumnButtonStyle())
        .disabled(viewModel.isSetupLocked)
        .keyboardShortcut("t", modifiers: .command)
        .help("Add Track (⌘T)")
    }

    // MARK: Inspector

    private var rackInspectorPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Picker("Inspector", selection: $rackInspectorMode) {
                    Image(systemName: "dial.medium").help("Plugin Editor").tag(RackTabInspectorMode.plugin)
                    Image(systemName: "tuningfork").help("Tune Control").tag(RackTabInspectorMode.tuning)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                HStack(spacing: 6) {
                    Text(rackInspectorTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(StudioTheme.strongText)
                    if let rackInspectorSubtitle {
                        Text(rackInspectorSubtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(StudioTheme.mutedText)
                    }
                }
                .lineLimit(1)

                Spacer(minLength: 0)

                Button {
                    popOutCurrentInspector()
                } label: {
                    Image(systemName: "macwindow.on.rectangle")
                }
                .buttonStyle(StudioIconButtonStyle())
                .help("Open in Separate Window")
                .disabled(!canPopOutInspector)

                Button {
                    showsEmbeddedPluginPane = false
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .buttonStyle(StudioIconButtonStyle())
                .help("Hide Inspector (⌥⌘I)")
            }
            .padding(.horizontal, 12)
            .frame(height: 40)

            Hairline()

            rackInspectorBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .background(StudioTheme.surface)
    }

    private var rackInspectorTitle: String {
        switch rackInspectorMode {
        case .plugin:
            selectedTrack?.name ?? "Plugin"
        case .tuning:
            "Tune Control"
        }
    }

    private var rackInspectorSubtitle: String? {
        switch rackInspectorMode {
        case .plugin:
            selectedPluginInfo?.name
        case .tuning:
            nil
        }
    }

    @ViewBuilder
    private var rackInspectorBody: some View {
        switch rackInspectorMode {
        case .plugin:
            embeddedPluginBody
        case .tuning:
            tuningInspectorBody
        }
    }

    private var tuningInspectorBody: some View {
        ScrollView {
            TuneControlPane(
                viewModel: viewModel,
                songSummary: selectedTuneSongSummary,
                showMissingInsertHint: true,
                showsEditableSongRows: true
            )
            .padding(StudioTheme.gutter)
        }
    }

    @ViewBuilder
    private var embeddedPluginBody: some View {
        if selectedTrack == nil {
            StudioEmptyState(systemImage: "slider.vertical.3", message: "Add a track to start")
        } else if selectedPlugin == nil {
            StudioEmptyState(systemImage: "square.stack.3d.up", message: "No inserts on this track") {
                if let track = selectedTrack {
                    Button("Add Insert") {
                        addInsert(to: track.id)
                    }
                    .buttonStyle(StudioSecondaryButtonStyle())
                    .disabled(viewModel.isSetupLocked)
                }
            }
        } else if selectedPlugin?.pluginID == nil {
            StudioEmptyState(systemImage: "square.dashed", message: "Empty insert") {
                if let track = selectedTrack, let plugin = selectedPlugin {
                    Button("Choose Plugin…") {
                        openPluginSelection(
                            trackID: track.id,
                            insertID: plugin.id,
                            insertTitle: "Insert",
                            emptyTitle: "None"
                        )
                    }
                    .buttonStyle(StudioSecondaryButtonStyle())
                    .disabled(viewModel.isSetupLocked)
                }
            }
        } else if !viewModel.isRunning {
            StudioEmptyState(systemImage: "power", message: "Editors open while the engine runs") {
                Button {
                    viewModel.startEngine()
                } label: {
                    Label("Start", systemImage: "play.fill")
                }
                .buttonStyle(StudioSecondaryButtonStyle())
                .disabled(viewModel.isBusy || viewModel.isRecovering)
            }
        } else if let session = viewModel.embeddedPluginEditorSession {
            EmbeddedPluginEditorContainer(viewController: session.viewController)
                .background(Color.black.opacity(0.4))
        } else {
            StudioEmptyState(systemImage: "hourglass", message: "Loading editor…")
        }
    }

    // MARK: Strip

    private func rackStrip(_ track: Binding<MultiTrackTrackConfiguration>) -> some View {
        let value = track.wrappedValue
        let isSelectedTrack = selectedTrack?.id == value.id

        return VStack(alignment: .leading, spacing: 0) {
            rackStripHeader(track, value: value)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 2) {
                rackLayoutControl(track, value: value)
                rackInputControl(track)
                rackOutputControl(track)
                rackModeControl(track)
                rackRoutingRow(label: "Rec") {
                    StudioInlinePicker(options: RecordingSource.allCases, selection: track.recordingSource, title: { $0.rawValue })
                    Button {
                        track.wrappedValue.isRecordArmed.toggle()
                    } label: {
                        Text("R")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 22, height: 18)
                            .foregroundStyle(value.isRecordArmed ? .white : StudioTheme.secondaryText)
                            .background(value.isRecordArmed ? StudioTheme.danger : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help(value.isRecordArmed ? "Disarm Recording" : "Arm for Recording")
                }
                .disabled(!value.isEnabled || viewModel.recordingPhase != .idle)
                if value.isRecordArmed {
                    rackRoutingRow(label: "MP3") {
                        StudioInlinePicker(
                            options: [nil] + RecordingSettings.bitrates.map(Optional.some),
                            selection: track.recordingBitrate,
                            title: { recordingBitrateTitle($0) }
                        )
                        .help("Use Setup defaults or override this track’s bitrate")
                    }
                    .disabled(!value.isEnabled || viewModel.recordingPhase != .idle)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .opacity(value.isEnabled ? 1 : 0.45)

            Hairline()

            rackInsertSection(track, value: value)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .opacity(value.isEnabled ? 1 : 0.45)

            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(isSelectedTrack ? Color.white.opacity(0.025) : Color.clear)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(isSelectedTrack ? StudioTheme.accent : .clear)
                .frame(height: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectTrack(value)
        }
        .contextMenu {
            trackActionsMenu(value)
        }
    }

    private func recordingBitrateTitle(_ bitrate: Int?) -> String {
        let settings = viewModel.recordingSettings
        if let bitrate {
            return settings.mode == .vbr ? "\(bitrate) kbps CBR" : "\(bitrate) kbps"
        }
        let label = settings.mode == .vbr ? "VBR \(settings.vbrQuality)" : "\(settings.bitrate) kbps"
        return "Auto · " + label
    }

    private func selectTrack(_ value: MultiTrackTrackConfiguration) {
        selectedRackTrackID = value.id
        if selectedPlugin(for: value) == nil {
            selectedRackPluginID = value.plugins.first?.id
        }
    }

    private func rackStripHeader(
        _ track: Binding<MultiTrackTrackConfiguration>,
        value: MultiTrackTrackConfiguration
    ) -> some View {
        HStack(spacing: 2) {
            TextField("Track name", text: track.name)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(value.isEnabled ? StudioTheme.strongText : StudioTheme.mutedText)
                .disabled(viewModel.isSetupLocked)

            Button {
                track.wrappedValue.isEnabled.toggle()
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(StudioIconButtonStyle(size: 22, tint: StudioTheme.mutedText, isActive: value.isEnabled))
            .help(value.isEnabled ? "Disable Track" : "Enable Track")
            .disabled(viewModel.isSetupLocked)

            Menu {
                trackActionsMenu(value)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StudioTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Track Actions")
        }
    }

    @ViewBuilder
    private func trackActionsMenu(_ value: MultiTrackTrackConfiguration) -> some View {
        Button {
            viewModel.copyTrackProcessing(from: value.id)
        } label: {
            Label("Copy Effects", systemImage: "doc.on.doc")
        }
        Button {
            viewModel.pasteTrackProcessing(to: value.id)
            if selectedRackTrackID == value.id {
                selectedRackPluginID = viewModel.tracks.first(where: { $0.id == value.id })?.plugins.first?.id
            }
        } label: {
            Label("Paste Effects", systemImage: "doc.on.clipboard")
        }
        .disabled(!viewModel.canPasteTrackProcessing(to: value.id))

        Divider()

        Button {
            saveChainPreset(for: value.id)
        } label: {
            Label("Save Chain Preset…", systemImage: "square.and.arrow.down")
        }
        Button {
            loadChainPreset(for: value.id) {
                if selectedRackTrackID == value.id {
                    selectedRackPluginID = viewModel.tracks.first(where: { $0.id == value.id })?.plugins.first?.id
                }
            }
        } label: {
            Label("Load Chain Preset…", systemImage: "folder")
        }
        .disabled(viewModel.isSetupLocked)

        Divider()

        Button {
            saveParameterPreset(for: value.id)
        } label: {
            Label("Save Parameter Preset…", systemImage: "slider.horizontal.3")
        }
        .disabled(!value.hasPlugins)
        Button {
            loadParameterPreset(for: value.id) {
                if selectedRackTrackID == value.id {
                    selectedRackPluginID = viewModel.tracks.first(where: { $0.id == value.id })?.plugins.first?.id
                }
            }
        } label: {
            Label("Load Parameter Preset…", systemImage: "slider.horizontal.below.square.and.square.filled")
        }
        .disabled(!value.hasPlugins)

        Divider()

        Button(role: .destructive) {
            viewModel.removeTrack(id: value.id)
            syncRackSelection()
        } label: {
            Label("Remove Track", systemImage: "trash")
        }
        .disabled(viewModel.isSetupLocked)
    }

    // MARK: Routing rows

    private func rackLayoutControl(
        _ track: Binding<MultiTrackTrackConfiguration>,
        value: MultiTrackTrackConfiguration
    ) -> some View {
        Picker("Layout", selection: track.layout) {
            ForEach(TrackChannelLayout.allCases) { layout in
                Text(layout.title).tag(layout)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .disabled(viewModel.isSetupLocked)
        .padding(.bottom, 4)
        .onChange(of: track.wrappedValue.layout) { _, _ in
            viewModel.sanitizeTrack(id: value.id)
        }
    }

    private func rackInputControl(_ track: Binding<MultiTrackTrackConfiguration>) -> some View {
        let value = track.wrappedValue
        let channels = viewModel.availableInputStartChannels(for: value)
        let isInvalid = !viewModel.inputRoutingIsValid(for: value)
        return rackRoutingRow(label: "In", isInvalid: isInvalid, invalidHelp: "Input channels unavailable on this interface") {
            StudioInlinePicker(
                options: channels,
                selection: track.inputStartChannel,
                title: { channelLabel(startChannel: $0, layout: value.layout) },
                tint: isInvalid ? StudioTheme.warning : StudioTheme.strongText
            )
            .disabled(viewModel.isSetupLocked || channels.isEmpty)
        }
    }

    private func rackOutputControl(_ track: Binding<MultiTrackTrackConfiguration>) -> some View {
        let value = track.wrappedValue
        let channels = viewModel.availableOutputStartChannels(for: value)
        let isInvalid = !viewModel.outputRoutingIsValid(for: value)
        let invalidHelp = value.isOutputAssigned
            ? "Output overlaps another track or is unavailable"
            : "No free output channels. Free one on another track, then pick it here."
        // 0 stands for "no output" in the menu only; picking a channel assigns it.
        let selection = Binding<Int>(
            get: { track.wrappedValue.isOutputAssigned ? track.wrappedValue.outputStartChannel : 0 },
            set: { newValue in
                guard newValue >= 1 else { return }
                track.wrappedValue.outputStartChannel = newValue
                track.wrappedValue.isOutputAssigned = true
            }
        )
        return rackRoutingRow(label: "Out", isInvalid: isInvalid, invalidHelp: invalidHelp) {
            StudioInlinePicker(
                options: value.isOutputAssigned ? channels : [0] + channels,
                selection: selection,
                title: { $0 == 0 ? "—" : channelLabel(startChannel: $0, layout: value.layout) },
                tint: isInvalid ? StudioTheme.warning : StudioTheme.strongText
            )
            .disabled(viewModel.isSetupLocked || channels.isEmpty)
        }
    }

    private func rackModeControl(_ track: Binding<MultiTrackTrackConfiguration>) -> some View {
        rackRoutingRow(label: "Mode") {
            VStack(alignment: .trailing, spacing: 0) {
                StudioInlinePicker(
                    options: TrackLatencyClass.allCases,
                    selection: track.latencyClass,
                    title: { $0.title }
                )
                .disabled(viewModel.isSetupLocked)
            }
        } trailing: {
            Text(viewModel.latencyReadout(for: track.wrappedValue))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(StudioTheme.mutedText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private func channelLabel(startChannel: Int, layout: TrackChannelLayout) -> String {
        switch layout {
        case .mono:
            return "\(startChannel)"
        case .stereo:
            let secondChannel = startChannel < Int.max ? startChannel + 1 : startChannel
            return "\(startChannel)–\(secondChannel)"
        }
    }

    private func rackRoutingRow<Content: View, Trailing: View>(
        label: String,
        isInvalid: Bool = false,
        invalidHelp: String = "",
        @ViewBuilder content: () -> Content,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(isInvalid ? StudioTheme.warning : StudioTheme.mutedText)
                    .frame(width: 34, alignment: .leading)
                content()
                Spacer(minLength: 0)
                if isInvalid {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(StudioTheme.warning)
                        .help(invalidHelp)
                }
            }
            .frame(height: 22)
            HStack {
                Spacer().frame(width: 40)
                trailing()
            }
        }
    }

    // MARK: Inserts

    private func rackInsertSection(
        _ track: Binding<MultiTrackTrackConfiguration>,
        value: MultiTrackTrackConfiguration
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(track.plugins.enumerated()), id: \.element.id) { index, plugin in
                RackInsertRow(
                    index: index,
                    title: pluginSelectionTitle(for: plugin.wrappedValue.pluginID, emptyTitle: "Empty"),
                    isLoaded: plugin.wrappedValue.pluginID != nil,
                    isSelected: selectedRackTrackID == value.id && selectedRackPluginID == plugin.wrappedValue.id,
                    isLocked: viewModel.isSetupLocked,
                    canMoveUp: index > 0,
                    canMoveDown: index < value.plugins.count - 1,
                    canOpenEditor: viewModel.canOpenPluginEditor(for: plugin.wrappedValue),
                    onSelect: {
                        selectedRackTrackID = value.id
                        selectedRackPluginID = plugin.wrappedValue.id
                    },
                    onChoose: {
                        selectedRackTrackID = value.id
                        selectedRackPluginID = plugin.wrappedValue.id
                        openPluginSelection(
                            trackID: value.id,
                            insertID: plugin.wrappedValue.id,
                            insertTitle: "Insert \(index + 1)",
                            emptyTitle: "None"
                        )
                    },
                    onMove: { direction in
                        let pluginID = plugin.wrappedValue.id
                        viewModel.movePluginInsert(trackID: value.id, pluginID: pluginID, direction: direction)
                        selectedRackTrackID = value.id
                        selectedRackPluginID = pluginID
                    },
                    onOpenEditor: {
                        viewModel.openPluginEditor(for: value.id, pluginID: plugin.wrappedValue.id)
                    },
                    onRemove: {
                        removeInsert(trackID: value.id, pluginID: plugin.wrappedValue.id, index: index)
                    }
                )
            }

            Button {
                addInsert(to: value.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 14)
                    Text("Insert")
                        .font(.system(size: 11))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(StudioTheme.mutedText)
                .padding(.horizontal, 6)
                .frame(height: 24)
            }
            .buttonStyle(StudioRowButtonStyle())
            .disabled(viewModel.isSetupLocked)
            .help("Add Insert")
        }
    }

    private func addInsert(to trackID: UUID) {
        viewModel.addPluginInsert(to: trackID)
        selectedRackTrackID = trackID
        selectedRackPluginID = viewModel.tracks.first(where: { $0.id == trackID })?.plugins.last?.id
    }

    private func removeInsert(trackID: UUID, pluginID: UUID, index: Int) {
        viewModel.removePluginInsert(trackID: trackID, pluginID: pluginID)
        selectedRackTrackID = trackID
        let remainingPlugins = viewModel.tracks.first(where: { $0.id == trackID })?.plugins ?? []
        if remainingPlugins.isEmpty {
            selectedRackPluginID = nil
        } else {
            selectedRackPluginID = remainingPlugins[min(index, remainingPlugins.count - 1)].id
        }
    }

    private var selectedTuneSongSummary: String? {
        guard let selectedIndex = viewModel.selectedTuneSongIndex else { return nil }
        return "\(selectedIndex + 1) / \(viewModel.tuneSongs.count) · \(viewModel.selectedTuneSongKeyTitle)"
    }

}

private extension RackTabView {
    func syncRackSelection() {
        guard !viewModel.tracks.isEmpty else {
            selectedRackTrackID = nil
            selectedRackPluginID = nil
            return
        }

        if selectedTrack == nil {
            selectedRackTrackID = viewModel.tracks.first?.id
        }

        if let track = selectedTrack {
            if let pluginID = selectedRackPluginID,
               track.plugins.contains(where: { $0.id == pluginID }) {
                return
            }
            selectedRackPluginID = track.plugins.first?.id
        }
    }

    private var selectedTrack: MultiTrackTrackConfiguration? {
        if let selectedRackTrackID,
           let track = viewModel.tracks.first(where: { $0.id == selectedRackTrackID }) {
            return track
        }
        return viewModel.tracks.first
    }

    private var selectedPlugin: MultiTrackTrackConfiguration.PluginInsert? {
        guard let track = selectedTrack else { return nil }
        if let selectedRackPluginID,
           let plugin = track.plugins.first(where: { $0.id == selectedRackPluginID }) {
            return plugin
        }
        return track.plugins.first
    }

    private func selectedPlugin(for track: MultiTrackTrackConfiguration) -> MultiTrackTrackConfiguration.PluginInsert? {
        if selectedRackTrackID == track.id,
           let selectedRackPluginID,
           let plugin = track.plugins.first(where: { $0.id == selectedRackPluginID }) {
            return plugin
        }
        return track.plugins.first
    }

    private var selectedPluginInfo: AudioUnitPluginInfo? {
        guard let pluginID = selectedPlugin?.pluginID else { return nil }
        return viewModel.plugins.first(where: { $0.id == pluginID })
    }

    private func openPluginSelection(
        trackID: UUID,
        insertID: UUID,
        insertTitle: String,
        emptyTitle: String
    ) {
        rackPluginSelectionRequest = RackTabPluginSelectionRequest(
            trackID: trackID,
            insertID: insertID,
            insertTitle: insertTitle,
            emptyTitle: emptyTitle
        )
    }

    private func currentPluginID(for request: RackTabPluginSelectionRequest) -> String? {
        guard let track = viewModel.tracks.first(where: { $0.id == request.trackID }),
              let insert = track.plugins.first(where: { $0.id == request.insertID }) else {
            return nil
        }

        return insert.pluginID
    }

    private func updatePluginID(trackID: UUID, insertID: UUID, newValue: String?) {
        guard !viewModel.isSetupLocked,
              let trackIndex = viewModel.tracks.firstIndex(where: { $0.id == trackID }),
              let pluginIndex = viewModel.tracks[trackIndex].plugins.firstIndex(where: { $0.id == insertID }) else {
            return
        }

        viewModel.tracks[trackIndex].plugins[pluginIndex].selectPlugin(newValue)
        selectedRackTrackID = trackID
        selectedRackPluginID = viewModel.tracks[trackIndex].plugins[pluginIndex].id
        refreshEmbeddedPluginPane()
    }

    private func refreshEmbeddedPluginPane() {
        guard showsEmbeddedPluginPane, rackInspectorMode == .plugin else {
            viewModel.clearEmbeddedPluginEditor()
            return
        }
        guard let track = selectedTrack, let plugin = selectedPlugin, plugin.pluginID != nil else {
            viewModel.clearEmbeddedPluginEditor()
            return
        }

        viewModel.showEmbeddedPluginEditor(for: track.id, pluginID: plugin.id)
    }

    private var canPopOutInspector: Bool {
        switch rackInspectorMode {
        case .plugin:
            return viewModel.embeddedPluginEditorSession != nil
        case .tuning:
            return true
        }
    }

    private func popOutCurrentInspector() {
        switch rackInspectorMode {
        case .plugin:
            viewModel.popOutEmbeddedPluginEditor()
        case .tuning:
            popOutTuningInspector()
        }
    }

    private func saveChainPreset(for trackID: UUID) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.directoryURL = try? viewModel.chainPresetsDirectoryURL()
        panel.nameFieldStringValue = viewModel.suggestedChainPresetFilename(for: trackID)

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        Task {
            do {
                try await viewModel.saveChainPreset(for: trackID, to: url)
            } catch {
                viewModel.statusMessage = error.localizedDescription
            }
        }
    }

    private func loadChainPreset(for trackID: UUID, onLoaded: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = try? viewModel.chainPresetsDirectoryURL()

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        Task {
            do {
                try await viewModel.loadChainPreset(for: trackID, from: url)
                onLoaded()
            } catch {
                viewModel.statusMessage = error.localizedDescription
            }
        }
    }

    private func saveParameterPreset(for trackID: UUID) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.directoryURL = try? viewModel.parameterPresetsDirectoryURL()
        panel.nameFieldStringValue = viewModel.suggestedParameterPresetFilename(for: trackID)

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        Task {
            do {
                try await viewModel.saveParameterPreset(for: trackID, to: url)
            } catch {
                viewModel.statusMessage = error.localizedDescription
            }
        }
    }

    private func loadParameterPreset(for trackID: UUID, onLoaded: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = try? viewModel.parameterPresetsDirectoryURL()

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        Task {
            do {
                try await viewModel.loadParameterPreset(for: trackID, from: url)
                onLoaded()
            } catch {
                viewModel.statusMessage = error.localizedDescription
            }
        }
    }

    private func pluginSelectionTitle(for pluginID: String?, emptyTitle: String) -> String {
        guard let pluginID,
              let plugin = viewModel.plugins.first(where: { $0.id == pluginID }) else {
            return emptyTitle
        }

        return plugin.name
    }
}

private struct RackInsertRow: View {
    let index: Int
    let title: String
    let isLoaded: Bool
    let isSelected: Bool
    let isLocked: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let canOpenEditor: Bool
    let onSelect: () -> Void
    let onChoose: () -> Void
    let onMove: (Int) -> Void
    let onOpenEditor: () -> Void
    let onRemove: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text("\(index + 1)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(isSelected ? StudioTheme.accent : StudioTheme.mutedText)
                .frame(width: 14)

            Button(action: onChoose) {
                Text(title)
                    .font(.system(size: 12, weight: isLoaded ? .medium : .regular))
                    .foregroundStyle(isLoaded ? StudioTheme.strongText : StudioTheme.mutedText)
                    .italic(!isLoaded)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isLocked)
            .help(isLoaded ? "Replace Plugin" : "Choose Plugin")

            if isHovering {
                HStack(spacing: 0) {
                    if !isLocked {
                        iconButton("chevron.up", help: "Move Up") { onMove(-1) }
                            .disabled(!canMoveUp)
                        iconButton("chevron.down", help: "Move Down") { onMove(1) }
                            .disabled(!canMoveDown)
                    }
                    if isLoaded {
                        iconButton("macwindow.on.rectangle", help: "Open Editor Window", action: onOpenEditor)
                            .disabled(!canOpenEditor)
                    }
                    if !isLocked {
                        iconButton("xmark", help: "Remove Insert", action: onRemove)
                    }
                }
            } else {
                Circle()
                    .fill(isLoaded ? StudioTheme.accent : Color.clear)
                    .frame(width: 5, height: 5)
                    .padding(.trailing, 4)
            }
        }
        .padding(.leading, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                .fill(isSelected ? StudioTheme.accent.opacity(0.12) : (isHovering ? StudioTheme.hover : .clear))
        )
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isSelected ? StudioTheme.accent : .clear)
                .frame(width: 2)
                .padding(.vertical, 5)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button(isLoaded ? "Replace Plugin…" : "Choose Plugin…", action: onChoose).disabled(isLocked)
            if isLoaded {
                Button("Open Editor Window", action: onOpenEditor).disabled(!canOpenEditor)
            }
            Divider()
            Button("Move Up") { onMove(-1) }.disabled(isLocked || !canMoveUp)
            Button("Move Down") { onMove(1) }.disabled(isLocked || !canMoveDown)
            Divider()
            Button("Remove Insert", role: .destructive, action: onRemove).disabled(isLocked)
        }
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .semibold))
        }
        .buttonStyle(StudioIconButtonStyle(size: 20, tint: StudioTheme.mutedText))
        .help(help)
    }
}

private struct AddTrackColumnButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AddTrackColumnBody(configuration: configuration)
    }
}

private struct AddTrackColumnBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .foregroundStyle(isEnabled ? (isHovering ? StudioTheme.strongText : StudioTheme.mutedText) : StudioTheme.mutedText.opacity(0.4))
            .background(isEnabled && (isHovering || configuration.isPressed) ? StudioTheme.hover : Color.clear)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
    }
}
