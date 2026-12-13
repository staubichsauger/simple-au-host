import SwiftUI

struct RecordingTransport: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    @State private var showsError = false

    var body: some View {
        HStack(spacing: 6) {
            if let error = viewModel.recordingError {
                Button { showsError = true } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(StudioTheme.warning)
                }
                .help(error)
                .alert("Recording failed", isPresented: $showsError) {
                    Button("Dismiss") { viewModel.recordingError = nil }
                } message: { Text(error) }
            }
            switch viewModel.recordingPhase {
            case .idle:
                Button {
                    do { try viewModel.startRecording() } catch { viewModel.recordingError = error.localizedDescription }
                } label: {
                    Label("REC", systemImage: "record.circle")
                        .foregroundStyle(StudioTheme.danger)
                }
                .disabled(!viewModel.isRunning || viewModel.isBusy || !viewModel.hasArmedTracks)
                .help("Start the engine and arm tracks in Rack to record MP3s")
            case .starting, .active:
                Button { viewModel.stopRecording() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(viewModel.recordingPhase == .starting ? "Starting…" : viewModel.recordingSnapshot.duration)
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(StudioTheme.danger)
                }
                .help("Stop Recording")
            case .finishing:
                Text("Saving…")
            }
            if let folder = viewModel.lastRecordingFolder {
                Button { NSWorkspace.shared.open(folder) } label: {
                    Image(systemName: "folder")
                }
                .help("Open \(folder.path)")
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .fixedSize()
        .buttonStyle(.plain)
    }
}
