import Foundation

extension MultiTrackAudioHostController {
    /// Watches a running engine from outside the audio threads. Takes hung plugins off their worker,
    /// notices when the hardware goes quiet, and explains late audio in the event log.
    final class EngineMonitor: @unchecked Sendable {
        private let runtime: EngineRuntime
        private let tuning: EngineTuning
        private let eventLog: EngineEventLog
        private let onFault: @Sendable (EngineFault) -> Void
        private let queue = DispatchQueue(label: "SimpleAUHost.EngineMonitor", qos: .userInitiated)
        private let timer: DispatchSourceTimer

        // Monitor queue only.
        private var lastCallbacks: (input: UInt64, output: UInt64) = (0, 0)
        private var lastProgress = ContinuousClock.now
        private var lastReport: ContinuousClock.Instant?
        private var reported = Totals()
        private var stalledTracks: [UUID: String] = [:]
        private var hasReportedBlockedAudioThread = false

        private struct Totals {
            var trackGaps: [UUID: UInt64] = [:]
            var trackFrames: [UUID: UInt64] = [:]
            var hardwareGaps: UInt64 = 0
            var hardwareFrames: UInt64 = 0
            var resyncs: UInt64 = 0
            var overloads: UInt64 = 0
            var renderFailures: [UUID: UInt64] = [:]
            var gaps: UInt64 { trackGaps.values.reduce(hardwareGaps, +) }
            var frames: UInt64 { trackFrames.values.reduce(hardwareFrames, +) }
        }

        init(runtime: EngineRuntime, tuning: EngineTuning, eventLog: EngineEventLog, onFault: @escaping @Sendable (EngineFault) -> Void) {
            self.runtime = runtime
            self.tuning = tuning
            self.eventLog = eventLog
            self.onFault = onFault
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + tuning.monitorInterval.seconds, repeating: tuning.monitorInterval.seconds)
            timer.setEventHandler { [weak self] in self?.check() }
        }

        func start() {
            // Before the audio starts, so the first blocks already benefit.
            raisePluginHelperThreads()
            queue.async { self.lastProgress = .now }
            timer.activate()
        }

        /// Writes down what happened since the last report. No check runs after this returns.
        func stop() {
            timer.cancel()
            queue.sync { reportLateAudio(force: true) }
        }

        /// Forgets exactly what was reported. A gap that happens meanwhile counts as a new one.
        func resetCounters() {
            queue.sync {
                reportLateAudio(force: true)
                runtime.resetDropoutCount(to: reported.gaps, frames: reported.frames)
                runtime.resetTelemetry()
            }
        }

        private func check() {
            guard !timer.isCancelled else { return }
            if runtime.isInvalidated {
                if runtime.hasExceededCallbackCapacity { onFault(.callbackTooLarge) }
                return
            }
            raisePluginHelperThreads()
            let isAudioThreadBlocked = checkPlugins()
            checkHardware(isAudioThreadBlocked: isAudioThreadBlocked)
            reportInvalidAudio()
            reportLateAudio(force: false)
        }

        // MARK: Hangs

        /// Returns true while a plugin blocks the audio thread itself.
        private func checkPlugins() -> Bool {
            var isAudioThreadBlocked = false
            for track in runtime.tracks {
                let name = track.configuration.name
                if let plugin = stalledTracks[track.configuration.id], !track.isStalled {
                    stalledTracks[track.configuration.id] = nil
                    eventLog.record(.info, "\(plugin) on \(name) is responding again. The track is back.")
                }
                guard let stuck = track.stuckPlugin(after: tuning.hangTimeout) else { continue }
                if stuck.isOnAudioThread {
                    isAudioThreadBlocked = true
                    if !hasReportedBlockedAudioThread {
                        hasReportedBlockedAudioThread = true
                        eventLog.record(.error, "\(stuck.name) on \(name) stopped responding and is blocking all audio.")
                    }
                    if track.stuckPlugin(after: tuning.audioThreadHangTimeout) != nil {
                        // Nobody may ask this plugin for its state anymore, they would hang as well.
                        track.markStalled()
                        onFault(.audioThreadBlocked(track: name, plugin: stuck.name))
                    }
                } else if !track.isStalled {
                    track.markStalled()
                    stalledTracks[track.configuration.id] = stuck.name
                    eventLog.record(.error, "\(stuck.name) on \(name) stopped responding. That track is silent; all others continue.")
                    if track.isRealtime {
                        runtime.pool?.replaceHelpers()
                    } else {
                        runtime.shards.first { $0.tracks.contains { $0 === track } }?.replaceStuckWorker()
                    }
                }
            }
            if !isAudioThreadBlocked { hasReportedBlockedAudioThread = false }
            return isAudioThreadBlocked
        }

        private func checkHardware(isAudioThreadBlocked: Bool) {
            let callbacks = (input: runtime.inputCallbacks.load(), output: runtime.outputCallbacks.load())
            let isLate = runtime.lacksRealtimeInput
            let isInStep = callbacks.input != lastCallbacks.input && callbacks.output != lastCallbacks.output && !isLate
            if isInStep || isAudioThreadBlocked {
                lastCallbacks = callbacks
                lastProgress = .now
            } else if ContinuousClock.now - lastProgress > tuning.stallTimeout {
                onFault(isLate ? .inputLate : .audioStalled)
            }
        }

        // MARK: Reports

        private func reportInvalidAudio() {
            for track in runtime.tracks {
                for plugin in track.consumeInvalidOutputPlugins() {
                    eventLog.record(.error, "\(plugin) on \(track.configuration.name) produced invalid audio. Its output was muted and the plugin was reset.")
                }
            }
        }

        private func currentTotals() -> Totals {
            var totals = Totals()
            for track in runtime.tracks {
                let id = track.configuration.id
                totals.trackGaps[id] = track.audioDropoutCount()
                totals.trackFrames[id] = track.droppedFrameCount()
                totals.renderFailures[id] = track.renderFailureCounter.load()
            }
            totals.hardwareGaps = runtime.dropoutCounter.load()
            totals.hardwareFrames = runtime.droppedFrameCounter.load()
            totals.resyncs = runtime.resyncCounter.load()
            totals.overloads = runtime.overloadCounter.load()
            return totals
        }

        private func reportLateAudio(force: Bool) {
            if !force, let lastReport, ContinuousClock.now - lastReport < tuning.reportInterval { return }
            let totals = currentTotals()
            var messages: [String] = []
            for latencyClass in TrackLatencyClass.allCases {
                if let message = lateMessage(for: latencyClass, totals: totals) { messages.append(message) }
            }
            if let message = hardwareMessage(totals) { messages.append(message) }
            for track in runtime.tracks where Self.increase(totals.renderFailures, reported.renderFailures, track) > 0 {
                messages.append("A plugin on \(track.configuration.name) reported an error. The track passed its input through unprocessed.")
            }
            reported = totals
            guard !messages.isEmpty else { return }
            lastReport = .now
            for message in messages { eventLog.record(.warning, message) }
        }

        private func lateMessage(for latencyClass: TrackLatencyClass, totals: Totals) -> String? {
            let late = runtime.tracks.filter {
                $0.configuration.latencyClass == latencyClass && stalledTracks[$0.configuration.id] == nil
                    && Self.increase(totals.trackFrames, reported.trackFrames, $0) > 0
            }
            guard !late.isEmpty else { return nil }
            let gaps = late.reduce(0) { $0 + Self.increase(totals.trackGaps, reported.trackGaps, $1) }
            let frames = late.reduce(0) { $0 + Self.increase(totals.trackFrames, reported.trackFrames, $1) }
            let names = late.map(\.configuration.name).formatted(.list(type: .and))
            var message = "\(latencyClass.title) audio was late on \(names): \(Self.count(gaps, "gap")), \(frames) frames."
            let telemetry = runtime.telemetry()
            let detail = switch latencyClass {
            case .realtime: telemetry.realtime
            case .buffered: telemetry.buffered
            case .broadcast: telemetry.broadcast
            }
            if let recommendation = detail.recommendation {
                message += " Rendering took up to \(detail.peakNeededFrames) of \(detail.renderWindowFrames) available frames."
                message += " " + recommendation.message(sampleRate: runtime.format.sampleRate)
            } else {
                message += " Since the plugins finished starting up, rendering has stayed on time. No buffer change is needed."
            }
            return message
        }

        private func hardwareMessage(_ totals: Totals) -> String? {
            let gaps = Self.increase(totals.hardwareGaps, reported.hardwareGaps)
            let frames = Self.increase(totals.hardwareFrames, reported.hardwareFrames)
            let overloads = totals.overloads - reported.overloads
            guard gaps > 0 || overloads > 0 else { return nil }
            let events = [
                gaps > 0 ? "missed \(frames) frames in \(Self.count(gaps, "gap"))" : nil,
                overloads > 0 ? "reported \(Self.count(overloads, "overload"))" : nil
            ]
            var message = "The audio device " + events.compactMap(\.self).joined(separator: " and ") + "."
            if totals.resyncs > reported.resyncs { message += " Playback returned to its set delay." }
            if let recommendation = runtime.recommendation(for: .realtime) {
                message += " " + recommendation.message(sampleRate: runtime.format.sampleRate)
            } else if !runtime.realtimeTracks.isEmpty {
                message += " Realtime plugins stayed on time, so the cause is elsewhere."
            }
            return message
        }

        private static func increase(_ current: [UUID: UInt64], _ previous: [UUID: UInt64], _ track: TrackRuntime) -> UInt64 {
            increase(current[track.configuration.id] ?? 0, previous[track.configuration.id] ?? 0)
        }

        private static func increase(_ current: UInt64, _ previous: UInt64) -> UInt64 { current - previous }

        private static func count(_ number: UInt64, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
