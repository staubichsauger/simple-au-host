import CoreAudio
import SwiftUI

struct SetupTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let chooseStartupSessionPanel: () -> Void

    @State private var isConfirmingTokenReset = false

    private var isLocked: Bool { viewModel.isBusy || viewModel.isRunning }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                audioSection
                latencySection
                RecordingSettingsView(settings: $viewModel.recordingSettings)
                    .disabled(viewModel.recordingPhase != .idle)
                AutoRecordSettingsView(settings: $viewModel.autoRecordSettings, status: viewModel.autoRecordStatus)
                startupSection
                companionSection
                churchToolsSection
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Audio

    private var audioSection: some View {
        StudioSection("Audio") {
            VStack(alignment: .leading, spacing: 12) {
                StudioFormRow("Interface") {
                    HStack(spacing: 6) {
                        Picker("Interface", selection: $viewModel.selectedAudioDeviceID) {
                            ForEach(viewModel.inputDevices) { device in
                                Text(device.displayName).tag(Optional(device.id))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                        .onChange(of: viewModel.selectedAudioDeviceID) { _, _ in
                            viewModel.handleDeviceSelectionChange()
                        }

                        Button {
                            viewModel.load()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(StudioIconButtonStyle())
                        .help("Rescan Devices")
                    }
                }

                StudioFormRow("Buffer size") {
                    HStack(spacing: 8) {
                        if !viewModel.availableBufferSizes.isEmpty {
                            Picker("Buffer size", selection: $viewModel.selectedBufferSize) {
                                ForEach(menuBufferSizes, id: \.self) { size in
                                    Text("\(size)").tag(size)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                            .onChange(of: viewModel.selectedBufferSize) { _, newValue in
                                viewModel.customBufferSizeText = String(newValue)
                            }
                        }

                        Text("or")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.mutedText)

                        FramesField(
                            text: $viewModel.customBufferSizeText,
                            appliedValue: viewModel.selectedBufferSize,
                            apply: viewModel.applyCustomBufferSize
                        )

                        Text(viewModel.bufferSizeHelpText.replacingOccurrences(of: " frames", with: ""))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(StudioTheme.mutedText)
                    }
                }
            }
            .disabled(isLocked)
        }
    }

    /// Hardware sizes plus the active custom size, so the menu always reflects the current value.
    private var menuBufferSizes: [Int] {
        var sizes = viewModel.availableBufferSizes
        if !sizes.contains(viewModel.selectedBufferSize) {
            sizes.append(viewModel.selectedBufferSize)
            sizes.sort()
        }
        return sizes
    }

    // MARK: Latency

    private var latencySection: some View {
        StudioSection("Latency Classes") {
            VStack(alignment: .leading, spacing: 12) {
                StudioFormRow("Realtime") {
                    Text("\(viewModel.selectedBufferSize) frames")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(StudioTheme.secondaryText)
                }

                StudioFormRow("Buffered") {
                    HStack(spacing: 8) {
                        FramesField(
                            text: $viewModel.bufferedInternalBufferText,
                            appliedValue: viewModel.latencyBufferSettings.bufferedFrames,
                            apply: viewModel.applyBufferedInternalBufferSize
                        )
                        addedDelay(.buffered)
                    }
                }

                StudioFormRow("Broadcast/Post") {
                    HStack(spacing: 8) {
                        FramesField(
                            text: $viewModel.broadcastInternalBufferText,
                            appliedValue: viewModel.latencyBufferSettings.broadcastFrames,
                            apply: viewModel.applyBroadcastInternalBufferSize
                        )
                        addedDelay(.broadcast)
                    }
                }

                StudioFormRow("Broadcast preroll") {
                    Picker(
                        "Broadcast preroll",
                        selection: Binding(
                            get: { viewModel.broadcastPrerollMultiplier },
                            set: { viewModel.setBroadcastPrerollMultiplier($0) }
                        )
                    ) {
                        Text("1×").tag(1)
                        Text("2×").tag(2)
                        Text("3×").tag(3)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }

                StudioFormRow("Realtime tracks") {
                    Toggle(
                        "Render on several cores",
                        isOn: Binding(
                            get: { viewModel.usesParallelRealtime },
                            set: { viewModel.setUsesParallelRealtime($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .help("Renders separate Realtime tracks at the same time when one core gets tight. Delay stays the same.")
                }

                StudioFormRow("") {
                    Text("""
                    Buffered and Broadcast/Post add this latency on top of the interface round trip. Realtime adds none. \
                    Sizes must be multiples of the hardware buffer.
                    """)
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }
            .disabled(isLocked)
        }
    }

    private func addedDelay(_ latencyClass: TrackLatencyClass) -> some View {
        Text("+" + viewModel.classDelayReadout(latencyClass))
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(StudioTheme.mutedText)
            .help("Exact delay on top of the interface's own round trip, without plugin latency")
    }

    // MARK: Startup

    private var startupSection: some View {
        StudioSection("On Launch") {
            VStack(alignment: .leading, spacing: 10) {
                StudioFormRow("Show") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(
                            "Open a show",
                            isOn: Binding(
                                get: { viewModel.loadsSavedSessionOnStartup },
                                set: { viewModel.setLoadsSavedSessionOnStartup($0) }
                            )
                        )
                        .toggleStyle(.checkbox)

                        if viewModel.loadsSavedSessionOnStartup {
                            startupShowOptions
                                .padding(.leading, 20)
                        }
                    }
                }

                StudioFormRow("Workspace") {
                    Toggle(
                        "Start in Perform",
                        isOn: Binding(
                            get: { viewModel.launchesIntoPerformViewOnStartup },
                            set: { viewModel.setLaunchesIntoPerformViewOnStartup($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                }

                StudioFormRow("Engine") {
                    Toggle(
                        "Start automatically",
                        isOn: Binding(
                            get: { viewModel.startsEngineOnLaunch },
                            set: { viewModel.setStartsEngineOnLaunch($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                }

                StudioFormRow("After a crash") {
                    Toggle(
                        "Relaunch and continue",
                        isOn: Binding(
                            get: { viewModel.relaunchesAfterCrash },
                            set: { viewModel.setRelaunchesAfterCrash($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .help("Opens the show again with its unsaved changes and restarts the engine if it was running")
                }
            }
            .font(.system(size: 12))
        }
    }

    @ViewBuilder
    private var startupShowOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(
                "Startup show",
                selection: Binding(
                    get: { viewModel.startupSavedSessionSelection },
                    set: { viewModel.setStartupSavedSessionSelection($0) }
                )
            ) {
                ForEach(StartupSavedSessionSelection.allCases) { selection in
                    Text(selection.title).tag(selection)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            switch viewModel.startupSavedSessionSelection {
            case .lastSaved:
                startupFileLine(
                    name: viewModel.lastSavedSessionDisplayName,
                    path: viewModel.lastSavedSessionPath,
                    isMissing: viewModel.lastSavedSessionURL != nil && !viewModel.lastSavedSessionExists
                )

            case .specific:
                HStack(spacing: 8) {
                    startupFileLine(
                        name: viewModel.startupSpecificSessionDisplayName,
                        path: viewModel.startupSpecificSessionPath,
                        isMissing: viewModel.startupSpecificSessionURL != nil && !viewModel.startupSpecificSessionExists
                    )

                    Button("Choose…") {
                        chooseStartupSessionPanel()
                    }
                    .buttonStyle(StudioSecondaryButtonStyle())

                    if viewModel.startupSpecificSessionURL != nil {
                        Button {
                            viewModel.setStartupSpecificSessionURL(nil)
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(StudioIconButtonStyle(size: 22))
                        .help("Clear")
                    }
                }

                Toggle(
                    "Open as template",
                    isOn: Binding(
                        get: { viewModel.opensStartupSpecificSessionAsTemplate },
                        set: { viewModel.setOpensStartupSpecificSessionAsTemplate($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .help("Saving asks for a new file so the original stays intact")
            }
        }
    }

    private func startupFileLine(name: String, path: String?, isMissing: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isMissing ? "exclamationmark.triangle.fill" : "doc")
                .font(.system(size: 11))
                .foregroundStyle(isMissing ? StudioTheme.warning : StudioTheme.mutedText)
            Text(name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isMissing ? StudioTheme.warning : StudioTheme.strongText)
                .lineLimit(1)
        }
        .help(isMissing ? "File not found: \(path ?? "")" : (path ?? ""))
    }

    // MARK: Companion

    private var companionSection: some View {
        StudioSection("Companion") {
            VStack(alignment: .leading, spacing: 12) {
                StudioFormRow("Endpoint") {
                    HStack(spacing: 8) {
                        StatusDot(color: companionStatusColor)
                        Text(viewModel.companionControlEndpointURLString)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(StudioTheme.strongText)
                            .textSelection(.enabled)
                        Text(viewModel.companionControlStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.mutedText)
                            .lineLimit(1)
                    }
                }

                StudioFormRow("Network") {
                    Toggle(
                        "Allow access from other computers",
                        isOn: Binding(
                            get: { viewModel.allowsCompanionNetworkAccess },
                            set: { viewModel.setAllowsCompanionNetworkAccess($0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                }

                if let error = viewModel.companionNetworkError {
                    StudioFormRow("") {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.danger)
                    }
                }

                if viewModel.allowsCompanionNetworkAccess {
                    companionNetworkDetails
                }
            }
        }
    }

    @ViewBuilder
    private var companionNetworkDetails: some View {
        StudioFormRow("Available on") {
            VStack(alignment: .leading, spacing: 6) {
                if viewModel.companionNetworkInterfaces.isEmpty {
                    Text("No network connection found")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.warning)
                } else if viewModel.selectedCompanionInterfaces.isEmpty {
                    Text("Select at least one network")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioTheme.warning)
                }
                ForEach(viewModel.companionNetworkInterfaces) { interface in
                    companionInterfaceRow(interface)
                }
            }
        }

        StudioFormRow("Access token") {
            HStack(spacing: 8) {
                Text(viewModel.companionNetworkToken)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(viewModel.companionNetworkToken, forType: .string)
                }
                .buttonStyle(StudioSecondaryButtonStyle())

                Button("Reset…") { isConfirmingTokenReset = true }
                    .buttonStyle(StudioSecondaryButtonStyle())
                    .confirmationDialog("Reset the access token?", isPresented: $isConfirmingTokenReset) {
                        Button("Reset Token", role: .destructive) {
                            viewModel.regenerateCompanionNetworkToken()
                        }
                    } message: {
                        Text("Other computers lose control until you enter the new token there.")
                    }
            }
        }

        StudioFormRow("") {
            Text("Other computers need this token. Traffic is not encrypted, so use a trusted production network only.")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.mutedText)
        }
    }

    private func companionInterfaceRow(_ interface: CompanionNetworkInterface) -> some View {
        let isSelected = viewModel.selectedCompanionInterfaces[interface.id] != nil
        let isListening = !interface.addresses.isEmpty
            && viewModel.companionListeningAddresses.isSuperset(of: interface.addresses)
        return HStack(spacing: 8) {
            Toggle(
                viewModel.companionInterfaceName(interface.id),
                isOn: Binding(
                    get: { isSelected },
                    set: { viewModel.setCompanionInterface(interface.id, isSelected: $0) }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 12))

            Text(interface.addresses.isEmpty ? "Not connected" : interface.addresses.joined(separator: ", "))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(isSelected ? StudioTheme.strongText : StudioTheme.mutedText)
                .textSelection(.enabled)

            if isSelected {
                StatusDot(color: isListening ? StudioTheme.success : StudioTheme.warning)
                    .help(isListening ? "Listening" : "Not listening")
            }
        }
    }

    private var companionStatusColor: Color {
        switch viewModel.companionControlStatus {
        case "Listening": StudioTheme.success
        case "Starting…": StudioTheme.warning
        case "Stopped": StudioTheme.mutedText
        default: StudioTheme.danger
        }
    }

    // MARK: ChurchTools

    private var churchToolsSection: some View {
        StudioSection("ChurchTools") {
            VStack(alignment: .leading, spacing: 12) {
                StudioFormRow("Server URL") {
                    TextField("https://yourchurch.church.tools", text: $viewModel.churchToolsBaseURLString)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: 320)
                        .onSubmit { viewModel.persistChurchToolsSettings() }
                        .onChange(of: viewModel.churchToolsBaseURLString) { _, _ in
                            viewModel.persistChurchToolsSettings()
                            viewModel.handleChurchToolsCredentialsEdited()
                        }
                }

                StudioFormRow("Login token") {
                    HStack(spacing: 8) {
                        SecureField("Stored in macOS Keychain", text: $viewModel.churchToolsAPIToken)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: 220)
                            .onSubmit {
                                viewModel.saveChurchToolsTokenIfNeeded()
                                viewModel.confirmAutoRecordServer()
                            }
                            .onChange(of: viewModel.churchToolsAPIToken) { _, _ in
                                viewModel.handleChurchToolsCredentialsEdited()
                            }

                        if viewModel.hasUnsavedChurchToolsToken {
                            Button("Save") {
                                viewModel.saveChurchToolsTokenIfNeeded()
                                viewModel.confirmAutoRecordServer()
                            }
                            .buttonStyle(StudioSecondaryButtonStyle())
                        }

                        Button(viewModel.isTestingChurchToolsConnection ? "Testing…" : "Test") {
                            viewModel.testChurchToolsConnection()
                        }
                        .buttonStyle(StudioSecondaryButtonStyle())
                        .disabled(viewModel.isTestingChurchToolsConnection || !viewModel.isChurchToolsConfigured)
                    }
                }

                if let tokenError = viewModel.churchToolsTokenError {
                    StudioFormRow("") {
                        Text(tokenError)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.danger)
                    }
                }

                if let connectionStatus = viewModel.churchToolsConnectionStatus {
                    StudioFormRow("") {
                        HStack(spacing: 6) {
                            StatusDot(
                                color: viewModel.isTestingChurchToolsConnection
                                    ? StudioTheme.warning
                                    : (viewModel.churchToolsConnectionSucceeded ? StudioTheme.success : StudioTheme.danger)
                            )
                            Text(connectionStatus)
                                .font(.system(size: 11))
                                .foregroundStyle(
                                    viewModel.churchToolsConnectionSucceeded ? StudioTheme.secondaryText : StudioTheme.danger
                                )
                        }
                    }
                }

                StudioFormRow("Filter") {
                    TextField("Optional calendar or event filter, e.g. 10:30, 5pm", text: $viewModel.churchToolsCalendarFilterText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(maxWidth: 320)
                        .onChange(of: viewModel.churchToolsCalendarFilterText) { _, _ in
                            viewModel.persistChurchToolsSettings()
                        }
                }

                StudioFormRow("Exclude") {
                    TextField("Platzhalter, Jingle", text: $viewModel.churchToolsExcludeTermsText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(maxWidth: 320)
                        .onChange(of: viewModel.churchToolsExcludeTermsText) { _, _ in
                            viewModel.persistChurchToolsSettings()
                        }
                }

                StudioFormRow("") {
                    Text("Token is saved in macOS Keychain on Save/Test and never stored inside show files.")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }
            .onDisappear {
                viewModel.saveChurchToolsTokenIfNeeded()
            }
        }
    }
}

/// Numeric frame-count field that applies on Return. A confirm button appears only while the
/// typed value differs from what is applied, so the field shows its own state.
private struct FramesField: View {
    @Binding var text: String
    let appliedValue: Int
    let apply: () -> Void

    private var isDirty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) != String(appliedValue)
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField("Frames", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 72)
                .onSubmit(apply)

            Text("frames")
                .font(.system(size: 11))
                .foregroundStyle(StudioTheme.mutedText)

            if isDirty {
                Button(action: apply) {
                    Image(systemName: "return")
                }
                .buttonStyle(StudioIconButtonStyle(size: 22, isActive: true))
                .help("Apply")
            }
        }
    }
}
