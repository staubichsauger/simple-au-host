import SwiftUI

struct TuningPopoutView: View {
    @ObservedObject var viewModel: MultiTrackViewModel

    var body: some View {
        ScrollView {
            TuneControlPane(
                viewModel: viewModel,
                songSummary: songSummary,
                showMissingInsertHint: false,
                showsEditableSongRows: false
            )
            .padding(StudioTheme.gutter)
        }
        .frame(minWidth: 440, minHeight: 400)
        .background(StudioTheme.surface)
        .preferredColorScheme(.dark)
    }

    private var songSummary: String? {
        guard let idx = viewModel.selectedTuneSongIndex else { return nil }
        return "\(idx + 1) / \(viewModel.tuneSongs.count) · \(viewModel.selectedTuneSongKeyTitle)"
    }
}
