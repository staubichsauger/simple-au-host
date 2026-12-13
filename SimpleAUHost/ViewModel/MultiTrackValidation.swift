import Foundation

enum MultiTrackValidation {
    static func normalizedBroadcastPrerollMultiplier(_ value: Int) -> Int {
        min(max(value, 1), 3)
    }

    static func normalizedInternalBufferSize(_ value: Int, hardwareBufferSize: Int) -> Int {
        let minimum = max(1, hardwareBufferSize)
        let maximum = 16_384
        let clamped = min(max(value, minimum), maximum)
        let remainder = clamped % minimum
        if remainder == 0 {
            return clamped
        }
        return min(clamped + (minimum - remainder), maximum)
    }

    static func validateLatencyBufferText(
        _ text: String,
        for latencyClass: TrackLatencyClass,
        hardwareBufferSize: Int
    ) -> String? {
        guard hardwareBufferSize > 0 else {
            return "Select a valid hardware buffer size first."
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else {
            return "\(latencyClass.title) buffer must be numeric."
        }

        guard value >= hardwareBufferSize else {
            return "\(latencyClass.title) buffer must be at least the hardware buffer."
        }

        guard value <= 16_384 else {
            return "\(latencyClass.title) buffer must not exceed 16384 frames."
        }

        guard value % hardwareBufferSize == 0 else {
            return "\(latencyClass.title) buffer must be a multiple of hardware buffer."
        }

        return nil
    }

    static func sanitizedTrack(
        _ track: MultiTrackTrackConfiguration,
        inputDevice: AudioDeviceInfo?,
        outputDevice: AudioDeviceInfo?
    ) -> MultiTrackTrackConfiguration {
        var track = track
        if let inputDevice {
            let maxStart = max(1, inputDevice.inputChannelCount - track.channelCount + 1)
            track.inputStartChannel = min(max(1, track.inputStartChannel), maxStart)
        } else {
            track.inputStartChannel = 1
        }

        if let outputDevice {
            let maxStart = max(1, outputDevice.outputChannelCount - track.channelCount + 1)
            track.outputStartChannel = min(max(1, track.outputStartChannel), maxStart)
        } else {
            track.outputStartChannel = 1
        }

        track.inputTrimDB = MultiTrackTrackConfiguration.clampedInputTrimDB(track.inputTrimDB)

        return track
    }

    static func validateTrack(
        _ track: MultiTrackTrackConfiguration,
        inputDevice: AudioDeviceInfo?,
        outputDevice: AudioDeviceInfo?,
        availablePluginIDs: Set<String>
    ) -> String? {
        guard track.isEnabled else { return nil }
        guard let inputDevice, let outputDevice else {
            return "Select an audio interface."
        }

        guard !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Every enabled track needs a name."
        }

        guard track.inputStartChannel >= 1,
              track.inputStartChannel <= inputDevice.inputChannelCount - track.channelCount + 1 else {
            return "\(track.name) has an invalid input channel range for the selected interface."
        }

        guard track.outputStartChannel >= 1,
              track.outputStartChannel <= outputDevice.outputChannelCount - track.channelCount + 1 else {
            return "\(track.name) has an invalid output channel range for the selected interface."
        }

        guard track.isOutputAssigned else {
            return "\(track.name) has no output channel."
        }

        for insert in track.plugins {
            if let pluginID = insert.pluginID, !availablePluginIDs.contains(pluginID) {
                return "\(track.name): plugin not installed."
            }
        }

        return nil
    }

    static func validateExclusiveOutputRouting(
        for tracks: [MultiTrackTrackConfiguration]
    ) -> String? {
        var channelOwners: [Int: String] = [:]

        for track in tracks where track.isEnabled && track.isOutputAssigned {
            guard track.outputStartChannel >= 1,
                  track.outputStartChannel <= Int.max - track.channelCount else {
                return "\(track.name) has an invalid output channel range."
            }
            let outputChannels = track.outputStartChannel..<(track.outputStartChannel + track.channelCount)
            for channel in outputChannels {
                if let existingOwner = channelOwners[channel] {
                    return "\(track.name) conflicts with \(existingOwner) on output channel \(channel). Outputs are exclusive."
                }
                channelOwners[channel] = track.name
            }
        }

        return nil
    }

    static func outputChannelsAreAvailable(
        for track: MultiTrackTrackConfiguration,
        proposedStartChannel: Int,
        tracks: [MultiTrackTrackConfiguration]
    ) -> Bool {
        guard proposedStartChannel >= 1,
              proposedStartChannel <= Int.max - track.channelCount else {
            return false
        }
        let proposedRange = proposedStartChannel..<(proposedStartChannel + track.channelCount)

        for otherTrack in tracks where otherTrack.id != track.id && otherTrack.isEnabled && otherTrack.isOutputAssigned {
            guard otherTrack.outputStartChannel >= 1,
                  otherTrack.outputStartChannel <= Int.max - otherTrack.channelCount else {
                continue
            }
            let otherRange = otherTrack.outputStartChannel..<(otherTrack.outputStartChannel + otherTrack.channelCount)
            if proposedRange.overlaps(otherRange) {
                return false
            }
        }

        return true
    }

    /// First output start channel for `track` that overlaps no other track. Channels used only by
    /// disabled tracks are a fallback, so re-enabling those tracks stays conflict-free when possible.
    /// Returns nil when every placement would conflict with an enabled track.
    static func firstFreeOutputStartChannel(
        for track: MultiTrackTrackConfiguration,
        tracks: [MultiTrackTrackConfiguration],
        outputDevice: AudioDeviceInfo
    ) -> Int? {
        let maxStart = outputDevice.outputChannelCount - track.channelCount + 1
        guard maxStart >= 1 else { return nil }

        let others = tracks.filter { $0.id != track.id && $0.isOutputAssigned }

        func isFree(_ start: Int, against blockers: [MultiTrackTrackConfiguration]) -> Bool {
            let proposed = start..<(start + track.channelCount)
            return !blockers.contains { other in
                guard other.outputStartChannel >= 1,
                      other.outputStartChannel <= Int.max - other.channelCount else {
                    return false
                }
                return proposed.overlaps(other.outputStartChannel..<(other.outputStartChannel + other.channelCount))
            }
        }

        if let start = (1...maxStart).first(where: { isFree($0, against: others) }) {
            return start
        }
        let enabledOthers = others.filter(\.isEnabled)
        return (1...maxStart).first { isFree($0, against: enabledOthers) }
    }
}
