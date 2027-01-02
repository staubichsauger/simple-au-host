import Foundation

/// Renders the Realtime tracks of one hardware callback on several cores.
///
/// The audio thread renders too, and only returns once every track is done or the deadline is
/// reached, so parallel rendering adds no delay. The helpers join the device's workgroup, which
/// tells macOS that they share the audio thread's deadline. They sleep while the tracks easily fit
/// one core.
final class RealtimeRenderPool: @unchecked Sendable {
    typealias Track = MultiTrackAudioHostController.TrackRuntime

    private final class Helper: @unchecked Sendable {
        let wakeup = AudioWorkerWakeup()
        let generation = AtomicCounter()
        var exitGroup: DispatchGroup?
    }

    /// Claimed in this order. Heaviest first lets the cores finish together.
    private let tracks: [Track]
    private let input: AudioTimeline
    private let helpers: [Helper]
    private let workgroup: AudioWorkgroupHandle?
    private let periodSeconds: Double
    private let deadlineNanoseconds: UInt64
    private let shouldRunFlag = AtomicCounter()
    private let helpThresholdNanoseconds: Double
    /// Audio thread only. Recent peak of what all tracks take together on one core.
    private var recentLoad = 0.0
    private let helpedCallbacks = AtomicCounter()

    var helperCount: Int { helpers.count }
    /// Number of callbacks so far in which the helpers were needed.
    var helpedCallbackCount: UInt64 { helpedCallbacks.load() }

    init(
        tracks: [Track],
        helperCount: Int,
        input: AudioTimeline,
        workgroup: AudioWorkgroupHandle?,
        periodSeconds: Double,
        deadlineFraction: Double,
        helpThreshold: Double
    ) {
        self.tracks = tracks
        self.input = input
        self.workgroup = workgroup
        self.periodSeconds = periodSeconds
        deadlineNanoseconds = UInt64(max(0, periodSeconds * deadlineFraction * 1_000_000_000))
        helpThresholdNanoseconds = periodSeconds * helpThreshold * 1_000_000_000
        helpers = (0..<helperCount).map { _ in Helper() }
    }

    /// Audio thread only. Every track must have been queued for this callback.
    func renderQueuedTracks() {
        let deadline = currentUptimeNanoseconds() + deadlineNanoseconds
        if recentLoad > helpThresholdNanoseconds {
            for helper in helpers { helper.wakeup.signal() }
            helpedCallbacks.increment()
        }
        defer {
            let load = tracks.reduce(0.0) { $0 + Double($1.lastRenderNanoseconds) }
            recentLoad = max(load, recentLoad * 0.98)
        }
        for track in tracks { track.renderQueuedRealtime(from: input, onAudioThread: true) }
        for track in tracks {
            while !track.isRealtimeRenderSettled {
                // A late track stays silent for this callback instead of holding up all others.
                if currentUptimeNanoseconds() >= deadline { return }
                SAHSpinWaitHint()
            }
        }
    }

    func start() {
        shouldRunFlag.store(1)
        for helper in helpers { startThread(for: helper) }
    }

    /// A stuck plugin occupies a helper for good, and it is not known which one. Replacing all of
    /// them is safe because a track can only be claimed by one thread.
    func replaceHelpers() {
        guard shouldRunFlag.load() != 0 else { return }
        for helper in helpers {
            startThread(for: helper)
            helper.wakeup.signal()
        }
    }

    func requestStop() {
        shouldRunFlag.store(0)
        for helper in helpers { helper.wakeup.signal() }
    }

    func joinStopped(deadline: DispatchTime) -> Bool {
        var exitedCleanly = true
        for helper in helpers where helper.exitGroup?.wait(timeout: deadline) == .timedOut { exitedCleanly = false }
        return exitedCleanly
    }

    private func startThread(for helper: Helper) {
        helper.generation.increment()
        let current = helper.generation.load()
        let exitGroup = DispatchGroup()
        exitGroup.enter()
        helper.exitGroup = exitGroup
        let thread = Thread { [weak self] in
            defer { exitGroup.leave() }
            self?.run(helper, generation: current)
        }
        thread.name = "SimpleAUHost.RealtimeHelper"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run(_ helper: Helper, generation current: UInt64) {
        promoteCurrentThreadToRealtime(periodSeconds: periodSeconds)
        let loop = {
            while self.shouldRunFlag.load() != 0, helper.generation.load() == current {
                helper.wakeup.wait()
                for track in self.tracks where helper.generation.load() == current {
                    track.renderQueuedRealtime(from: self.input, onAudioThread: false)
                }
            }
        }
        if let workgroup {
            workgroup.withJoinedThread { _ in loop() }
        } else {
            loop()
        }
    }
}
