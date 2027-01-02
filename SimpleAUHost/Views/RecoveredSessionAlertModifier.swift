import SwiftUI

struct RecoveredSessionAlertModifier: ViewModifier {
    @ObservedObject var viewModel: MultiTrackViewModel

    func body(content: Content) -> some View {
        content.alert(
            "Restore Unsaved Changes?",
            isPresented: Binding(get: { viewModel.recoveredSession != nil }, set: { _ in }),
            presenting: viewModel.recoveredSession
        ) { _ in
            Button("Restore") {
                Task { await viewModel.restoreRecoveredSession() }
            }
            Button("Discard", role: .destructive) {
                viewModel.discardRecoveredSession()
            }
        } message: { snapshot in
            Text(message(snapshot))
        }
    }

    private func message(_ snapshot: SessionRecoverySnapshot) -> String {
        let time = snapshot.savedAt.formatted(date: .abbreviated, time: .shortened)
        let pause = viewModel.isRunning || viewModel.isRecovering ? " Restoring interrupts the audio for a moment." : ""
        return "SimpleAUHost ended unexpectedly. \"\(snapshot.name)\" had unsaved changes from \(time).\(pause)"
    }
}
