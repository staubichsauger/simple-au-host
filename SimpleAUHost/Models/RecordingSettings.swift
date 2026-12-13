import Foundation

struct RecordingSettings: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable {
        case cbr = "CBR"
        case abr = "ABR"
        case vbr = "VBR"
    }

    enum Stereo: String, Codable, CaseIterable {
        case automatic = "Automatic"
        case joint = "Joint Stereo"
        case stereo = "Stereo"
        case mono = "Mono"
    }

    enum Scheduling: String, Codable, CaseIterable {
        case adaptive = "Adaptive"
        case background = "Background"
        case utility = "Utility"
    }

    static let bitrates = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    static let sampleRates = [0, 32000, 44100, 48000]
    private static let key = "recording.settings.v1"

    var mode: Mode = .cbr
    var bitrate = 320
    var vbrQuality = 2
    var algorithmQuality = 2
    var stereo: Stereo = .joint
    var sampleRate = 0
    // LAME uses 0 for automatic, -1 for disabled, positive values for Hz.
    var lowPass = 0
    var highPass = 0
    var gainDB = 0
    var scheduling: Scheduling = .adaptive
    var directory: URL?

    func outputRate(inputRate: Int) -> Int {
        if sampleRate != 0 { return sampleRate }
        if inputRate == 32000 { return 32000 }
        return [44100, 88200, 176400].contains(inputRate) ? 44100 : 48000
    }

    func resolved(for track: MultiTrackTrackConfiguration) -> Self {
        var settings = self
        if let override = track.recordingBitrate {
            settings.bitrate = override
            // A fixed kbps override has no VBR quality equivalent.
            if mode == .vbr { settings.mode = .cbr }
        }
        if track.channelCount == 1 { settings.stereo = .mono }
        return settings
    }

    var isValid: Bool {
        Self.bitrates.contains(bitrate) && Self.sampleRates.contains(sampleRate)
            && (0...9).contains(algorithmQuality) && (0...9).contains(vbrQuality)
            && (-24...12).contains(gainDB)
            && ((-1...0).contains(highPass) || (550...4000).contains(highPass))
            && ((-1...0).contains(lowPass) || (5000...20500).contains(lowPass))
            && (directory?.isFileURL ?? true)
    }

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(Self.self, from: data),
              settings.isValid else { return Self() }
        return settings
    }

    func save(to defaults: UserDefaults) {
        guard isValid, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
