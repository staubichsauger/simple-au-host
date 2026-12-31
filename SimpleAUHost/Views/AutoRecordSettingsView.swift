import SwiftUI

struct AutoRecordSettingsView: View {
    @Binding var settings: AutoRecordSettings
    let status: AutoRecordStatus?

    var body: some View {
        StudioSection("Auto Record") {
            VStack(alignment: .leading, spacing: 12) {
                StudioFormRow("Services") {
                    Toggle("Record ChurchTools services automatically", isOn: $settings.isEnabled)
                        .toggleStyle(.checkbox)
                        .help("Uses the ChurchTools connection and filter below. The audio engine must be running.")
                }
                if settings.isEnabled {
                    StudioFormRow("Start") {
                        Stepper(
                            "\(settings.startBufferMinutes) min before the service",
                            value: $settings.startBufferMinutes,
                            in: AutoRecordSettings.startBufferRange
                        )
                        .fixedSize()
                    }
                    StudioFormRow("Stop") {
                        Stepper(
                            "\(settings.stopBufferMinutes) min after the service",
                            value: $settings.stopBufferMinutes,
                            in: AutoRecordSettings.stopBufferRange,
                            step: 5
                        )
                        .fixedSize()
                    }
                    if let status {
                        StudioFormRow("") {
                            Text(status.message)
                                .font(.system(size: 11))
                                .foregroundStyle(status.isWarning ? StudioTheme.warning : StudioTheme.mutedText)
                        }
                    }
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(StudioTheme.secondaryText)
        }
    }
}
