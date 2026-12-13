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
    var momentaryLUFS: Double?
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

/// BS.1770 K-weighting for mono/stereo. Only the audio thread mutates filter
/// history and energy blocks. The UI reads the last complete window atomically.
final class MomentaryLoudness {
    private struct Biquad {
        let feed0, feed1, feed2, feedback1, feedback2: Double
        var delay1 = 0.0
        var delay2 = 0.0

        mutating func filter(_ input: Double) -> Double {
            let output = feed0 * input + delay1
            delay1 = feed1 * input - feedback1 * output + delay2
            delay2 = feed2 * input - feedback2 * output
            return output
        }
    }

    private struct Channel {
        var shelf: Biquad
        var highPass: Biquad

        init(rate: Double) {
            let shelfWarp = tan(.pi * 1681.974450955533 / rate)
            let damping = shelfWarp / 0.7071752369554196
            let gain = pow(10.0, 3.999843853973347 / 20)
            let mid = pow(gain, 0.4996667741545416)
            let scale = 1 / (1 + damping + shelfWarp * shelfWarp)
            shelf = Biquad(
                feed0: (gain + mid * damping + shelfWarp * shelfWarp) * scale,
                feed1: 2 * (shelfWarp * shelfWarp - gain) * scale,
                feed2: (gain - mid * damping + shelfWarp * shelfWarp) * scale,
                feedback1: 2 * (shelfWarp * shelfWarp - 1) * scale,
                feedback2: (1 - damping + shelfWarp * shelfWarp) * scale
            )
            let passWarp = tan(.pi * 38.13547087602444 / rate)
            let passDamping = passWarp / 0.5003270373238773
            let norm = 1 / (1 + passDamping + passWarp * passWarp)
            highPass = Biquad(feed0: 1, feed1: -2, feed2: 1,
                              feedback1: 2 * (passWarp * passWarp - 1) * norm, feedback2: (1 - passDamping + passWarp * passWarp) * norm)
        }

        mutating func energy(_ sample: Float) -> Double {
            let weighted = highPass.filter(shelf.filter(sample.isFinite ? Double(sample) : 0))
            return weighted * weighted
        }
    }

    private var left, right: Channel
    private let blockFrames: Int
    private var frames = 0
    private var energy = 0.0
    private var previous = (0.0, 0.0, 0.0)
    private var completed = 0
    private let meanSquare = AtomicFloat()

    init(sampleRate: Double) {
        left = Channel(rate: sampleRate)
        right = left
        blockFrames = max(1, Int((sampleRate / 10).rounded()))
    }

    var value: Double? {
        let power = meanSquare.load()
        guard power.isFinite, power > 1e-12 else { return nil }
        return -0.691 + 10 * log10(Double(power))
    }

    func process(_ first: UnsafePointer<Float>, _ second: UnsafePointer<Float>?, count: Int) {
        for index in 0..<count {
            energy += left.energy(first[index])
            if let second { energy += right.energy(second[index]) }
            frames += 1
            if frames == blockFrames {
                completed += 1
                if completed >= 4 {
                    let sum = previous.0 + previous.1 + previous.2 + energy
                    meanSquare.store(Float(sum / Double(4 * blockFrames)))
                }
                previous = (previous.1, previous.2, energy)
                frames = 0
                energy = 0
            }
        }
    }
}
