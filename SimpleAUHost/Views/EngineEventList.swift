import AppKit
import SwiftUI

/// What happened to the audio, newest first.
struct EngineEventList: View {
    let log: EngineEventLog
    @State private var events: [EngineEvent] = []

    var body: some View {
        StudioSection("Events") {
            if let fileURL = log.fileURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .buttonStyle(StudioIconButtonStyle(size: 22))
                .help("Show Log in Finder")
            }
        } content: {
            if events.isEmpty {
                Text("Late audio, device problems, and restarts appear here")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioTheme.mutedText)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(events.reversed()) { row($0) }
                }
            }
        }
        .onAppear { events = log.events }
        .onReceive(NotificationCenter.default.publisher(for: EngineEventLog.didChange, object: log).receive(on: DispatchQueue.main)) { _ in
            events = log.events
        }
    }

    private func row(_ event: EngineEvent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(event.date.formatted(date: .omitted, time: .standard))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(StudioTheme.mutedText)
                .frame(width: 92, alignment: .leading)
            Text(event.message)
                .font(.system(size: 11))
                .foregroundStyle(tint(event.severity))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func tint(_ severity: EngineEvent.Severity) -> Color {
        switch severity {
        case .info: StudioTheme.strongText
        case .warning: StudioTheme.warning
        case .error: StudioTheme.danger
        }
    }
}
