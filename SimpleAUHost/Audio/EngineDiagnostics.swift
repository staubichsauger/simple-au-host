import Foundation
import os

/// Limits the engine works with. Only the verification harness changes more than `usesParallelRealtime`.
struct EngineTuning: Sendable {
    /// Renders Realtime tracks on several cores. Never changes the delay.
    var usesParallelRealtime = true
    /// Nil chooses a number that fits the Mac's performance cores.
    var realtimeHelperCount: Int?
    /// Share of a hardware callback that Realtime tracks may take on one core before helpers wake.
    /// Nil chooses a low share, or a higher one if Buffered and Broadcast workers need the cores too.
    var realtimeHelpThreshold: Double?
    /// Share of a hardware callback after which a Realtime track is given up as late.
    var realtimeDeadlineFraction = 0.8
    /// How long one plugin call may take before the track is taken off its worker.
    var hangTimeout: Duration = .seconds(2)
    /// How long a plugin may block the audio thread before the engine counts as lost.
    var audioThreadHangTimeout: Duration = .seconds(5)
    /// How long the hardware may go without a callback.
    var stallTimeout: Duration = .seconds(2)
    /// How long stopping waits for a plugin to return.
    var stopTimeout: Duration = .seconds(5)
    var monitorInterval: Duration = .milliseconds(250)
    /// Shortest time between two reports about late audio.
    var reportInterval: Duration = .seconds(10)
    /// Plugins are often slow the first few times. Gaps in this time are counted and logged, but do
    /// not lead to a buffer recommendation.
    var warmupSeconds = 1.0
    /// Nanoseconds for measuring load. The harness replaces it with simulated time.
    var now: @Sendable () -> UInt64 = currentUptimeNanoseconds
}

/// Why a running engine stopped producing audio.
enum EngineFault: Equatable, Sendable {
    case deviceChanged
    case callbackTooLarge
    case audioStalled
    /// The device lastingly asks for output before it delivers the input.
    case inputLate
    case audioThreadBlocked(track: String, plugin: String)
    /// A plugin never returned while the engine stopped.
    case stopTimedOut(isAudioThread: Bool)

    var message: String {
        switch self {
        case .deviceChanged:
            "The audio device was disconnected, or its sample rate or buffer size changed."
        case .callbackTooLarge:
            "The audio device asked for more audio at once than its buffer size allows."
        case .audioStalled:
            "The audio device stopped asking for audio."
        case .inputLate:
            "The audio device delivers its input too late for Realtime tracks."
        case .audioThreadBlocked(let track, let plugin):
            "\(plugin) on \(track) stopped responding and blocks all audio. Only relaunching the app can recover from this."
        case .stopTimedOut:
            "A plugin did not respond while the engine stopped. Relaunch the app before the next show."
        }
    }

    /// False when the audio thread itself is stuck, which a restart inside this process cannot fix.
    var canRestartEngine: Bool {
        switch self {
        case .deviceChanged, .callbackTooLarge, .audioStalled, .inputLate: true
        // A stuck worker thread stays behind, but a new run gets its own.
        case .stopTimedOut(let isAudioThread): !isAudioThread
        case .audioThreadBlocked: false
        }
    }

    /// True if nothing is left of the problem once the engine has stopped.
    var endsWithTheRun: Bool {
        switch self {
        case .deviceChanged, .callbackTooLarge, .audioStalled, .inputLate: true
        case .audioThreadBlocked, .stopTimedOut: false
        }
    }
}

struct EngineEvent: Identifiable, Equatable, Sendable {
    enum Severity: String, Sendable {
        case info, warning, error
    }

    let id: UInt64
    let date: Date
    let severity: Severity
    let message: String
}

/// Everything noteworthy that happened to the audio, in memory for the Show tab and in a file for
/// later. Never called from an audio thread.
final class EngineEventLog: @unchecked Sendable {
    static let shared = EngineEventLog(fileURL: defaultFileURL)
    static let didChange = Notification.Name("SimpleAUHost.EngineEventLog.didChange")

    static var defaultFileURL: URL? {
        guard !AppEnvironment.isRunningTests else { return nil }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/SimpleAUHost/engine.log")
    }

    private static let maximumEvents = 200
    private static let maximumFileBytes: UInt64 = 2_000_000

    let fileURL: URL?
    private let logger = Logger(subsystem: "dev.staubichsauger.SimpleAUHost", category: "engine")
    private let lock = NSLock()
    private var storedEvents: [EngineEvent] = []
    private var nextID: UInt64 = 0
    private let fileQueue = DispatchQueue(label: "SimpleAUHost.EngineEventLog", qos: .utility)

    init(fileURL: URL? = nil) { self.fileURL = fileURL }

    var events: [EngineEvent] { lock.withLock { storedEvents } }

    func record(_ severity: EngineEvent.Severity, _ message: String) {
        let event = lock.withLock {
            let event = EngineEvent(id: nextID, date: Date(), severity: severity, message: message)
            nextID += 1
            storedEvents.append(event)
            if storedEvents.count > Self.maximumEvents { storedEvents.removeFirst() }
            return event
        }
        switch severity {
        case .info: logger.info("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        fileQueue.async { self.append(event) }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Returns once everything recorded so far is in the file.
    func flush() { fileQueue.sync {} }

    private func append(_ event: EngineEvent) {
        guard let fileURL else { return }
        let line = "\(event.date.formatted(.iso8601)) \(event.severity.rawValue.uppercased()) \(event.message)\n"
        let files = FileManager.default
        try? files.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? files.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64) ?? 0
        if size > Self.maximumFileBytes {
            let previous = fileURL.deletingPathExtension().appendingPathExtension("previous.log")
            try? files.removeItem(at: previous)
            try? files.moveItem(at: fileURL, to: previous)
        }
        if !files.fileExists(atPath: fileURL.path) { files.createFile(atPath: fileURL.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
