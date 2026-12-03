import CoreAudio
import SwiftUI

struct SetupTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let chooseStartupSessionPanel: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                sessionOverviewPanel
                bufferingPanel
                startupSettingsPanel
                companionControlPanel
            }
            .padding(.bottom, 8)
        }
    }

    private var sessionOverviewPanel: some View {
        StudioPanel("Audio I/O") {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .bottom, spacing: 16) {
                        setupDevicePicker(
                            title: "Audio Interface",
                            selection: $viewModel.selectedAudioDeviceID,
                            devices: viewModel.inputDevices
                        ) {
                            viewModel.handleDeviceSelectionChange()
                        }

                        Button("Refresh") {
                            viewModel.load()
                        }
                        .buttonStyle(StudioSecondaryButtonStyle())
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        setupDevicePicker(
                            title: "Audio Interface",
                            selection: $viewModel.selectedAudioDeviceID,
                            devices: viewModel.inputDevices
                        ) {
                            viewModel.handleDeviceSelectionChange()
                        }

                        HStack {
                            Spacer()
                            Button("Refresh") {
                                viewModel.load()
                            }
                            .buttonStyle(StudioSecondaryButtonStyle())
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    StudioFieldLabel("Buffer Size")
                    if !viewModel.availableBufferSizes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            Picker("Buffer size", selection: $viewModel.selectedBufferSize) {
                                ForEach(viewModel.availableBufferSizes, id: \.self) { size in
                                    Text("\(size) frames").tag(size)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(minWidth: 780)
                            .onChange(of: viewModel.selectedBufferSize) { _, newValue in
                                viewModel.customBufferSizeText = String(newValue)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        TextField("Frames", text: $viewModel.customBufferSizeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 180)
                            .onSubmit {
                                viewModel.applyCustomBufferSize()
                            }

                        Button("Apply") {
                            viewModel.applyCustomBufferSize()
                        }
                        .buttonStyle(StudioSecondaryButtonStyle())
                        .disabled(viewModel.isBusy || viewModel.isRunning)
                    }

                    Text(viewModel.bufferSizeHelpText)
                        .font(.caption)
                        .foregroundStyle(StudioTheme.mutedText)
                }
            }
            .disabled(viewModel.isBusy || viewModel.isRunning)
        }
    }

    private var bufferingPanel: some View {
        StudioPanel("Latency") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    StudioFieldLabel("Realtime")
                    Text("\(viewModel.selectedBufferSize) frames")
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .foregroundStyle(StudioTheme.accent)
                }

                Text("Must be multiples of the hardware buffer.")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.mutedText)

                VStack(alignment: .leading, spacing: 14) {
                    latencyField(title: "Buffered", text: $viewModel.bufferedInternalBufferText, action: viewModel.applyBufferedInternalBufferSize)
                    latencyField(title: "Broadcast/Post", text: $viewModel.broadcastInternalBufferText, action: viewModel.applyBroadcastInternalBufferSize)
                    broadcastPrerollPicker
                }
            }
        }
    }

    private var broadcastPrerollPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioFieldLabel("Broadcast Preroll")
            Picker(
                "Broadcast Preroll",
                selection: Binding(
                    get: { viewModel.broadcastPrerollMultiplier },
                    set: { viewModel.setBroadcastPrerollMultiplier($0) }
                )
            ) {
                Text("1x").tag(1)
                Text("2x").tag(2)
                Text("3x").tag(3)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            .disabled(viewModel.isBusy || viewModel.isRunning)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var startupSettingsPanel: some View {
        StudioPanel("Startup") {
            VStack(alignment: .leading, spacing: 14) {
                Toggle(
                    "Open show on launch",
                    isOn: Binding(
                        get: { viewModel.loadsSavedSessionOnStartup },
                        set: { viewModel.setLoadsSavedSessionOnStartup($0) }
                    )
                )
                .toggleStyle(.checkbox)

                if viewModel.loadsSavedSessionOnStartup {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            StudioFieldLabel("Startup Show")
                            Picker(
                                "Startup Show",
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
                            .frame(maxWidth: 360)
                        }

                        switch viewModel.startupSavedSessionSelection {
                        case .lastSaved:
                            VStack(alignment: .leading, spacing: 4) {
                                Text(viewModel.lastSavedSessionDisplayName)
                                    .font(.system(size: 13, weight: .semibold, design: .default))
                                    .foregroundStyle(StudioTheme.strongText)

                                if let path = viewModel.lastSavedSessionPath {
                                    Text(path)
                                        .font(.caption)
                                        .foregroundStyle(StudioTheme.mutedText)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if viewModel.lastSavedSessionURL != nil && !viewModel.lastSavedSessionExists {
                                    Text("File not found")
                                        .font(.caption)
                                        .foregroundStyle(StudioTheme.warning)
                                }
                            }

                        case .specific:
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    Button("Choose…") {
                                        chooseStartupSessionPanel()
                                    }
                                    .buttonStyle(StudioSecondaryButtonStyle())

                                    Button("Clear") {
                                        viewModel.setStartupSpecificSessionURL(nil)
                                    }
                                    .buttonStyle(StudioSecondaryButtonStyle())
                                    .disabled(viewModel.startupSpecificSessionURL == nil)
                                }

                                Toggle(
                                    "Open as template",
                                    isOn: Binding(
                                        get: { viewModel.opensStartupSpecificSessionAsTemplate },
                                        set: { viewModel.setOpensStartupSpecificSessionAsTemplate($0) }
                                    )
                                )
                                .toggleStyle(.checkbox)

                                Text(viewModel.startupSpecificSessionDisplayName)
                                    .font(.system(size: 13, weight: .semibold, design: .default))
                                    .foregroundStyle(StudioTheme.strongText)

                                if let path = viewModel.startupSpecificSessionPath {
                                    Text(path)
                                        .font(.caption)
                                        .foregroundStyle(StudioTheme.mutedText)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                if viewModel.startupSpecificSessionURL != nil && !viewModel.startupSpecificSessionExists {
                                    Text("File not found")
                                        .font(.caption)
                                        .foregroundStyle(StudioTheme.warning)
                                }

                                if viewModel.opensStartupSpecificSessionAsTemplate {
                                    Text("Save prompts for a new file to keep the original intact.")
                                        .font(.caption)
                                        .foregroundStyle(StudioTheme.mutedText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }

                Toggle(
                    "Start in Perform",
                    isOn: Binding(
                        get: { viewModel.launchesIntoPerformViewOnStartup },
                        set: { viewModel.setLaunchesIntoPerformViewOnStartup($0) }
                    )
                )
                .toggleStyle(.checkbox)

                Toggle(
                    "Auto-start engine",
                    isOn: Binding(
                        get: { viewModel.startsEngineOnLaunch },
                        set: { viewModel.setStartsEngineOnLaunch($0) }
                    )
                )
                .toggleStyle(.checkbox)
            }
        }
    }

    private var companionControlPanel: some View {
        StudioPanel("Companion API") {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                StudioMetricTile("Endpoint", value: viewModel.companionControlEndpointURLString, tint: StudioTheme.accent)
                StudioMetricTile("Status", value: viewModel.companionControlStatus)
            }
        }
    }

    private func setupDevicePicker(
        title: String,
        selection: Binding<AudioDeviceID?>,
        devices: [AudioDeviceInfo],
        onChange: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            StudioFieldLabel(title)
            Picker(title, selection: selection) {
                ForEach(devices) { device in
                    Text(device.displayName).tag(Optional(device.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .onChange(of: selection.wrappedValue) { _, _ in
                onChange()
            }
        }
    }

    private func latencyField(
        title: String,
        text: Binding<String>,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioFieldLabel(title)
            HStack(spacing: 10) {
                TextField("Frames", text: text)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                    .onSubmit {
                        action()
                    }

                Button("Apply") {
                    action()
                }
                .buttonStyle(StudioSecondaryButtonStyle())
                .disabled(viewModel.isBusy || viewModel.isRunning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
