import Foundation

struct LatencyClassTelemetrySnapshot {
    let trackCount: Int
    let workerShardCount: Int
    let peakTrackRenderDurationMicros: UInt64
    let averageTrackRenderDurationMicros: UInt64
    let peakShardRenderDurationMicros: UInt64
    let averageShardRenderDurationMicros: UInt64
    let peakShardUtilizationPercent: UInt64
    let peakWorkerWakeupsPerSecond: UInt64

    static let zero = LatencyClassTelemetrySnapshot(
        trackCount: 0,
        workerShardCount: 0,
        peakTrackRenderDurationMicros: 0,
        averageTrackRenderDurationMicros: 0,
        peakShardRenderDurationMicros: 0,
        averageShardRenderDurationMicros: 0,
        peakShardUtilizationPercent: 0,
        peakWorkerWakeupsPerSecond: 0
    )
}

struct AudioEngineTelemetrySnapshot {
    let peakInputCallbackFrames: UInt64
    let peakOutputCallbackFrames: UInt64
    let peakEffectRenderFrames: UInt64
    let peakInputRingOccupancyFrames: UInt64
    let peakOutputRingOccupancyFrames: UInt64
    let inputRingCapacityFrames: Int
    let outputRingCapacityFrames: Int
    let peakTrackRenderDurationMicros: UInt64
    let averageTrackRenderDurationMicros: UInt64
    let peakShardRenderDurationMicros: UInt64
    let averageShardRenderDurationMicros: UInt64
    let peakShardUtilizationPercent: UInt64
    let peakWorkerWakeupsPerSecond: UInt64
    let workerShardCount: Int
    let realtime: LatencyClassTelemetrySnapshot
    let buffered: LatencyClassTelemetrySnapshot
    let broadcast: LatencyClassTelemetrySnapshot

    static let zero = AudioEngineTelemetrySnapshot(
        peakInputCallbackFrames: 0,
        peakOutputCallbackFrames: 0,
        peakEffectRenderFrames: 0,
        peakInputRingOccupancyFrames: 0,
        peakOutputRingOccupancyFrames: 0,
        inputRingCapacityFrames: 0,
        outputRingCapacityFrames: 0,
        peakTrackRenderDurationMicros: 0,
        averageTrackRenderDurationMicros: 0,
        peakShardRenderDurationMicros: 0,
        averageShardRenderDurationMicros: 0,
        peakShardUtilizationPercent: 0,
        peakWorkerWakeupsPerSecond: 0,
        workerShardCount: 0,
        realtime: .zero,
        buffered: .zero,
        broadcast: .zero
    )
}

struct TrackPluginLatencySnapshot: Hashable {
    let trackID: UUID
    let pluginLatencyFrames: Int
}

struct RawTrackMeterSample: Sendable, Equatable {
    let trackID: UUID
    let channelCount: Int
    let inputPeakLeft: Float
    let inputPeakRight: Float?
    let outputPeakLeft: Float
    let outputPeakRight: Float?
    let inputClipped: Bool
    let outputClipped: Bool
}

/// Lock-free, allocation-free linear gain ramp used on the audio thread so
/// live trim and mute changes transition smoothly without clicks.
struct RealtimeGainSmoother {
    private(set) var currentGain: Float
    private var activeTargetGain: Float
    private var stepPerSample: Float = 0
    private var remainingRampFrames: Int = 0
    let rampFrames: Int

    init(initialGain: Float, sampleRate: Double, rampDurationSeconds: Double = 0.008) {
        self.currentGain = initialGain
        self.activeTargetGain = initialGain
        self.rampFrames = max(1, Int((max(1.0, sampleRate) * rampDurationSeconds).rounded()))
    }

    /// Updates the target gain if it changed and returns `true` when steady
    /// (no ramp in progress).
    @inline(__always)
    mutating func prepare(targetGain: Float) -> Bool {
        if targetGain != activeTargetGain {
            activeTargetGain = targetGain
            let delta = targetGain - currentGain
            if abs(delta) < 1e-6 {
                currentGain = targetGain
                stepPerSample = 0
                remainingRampFrames = 0
            } else {
                stepPerSample = delta / Float(rampFrames)
                remainingRampFrames = rampFrames
            }
        }
        return remainingRampFrames == 0
    }

    @inline(__always)
    mutating func nextSampleGain() -> Float {
        if remainingRampFrames > 0 {
            currentGain += stepPerSample
            remainingRampFrames -= 1
            if remainingRampFrames == 0 {
                currentGain = activeTargetGain
            }
        }
        return currentGain
    }
}
