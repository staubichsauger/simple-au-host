import AppKit
import SwiftUI

private enum MultiTrackWorkspaceTab: String, CaseIterable, Identifiable {
    case perform = "Perform"
    case rack = "Rack"
    case show = "Show"
    case setup = "Setup"

    var id: String { rawValue }
}

private struct PendingSessionLoadRequest {
    let url: URL
    let sessionName: String
}

struct MultiTrackView: View {
    @StateObject private var viewModel = MultiTrackViewModel()
    let closeCoordinator: AppCloseCoordinator
    @State private var selectedTab: MultiTrackWorkspaceTab = .rack
    @State private var showsDiagnostics = true
    @AppStorage("rackInspectorVisible") private var showsEmbeddedPluginPane = true
    @State private var pendingSessionLoadRequest: PendingSessionLoadRequest?
    @State private var showsNewSessionConfirmation = false
    @State private var tuningPopoutPanel: NSPanel?
    @State private var tuningPopoutCloseObserver: NSObjectProtocol?

    init(closeCoordinator: AppCloseCoordinator) {
        self.closeCoordinator = closeCoordinator
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Hairline()
            workspaceBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(StudioTheme.background.ignoresSafeArea())
        .tint(StudioTheme.accent)
        .preferredColorScheme(.dark)
        .task {
            selectedTab = viewModel.launchesIntoPerformViewOnStartup ? .perform : .rack
            viewModel.checkLastExit()
            configureCloseHandling()
            await viewModel.loadAsync()
            if !viewModel.resumeAfterCrash() {
                await viewModel.applyStartupSessionPreferenceIfNeededAsync()
                viewModel.applyStartupEnginePreferenceIfNeeded()
            }
            updateTelemetryPublishing()
        }
        .onChange(of: selectedTab) { _, _ in
            updateTelemetryPublishing()
            if selectedTab != .rack {
                viewModel.clearEmbeddedPluginEditor()
            }
        }
        .onChange(of: showsDiagnostics) { _, _ in
            updateTelemetryPublishing()
        }
        .onChange(of: viewModel.isRunning) { _, _ in
            updateTelemetryPublishing()
        }
        .onDisappear {
            viewModel.setTelemetryPublishingEnabled(false)
            viewModel.clearEmbeddedPluginEditor()
            if let observer = tuningPopoutCloseObserver {
                NotificationCenter.default.removeObserver(observer)
                tuningPopoutCloseObserver = nil
            }
            tuningPopoutPanel?.contentViewController = nil
            tuningPopoutPanel?.close()
            tuningPopoutPanel = nil
            closeCoordinator.updateHandler(nil)
        }
        .alert("Unsaved Changes", isPresented: Binding(
            get: { pendingSessionLoadRequest != nil },
            set: { isPresented in
                if !isPresented {
                    pendingSessionLoadRequest = nil
                }
            }
        )) {
            Button("Cancel", role: .cancel) {
                pendingSessionLoadRequest = nil
            }

            Button("Load", role: .destructive) {
                if let request = pendingSessionLoadRequest {
                    performSessionLoad(from: request.url)
                }
                pendingSessionLoadRequest = nil
            }
        } message: {
            Text("Load \"\(pendingSessionLoadRequest?.sessionName ?? "this show")\"? Unsaved changes will be lost.")
        }
        .alert("Unsaved Changes", isPresented: $showsNewSessionConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("New Show", role: .destructive) {
                performCreateNewSession()
            }
        } message: {
            Text("Start a new show? Unsaved changes will be lost.")
        }
        .alert(
            "Audio Device Unavailable",
            isPresented: Binding(
                get: { viewModel.sessionDeviceResolutionAlert != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.sessionDeviceResolutionAlert = nil
                    }
                }
            ),
            presenting: viewModel.sessionDeviceResolutionAlert
        ) { _ in
            Button("Retry") {
                viewModel.retrySessionDeviceResolution()
            }
            Button("Cancel", role: .cancel) {
                viewModel.sessionDeviceResolutionAlert = nil
            }
        } message: { alert in
            Text(alert.message)
        }
        .modifier(EngineStartFailureAlertModifier(viewModel: viewModel))
        .modifier(RecoveredSessionAlertModifier(viewModel: viewModel))
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                sessionTitleView
                sessionFileActions
                    .preventsWindowDrag()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            workspaceTabButtons
                .preventsWindowDrag()

            HStack(spacing: 10) {
                engineStatusView
                RecordingTransport(viewModel: viewModel)
                    .preventsWindowDrag()
                if selectedTab == .rack {
                    Button {
                        showsEmbeddedPluginPane.toggle()
                    } label: {
                        Image(systemName: "sidebar.right")
                    }
                    .buttonStyle(StudioIconButtonStyle(isActive: showsEmbeddedPluginPane))
                    .preventsWindowDrag()
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help(showsEmbeddedPluginPane ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
                }
                startStopButton
                    .preventsWindowDrag()
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        // Leading inset clears the window's traffic-light buttons; the bar doubles as the title bar.
        .padding(.leading, 78)
        .padding(.trailing, 10)
        .frame(height: 34)
    }

    private var sessionTitleView: some View {
        HStack(spacing: 6) {
            Text(viewModel.currentSessionName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(StudioTheme.strongText)
                .lineLimit(1)
                .truncationMode(.middle)
            if viewModel.hasUnsavedChanges {
                Circle()
                    .fill(StudioTheme.secondaryText)
                    .frame(width: 6, height: 6)
                    .help("Unsaved changes")
            }
        }
    }

    private var sessionFileActions: some View {
        HStack(spacing: 0) {
            Button(action: requestCreateNewSession) {
                Image(systemName: "doc.badge.plus")
            }
            .help("New Show (⌘N)")
            .keyboardShortcut("n", modifiers: .command)
            .disabled(viewModel.isSetupLocked)

            Button(action: openSessionPanel) {
                Image(systemName: "folder")
            }
            .help("Open Show… (⌘O)")
            .keyboardShortcut("o", modifiers: .command)
            .disabled(viewModel.isSetupLocked)

            Button(action: saveCurrentSession) {
                Image(systemName: "square.and.arrow.down")
            }
            .help("Save Show (⌘S)")
            .keyboardShortcut("s", modifiers: .command)

            Button {
                _ = saveSessionAs()
            } label: {
                Image(systemName: "square.and.arrow.down.on.square")
            }
            .help("Save Show As… (⇧⌘S)")
            .keyboardShortcut("s", modifiers: [.command, .shift])
        }
        .buttonStyle(StudioIconButtonStyle())
    }

    private var workspaceTabButtons: some View {
        HStack(spacing: 2) {
            ForEach(MultiTrackWorkspaceTab.allCases) { tab in
                workspaceTabButton(for: tab)
            }
        }
        .fixedSize()
    }

    private func workspaceTabButton(for tab: MultiTrackWorkspaceTab) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            Text(tab.rawValue)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? StudioTheme.strongText : StudioTheme.mutedText)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(isSelected ? StudioTheme.accent : .clear)
                        .frame(height: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var engineStatusView: some View {
        HStack(spacing: 6) {
            StatusDot(color: engineStatusColor)
            // Always the latest message (it reads "Running" after start), so live failures such
            // as rejected presets stay visible; the light carries the engine state.
            Text(viewModel.statusMessage.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: 240, alignment: .trailing)
        .help(viewModel.statusMessage)
    }

    private var engineStatusColor: Color {
        if viewModel.isRecovering { return StudioTheme.warning }
        if viewModel.isRunning {
            return viewModel.audioDropoutCount > 0 ? StudioTheme.warning : StudioTheme.success
        }
        return StudioTheme.mutedText
    }

    /// Also true while the app brings the audio back, so the operator can stop that.
    private var isEngineOn: Bool { viewModel.isRunning || viewModel.isRecovering }

    private var startStopButton: some View {
        Button {
            viewModel.toggleStartStop()
        } label: {
            Image(systemName: isEngineOn ? "stop.fill" : "play.fill")
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                        .fill(isEngineOn ? StudioTheme.danger.opacity(0.18) : StudioTheme.success.opacity(0.18))
                )
                .foregroundStyle(isEngineOn ? StudioTheme.danger : StudioTheme.success)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEngineOn && viewModel.isBusy)
        .opacity(!isEngineOn && viewModel.isBusy ? 0.4 : 1)
        .help(isEngineOn ? "Stop Engine" : "Start Engine")
    }

    @ViewBuilder
    private var workspaceBody: some View {
        switch selectedTab {
        case .perform:
            PerformTabView(
                viewModel: viewModel,
                requestSessionLoad: { requestSessionLoad(from: $0) }
            )
        case .rack:
            RackTabView(
                viewModel: viewModel,
                showsEmbeddedPluginPane: $showsEmbeddedPluginPane,
                popOutTuningInspector: popOutTuningInspector
            )
        case .show:
            ShowTabView(
                viewModel: viewModel,
                showsDiagnostics: $showsDiagnostics,
                requestSessionLoad: { requestSessionLoad(from: $0) }
            )
        case .setup:
            SetupTabView(
                viewModel: viewModel,
                chooseStartupSessionPanel: chooseStartupSessionPanel
            )
        }
    }

    private func popOutTuningInspector() {
        if let existing = tuningPopoutPanel {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let tuningView = TuningPopoutView(viewModel: viewModel)
        let hostingController = NSHostingController(rootView: tuningView)
        hostingController.preferredContentSize = NSSize(width: 480, height: 600)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Tune Control"
        panel.contentViewController = hostingController
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.center()
        panel.makeKeyAndOrderFront(nil)

        tuningPopoutPanel = panel
        if let existingObserver = tuningPopoutCloseObserver {
            NotificationCenter.default.removeObserver(existingObserver)
        }
        tuningPopoutCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak panel] _ in
            Task { @MainActor in
                panel?.contentViewController = nil
                if tuningPopoutPanel === panel {
                    if let observer = tuningPopoutCloseObserver {
                        NotificationCenter.default.removeObserver(observer)
                        tuningPopoutCloseObserver = nil
                    }
                    tuningPopoutPanel = nil
                }
            }
        }
    }

    private func updateTelemetryPublishing() {
        let shouldPublishTelemetry = viewModel.isRunning && selectedTab == .show && showsDiagnostics
        viewModel.setTelemetryPublishingEnabled(shouldPublishTelemetry)
    }

    private func openSessionPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.simpleAUHostMultiTrackSession, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = try? viewModel.managedSessionsDirectoryURL()

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        requestSessionLoad(from: url)
    }

    private func chooseStartupSessionPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.simpleAUHostMultiTrackSession, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = try? viewModel.managedSessionsDirectoryURL()

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        viewModel.setStartupSpecificSessionURL(url)
    }

    private func configureCloseHandling() {
        closeCoordinator.updateHandler(
            .init(
                hasUnsavedChanges: { viewModel.hasUnsavedChangesIncludingLivePlugins() },
                documentName: { viewModel.currentSessionName },
                save: { saveCurrentSessionForClose() },
                finishRecordingIfNeeded: { completion in
                    guard viewModel.recordingPhase != .idle else { return false }
                    viewModel.stopRecordingByOperator()
                    viewModel.controller.recorder.finishBeforeExit(completion)
                    return true
                },
                willTerminate: { viewModel.prepareForNormalExit() }
            )
        )
    }

    @discardableResult
    private func saveCurrentSessionForClose() -> Bool {
        do {
            if viewModel.hasStoredSessionFile {
                try viewModel.saveSession()
                return true
            }
            return saveSessionAs()
        } catch {
            viewModel.statusMessage = error.localizedDescription
            presentErrorAlert(error)
            return false
        }
    }

    private func saveCurrentSession() {
        Task {
            if viewModel.hasStoredSessionFile {
                do {
                    try await viewModel.saveSessionAsync()
                } catch {
                    viewModel.statusMessage = error.localizedDescription
                }
            } else {
                _ = saveSessionAs()
            }
        }
    }

    @discardableResult
    private func saveSessionAs() -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.simpleAUHostMultiTrackSession]
        panel.canCreateDirectories = true
        panel.directoryURL = try? viewModel.managedSessionsDirectoryURL()
        panel.nameFieldStringValue = viewModel.suggestedSessionFilename()

        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }

        do {
            try viewModel.saveSession(to: url)
            return true
        } catch {
            viewModel.statusMessage = error.localizedDescription
            presentErrorAlert(error)
            return false
        }
    }

    private func presentErrorAlert(_ error: Error) {
        NSAlert(error: error).runModal()
    }

    private func requestSessionLoad(from url: URL) {
        let sessionName = url.deletingPathExtension().lastPathComponent
        if viewModel.hasUnsavedChanges {
            pendingSessionLoadRequest = PendingSessionLoadRequest(url: url, sessionName: sessionName)
            return
        }

        performSessionLoad(from: url)
    }

    private func requestCreateNewSession() {
        if viewModel.hasUnsavedChanges {
            showsNewSessionConfirmation = true
            return
        }

        performCreateNewSession()
    }

    private func performCreateNewSession() {
        viewModel.createNewSession()
    }

    private func performSessionLoad(from url: URL) {
        Task {
            do {
                try await viewModel.loadSessionAsync(from: url)
            } catch is CancellationError {
                return
            } catch {
                viewModel.statusMessage = error.localizedDescription
            }
        }
    }
}
