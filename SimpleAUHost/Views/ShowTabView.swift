import SwiftUI

struct ShowTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    @Binding var showsDiagnostics: Bool
    let requestSessionLoad: (URL) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                StudioSection("Shows") {
                    SavedShowsList(viewModel: viewModel, requestSessionLoad: requestSessionLoad)
                }
                .padding(StudioTheme.gutter)
            }
            .frame(minWidth: 300, idealWidth: 380, maxWidth: 440)

            Hairline(axis: .vertical)

            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    statusSection
                    diagnosticsSection
                    EngineEventList(log: viewModel.controller.eventLog)
                }
                .padding(StudioTheme.gutter)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var issues: [String] {
        viewModel.sessionWarnings + viewModel.invalidTrackMessages + viewModel.latencyBufferValidationMessages
    }

    private var statusSection: some View {
        StudioSection("Status") {
            VStack(alignment: .leading, spacing: 0) {
                StudioReadout(
                    label: "Engine",
                    value: viewModel.isRunning ? "Running" : viewModel.isRecovering ? "Restarting" : "Stopped",
                    tint: viewModel.isRunning ? StudioTheme.success : viewModel.isRecovering ? StudioTheme.warning : StudioTheme.strongText
                )
                StudioReadout(label: "Status", value: viewModel.statusMessage.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
                StudioReadout(label: "Tracks", value: "\(viewModel.tracks.filter(\.isEnabled).count) of \(viewModel.tracks.count) enabled")

                warnings(issues)
            }
        }
    }

    @ViewBuilder
    private func warnings(_ messages: [String]) -> some View {
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(messages, id: \.self) { message in
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 10)
        }
    }

    private var diagnosticsSection: some View {
        StudioSection("Diagnostics") {
            HStack(spacing: 4) {
                Toggle("Live", isOn: $showsDiagnostics)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.secondaryText)
                    .help("Publish live telemetry while the engine runs")

                Button {
                    viewModel.resetDropoutCounters()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(StudioIconButtonStyle(size: 22))
                .help("Reset Counters")
                .disabled(!viewModel.isRunning && viewModel.audioDropoutCount == 0 && viewModel.droppedFrameCount == 0)
            }
        } content: {
            if showsDiagnostics {
                VStack(alignment: .leading, spacing: 0) {
                    StudioReadout(
                        label: "Dropouts",
                        value: "\(viewModel.audioDropoutCount)",
                        tint: viewModel.audioDropoutCount > 0 ? StudioTheme.warning : StudioTheme.strongText
                    )
                    StudioReadout(label: "Dropped frames", value: "\(viewModel.droppedFrameCount)")
                    StudioReadout(label: "Callbacks", value: viewModel.engineTelemetry.callbacks)
                    StudioReadout(label: "Realtime", value: viewModel.engineTelemetry.realtime)
                    StudioReadout(label: "Buffered", value: viewModel.engineTelemetry.buffered)
                    StudioReadout(label: "Broadcast/Post", value: viewModel.engineTelemetry.broadcast)
                    warnings(viewModel.engineTelemetry.recommendations)
                }
            } else {
                Text("Telemetry paused")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
            }
        }
    }
}

/// Flat list of managed shows. A row click loads the show; the current show is marked.
struct SavedShowsList: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let requestSessionLoad: (URL) -> Void

    var body: some View {
        if viewModel.managedSessions.isEmpty {
            Text("Saved shows appear here")
                .font(.system(size: 12))
                .foregroundStyle(StudioTheme.mutedText)
                .padding(.vertical, 6)
        } else {
            VStack(spacing: 1) {
                ForEach(viewModel.managedSessions) { session in
                    row(session)
                }
            }
        }
    }

    private func row(_ session: ManagedSessionFile) -> some View {
        let isCurrent = viewModel.currentSessionURL?.standardizedFileURL == session.url.standardizedFileURL
        return Button {
            requestSessionLoad(session.url)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isCurrent ? "doc.fill" : "doc")
                    .font(.system(size: 11))
                    .foregroundStyle(isCurrent ? StudioTheme.accent : StudioTheme.mutedText)
                    .frame(width: 14)
                Text(session.displayName)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(session.modifiedDateLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.mutedText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
        }
        .buttonStyle(StudioRowButtonStyle(isSelected: isCurrent))
        .disabled(viewModel.isSetupLocked)
        .help(viewModel.isRunning ? "Stop the engine to load a show" : "Load \(session.displayName)")
    }
}
