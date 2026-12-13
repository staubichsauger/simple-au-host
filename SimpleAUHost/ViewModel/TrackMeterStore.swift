import Combine
import Foundation

struct TrackChannelMeterState: Equatable {
    static let silenceDB: Double = -120.0
    static let meterFloorDB: Double = -60.0
    static let releaseDBPerSecond: Double = 28.0
    static let peakHoldDurationSeconds: Double = 1.2
    static let peakHoldReleaseDBPerSecond: Double = 20.0
    static let linearSilenceThreshold: Float = 1e-6

    var levelLinear: Float = 0
    var peakHoldLinear: Float = 0
    var peakHoldRemainingSeconds: Double = 0

    var levelDB: Double {
        Self.decibels(forLinear: levelLinear)
    }

    var peakHoldDB: Double {
        Self.decibels(forLinear: peakHoldLinear)
    }

    var normalizedLevel: Double {
        Self.normalizedPosition(forDecibels: levelDB)
    }

    var normalizedPeakHold: Double {
        Self.normalizedPosition(forDecibels: peakHoldDB)
    }

    mutating func update(withLinearPeak rawPeak: Float, deltaTime: Double) {
        let peak = rawPeak.isFinite && rawPeak > 0 ? rawPeak : 0
        let clampedDelta = max(0.0, deltaTime)

        if peak >= levelLinear {
            levelLinear = peak
        } else if levelLinear > 0 {
            let decayFactor = Float(pow(10.0, (-Self.releaseDBPerSecond * clampedDelta) / 20.0))
            let decayed = max(peak, levelLinear * decayFactor)
            levelLinear = decayed < Self.linearSilenceThreshold ? 0 : decayed
        }

        if peak >= peakHoldLinear && peak > Self.linearSilenceThreshold {
            peakHoldLinear = peak
            peakHoldRemainingSeconds = Self.peakHoldDurationSeconds
        } else if peakHoldLinear > 0 {
            if peakHoldRemainingSeconds > clampedDelta {
                peakHoldRemainingSeconds -= clampedDelta
            } else {
                let overflowTime = clampedDelta - peakHoldRemainingSeconds
                peakHoldRemainingSeconds = 0
                let decayFactor = Float(pow(10.0, (-Self.peakHoldReleaseDBPerSecond * max(overflowTime, clampedDelta)) / 20.0))
                let decayed = peakHoldLinear * decayFactor
                peakHoldLinear = max(levelLinear, decayed < Self.linearSilenceThreshold ? 0 : decayed)
            }
        }
    }

    static func decibels(forLinear linear: Float) -> Double {
        guard linear.isFinite, linear > linearSilenceThreshold else {
            return silenceDB
        }
        let decibels = 20.0 * log10(Double(linear))
        return min(max(decibels, silenceDB), 24.0)
    }

    static func normalizedPosition(forDecibels decibels: Double) -> Double {
        guard decibels.isFinite else { return 0 }
        let span = -meterFloorDB
        guard span > 0 else { return 0 }
        return min(max((decibels - meterFloorDB) / span, 0.0), 1.0)
    }
}

struct TrackMeterState: Equatable {
    static let signalPresentThresholdDB: Double = -50.0

    var inputLeft: TrackChannelMeterState = .init()
    var inputRight: TrackChannelMeterState?
    var outputLeft: TrackChannelMeterState = .init()
    var outputRight: TrackChannelMeterState?
    var inputClipped = false
    var outputClipped = false
    var momentaryLUFS: Double?

    static func silent(channelCount: Int) -> TrackMeterState {
        let isStereo = channelCount >= 2
        return TrackMeterState(
            inputLeft: .init(),
            inputRight: isStereo ? .init() : nil,
            outputLeft: .init(),
            outputRight: isStereo ? .init() : nil,
            inputClipped: false,
            outputClipped: false
        )
    }

    var isClipped: Bool {
        inputClipped || outputClipped
    }

    var inputPeakDB: Double {
        if let inputRight {
            return max(inputLeft.levelDB, inputRight.levelDB)
        }
        return inputLeft.levelDB
    }

    var outputPeakDB: Double {
        if let outputRight {
            return max(outputLeft.levelDB, outputRight.levelDB)
        }
        return outputLeft.levelDB
    }

    var inputChannelPeaksDB: [Double] {
        if let inputRight {
            return [Self.roundedDB(inputLeft.levelDB), Self.roundedDB(inputRight.levelDB)]
        }
        return [Self.roundedDB(inputLeft.levelDB)]
    }

    var outputChannelPeaksDB: [Double] {
        if let outputRight {
            return [Self.roundedDB(outputLeft.levelDB), Self.roundedDB(outputRight.levelDB)]
        }
        return [Self.roundedDB(outputLeft.levelDB)]
    }

    var hasSignal: Bool {
        inputPeakDB > Self.signalPresentThresholdDB || outputPeakDB > Self.signalPresentThresholdDB
    }

    mutating func update(with sample: RawTrackMeterSample, deltaTime: Double) {
        momentaryLUFS = sample.momentaryLUFS
        inputLeft.update(withLinearPeak: sample.inputPeakLeft, deltaTime: deltaTime)
        if let rightPeak = sample.inputPeakRight {
            var right = inputRight ?? TrackChannelMeterState()
            right.update(withLinearPeak: rightPeak, deltaTime: deltaTime)
            inputRight = right
        } else {
            inputRight = nil
        }

        outputLeft.update(withLinearPeak: sample.outputPeakLeft, deltaTime: deltaTime)
        if let rightPeak = sample.outputPeakRight {
            var right = outputRight ?? TrackChannelMeterState()
            right.update(withLinearPeak: rightPeak, deltaTime: deltaTime)
            outputRight = right
        } else {
            outputRight = nil
        }

        if sample.inputClipped {
            inputClipped = true
        }
        if sample.outputClipped {
            outputClipped = true
        }
    }

    static func roundedDB(_ value: Double) -> Double {
        guard value.isFinite else { return TrackChannelMeterState.silenceDB }
        let clamped = min(max(value, TrackChannelMeterState.silenceDB), 24.0)
        return (clamped * 10.0).rounded() / 10.0
    }
}

/// Holds high-frequency per-track meter state in its own `ObservableObject` so
/// 25 Hz polling only invalidates meter views rather than the full workspace.
@MainActor
final class TrackMeterStore: ObservableObject {
    static let pollIntervalSeconds: Double = 0.04

    @Published private(set) var metersByTrackID: [UUID: TrackMeterState] = [:]

    func meterState(for trackID: UUID, channelCount: Int) -> TrackMeterState {
        if let existing = metersByTrackID[trackID] {
            return existing
        }
        return TrackMeterState.silent(channelCount: channelCount)
    }

    func ingest(_ samples: [RawTrackMeterSample], deltaTime: Double = pollIntervalSeconds) {
        var nextMeters = metersByTrackID
        var activeIDs = Set<UUID>()
        activeIDs.reserveCapacity(samples.count)

        for sample in samples {
            activeIDs.insert(sample.trackID)
            var state = nextMeters[sample.trackID] ?? TrackMeterState.silent(channelCount: sample.channelCount)
            state.update(with: sample, deltaTime: deltaTime)
            nextMeters[sample.trackID] = state
        }

        for trackID in nextMeters.keys where !activeIDs.contains(trackID) {
            nextMeters.removeValue(forKey: trackID)
        }

        if nextMeters != metersByTrackID {
            metersByTrackID = nextMeters
        }
    }

    func clearClip(for trackID: UUID) {
        guard var state = metersByTrackID[trackID], state.isClipped else { return }
        state.inputClipped = false
        state.outputClipped = false
        metersByTrackID[trackID] = state
    }

    func clearAllClips() {
        var nextMeters = metersByTrackID
        var didChange = false
        for (trackID, var state) in nextMeters where state.isClipped {
            state.inputClipped = false
            state.outputClipped = false
            nextMeters[trackID] = state
            didChange = true
        }
        if didChange {
            metersByTrackID = nextMeters
        }
    }

    func reset() {
        if !metersByTrackID.isEmpty {
            metersByTrackID = [:]
        }
    }
}

extension MultiTrackViewModel {
    func setTrackInputTrimDB(_ decibels: Double, for trackID: UUID) {
        guard let index = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        let clamped = MultiTrackTrackConfiguration.clampedInputTrimDB(decibels)
        let rounded = (clamped * 10.0).rounded() / 10.0
        let normalized = rounded == 0 ? 0.0 : rounded
        guard tracks[index].inputTrimDB != normalized else { return }
        tracks[index].inputTrimDB = normalized
        if isRunning {
            controller.setTrackInputTrimDB(normalized, for: trackID)
        }
    }

    func nudgeTrackInputTrimDB(_ deltaDB: Double, for trackID: UUID) {
        guard deltaDB.isFinite,
              let track = tracks.first(where: { $0.id == trackID }) else { return }
        setTrackInputTrimDB(track.inputTrimDB + deltaDB, for: trackID)
    }

    func resetTrackInputTrim(for trackID: UUID) {
        setTrackInputTrimDB(0.0, for: trackID)
    }

    func setTrackMuted(_ isMuted: Bool, for trackID: UUID) {
        guard let index = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        guard tracks[index].isMuted != isMuted else { return }
        tracks[index].isMuted = isMuted
        if isRunning {
            controller.setTrackMuted(isMuted, for: trackID)
        }
    }

    func toggleTrackMute(for trackID: UUID) {
        guard let track = tracks.first(where: { $0.id == trackID }) else { return }
        setTrackMuted(!track.isMuted, for: trackID)
    }

    func clearTrackClip(for trackID: UUID) {
        controller.clearTrackClipLatch(for: trackID)
        meterStore.clearClip(for: trackID)
    }

    func clearAllTrackClips() {
        controller.clearAllTrackClipLatches()
        meterStore.clearAllClips()
    }

    func syncTrackSignalControlsToRunningEngine() {
        for track in tracks where track.isEnabled {
            controller.setTrackInputTrimDB(track.inputTrimDB, for: track.id)
            controller.setTrackMuted(track.isMuted, for: track.id)
        }
    }

    func startTrackMeterPolling() {
        stopTrackMeterPolling(resetMeters: false)
        let interval = TrackMeterStore.pollIntervalSeconds
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                let samples = self.controller.consumeTrackMeterSamples()
                self.meterStore.ingest(samples, deltaTime: interval)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trackMeterPollTimer = timer
    }

    func stopTrackMeterPolling(resetMeters: Bool) {
        trackMeterPollTimer?.invalidate()
        trackMeterPollTimer = nil
        if resetMeters {
            meterStore.reset()
        }
    }
}
