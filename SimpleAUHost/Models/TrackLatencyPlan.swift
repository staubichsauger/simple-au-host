import Foundation

/// The only place where a track's delay is decided. The engine, the Rack readout and the
/// verification harness all use it, so what the app shows is what the engine does.
///
/// The delay depends on settings alone. It never depends on how long a plugin takes to render,
/// so it is the same on every start and cannot drift while the engine runs. Audio that is not
/// ready in time becomes a counted gap instead of extra delay.
struct TrackLatencyPlan: Equatable, Sendable {
    /// Frames between a track's input and its output, on top of the hardware round trip that
    /// Realtime tracks have too. Plugin look-ahead is not included.
    let delayFrames: Int
    /// Frames passed to the plugins per render call.
    let blockFrames: Int
    /// Frames of time a worker has to render one block before its audio is due.
    let renderWindowFrames: Int

    init(latencyClass: TrackLatencyClass, settings: MultiTrackLatencyBufferSettings, hardwareBufferSize: Int) {
        let hardware = max(1, hardwareBufferSize)
        let largestBlock: Int
        switch latencyClass {
        case .realtime:
            delayFrames = 0
            blockFrames = hardware
            renderWindowFrames = hardware
            return
        case .buffered:
            // Nothing to collect beyond a hardware buffer, so the whole delay is time to render. This
            // class is for plugins with uneven render times, which need that more than large blocks.
            delayFrames = max(hardware, settings.bufferedFrames)
            largestBlock = hardware
        case .broadcast:
            // Large blocks save CPU, but collecting them takes time from the delay. Without preroll, one
            // buffer has to cover collecting and rendering, so a block is half of it.
            let buffer = max(hardware, settings.broadcastFrames)
            let multiplier = max(1, settings.broadcastPrerollMultiplier)
            delayFrames = buffer * multiplier
            largestBlock = multiplier > 1 ? buffer : buffer / 2
        }
        blockFrames = max(hardware, largestBlock / hardware * hardware)
        // A block is complete one callback before the next one plays, which adds one buffer.
        renderWindowFrames = delayFrames / hardware * hardware - blockFrames + hardware
    }
}

/// What to change when a latency class could not render in time.
enum BufferRecommendation: Equatable, Sendable {
    case increase(latencyClass: TrackLatencyClass, frames: Int)
    /// The plugins need more time than they produce audio for, so no buffer size helps.
    case overloaded(latencyClass: TrackLatencyClass)

    static let headroom = 1.1
    static let sustainableLoad = 0.9
    /// Share of a hardware callback that Realtime plugins can use. Core Audio needs the rest.
    static let realtimeShare = 0.8
    static let maximumFrames = 16_384

    /// - Parameters:
    ///   - neededFrames: Longest time a block took from being complete to being rendered.
    ///   - load: Average render time of a block divided by the block's duration.
    static func forWorkers(
        latencyClass: TrackLatencyClass,
        settings: MultiTrackLatencyBufferSettings,
        hardwareBufferSize: Int,
        neededFrames: Int,
        load: Double
    ) -> BufferRecommendation? {
        guard latencyClass != .realtime else { return nil }
        let hardware = max(1, hardwareBufferSize)
        let current = TrackLatencyPlan(latencyClass: latencyClass, settings: settings, hardwareBufferSize: hardware)
        guard neededFrames > current.renderWindowFrames else { return nil }
        guard load < sustainableLoad else { return .overloaded(latencyClass: latencyClass) }

        let step = 64.isMultiple(of: hardware) ? 64 : hardware
        let currentFrames = latencyClass == .buffered ? settings.bufferedFrames : settings.broadcastFrames
        var frames = (currentFrames / step + 1) * step
        while frames <= maximumFrames {
            var candidate = settings
            if latencyClass == .buffered { candidate.bufferedFrames = frames } else { candidate.broadcastFrames = frames }
            let plan = TrackLatencyPlan(latencyClass: latencyClass, settings: candidate, hardwareBufferSize: hardware)
            // Larger blocks take proportionally longer. The observed spike comes on top.
            let needed = Double(neededFrames) * headroom + load * Double(plan.blockFrames - current.blockFrames)
            if needed <= Double(plan.renderWindowFrames) {
                return .increase(latencyClass: latencyClass, frames: frames)
            }
            frames += step
        }
        return .overloaded(latencyClass: latencyClass)
    }

    /// - Parameters:
    ///   - peakSeconds: Longest time all Realtime tracks took in one hardware callback.
    ///   - averageSeconds: Average of the same.
    static func forRealtime(
        hardwareBufferSize: Int,
        sampleRate: Double,
        peakSeconds: Double,
        averageSeconds: Double
    ) -> BufferRecommendation {
        let hardware = Double(max(1, hardwareBufferSize))
        var frames = hardware * 2
        while frames <= 4096 {
            let needed = peakSeconds * headroom + averageSeconds * (frames / hardware - 1)
            if needed <= realtimeShare * frames / sampleRate { return .increase(latencyClass: .realtime, frames: Int(frames)) }
            frames *= 2
        }
        return .overloaded(latencyClass: .realtime)
    }

    /// For comparing recommendations of the same class. Overload outranks every size.
    var frames: Int {
        switch self {
        case .increase(_, let frames): frames
        case .overloaded: .max
        }
    }

    func message(sampleRate: Double) -> String {
        switch self {
        case .increase(.realtime, let frames):
            return "Try a hardware buffer of \(frames) frames (\(Self.milliseconds(frames, sampleRate)) ms) in Setup."
        case .increase(let latencyClass, let frames):
            return "Try setting \(latencyClass.title) to \(frames) frames (\(Self.milliseconds(frames, sampleRate)) ms) in Setup."
        case .overloaded(let latencyClass):
            return "The \(latencyClass.title) plugins need more processing time than any buffer size provides. Use fewer or lighter plugins."
        }
    }

    private static func milliseconds(_ frames: Int, _ sampleRate: Double) -> String {
        String(format: "%.1f", sampleRate > 0 ? Double(frames) / sampleRate * 1000 : 0)
    }
}
