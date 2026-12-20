import AppKit
import SwiftUI

struct RecordingSettingsView: View {
    @Binding var settings: RecordingSettings

    var body: some View {
        StudioSection("Recording") {
            VStack(alignment: .leading, spacing: 12) {
                directoryRow
                StudioFormRow("MP3 mode") {
                    HStack(spacing: 12) {
                        Picker("MP3 mode", selection: $settings.mode) {
                            ForEach(RecordingSettings.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        Text(modeHint)
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.mutedText)
                    }
                }
                if settings.mode == .vbr {
                    qualityRow("VBR quality", value: $settings.vbrQuality, hint: "0 highest quality · 9 smallest files")
                } else {
                    StudioFormRow(settings.mode == .abr ? "Average bitrate" : "Bitrate") {
                        HStack(spacing: 12) {
                            Picker("Bitrate", selection: $settings.bitrate) {
                                ForEach(RecordingSettings.bitrates, id: \.self) { Text("\($0) kbps").tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Text("≈ \(Int((Double(settings.bitrate) * 0.45).rounded())) MB per track per hour")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.mutedText)
                        }
                    }
                }
                qualityRow("Algorithm quality", value: $settings.algorithmQuality, hint: "0 most processing · 9 fastest")
                StudioFormRow("Channel mode") {
                    HStack(spacing: 12) {
                        Picker("Channel mode", selection: $settings.stereo) {
                            ForEach(RecordingSettings.Stereo.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Text(settings.stereo == .mono ? "Mix stereo tracks down to mono" : "Mono tracks stay mono")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.mutedText)
                    }
                }
                StudioFormRow("Sample rate") {
                    Picker("MP3 sample rate", selection: $settings.sampleRate) {
                        ForEach(RecordingSettings.sampleRates, id: \.self) { rate in
                            Text(rate == 0 ? "Automatic" : "\(rate) Hz").tag(rate)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                StudioFormRow("Recording gain") {
                    HStack(spacing: 12) {
                        Stepper("\(settings.gainDB) dB", value: $settings.gainDB, in: -24...12)
                            .fixedSize()
                        Text(settings.gainDB > 0 ? "Positive gain can cause clipping" : "Applies only to recorded files")
                            .font(.system(size: 11))
                            .foregroundStyle(settings.gainDB > 0 ? StudioTheme.warning : StudioTheme.mutedText)
                    }
                }
                filterRow("Low-pass", value: $settings.lowPass, range: 5000...(settings.sampleRate == 32000 ? 16000 : 20500), automatic: true)
                filterRow("High-pass", value: $settings.highPass, range: 550...4000, automatic: false)
                StudioFormRow("CPU scheduling") {
                    HStack(spacing: 12) {
                        Picker("CPU scheduling", selection: $settings.scheduling) {
                            ForEach(RecordingSettings.Scheduling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        if settings.scheduling == .adaptive {
                            Text("Boost priority when buffers exceed 50%")
                                .font(.system(size: 11))
                                .foregroundStyle(StudioTheme.mutedText)
                        }
                    }
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(StudioTheme.secondaryText)
            .onChange(of: settings.sampleRate) { _, rate in
                if rate == 32000 { settings.lowPass = min(settings.lowPass, 16000) }
            }
        }
    }

    private var modeHint: String {
        switch settings.mode {
        case .cbr: "Constant bitrate"
        case .abr: "Average bitrate"
        case .vbr: "Variable bitrate · Rack overrides use CBR"
        }
    }

    private var directoryRow: some View {
        StudioFormRow("Save takes in") {
            HStack(spacing: 8) {
                let path = settings.directory?.path ?? "~/Music/SAH/Recordings"
                Text(path)
                    .foregroundStyle(StudioTheme.strongText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.directoryURL = settings.directory
                    panel.prompt = "Choose"
                    if panel.runModal() == .OK { settings.directory = panel.url }
                }
                .buttonStyle(StudioSecondaryButtonStyle())
                if settings.directory != nil {
                    Button("Use Default") { settings.directory = nil }
                        .buttonStyle(StudioSecondaryButtonStyle())
                }
            }
        }
    }

    private func qualityRow(_ title: String, value: Binding<Int>, hint: String) -> some View {
        StudioFormRow(title) {
            HStack(spacing: 12) {
                Picker(title, selection: value) {
                    ForEach(0...9, id: \.self) { Text("\($0)").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(StudioTheme.mutedText)
            }
        }
    }

    private func filterRow(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, automatic: Bool) -> some View {
        StudioFormRow(title) {
            HStack(spacing: 12) {
                Picker(title, selection: Binding(
                    get: { value.wrappedValue > 0 ? 1 : (automatic ? value.wrappedValue : -1) },
                    set: { value.wrappedValue = $0 == 1 ? range.lowerBound : $0 }
                )) {
                    if automatic { Text("Automatic").tag(0) }
                    Text("Disabled").tag(-1)
                    Text("Custom").tag(1)
                }
                .labelsHidden()
                .fixedSize()
                if value.wrappedValue > 0 {
                    Slider(value: Binding(
                        get: { Double(value.wrappedValue) },
                        set: { value.wrappedValue = Int($0) }
                    ), in: Double(range.lowerBound)...Double(range.upperBound), step: 50)
                    .frame(width: 160)
                    Stepper("\(value.wrappedValue) Hz", value: value, in: range, step: 50)
                        .fixedSize()
                }
            }
        }
    }
}
