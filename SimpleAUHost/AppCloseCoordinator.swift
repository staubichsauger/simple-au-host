import AppKit
import SwiftUI

@MainActor
final class AppCloseCoordinator: NSObject, ObservableObject, NSWindowDelegate {
    struct Handler {
        let hasUnsavedChanges: () -> Bool
        let documentName: () -> String
        let save: () -> Bool
        let finishAudioIfNeeded: (@escaping @MainActor @Sendable () -> Void) -> Bool
        let willTerminate: () -> Void
    }

    private weak var observedWindow: NSWindow?
    private var allowsNextWindowClose = false
    private var isFinishingAudio = false
    private var handler: Handler?
    private var willTerminate: (() -> Void)?

    func updateHandler(_ handler: Handler?) {
        self.handler = handler
        // The window may already be gone when the app terminates.
        if let handler { willTerminate = handler.willTerminate }
    }

    func attach(to window: NSWindow) {
        guard observedWindow !== window else { return }

        if let observedWindow, observedWindow.delegate === self {
            observedWindow.delegate = nil
        }

        observedWindow = window
        window.delegate = self
    }

    func detach(from window: NSWindow) {
        guard observedWindow === window else { return }

        if window.delegate === self {
            window.delegate = nil
        }
        observedWindow = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if allowsNextWindowClose {
            allowsNextWindowClose = false
            return true
        }

        guard !isFinishingAudio, confirmSessionChanges() else { return false }
        isFinishingAudio = handler?.finishAudioIfNeeded { [weak self] in
            self?.isFinishingAudio = false
            self?.closeWindowAfterConfirmation()
        } ?? false
        return !isFinishingAudio
    }

    func confirmApplicationTermination() -> NSApplication.TerminateReply {
        guard !isFinishingAudio, confirmSessionChanges() else { return .terminateCancel }
        isFinishingAudio = handler?.finishAudioIfNeeded { [weak self] in
            self?.isFinishingAudio = false
            NSApp.reply(toApplicationShouldTerminate: true)
        } ?? false
        return isFinishingAudio ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate() {
        willTerminate?()
        guard !AppEnvironment.isRunningTests else { return }
        // Plugin libraries stay loaded after the engine has released their plugins. On exit, some tear
        // down shared data that their own threads still use, and crash the app. Exit handlers run in
        // reverse order, so this one ends the process before theirs.
        atexit { _exit(EXIT_SUCCESS) }
    }

    private func confirmSessionChanges() -> Bool {
        guard let handler, handler.hasUnsavedChanges() else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes before closing?"
        alert.informativeText = "The show \"\(handler.documentName())\" has unsaved changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return handler.save()
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func closeWindowAfterConfirmation() {
        guard let observedWindow else { return }
        allowsNextWindowClose = true
        observedWindow.performClose(nil)
    }
}

final class SimpleAUHostAppDelegate: NSObject, NSApplicationDelegate {
    weak var closeCoordinator: AppCloseCoordinator?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        closeCoordinator?.confirmApplicationTermination() ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        closeCoordinator?.applicationWillTerminate()
    }
}

struct MainWindowObserver: NSViewRepresentable {
    let closeCoordinator: AppCloseCoordinator

    func makeNSView(context: Context) -> WindowObserverView {
        let view = WindowObserverView()
        view.closeCoordinator = closeCoordinator
        return view
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        nsView.closeCoordinator = closeCoordinator
        nsView.syncObservedWindow()
    }
}

final class WindowObserverView: NSView {
    weak var closeCoordinator: AppCloseCoordinator?
    private weak var trackedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncObservedWindow()
    }

    func syncObservedWindow() {
        if let trackedWindow, trackedWindow !== window {
            closeCoordinator?.detach(from: trackedWindow)
        }

        trackedWindow = window

        if let window {
            closeCoordinator?.attach(to: window)
        }
    }
}
