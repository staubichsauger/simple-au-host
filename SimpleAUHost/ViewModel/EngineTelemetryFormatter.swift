import Foundation

struct EngineTelemetryStrings: Equatable {
    var callbacks = "0 / 0 frames"
    var realtime = "0 tracks"
    var buffered = "0 tracks"
    var broadcast = "0 tracks"
    /// What to change so late audio would have been on time. Empty while nothing was late.
    var recommendations: [String] = []
}

enum EngineTelemetryFormatter {
    static func strings(for telemetry: AudioEngineTelemetrySnapshot) -> EngineTelemetryStrings {
        EngineTelemetryStrings(
            callbacks: "\(telemetry.peakInputCallbackFrames) / \(telemetry.peakOutputCallbackFrames) frames",
            realtime: realtimeString(telemetry),
            buffered: workerString(telemetry.buffered, sampleRate: telemetry.sampleRate),
            broadcast: workerString(telemetry.broadcast, sampleRate: telemetry.sampleRate),
            recommendations: telemetry.classes.compactMap { $0.recommendation?.message(sampleRate: telemetry.sampleRate) }
        )
    }

    private static func realtimeString(_ telemetry: AudioEngineTelemetrySnapshot) -> String {
        let detail = telemetry.realtime
        guard detail.trackCount > 0 else { return "0 tracks" }
        let cores = telemetry.realtimeHelperCount + 1
        return [
            detail.trackCount == 1 ? "1 track" : "\(detail.trackCount) tracks",
            "delay 0",
            renderTime(detail),
            cores == 1 ? "1 core" : "\(cores) cores",
            "peak \(detail.peakTrackRenderDurationMicros) µs"
        ].joined(separator: " · ")
    }

    private static func workerString(_ telemetry: LatencyClassTelemetrySnapshot, sampleRate: Double) -> String {
        guard telemetry.trackCount > 0 else { return "0 tracks" }
        return [
            telemetry.trackCount == 1 ? "1 track" : "\(telemetry.trackCount) tracks",
            "delay \(delay(telemetry.delayFrames, sampleRate: sampleRate))",
            renderTime(telemetry),
            telemetry.workerShardCount == 1 ? "1 worker" : "\(telemetry.workerShardCount) workers",
            "peak \(telemetry.peakShardRenderDurationMicros) µs"
        ].joined(separator: " · ")
    }

    private static func renderTime(_ telemetry: LatencyClassTelemetrySnapshot) -> String {
        "used \(telemetry.peakNeededFrames) of \(telemetry.renderWindowFrames) fr"
    }

    /// The same wording everywhere a delay is shown.
    static func delay(_ frames: Int, sampleRate: Double) -> String {
        guard sampleRate > 0 else { return "\(frames) fr" }
        return "\(frames) fr / \((Double(frames) / sampleRate * 1_000).formatted(.number.precision(.fractionLength(1)))) ms"
    }
}
