import Foundation

/// Stops a plugin that crashes on every start from relaunching the app forever.
struct RelaunchHistory: Equatable {
    static let period: TimeInterval = 600
    static let limit = 3

    private(set) var dates: [Date] = []

    /// Returns false once there were too many crashes in a short time.
    mutating func noteCrash(at date: Date) -> Bool {
        dates = (dates + [date]).filter { abs(date.timeIntervalSince($0)) < Self.period }
        return dates.count < Self.limit
    }
}

/// Opens the app again after a crash.
///
/// A small shell waits on a pipe that closes when this process ends, however that happens. It only
/// acts if the crash handler wrote to the pipe before. Quit and Force Quit therefore stay final.
final class CrashRelauncher: @unchecked Sendable {
    static let argument = "--resume-after-crash"
    static let shared: CrashRelauncher? = AppEnvironment.isRunningTests || AppEnvironment.isBeingDebugged ? nil : CrashRelauncher()

    enum Launch: Equatable { case normal, resume, tooManyCrashes }

    private static let historyKey = "recovery.crashDates"
    private let command: [String]
    private let defaults: UserDefaults
    private let pause: Double
    private var markerDescriptor: Int32 = -1

    init(
        // After a crash, macOS may ask whether to reopen the windows. Nobody may be there to answer.
        command: [String] = [
            "/usr/bin/open", "-n", Bundle.main.bundlePath, "--args", CrashRelauncher.argument, "-ApplePersistenceIgnoreState", "YES"
        ],
        defaults: UserDefaults = .standard,
        pause: Double = 1
    ) {
        self.command = command
        self.defaults = defaults
        self.pause = pause
    }

    var isArmed: Bool { markerDescriptor >= 0 }

    /// Why this process was started. Call once.
    func noteLaunch(arguments: [String] = CommandLine.arguments, now: Date = Date()) -> Launch {
        guard arguments.contains(Self.argument) else { return .normal }
        let stored = defaults.array(forKey: Self.historyKey) as? [Date] ?? []
        var history = RelaunchHistory(dates: stored)
        let isAllowed = history.noteCrash(at: now)
        defaults.set(history.dates, forKey: Self.historyKey)
        return isAllowed ? .resume : .tooManyCrashes
    }

    /// `handlesSignals` is only false in tests, which must not change the test process.
    func arm(handlesSignals: Bool = true) {
        guard !isArmed else { return }
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { return }
        // No child process may keep the pipe open.
        for descriptor in descriptors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(descriptors[1], F_SETNOSIGPIPE, 1)
        guard startWatcher(reading: descriptors[0]) else {
            descriptors.forEach { close($0) }
            return
        }
        close(descriptors[0])
        markerDescriptor = descriptors[1]
        if handlesSignals { SAHSetCrashMarker(markerDescriptor) }
    }

    func disarm() {
        guard isArmed else { return }
        SAHSetCrashMarker(-1)
        close(markerDescriptor)
        markerDescriptor = -1
    }

    /// Ends this process at once and opens the app again. For when a plugin holds the audio thread,
    /// which would also keep a normal exit from finishing.
    func relaunchNow() -> Never {
        markForRelaunch()
        _exit(EXIT_FAILURE)
    }

    func markForRelaunch() {
        guard isArmed else { return }
        _ = write(markerDescriptor, "R", 1)
    }

    private func startWatcher(reading descriptor: Int32) -> Bool {
        let script = "marker=$(cat); [ -n \"$marker\" ] || exit 0; sleep \(pause); exec \"$@\""
        let arguments = ["/bin/sh", "-c", script, "sh"] + command
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, descriptor, STDIN_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        // Its own session, so nothing that ends the app also ends the watcher.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        var process: pid_t = 0
        guard posix_spawn(&process, "/bin/sh", &actions, &attributes, &pointers, environ) == 0 else { return false }
        let watcher = process
        Thread.detachNewThread {
            var status: Int32 = 0
            waitpid(watcher, &status, 0)
        }
        return true
    }
}
