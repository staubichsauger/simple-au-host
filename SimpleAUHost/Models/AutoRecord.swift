import Foundation

/// Stored separately from `RecordingSettings` so its saved format stays unchanged.
struct AutoRecordSettings: Codable, Equatable, Sendable {
    static let startBufferRange = 0...60
    static let stopBufferRange = 0...120
    private static let key = "recording.auto.v1"

    var isEnabled = false
    var startBufferMinutes = 5
    var stopBufferMinutes = 15
    /// The server the operator last used deliberately. Background requests go nowhere
    /// else, so the login token never reaches a half-typed or changed host.
    var confirmedServerURL: String?

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(Self.self, from: data),
              startBufferRange.contains(settings.startBufferMinutes),
              stopBufferRange.contains(settings.stopBufferMinutes) else { return Self() }
        return settings
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

struct AutoRecordStatus: Equatable, Sendable {
    let message: String
    var isWarning = false
}

/// Decides when to record from service times. It has no side effects, so the
/// caller owns the clock, the network and the recorder.
struct AutoRecordScheduler {
    /// A service with its buffers applied.
    struct Service: Equatable {
        let id: Int
        let title: String
        let plannedStart: Date
        let start: Date
        let end: Date

        func contains(_ date: Date) -> Bool { start <= date && date < end }
    }

    /// One continuous take. Services whose buffered times touch share a window.
    struct Window: Equatable {
        /// Never empty.
        var services: [Service]

        var eventIDs: Set<Int> { Set(services.map(\.id)) }
        var title: String { services.map(\.title).joined(separator: " + ") }
        var start: Date { services.map(\.start).min() ?? .distantFuture }
        var end: Date { services.map(\.end).max() ?? .distantPast }

        func contains(_ date: Date) -> Bool { start <= date && date < end }
    }

    enum Action: Equatable {
        case none
        case start(Window)
        case stop
    }

    var events: [ChurchToolsEventSummary]
    /// The take this scheduler started. Takes started by the operator are never tracked here.
    private(set) var take: Window?
    private(set) var retryAfter: Date?
    /// The last loaded schedule, so a stop still finds the service while events reload.
    private var lastServices: [Service] = []
    private var dismissedEventIDs: Set<Int> = []
    /// When the operator stopped a take before any service times were known.
    private var unresolvedStop: Date?

    init(events: [ChurchToolsEventSummary] = []) { self.events = events }

    func windows(settings: AutoRecordSettings) -> [Window] {
        services(settings: settings).reduce(into: []) { merged, next in
            if let last = merged.last, next.start <= last.end {
                merged[merged.count - 1].services.append(next)
            } else {
                merged.append(Window(services: [next]))
            }
        }
    }

    /// `isIdle` is false for any take, including one the operator started.
    mutating func nextAction(now: Date, settings: AutoRecordSettings, isIdle: Bool, canRecord: Bool) -> Action {
        if !events.isEmpty, let stop = unresolvedStop {
            unresolvedStop = nil
            dismissCurrentServices(now: stop, settings: settings)
        }
        let windows = windows(settings: settings)
        if !events.isEmpty { lastServices = windows.flatMap(\.services) }
        if let current = take {
            // Follow schedule changes and newly adjoining services. A service that
            // disappeared or moved to later keeps its last known times, so a take
            // is never cut short.
            let changed = windows
                .filter { $0.contains(now) || ($0.start <= now && !$0.eventIDs.isDisjoint(with: current.eventIDs)) }
                .flatMap(\.services)
            let changedIDs = Set(changed.map(\.id))
            let unchanged = current.services.filter { !changedIDs.contains($0.id) }
            let updated = Window(services: (unchanged + changed).sorted { $0.start < $1.start })
            take = updated
            return now >= updated.end ? .stop : .none
        }
        // A retry belongs to the service that failed, not to a later one.
        // Events are empty while they reload after a settings change.
        if !events.isEmpty, !windows.contains(where: { $0.contains(now) }) { retryAfter = nil }
        guard isIdle, canRecord, now >= retryAfter ?? .distantPast,
              let window = windows.first(where: { $0.contains(now) }) else { return .none }
        return .start(window)
    }

    mutating func didStart(_ window: Window) {
        take = window
        retryAfter = nil
    }

    /// Any new take, including the operator's own, settles an earlier failure.
    mutating func clearRetry() { retryAfter = nil }

    mutating func didStop() { take = nil }

    mutating func didFail(now: Date) {
        take = nil
        retryAfter = now.addingTimeInterval(30)
    }

    /// Keeps a service from restarting after the operator stops it. A service that
    /// is only in its lead-in is dismissed when its own take or retry is stopped,
    /// but not when a soundcheck or the previous service ends.
    mutating func dismissCurrentServices(now: Date, settings: AutoRecordSettings) {
        let known = services(settings: settings)
        let excludedIDs = dismissedEventIDs.union(known.map(\.id))
        let reloading = ((take?.services ?? []) + lastServices).filter { !excludedIDs.contains($0.id) }
        let current = (known + reloading).filter { $0.contains(now) }
        if events.isEmpty, current.isEmpty { unresolvedStop = now }
        let started = current.filter { $0.plannedStart <= now }
        let stopsAutomaticTake = take != nil || retryAfter != nil
        dismissedEventIDs.formUnion((started.isEmpty && stopsAutomaticTake ? current : started).map(\.id))
        retryAfter = nil
    }

    private func services(settings: AutoRecordSettings) -> [Service] {
        events.compactMap { event in
            guard !dismissedEventIDs.contains(event.id),
                  let start = event.parsedStartDate, let end = event.parsedEndDate, end > start else { return nil }
            return Service(
                id: event.id,
                title: event.title,
                plannedStart: start,
                start: start.addingTimeInterval(-60 * Double(settings.startBufferMinutes)),
                end: end.addingTimeInterval(60 * Double(settings.stopBufferMinutes))
            )
        }
        .sorted { $0.start < $1.start }
    }
}
