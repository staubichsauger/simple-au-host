import SwiftUI

struct RecordingTransport: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    @State private var showsError = false

    private var canStartRecording: Bool {
        viewModel.isRunning && !viewModel.isBusy && viewModel.hasArmedTracks
    }

    var body: some View {
        HStack(spacing: 4) {
            if let error = viewModel.recordingError {
                Button { showsError = true } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .buttonStyle(StudioIconButtonStyle(size: 24, tint: StudioTheme.warning))
                .help(error)
                .alert("Recording failed", isPresented: $showsError) {
                    Button("Dismiss") { viewModel.recordingError = nil }
                } message: { Text(error) }
            }
            if let status = viewModel.autoRecordStatus {
                Image(systemName: "calendar.badge.clock")
                    .font(.system(size: 12))
                    .foregroundStyle(status.isWarning ? StudioTheme.warning : StudioTheme.secondaryText)
                    .frame(width: 24, height: 24)
                    .help("Auto record: \(status.message)")
                    .accessibilityLabel("Auto record: \(status.message)")
            }
            switch viewModel.recordingPhase {
            case .idle where viewModel.resumesRecording, .finishing where viewModel.resumesRecording:
                Button { viewModel.stopRecordingByOperator() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("REC waiting…")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                            .fill(StudioTheme.warning.opacity(0.18))
                    )
                    .foregroundStyle(StudioTheme.warning)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Recording will resume in a new take once audio returns. Click to stop recording instead.")
            case .idle:
                Button {
                    do { try viewModel.startRecording() } catch { viewModel.recordingError = error.localizedDescription }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle")
                            .font(.system(size: 10, weight: .bold))
                        Text("REC")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                            .fill(canStartRecording ? StudioTheme.danger.opacity(0.18) : StudioTheme.control)
                    )
                    .foregroundStyle(canStartRecording ? StudioTheme.danger : StudioTheme.mutedText)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canStartRecording)
                .opacity(canStartRecording ? 1 : 0.6)
                .help("Start the engine and arm tracks in Rack to record MP3s")
            case .starting, .active:
                Button { viewModel.stopRecordingByOperator() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(viewModel.recordingPhase == .starting ? "Starting…" : viewModel.recordingSnapshot.duration)
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                            .fill(StudioTheme.danger)
                    )
                    .foregroundStyle(Color.white)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Stop Recording")
            case .finishing:
                Text("Saving…")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.secondaryText)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radius, style: .continuous)
                            .fill(StudioTheme.control)
                    )
            }
            if let folder = viewModel.lastRecordingFolder {
                Button { NSWorkspace.shared.open(folder) } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(StudioIconButtonStyle(size: 24))
                .help("Open \(folder.path)")
            }
        }
        .fixedSize()
    }
}
