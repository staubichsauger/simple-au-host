import SwiftUI

struct PerformTabView: View {
    @ObservedObject var viewModel: MultiTrackViewModel
    let requestSessionLoad: (URL) -> Void

    var body: some View {
        HSplitView {
            GeometryReader { pane in
                performTrackBoard(width: pane.size.width)
            }
            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            performTuningPane
                .frame(minWidth: 460, idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func performTrackBoard(width: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                StudioSection("Tracks") {
                    if viewModel.tracks.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .foregroundStyle(StudioTheme.mutedText)
                            Text("Add a track in Rack")
                                .font(.system(size: 12))
                                .foregroundStyle(StudioTheme.mutedText)
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(viewModel.tracks) { track in
                                performTrackRow(track, paneWidth: width)
                            }
                        }
                    }
                }

                StudioSection("Shows") {
                    SavedShowsList(viewModel: viewModel, requestSessionLoad: requestSessionLoad)
                }
            }
            .padding(StudioTheme.gutter)
        }
        .background(StudioTheme.background)
    }

    private func performTrackRow(_ track: MultiTrackTrackConfiguration, paneWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                StatusDot(color: trackStatusDotColor(for: track), size: 6)
                    .help(trackStatusDotHelp(for: track))
                Text(track.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(track.isEnabled ? StudioTheme.strongText : StudioTheme.mutedText)
                    .lineLimit(1)
                    .frame(minWidth: 64, alignment: .leading)

                if let summary = viewModel.tuneStrengthParameterSummary(for: track) {
                    Text(summary)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(StudioTheme.mutedText)
                        .lineLimit(1)
                        .help(summary)
                }

                Spacer(minLength: 4)

                if track.latencyClass == .broadcast {
                    LoudnessReadout(trackID: track.id, meterStore: viewModel.meterStore)
                }

                if track.isEnabled && track.isRecordArmed {
                    recordBadge(for: track)
                }

                muteButton(for: track)

                if viewModel.trackHasConfiguredTuneInsert(track) {
                    // Select one picker from the pane width instead of measuring both on every update.
                    let reservedWidth: CGFloat = (track.latencyClass == .broadcast ? 88 : 0)
                        + (track.isEnabled && track.isRecordArmed ? 42 : 0)
                    let availableWidth = paneWidth - reservedWidth
                    if availableWidth >= 600 {
                        speedPicker(for: track).pickerStyle(.segmented).fixedSize()
                    } else {
                        speedPicker(for: track).pickerStyle(.menu).frame(width: 92)
                    }
                }
            }

            HStack(spacing: 8) {
                TrimField(
                    value: track.inputTrimDB,
                    preview: { viewModel.previewTrackInputTrimDB($0, for: track.id) },
                    setValue: { viewModel.setTrackInputTrimDB($0, for: track.id) }
                )
                TrackMeterStripView(
                    trackID: track.id,
                    channelCount: track.channelCount,
                    isMuted: track.isMuted,
                    meterStore: viewModel.meterStore,
                    onClearClip: { viewModel.clearTrackClip(for: track.id) }
                )
            }
            .padding(.leading, 14)
        }
        .padding(.vertical, 9)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func recordBadge(for track: MultiTrackTrackConfiguration) -> some View {
        let isRecording: Bool = switch viewModel.recordingPhase {
        case .starting, .active: true
        case .idle, .finishing: false
        }
        return Text("REC")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isRecording ? StudioTheme.danger : StudioTheme.danger.opacity(0.18))
            )
            .foregroundStyle(isRecording ? Color.white : StudioTheme.danger)
            .help(
                isRecording
                    ? "Recording (\(track.recordingSource.rawValue))"
                    : "Armed for recording (\(track.recordingSource.rawValue)) — configure in Rack"
            )
    }

    private func muteButton(for track: MultiTrackTrackConfiguration) -> some View {
        Button {
            viewModel.toggleTrackMute(for: track.id)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: track.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                    .font(.system(size: 9, weight: .bold))
                Text("MUTE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
            }
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(track.isMuted ? StudioTheme.danger : StudioTheme.control)
            )
            .foregroundStyle(track.isMuted ? Color.white : StudioTheme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(track.isMuted ? "Unmute track output" : "Mute track output")
    }

    private func speedPicker(for track: MultiTrackTrackConfiguration) -> some View {
        Picker("Tune Speed", selection: Binding(
            get: { track.tuneStrength },
            set: { viewModel.setTuneStrength($0, for: track.id) }
        )) {
            ForEach(TuneStrengthPreset.allCases) { preset in
                Text(preset.title).tag(preset)
            }
        }
        .controlSize(.small)
        .labelsHidden()
    }

    private func trackStatusDotColor(for track: MultiTrackTrackConfiguration) -> Color {
        guard track.isEnabled else { return StudioTheme.mutedText }
        return track.isMuted ? StudioTheme.danger : StudioTheme.success
    }

    private func trackStatusDotHelp(for track: MultiTrackTrackConfiguration) -> String {
        guard track.isEnabled else { return "Track disabled" }
        return track.isMuted ? "Track muted" : "Track enabled"
    }

    private var performTuningPane: some View {
        ScrollView {
            TuneControlPane(
                viewModel: viewModel,
                songSummary: selectedTuneSongSummary,
                showMissingInsertHint: true,
                showsEditableSongRows: true
            )
            .padding(StudioTheme.gutter)
        }
        .background(StudioTheme.surface)
    }

    private var selectedTuneSongSummary: String? {
        guard let selectedIndex = viewModel.selectedTuneSongIndex else { return nil }
        return "\(selectedIndex + 1) / \(viewModel.tuneSongs.count) · \(viewModel.selectedTuneSongKeyTitle)"
    }
}

private struct TrimField: View {
    let value: Double
    let preview: (Double) -> Void
    let setValue: (Double) -> Void
    @State private var draggedValue: Double?
    @GestureState private var origin: Double?
    @State private var draft = ""
    @State private var editing = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text("TRIM").foregroundStyle(StudioTheme.mutedText)
            Group {
                if editing {
                    TextField("Trim", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onAppear { focused = true }
                        .onSubmit { commit() }
                        .onExitCommand { editing = false }
                        .onChange(of: focused) { _, active in
                            if !active && editing { commit() }
                        }
                } else {
                    Text(String(format: "%.1f", draggedValue ?? value))
                        .foregroundStyle((draggedValue ?? value) == 0 ? StudioTheme.secondaryText : StudioTheme.accent)
                }
            }
            .frame(width: 36, alignment: .trailing)
            Text("dB").foregroundStyle(StudioTheme.mutedText)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .multilineTextAlignment(.trailing)
        .padding(.horizontal, 6)
        .frame(height: 21)
        .background(StudioTheme.control, in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($origin) { _, start, _ in
                if start == nil { start = value }
            }
            .onChanged { drag in
                let gain = MultiTrackTrackConfiguration.draggedTrimDB(
                    from: origin ?? value, verticalTranslation: drag.translation.height
                )
                guard gain != (draggedValue ?? value) else { return }
                // Update only this field and the engine while scrubbing.
                draggedValue = gain
                preview(gain)
            }
            .onEnded { _ in
                guard let draggedValue else { return }
                self.draggedValue = nil
                setValue(draggedValue)
            }, including: editing ? .subviews : .all)
        .onChange(of: origin) { _, start in
            if start == nil { cancelPreview() }
        }
        .onDisappear { cancelPreview() }
        .onTapGesture {
            guard !editing else { return }
            draft = String(format: "%.1f", value)
            editing = true
        }
        .contextMenu { Button("Reset Trim to 0 dB") { setValue(0) } }
        .help("Drag up or down to adjust input trim, or click to type (±12 dB).")
    }

    private func cancelPreview() {
        guard draggedValue != nil else { return }
        draggedValue = nil
        preview(value)
    }

    private func commit() {
        editing = false
        let text = draft.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if let number = Double(text), number.isFinite { setValue(number) }
    }
}

private struct LoudnessReadout: View {
    let trackID: UUID
    let meterStore: TrackMeterStore

    var body: some View {
        let level = meterStore.displayedLUFS(for: trackID)
        // A live value must never participate in sizing the split pane or its pickers.
        Color.clear
            .frame(width: 80, height: 16)
            .overlay(alignment: .trailing) {
                Text(level.map { String(format: "%.1f LUFS", $0) } ?? "— LUFS")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.secondaryText)
                    .fixedSize()
            }
            .help("Momentary output loudness (400 ms, after mute)")
    }
}

private struct TrackMeterStripView: View {
    let trackID: UUID
    let channelCount: Int
    let isMuted: Bool
    let meterStore: TrackMeterStore
    let onClearClip: () -> Void

    var body: some View {
        let meter = meterStore.meterState(for: trackID, channelCount: channelCount)
        HStack(spacing: 8) {
            meterSlot(
                label: "IN",
                left: meter.inputLeft,
                right: channelCount >= 2 ? (meter.inputRight ?? .init()) : nil,
                dimmed: false
            )

            meterSlot(
                label: "OUT",
                left: meter.outputLeft,
                right: channelCount >= 2 ? (meter.outputRight ?? .init()) : nil,
                dimmed: isMuted
            )

            Button(action: onClearClip) {
                Text("CLIP")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(meter.isClipped ? StudioTheme.danger : StudioTheme.control)
                    )
                    .foregroundStyle(meter.isClipped ? Color.white : StudioTheme.mutedText.opacity(0.6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!meter.isClipped)
            .help(meter.isClipped ? "Signal clipped (≥ 0 dBFS) — click to clear" : "Clip indicator")
        }
    }

    private func meterSlot(
        label: String,
        left: TrackChannelMeterState,
        right: TrackChannelMeterState?,
        dimmed: Bool
    ) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(StudioTheme.mutedText)
                .frame(width: 22, alignment: .leading)

            LevelMeterBarView(left: left, right: right)
                .frame(maxWidth: .infinity)
                .frame(height: right == nil ? 7 : 9)
                .opacity(dimmed ? 0.4 : 1.0)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LevelMeterBarView: View {
    let left: TrackChannelMeterState
    let right: TrackChannelMeterState?

    private static let barGradient = Gradient(stops: [
        .init(color: StudioTheme.success, location: 0.0),
        .init(color: StudioTheme.success, location: 0.78),
        .init(color: StudioTheme.warning, location: 0.88),
        .init(color: StudioTheme.danger, location: 0.96),
        .init(color: StudioTheme.danger, location: 1.0)
    ])

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            if let right {
                let gap: CGFloat = 1.5
                let barHeight = max(2, (size.height - gap) / 2)
                drawBar(
                    in: &context,
                    rect: CGRect(x: 0, y: 0, width: size.width, height: barHeight),
                    channel: left
                )
                drawBar(
                    in: &context,
                    rect: CGRect(x: 0, y: barHeight + gap, width: size.width, height: barHeight),
                    channel: right
                )
            } else {
                drawBar(
                    in: &context,
                    rect: CGRect(origin: .zero, size: size),
                    channel: left
                )
            }
        }
    }

    private func drawBar(
        in context: inout GraphicsContext,
        rect: CGRect,
        channel: TrackChannelMeterState
    ) {
        let cornerRadius = min(2, rect.height / 2)
        let trackPath = Path(roundedRect: rect, cornerRadius: cornerRadius)
        context.fill(trackPath, with: .color(Color.white.opacity(0.07)))

        let levelWidth = rect.width * CGFloat(channel.normalizedLevel)
        if levelWidth > 0.5 {
            let fillRect = CGRect(x: rect.minX, y: rect.minY, width: levelWidth, height: rect.height)
            var fillContext = context
            fillContext.clip(to: trackPath)
            fillContext.fill(
                Path(fillRect),
                with: .linearGradient(
                    Self.barGradient,
                    startPoint: CGPoint(x: rect.minX, y: rect.midY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.midY)
                )
            )
        }

        let peakPosition = channel.normalizedPeakHold
        if peakPosition > 0.01 {
            let markerWidth: CGFloat = 2
            let markerX = min(
                max(rect.minX, rect.minX + rect.width * CGFloat(peakPosition) - markerWidth),
                rect.maxX - markerWidth
            )
            let markerRect = CGRect(x: markerX, y: rect.minY, width: markerWidth, height: rect.height)
            let markerColor: Color
            if peakPosition >= 0.95 {
                markerColor = StudioTheme.danger
            } else if peakPosition >= 0.80 {
                markerColor = StudioTheme.warning
            } else {
                markerColor = StudioTheme.success
            }
            context.fill(Path(markerRect), with: .color(markerColor))
        }
    }
}
