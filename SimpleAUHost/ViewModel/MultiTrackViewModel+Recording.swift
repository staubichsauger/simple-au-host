import Foundation

enum RecordingPhase: Equatable {
    case idle
    case starting
    case active(ContinuousClock.Instant)
    case finishing
}

struct RecordingSnapshot: Codable, Sendable {
    let active: Bool
    let duration: String
    let error: String?
}

extension MultiTrackViewModel {
    var recordingSnapshot: RecordingSnapshot {
        guard case .active(let start) = recordingPhase else {
            return RecordingSnapshot(active: false, duration: "00:00:00", error: recordingError)
        }
        let seconds = Int(start.duration(to: .now).components.seconds)
        let duration = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        return RecordingSnapshot(active: true, duration: duration, error: recordingError)
    }

    var hasArmedTracks: Bool { tracks.contains { $0.isEnabled && $0.isRecordArmed } }

    func startRecording() throws {
        guard isRunning, !isBusy else { throw AudioHostError("Start the audio engine before recording.") }
        guard recordingPhase == .idle else { throw AudioHostError("A recording is already in progress.") }
        try controller.recorder.start(
            tracks: tracks,
            sampleRate: controller.recordingSampleRate,
            settings: recordingSettings,
            started: { [weak self] folder in
                self?.lastRecordingFolder = folder
                if self?.recordingPhase == .starting { self?.recordingPhase = .active(.now) }
            },
            completed: { [weak self] failure in
                // Starting a take clears old errors, except when auto record retries.
                if let failure {
                    self?.recordingError = failure
                    self?.autoRecordScheduler.didFail(now: Date())
                }
                self?.recordingPhase = .idle
            }
        )
        recordingError = nil
        recordingPhase = .starting
        autoRecordScheduler.clearRetry()
    }

    func stopRecording() {
        guard recordingPhase != .idle else { return }
        autoRecordScheduler.didStop()
        recordingPhase = .finishing
        controller.recorder.stop()
    }
}
