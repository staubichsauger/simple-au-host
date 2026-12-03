import SwiftUI

struct TuningPopoutView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    @State private var showsAddSongSheet = false
    @State private var draftSongTitle = ""
    @State private var draftSongKey = TuneKeySelection()

    var body: some View {
        ScrollView {
            TuneControlPane(
                viewModel: viewModel,
                songSummary: songSummary,
                showMissingInsertHint: false,
                showsEditableSongRows: false,
                onAddSong: presentAddSongSheet
            )
            .padding(14)
        }
        .frame(minWidth: 440, minHeight: 400)
        .background(StudioTheme.panelFill)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showsAddSongSheet) {
            TuneAddSongSheet(
                title: $draftSongTitle,
                key: $draftSongKey,
                onCancel: { showsAddSongSheet = false },
                onConfirm: confirmAddSong
            )
        }
    }

    private var songSummary: String? {
        guard let idx = viewModel.selectedTuneSongIndex else { return nil }
        return "\(idx + 1) / \(viewModel.tuneSongs.count) · \(viewModel.selectedTuneSongKeyTitle)"
    }

    private func presentAddSongSheet() {
        draftSongTitle = ""
        draftSongKey = TuneKeySelection()
        showsAddSongSheet = true
    }

    private func confirmAddSong() {
        let title = draftSongTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        viewModel.addTuneSong(title: title, key: draftSongKey)
        showsAddSongSheet = false
    }
}
