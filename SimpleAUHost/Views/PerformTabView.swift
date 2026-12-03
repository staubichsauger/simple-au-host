import SwiftUI

struct PerformTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let requestSessionLoad: (URL) -> Void

    var body: some View {
        HSplitView {
            performTrackBoard
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            performTuningPane
                .frame(minWidth: 460, idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var performTrackBoard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                StudioSection("Tuner Tracks") {
                    if viewModel.performTracks.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "tuningfork")
                                .foregroundStyle(StudioTheme.mutedText)
                            Text("Load a tuner plugin on a track in Rack")
                                .font(.system(size: 12))
                                .foregroundStyle(StudioTheme.mutedText)
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(viewModel.performTracks) { track in
                                performTrackRow(track)
                            }
                        }
                    }
                }

                StudioSection("Shows") {
                    SavedShowsList(viewModel: viewModel, requestSessionLoad: requestSessionLoad)
                }
            }
            .padding(StudioTheme.gutter)
        }
        .background(StudioTheme.background)
    }

    private func performTrackRow(_ track: MultiTrackTrackConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                StatusDot(color: track.isEnabled ? StudioTheme.success : StudioTheme.mutedText, size: 6)
                    .help(track.isEnabled ? "Track enabled" : "Track disabled")
                Text(track.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(track.isEnabled ? StudioTheme.strongText : StudioTheme.mutedText)
                    .lineLimit(1)
                    .frame(minWidth: 80, alignment: .leading)

                Spacer(minLength: 0)

                Picker(
                    "Tune Speed",
                    selection: Binding(
                        get: { track.tuneStrength },
                        set: { viewModel.setTuneStrength($0, for: track.id) }
                    )
                ) {
                    ForEach(TuneStrengthPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .fixedSize()
            }

            if let summary = viewModel.tuneStrengthParameterSummary(for: track) {
                Text(summary)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(StudioTheme.mutedText)
                    .lineLimit(1)
                    .padding(.leading, 16)
            }
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private var performTuningPane: some View {
        ScrollView {
            TuneControlPane(
                viewModel: viewModel,
                songSummary: selectedTuneSongSummary,
                showMissingInsertHint: true,
                showsEditableSongRows: true
            )
            .padding(StudioTheme.gutter)
        }
        .background(StudioTheme.surface)
    }

    private var selectedTuneSongSummary: String? {
        guard let selectedIndex = viewModel.selectedTuneSongIndex else { return nil }
        return "\(selectedIndex + 1) / \(viewModel.tuneSongs.count) · \(viewModel.selectedTuneSongKeyTitle)"
    }
}
