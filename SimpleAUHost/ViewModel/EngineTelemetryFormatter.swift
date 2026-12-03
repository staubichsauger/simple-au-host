import Foundation

struct EngineTelemetryStrings {
    let telemetrySummary: String
    let ringTelemetrySummary: String
    let workerTelemetrySummary: String
    let realtimeTelemetrySummary: String
    let bufferedTelemetrySummary: String
    let broadcastTelemetrySummary: String
}

enum EngineTelemetryFormatter {
    static func strings(for telemetry: AudioEngineTelemetrySnapshot) -> EngineTelemetryStrings {
        EngineTelemetryStrings(
            telemetrySummary: "\(telemetry.peakInputCallbackFrames) / \(telemetry.peakOutputCallbackFrames) frames",
            ringTelemetrySummary: ringString(telemetry),
            workerTelemetrySummary: workerString(telemetry),
            realtimeTelemetrySummary: realtimeString(telemetry.realtime),
            bufferedTelemetrySummary: bufferedString(telemetry.buffered),
            broadcastTelemetrySummary: bufferedString(telemetry.broadcast)
        )
    }

    private static func ringString(_ telemetry: AudioEngineTelemetrySnapshot) -> String {
        let inputOccupancy = occupancyString(
            telemetry.peakInputRingOccupancyFrames,
            capacity: telemetry.inputRingCapacityFrames
        )
        let outputOccupancy = occupancyString(
            telemetry.peakOutputRingOccupancyFrames,
            capacity: telemetry.outputRingCapacityFrames
        )

        return "\(inputOccupancy) / \(outputOccupancy)"
    }

    private static func workerString(_ telemetry: AudioEngineTelemetrySnapshot) -> String {
        [
            "\(telemetry.workerShardCount) shards",
            "avg \(telemetry.averageTrackRenderDurationMicros)/\(telemetry.averageShardRenderDurationMicros) µs",
            "peak \(telemetry.peakTrackRenderDurationMicros)/\(telemetry.peakShardRenderDurationMicros) µs",
            "\(telemetry.peakShardUtilizationPercent)%",
            "\(telemetry.peakWorkerWakeupsPerSecond)/s"
        ].joined(separator: " · ")
    }

    private static func realtimeString(_ telemetry: LatencyClassTelemetrySnapshot) -> String {
        "\(telemetry.trackCount) tracks · avg \(telemetry.averageTrackRenderDurationMicros) µs · peak \(telemetry.peakTrackRenderDurationMicros) µs"
    }

    private static func bufferedString(
        _ telemetry: LatencyClassTelemetrySnapshot
    ) -> String {
        [
            "\(telemetry.trackCount) tracks",
            "\(telemetry.workerShardCount) shards",
            "avg \(telemetry.averageTrackRenderDurationMicros)/\(telemetry.averageShardRenderDurationMicros) µs",
            "peak \(telemetry.peakTrackRenderDurationMicros)/\(telemetry.peakShardRenderDurationMicros) µs",
            "\(telemetry.peakShardUtilizationPercent)%",
            "\(telemetry.peakWorkerWakeupsPerSecond)/s"
        ].joined(separator: " · ")
    }

    private static func occupancyString(_ frames: UInt64, capacity: Int) -> String {
        guard capacity > 0 else {
            return "\(frames) frames"
        }
        let percent = Double(frames) / Double(capacity) * 100
        return "\(frames) frames (\(Int(percent.rounded()))%)"
    }
}
