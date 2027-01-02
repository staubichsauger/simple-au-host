import Foundation

/// Everything needed to continue after the app ended without being asked to.
struct SessionRecoverySnapshot: Codable, Sendable {
    var savedAt: Date
    var session: MultiTrackSessionFile
    var name: String
    var sourcePath: String?
    var isTemplate: Bool
    var hasUnsavedChanges: Bool
    var wasRunning: Bool
    /// A take the operator started.
    var wasRecording: Bool
}

/// Keeps one snapshot of the open show on disk while the app runs. A normal exit removes it, so a
/// snapshot that is there at launch means the app crashed, was force quit, or the Mac lost power.
final class SessionRecoveryStore: @unchecked Sendable {
    static let shared: SessionRecoveryStore? = AppEnvironment.isRunningTests
        ? nil
        : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map {
            SessionRecoveryStore(directory: $0.appendingPathComponent("SimpleAUHost/Recovery", isDirectory: true))
        }

    private let current: URL
    /// Unsaved changes nobody has decided about yet.
    private let pending: URL
    private let queue = DispatchQueue(label: "SimpleAUHost.SessionRecoveryStore", qos: .utility)
    private var isClosed = false

    init(directory: URL) {
        current = directory.appendingPathComponent("current.json")
        pending = directory.appendingPathComponent("unsaved-changes.json")
    }

    func save(_ snapshot: SessionRecoverySnapshot) {
        queue.async { self.write(snapshot) }
    }

    /// Returns false if the snapshot is not on disk.
    @discardableResult
    func saveNow(_ snapshot: SessionRecoverySnapshot) -> Bool {
        queue.sync { write(snapshot) }
    }

    @discardableResult
    private func write(_ snapshot: SessionRecoverySnapshot) -> Bool {
        guard !isClosed else { return false }
        do {
            try FileManager.default.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: current, options: .atomic)
            return true
        } catch {
            NSLog("Cannot save the recovery snapshot: \(error.localizedDescription)")
            return false
        }
    }

    /// The state at the last unclean exit. Unsaved changes stay on disk until `resolve()`.
    func takeUncleanExit() -> SessionRecoverySnapshot? {
        queue.sync {
            let files = FileManager.default
            if let snapshot = read(current) {
                if snapshot.hasUnsavedChanges {
                    try? files.removeItem(at: pending)
                    try? files.moveItem(at: current, to: pending)
                } else {
                    try? files.removeItem(at: current)
                }
                return snapshot
            }
            return read(pending)
        }
    }

    private func read(_ url: URL) -> SessionRecoverySnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(SessionRecoverySnapshot.self, from: data),
              (try? snapshot.session.validateFormatVersion()) != nil else { return nil }
        return snapshot
    }

    /// The unsaved changes were restored or given up.
    func resolve() {
        queue.sync { _ = try? FileManager.default.removeItem(at: pending) }
    }

    /// The app is quitting normally.
    func finish() {
        queue.sync {
            isClosed = true
            try? FileManager.default.removeItem(at: current)
        }
    }
}

enum AppEnvironment {
    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    static var isBeingDebugged: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        return sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 && info.kp_proc.p_flag & P_TRACED != 0
    }
}
