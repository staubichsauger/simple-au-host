import AppKit
@preconcurrency import AudioToolbox
import Foundation

/// What happens to a start while its plugins still load.
final class EngineStart: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var mutes: [UUID: Bool] = [:]

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
    /// Call before telling the running engine, so the newest value always wins.
    func setMuted(_ isMuted: Bool, for trackID: UUID) { lock.withLock { mutes[trackID] = isMuted } }

    fileprivate func applyMutes(to tracks: [MultiTrackAudioHostController.TrackRuntime]) {
        lock.withLock {
            for track in tracks {
                if let isMuted = mutes[track.configuration.id] { track.startMuted(isMuted) }
            }
        }
    }
}

/// Starts and stops the multi-track engine and gives the app access to the running one.
///
/// The audio itself lives in `EngineRuntime`, which is created for every start and never changes
/// while it runs. Hardware access goes through `AudioHardwareIO`.
final class MultiTrackAudioHostController: @unchecked Sendable {
    let recorder = MP3Recorder()
    let eventLog: EngineEventLog
    private let makeHardware: @Sendable () -> AudioHardwareIO
    private let defaults: UserDefaults?
    private let priorityController = AudioHostingPriorityController()
    private let lifecycleQueue = DispatchQueue(label: "SimpleAUHost.MultiTrackAudioHostController.lifecycle")

    /// Guards the three properties below. Never taken on an audio thread.
    private let stateLock = NSLock()
    private var runtime: EngineRuntime?
    private var storedFault: EngineFault?
    private var monitor: EngineMonitor?

    // Lifecycle queue only.
    private var tuning: EngineTuning
    private var hardware: AudioHardwareIO?
    private let isAcceptingEditorsFlag = AtomicCounter()
    /// Cached per-plugin-chain measured steady-state average render durations
    /// (in nanoseconds), persisted across launches and updated on `lifecycleQueue`
    /// at clean shutdown so subsequent starts balance heavy plugins (such as
    /// AI/ML processors) across worker shards accurately.
    /// Note: this reflects host render-call wall time and does not include
    /// out-of-band work performed on plugins' own internal helper threads.
    private var measuredTrackRenderNanosBySignature: [TrackRuntime.LoadSignature: UInt64]
    private static let persistedTrackRenderNanosKey = "SimpleAUHost.measuredTrackRenderNanos.v1"

    private struct PersistedTrackRenderMeasurement: Codable {
        let signature: TrackRuntime.LoadSignature
        let averageNanos: UInt64
    }

    private static func loadPersistedTrackRenderNanos(from defaults: UserDefaults?) -> [TrackRuntime.LoadSignature: UInt64] {
        guard let data = defaults?.data(forKey: persistedTrackRenderNanosKey),
              let entries = try? JSONDecoder().decode([PersistedTrackRenderMeasurement].self, from: data) else {
            return [:]
        }
        return Dictionary(
            entries.prefix(256).map { ($0.signature, $0.averageNanos) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    private func persistTrackRenderNanos() {
        let entries = measuredTrackRenderNanosBySignature.prefix(256).map {
            PersistedTrackRenderMeasurement(signature: $0.key, averageNanos: $0.value)
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults?.set(data, forKey: Self.persistedTrackRenderNanosKey)
    }
    /// Called with the track after an editor window closed while the engine keeps running.
    @MainActor var editorDidClose: ((UUID) -> Void)?
    @MainActor private var pluginEditorSessions: [String: HostedPluginEditorSession] = [:]
    @MainActor private var pluginEditorWindows: [String: PluginEditorWindowController] = [:]

    init(
        makeHardware: @escaping @Sendable () -> AudioHardwareIO = { CoreAudioHardwareIO() },
        tuning: EngineTuning = EngineTuning(),
        eventLog: EngineEventLog = .shared,
        defaults: UserDefaults? = .standard
    ) {
        self.makeHardware = makeHardware
        self.tuning = tuning
        self.eventLog = eventLog
        self.defaults = defaults
        measuredTrackRenderNanosBySignature = Self.loadPersistedTrackRenderNanos(from: defaults)
    }

    deinit {
        stop()
    }

    // MARK: Lifecycle

    func start(
        configuration: MultiTrackHostConfiguration,
        initialTuneBypassed: Bool? = nil,
        initialTuneKey: TuneKeySelection? = nil,
        request: EngineStart = EngineStart()
    ) throws {
        try lifecycleQueue.sync {
            try startOnLifecycleQueue(
                configuration: configuration,
                initialTuneBypassed: initialTuneBypassed,
                initialTuneKey: initialTuneKey,
                request: request
            )
        }
    }

    /// No audio plays once this returns, even if the device runs already. The start then throws, or
    /// the caller stops the engine.
    func cancel(_ start: EngineStart) {
        start.cancel()
        currentRuntime?.invalidate()
    }

    private func startOnLifecycleQueue(
        configuration: MultiTrackHostConfiguration,
        initialTuneBypassed: Bool?,
        initialTuneKey: TuneKeySelection?,
        request: EngineStart
    ) throws {
        stopOnLifecycleQueue()
        stateLock.withLock { storedFault = nil }
        priorityController.activate(reason: "Low-latency audio hosting")

        let hardware = makeHardware()
        self.hardware = hardware
        do {
            let format = try hardware.open(configuration)
            guard format.bufferFrames > 0, format.sampleRate > 0 else {
                throw AudioHostError("The audio device reports an invalid buffer size or sample rate.")
            }
            try AudioHardwareFormat.requireBufferSize(
                configuration.bufferSize, of: configuration.inputDevice.name, actual: format.bufferFrames
            )
            let tracks = try makeTracks(configuration, format: format)
            if let initialTuneBypassed { try applyTuneBypass(initialTuneBypassed, to: tracks) }
            if let initialTuneKey { try applyTuneKey(initialTuneKey, to: tracks) }
            for track in tracks { track.captureInitialLoadSignatureBaseline() }

            let runtime = makeRuntime(configuration, format: format, tracks: tracks)
            let monitor = EngineMonitor(runtime: runtime, tuning: tuning, eventLog: eventLog) { [weak self, weak runtime] fault in
                guard let self, let runtime else { return }
                self.reportFault(fault, of: runtime)
            }
            stateLock.withLock { (self.runtime, self.monitor) = (runtime, monitor) }
            runtime.startWorkers()
            isAcceptingEditorsFlag.store(1)
            monitor.start()
            // `cancel` and `setTrackMuted` find the runtime from here on.
            guard !request.isCancelled else { throw CancellationError() }
            request.applyMutes(to: tracks)
            try hardware.start(runtime) { [weak self, weak runtime] in
                guard let self, let runtime else { return }
                self.reportFault(.deviceChanged, of: runtime)
            }
            logStart(configuration, format: format)
        } catch {
            stopOnLifecycleQueue()
            hardware.restoreDeviceSettings()
            throw error
        }
    }

    private func makeTracks(_ configuration: MultiTrackHostConfiguration, format: AudioHardwareFormat) throws -> [TrackRuntime] {
        let availablePlugins = try AudioHostController().availablePlugins()
        return try configuration.tracks.map { track in
            let plugins = track.plugins.compactMap { insert in
                insert.pluginID.flatMap { id in
                    availablePlugins.first { $0.id == id }.map { (insert, $0) }
                }
            }
            if plugins.count < track.plugins.filter(\.hasPlugin).count {
                eventLog.record(.warning, "A plugin on \(track.name) is not installed. The track runs without it.")
            }
            return try TrackRuntime(
                configuration: track,
                plugins: plugins,
                plan: TrackLatencyPlan(
                    latencyClass: track.latencyClass,
                    settings: configuration.latencyBufferSettings,
                    hardwareBufferSize: format.bufferFrames
                ),
                sampleRate: format.sampleRate,
                maximumCallbackFrames: format.maximumCallbackFrames
            )
        }
    }

    private func makeRuntime(
        _ configuration: MultiTrackHostConfiguration,
        format: AudioHardwareFormat,
        tracks: [TrackRuntime]
    ) -> EngineRuntime {
        let longestUse = tracks.map { $0.plan.delayFrames + $0.plan.blockFrames }.max() ?? 0
        let input = AudioTimeline(
            channelCount: format.inputChannelCount,
            minimumCapacity: 4 * (longestUse + format.maximumCallbackFrames)
        )
        let playedThrough = AtomicCounter()
        let invalidatedFlag = AtomicCounter()
        let warmupFrames = Int(tuning.warmupSeconds * format.sampleRate)
        let layout = WorkerLayout(tracks: tracks, tuning: tuning, performanceCores: estimatedPerformanceCoreCount())

        var shards: [BufferedTrackWorkerShard] = []
        for (latencyClass, count) in [(TrackLatencyClass.buffered, layout.bufferedShards), (.broadcast, layout.broadcastShards)] {
            let classTracks = tracks.filter { $0.configuration.latencyClass == latencyClass }
            for (index, group) in distribute(classTracks, over: count).enumerated() {
                shards.append(BufferedTrackWorkerShard(
                    id: index,
                    latencyClass: latencyClass,
                    plan: group[0].plan,
                    tracks: group,
                    input: input,
                    playedThrough: playedThrough,
                    hardwareFrames: format.bufferFrames,
                    warmupFrames: warmupFrames,
                    now: tuning.now,
                    runtimeInvalidatedFlag: invalidatedFlag
                ))
            }
        }
        let realtime = tracks.filter(\.isRealtime)
        let pool = layout.realtimeHelpers == 0 ? nil : RealtimeRenderPool(
            tracks: zip(realtime, loadWeights(realtime)).sorted { $0.1 > $1.1 }.map(\.0),
            helperCount: layout.realtimeHelpers,
            input: input,
            workgroup: format.workgroup,
            periodSeconds: Double(format.bufferFrames) / format.sampleRate,
            deadlineFraction: tuning.realtimeDeadlineFraction,
            // Helpers take cores away from Buffered and Broadcast workers, so then they have to be worth it.
            helpThreshold: tuning.realtimeHelpThreshold ?? (shards.isEmpty ? 0.1 : 0.5)
        )
        return EngineRuntime(
            configuration: configuration,
            format: format,
            parts: .init(
                tracks: tracks, shards: shards, pool: pool, input: input, playedThrough: playedThrough, invalidatedFlag: invalidatedFlag
            ),
            recorder: recorder,
            warmupFrames: warmupFrames
        )
    }

    private func loadWeights(_ tracks: [TrackRuntime]) -> [Int] {
        resolveShardTrackWeights(
            measuredNanos: tracks.map { track in track.loadSignature.flatMap { measuredTrackRenderNanosBySignature[$0] } },
            heuristicWeights: tracks.map { $0.estimatedLoadWeight() }
        )
    }

    /// Spreads tracks over workers so each has about the same to do.
    private func distribute(_ tracks: [TrackRuntime], over count: Int) -> [[TrackRuntime]] {
        guard !tracks.isEmpty else { return [] }
        var groups = Array(repeating: [TrackRuntime](), count: max(1, min(count, tracks.count)))
        var loads = Array(repeating: 0, count: groups.count)
        for (track, weight) in zip(tracks, loadWeights(tracks)).sorted(by: { $0.1 > $1.1 }) {
            let lightest = loads.indices.min { loads[$0] < loads[$1] } ?? 0
            groups[lightest].append(track)
            loads[lightest] += weight
        }
        return groups.filter { !$0.isEmpty }
    }

    private func logStart(_ configuration: MultiTrackHostConfiguration, format: AudioHardwareFormat) {
        let tracks = configuration.tracks.count == 1 ? "1 track" : "\(configuration.tracks.count) tracks"
        eventLog.record(
            .info,
            "Engine started with \(tracks) at \(Int(format.sampleRate)) Hz and a hardware buffer of \(format.bufferFrames) frames."
        )
    }

    /// Ends the current run's audio. The app decides whether to restart.
    private func reportFault(_ fault: EngineFault, of faulted: EngineRuntime) {
        let isNew = stateLock.withLock {
            guard runtime === faulted, storedFault == nil else { return false }
            storedFault = fault
            return true
        }
        faulted.invalidate()
        if isNew { eventLog.record(.error, "Audio stopped. \(fault.message)") }
    }

    func beginStop() {
        lifecycleQueue.sync { beginStopOnLifecycleQueue() }
    }

    func joinStopped() {
        lifecycleQueue.sync { joinStoppedOnLifecycleQueue() }
    }

    func stop() {
        lifecycleQueue.sync { stopOnLifecycleQueue() }
    }

    private func stopOnLifecycleQueue() {
        beginStopOnLifecycleQueue()
        joinStoppedOnLifecycleQueue()
    }

    private func beginStopOnLifecycleQueue() {
        recorder.stop()
        isAcceptingEditorsFlag.store(0)
        // Outside the lock, which a running check may need to report a fault.
        let monitor = stateLock.withLock {
            defer { self.monitor = nil }
            return self.monitor
        }
        monitor?.stop()
        currentRuntime?.requestStop()
        if let hardware { stopHardware(hardware) }
        hardware = nil
    }

    /// Core Audio waits for a running callback, which never ends if a plugin hangs in it.
    private func stopHardware(_ hardware: AudioHardwareIO) {
        let stopped = DispatchGroup()
        stopped.enter()
        // The thread keeps the runtime alive for as long as the callback may still use it.
        let runtime = currentRuntime
        let thread = Thread {
            hardware.stop()
            withExtendedLifetime(runtime) {}
            stopped.leave()
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        if stopped.wait(timeout: .now() + tuning.stopTimeout.seconds) == .timedOut { noteUnresponsiveStop(isAudioThread: true) }
    }

    private func noteUnresponsiveStop(isAudioThread: Bool) {
        let fault = EngineFault.stopTimedOut(isAudioThread: isAudioThread)
        let isNew = stateLock.withLock {
            // What is stored may already be worse.
            guard storedFault?.canRestartEngine != false, storedFault != fault else { return false }
            storedFault = fault
            return true
        }
        if isNew { eventLog.record(.error, fault.message) }
    }

    private func joinStoppedOnLifecycleQueue() {
        if let runtime = currentRuntime {
            if runtime.joinStopped(deadline: .now() + tuning.stopTimeout.seconds) {
                storeMeasuredLoads(of: runtime)
            } else {
                // The stuck thread keeps its shard, tracks and plugins alive.
                noteUnresponsiveStop(isAudioThread: false)
            }
            eventLog.record(.info, "Engine stopped.")
        }
        stateLock.withLock {
            runtime = nil
            if storedFault?.endsWithTheRun == true { storedFault = nil }
        }
        priorityController.deactivate()
    }

    /// Only clean runs with unchanged plugin state count. Later starts use them to spread heavy
    /// plugin chains evenly.
    private func storeMeasuredLoads(of runtime: EngineRuntime) {
        var didChange = false
        for track in runtime.tracks {
            guard let measurement = track.capturedSteadyStateLoadMeasurement() else { continue }
            if measuredTrackRenderNanosBySignature.count >= 256, measuredTrackRenderNanosBySignature[measurement.signature] == nil {
                measuredTrackRenderNanosBySignature.removeAll(keepingCapacity: true)
            }
            measuredTrackRenderNanosBySignature[measurement.signature] = measurement.averageNanos
            didChange = true
        }
        if didChange { persistTrackRenderNanos() }
    }

    /// Applies from the next start.
    func setUsesParallelRealtime(_ isEnabled: Bool) {
        lifecycleQueue.sync { tuning.usesParallelRealtime = isEnabled }
    }

    // MARK: State of the running engine

    var currentRuntime: EngineRuntime? { stateLock.withLock { runtime } }
    private func currentTrackRuntimes() -> [TrackRuntime] { currentRuntime?.tracks ?? [] }
    var recordingSampleRate: Double { currentRuntime?.format.sampleRate ?? 0 }

    /// Set while the engine cannot produce audio, until the next start.
    var fault: EngineFault? { stateLock.withLock { storedFault } }

    /// Changes as long as the hardware asks for audio.
    var playedFrames: UInt64 { currentRuntime?.playedThrough.load() ?? 0 }

    func audioDropoutCount() -> UInt64 { currentRuntime?.dropoutCount() ?? 0 }
    func droppedFrameCount() -> UInt64 { currentRuntime?.droppedFrameCount() ?? 0 }

    /// Also forgets the longest render times, so recommendations only reflect what happens next.
    func resetDropoutCounters() {
        stateLock.withLock { monitor }?.resetCounters()
    }

    func telemetrySnapshot() -> AudioEngineTelemetrySnapshot { currentRuntime?.telemetry() ?? .zero }

    /// Of every track, or only of the given one.
    func pluginStateSnapshot(of trackID: UUID? = nil) -> [UUID: [UUID: Data]] {
        Dictionary(uniqueKeysWithValues: currentTrackRuntimes().compactMap { runtime in
            guard trackID == nil || runtime.configuration.id == trackID else { return nil }
            let states = runtime.serializedPluginStates()
            return states.isEmpty ? nil : (runtime.configuration.id, states)
        })
    }

    func trackPluginLatencySnapshot() -> [TrackPluginLatencySnapshot] {
        currentTrackRuntimes().map { runtime in
            TrackPluginLatencySnapshot(
                trackID: runtime.configuration.id,
                pluginLatencyFrames: runtime.pluginLatencyFrames()
            )
        }
    }

    func consumeTrackMeterSamples() -> [RawTrackMeterSample] {
        currentTrackRuntimes().map { $0.consumeMeterSample() }
    }

    func setTrackInputTrimDB(_ decibels: Double, for trackID: UUID) {
        currentTrackRuntimes().first(where: { $0.configuration.id == trackID })?.setInputTrimDB(decibels)
    }

    func setTrackMuted(_ isMuted: Bool, for trackID: UUID) {
        currentTrackRuntimes().first(where: { $0.configuration.id == trackID })?.setMuted(isMuted)
    }

    func clearTrackClipLatch(for trackID: UUID) {
        currentTrackRuntimes().first(where: { $0.configuration.id == trackID })?.clearClipLatch()
    }

    func clearAllTrackClipLatches() {
        for runtime in currentTrackRuntimes() {
            runtime.clearClipLatch()
        }
    }

    func applyPluginStates(
        for trackID: UUID,
        statesByInsertID: [UUID: Data]
    ) throws -> [UUID: String] {
        guard let runtime = currentTrackRuntimes().first(where: { $0.configuration.id == trackID }) else {
            throw AudioHostError("This track is not loaded on the running engine.")
        }
        return runtime.applySerializedPluginStates(statesByInsertID)
    }

    private var isLoaded: Bool { currentRuntime != nil }

    func setTuneBypassed(_ isBypassed: Bool) throws -> Int {
        guard isLoaded else {
            throw AudioHostError("Start the engine before changing tune bypass.")
        }
        return try applyTuneBypass(isBypassed, to: currentTrackRuntimes())
    }

    func applyTuneKeySelection(_ selection: TuneKeySelection) throws -> Int {
        guard isLoaded else {
            throw AudioHostError("Start the engine before applying tune settings.")
        }
        return try applyTuneKey(selection, to: currentTrackRuntimes())
    }

    @discardableResult
    private func applyTuneBypass(_ isBypassed: Bool, to runtimes: [TrackRuntime]) throws -> Int {
        var totalCount = 0
        var firstError: Error?
        for runtime in runtimes {
            do {
                totalCount += try runtime.setWavesTuneRealtimeBypassed(isBypassed)
                totalCount += try runtime.setSimpleLiveTuneBypassed(isBypassed)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
        return totalCount
    }

    @discardableResult
    private func applyTuneKey(_ selection: TuneKeySelection, to runtimes: [TrackRuntime]) throws -> Int {
        let normalizedSelection = selection.normalized
        var totalCount = 0
        var firstError: Error?
        for runtime in runtimes {
            do {
                totalCount += try runtime.applyWavesTuneRealtimeKeySelection(normalizedSelection)
                totalCount += try runtime.applySimpleLiveTuneKeySelection(normalizedSelection)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
        return totalCount
    }

    func applyTuneStrength(
        _ strength: TuneStrengthPreset,
        to trackID: UUID
    ) throws -> Int {
        guard isLoaded else {
            throw AudioHostError("Start the engine before applying tune strength.")
        }

        guard let runtime = currentTrackRuntimes().first(where: { $0.configuration.id == trackID }) else {
            throw AudioHostError("This track is not loaded on the running engine.")
        }

        return try runtime.applyWavesTuneRealtimeStrength(strength)
            + runtime.applySimpleLiveTuneStrength(strength)
    }

    func currentTuneStrengthPreset(
        for trackID: UUID
    ) throws -> TuneStrengthPreset? {
        guard isLoaded else {
            throw AudioHostError("Start the engine before reading tune strength.")
        }

        guard let runtime = currentTrackRuntimes().first(where: { $0.configuration.id == trackID }) else {
            throw AudioHostError("This track is not loaded on the running engine.")
        }

        let wavesPreset = try runtime.currentWavesTuneRealtimeStrengthPreset()
        let simpleLiveTunePreset = try runtime.currentSimpleLiveTuneStrengthPreset()

        switch (wavesPreset, simpleLiveTunePreset) {
        case (nil, nil):
            return nil
        case let (preset?, nil), let (nil, preset?):
            return preset
        case let (wavesPreset?, simpleLiveTunePreset?):
            return wavesPreset == simpleLiveTunePreset ? wavesPreset : .custom
        }
    }

    // MARK: Plugin editors

    @MainActor
    func openPluginEditor(for trackID: UUID, pluginID: UUID? = nil) async throws {
        guard isAcceptingEditorsFlag.load() != 0,
              let runtime = currentTrackRuntimes().first(where: { $0.configuration.id == trackID }) else {
            throw AudioHostError("Start the engine before opening a plugin editor.")
        }
        guard runtime.hasOpenablePluginEditor else {
            throw AudioHostError("This track does not have a plugin loaded.")
        }

        let editorKey = pluginEditorKey(trackID: trackID, pluginID: pluginID)

        if let existingWindow = pluginEditorWindows[editorKey] {
            existingWindow.showWindow(nil)
            existingWindow.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let editorSession = try await runtime.makePluginEditorSession(pluginID: pluginID)
        // Verify the engine did not begin stopping or restart while editor creation awaited.
        guard isAcceptingEditorsFlag.load() != 0,
              currentTrackRuntimes().contains(where: { $0 === runtime }) else {
            editorSession.invalidate()
            throw AudioHostError("The audio engine stopped while opening the plugin editor.")
        }
        if let existingWindow = pluginEditorWindows[editorKey] {
            editorSession.invalidate()
            existingWindow.showWindow(nil)
            existingWindow.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let windowController = PluginEditorWindowController(
            trackID: trackID,
            title: runtime.configuration.name,
            contentViewController: editorSession.viewController
        )
        windowController.onClose = { [weak self] in
            Task { @MainActor in
                editorSession.invalidate()
                self?.pluginEditorSessions.removeValue(forKey: editorKey)
                self?.pluginEditorWindows.removeValue(forKey: editorKey)
                if self?.isAcceptingEditorsFlag.load() != 0 { self?.editorDidClose?(trackID) }
            }
        }
        pluginEditorSessions[editorKey] = editorSession
        pluginEditorWindows[editorKey] = windowController
        windowController.showWindow(nil)
        windowController.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    func makeHostedPluginEditorSession(for trackID: UUID, pluginID: UUID? = nil) async throws -> HostedPluginEditorSession {
        guard isAcceptingEditorsFlag.load() != 0,
              let runtime = currentTrackRuntimes().first(where: { $0.configuration.id == trackID }) else {
            throw AudioHostError("Start the engine before opening a plugin editor.")
        }
        guard runtime.hasOpenablePluginEditor else {
            throw AudioHostError("This track does not have a plugin loaded.")
        }

        let editorSession = try await runtime.makePluginEditorSession(pluginID: pluginID)
        guard isAcceptingEditorsFlag.load() != 0,
              currentTrackRuntimes().contains(where: { $0 === runtime }) else {
            editorSession.invalidate()
            throw AudioHostError("The audio engine stopped while opening the plugin editor.")
        }
        return editorSession
    }

    private func pluginEditorKey(trackID: UUID, pluginID: UUID?) -> String {
        if let pluginID {
            return "\(trackID.uuidString)::\(pluginID.uuidString)"
        }
        return "\(trackID.uuidString)::first"
    }

    @MainActor
    func closePluginEditorWindows() {
        // Close the editor gate immediately on MainActor so any in-flight
        // `openPluginEditor` awaiting AU view creation cannot open a window
        // after this sweep while `beginStop` runs asynchronously.
        isAcceptingEditorsFlag.store(0)
        for (editorKey, windowController) in pluginEditorWindows {
            if let session = pluginEditorSessions[editorKey] {
                session.invalidate()
            }
            windowController.close()
        }
        pluginEditorSessions.removeAll()
        pluginEditorWindows.removeAll()
    }
}

/// How many threads render what. The workers stay below the number of performance cores, so the
/// audio thread always has one to itself. Realtime helpers only run while the audio thread needs
/// them, see `RealtimeRenderPool`.
struct WorkerLayout: Equatable {
    var realtimeHelpers = 0
    var bufferedShards = 0
    var broadcastShards = 0

    init(tracks: [MultiTrackAudioHostController.TrackRuntime], tuning: EngineTuning, performanceCores: Int) {
        self.init(
            // Tracks without plugins cost less than waking another core.
            heavyRealtimeTracks: tracks.filter { $0.isRealtime && $0.hasEffect }.count,
            bufferedTracks: tracks.filter { $0.configuration.latencyClass == .buffered }.count,
            broadcastTracks: tracks.filter { $0.configuration.latencyClass == .broadcast }.count,
            tuning: tuning,
            performanceCores: performanceCores
        )
    }

    init(heavyRealtimeTracks: Int, bufferedTracks: Int, broadcastTracks: Int, tuning: EngineTuning, performanceCores: Int) {
        let budget = max(1, performanceCores - 1)
        if tuning.usesParallelRealtime, heavyRealtimeTracks > 1 {
            let available = bufferedTracks + broadcastTracks > 0 ? max(1, budget / 2) : budget
            realtimeHelpers = min(heavyRealtimeTracks - 1, tuning.realtimeHelperCount ?? available)
        }
        if bufferedTracks > 0 {
            let reserved = broadcastTracks > 0 ? max(1, min(broadcastTracks, budget / 3)) : 0
            bufferedShards = min(bufferedTracks, max(1, budget - reserved))
        }
        if broadcastTracks > 0 {
            broadcastShards = min(broadcastTracks, bufferedTracks > 0 ? max(1, budget / 3) : budget)
        }
    }
}
