@preconcurrency import AudioToolbox
import AppKit
import CoreAudio
import Darwin
import Foundation

final class MultiTrackAudioHostController: @unchecked Sendable {
    private final class StagedOutputChannelGroup: @unchecked Sendable {
        let tracks: [TrackRuntime]
        let outputChannelOffsets: [Int]
        let channelIndexMap: [Int: Int]
        let rings: [FloatRingBuffer]
        let scratchBuffers: [UnsafeMutablePointer<Float>]
        let prerollFrames: Int
        var isPrimed = false
        var hasCompletedInitialPrime = false

        init(
            tracks: [TrackRuntime],
            outputChannelCount: Int,
            hardwareBufferSize: Int,
            prerollFrames: Int
        ) throws {
            self.tracks = tracks
            self.prerollFrames = prerollFrames

            var usedChannels = Set<Int>()
            for track in tracks {
                let startOffset = track.configuration.outputStartChannel - 1
                if startOffset >= 0, startOffset < outputChannelCount {
                    usedChannels.insert(startOffset)
                }
                if track.configuration.channelCount == 2,
                   startOffset + 1 >= 0,
                   startOffset + 1 < outputChannelCount {
                    usedChannels.insert(startOffset + 1)
                }
            }

            let orderedChannels = usedChannels.sorted()
            self.outputChannelOffsets = orderedChannels
            self.channelIndexMap = Dictionary(uniqueKeysWithValues: orderedChannels.enumerated().map { ($1, $0) })

            let ringCapacityFrames = max(
                4096,
                max(hardwareBufferSize * 32, prerollFrames * 2)
            )
            let ringCapacity = UInt32(min(ringCapacityFrames, Int(UInt32.max)))

            var createdRings: [FloatRingBuffer] = []
            var createdScratch: [UnsafeMutablePointer<Float>] = []
            do {
                for _ in orderedChannels {
                    let ring = FloatRingBuffer()
                    guard ring.initialize(minimumCapacity: ringCapacity) else {
                        throw AudioHostError("Failed to allocate staged output buffer.")
                    }
                    createdRings.append(ring)
                    createdScratch.append(UnsafeMutablePointer<Float>.allocate(capacity: hardwareBufferSize))
                }
            } catch {
                for pointer in createdScratch {
                    pointer.deallocate()
                }
                throw error
            }
            self.rings = createdRings
            self.scratchBuffers = createdScratch
        }

        deinit {
            for pointer in scratchBuffers {
                pointer.deallocate()
            }
        }

        var maxRingCapacityFrames: Int {
            rings.reduce(0) { max($0, Int($1.capacity)) }
        }
    }
    private func recordDroppedFrames(_ frameCount: UInt32) {
        guard frameCount > 0 else { return }
        audioDropoutCounter.increment()
        droppedFrameCounter.add(UInt64(frameCount))
    }

    private func updateExpectedSampleTime(
        with inTimeStamp: UnsafePointer<AudioTimeStamp>?,
        frameCount: UInt32,
        expectedSampleTime: inout Double?
    ) {
        guard let inTimeStamp else { return }

        let sampleTimeValidRawValue: UInt32 = 1 << 0
        guard (inTimeStamp.pointee.mFlags.rawValue & sampleTimeValidRawValue) != 0 else {
            expectedSampleTime = nil
            return
        }

        let currentSampleTime = inTimeStamp.pointee.mSampleTime
        if let expectedSampleTime, currentSampleTime > expectedSampleTime + 0.5 {
            let missingFrames = UInt32((currentSampleTime - expectedSampleTime).rounded())
            recordDroppedFrames(missingFrames)
        }

        expectedSampleTime = currentSampleTime + Double(frameCount)
    }

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var configuration: MultiTrackHostConfiguration?
    private var trackRuntimes: [TrackRuntime] = []
    private var bufferedTrackRuntimes: [TrackRuntime] = []
    private var broadcastTrackRuntimes: [TrackRuntime] = []
    private var realtimeTrackRuntimes: [TrackRuntime] = []
    private var bufferedWorkerShards: [BufferedTrackWorkerShard] = []
    private var captureBufferList: UnsafeMutableAudioBufferListPointer?
    private var captureChannelBuffers: [UnsafeMutablePointer<Float>] = []
    private var stagedOutputGroups: [StagedOutputChannelGroup] = []
    private var outputDeviceWorkgroup: AudioWorkgroupHandle?
    private var maxFramesPerSlice: UInt32 = 0
    private var callbackFrameCapacity: Int = 0
    private let audioDropoutCounter = AtomicCounter()
    private let droppedFrameCounter = AtomicCounter()
    private let peakInputCallbackFrames = AtomicCounter()
    private let peakOutputCallbackFrames = AtomicCounter()
    private let peakSharedInputRingOccupancyFrames = AtomicCounter()
    private let peakStagedOutputRingOccupancyFrames = AtomicCounter()
    /// Owned by the respective audio callback thread. Off-thread resets while
    /// the engine runs must go through the reset-request flags below instead of
    /// writing these directly (`start()`/`stop()` may write them because the IO
    /// units are not running at that point).
    private var nextExpectedInputSampleTime: Double?
    private var nextExpectedOutputSampleTime: Double?
    /// Non-zero requests that the next input/output callback clears its expected
    /// sample time; lets `resetDropoutCounters()` avoid racing the callbacks.
    private let inputSampleTimeResetRequested = AtomicCounter()
    private let outputSampleTimeResetRequested = AtomicCounter()
    private let priorityController = AudioHostingPriorityController()
    /// Guards `runtimeStatus` plus the runtime collections (`trackRuntimes`,
    /// `bufferedTrackRuntimes`, `broadcastTrackRuntimes`, `realtimeTrackRuntimes`,
    /// `bufferedWorkerShards`) and the ring-capacity fields read by
    /// `telemetrySnapshot()`, so the telemetry monitor task can read them safely
    /// while `start()`/`stop()` mutate them.
    /// IMPORTANT: never take this lock inside the audio callbacks or worker loops.
    /// They read the collections without locking, which is safe because the IO
    /// units and workers are stopped before `stop()` mutates the collections.
    private let runtimeStateLock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "SimpleAUHost.MultiTrackAudioHostController.lifecycle")
    let recorder = MP3Recorder()
    var recordingSampleRate: Double { lifecycleQueue.sync { activeSampleRate } }
    private let deviceObserver = AudioHardwareChangeObserver()
    private var stagedOutputWakeup = AudioWorkerWakeup()
    private var stagedOutputExitGroup = DispatchGroup()
    private var runtimeStatus: String?
    /// Lock-free mirror of `runtimeStatus != nil` for the audio callbacks, which
    /// must not take `runtimeStateLock` (see the note on that lock). Non-zero
    /// means the runtime has been invalidated and callbacks should output silence.
    private let runtimeInvalidatedFlag = AtomicCounter()
    private let callbackFrameCapacityExceededFlag = AtomicCounter()
    private let isAcceptingEditorsFlag = AtomicCounter()
    private var stagedOutputThread: Thread?
    private let shouldRunStagedOutputFlag = AtomicCounter()
    private var activeHardwareBufferSize: Int = 0
    private var activeSampleRate: Double = 0
    /// Cached per-plugin-chain measured steady-state average render durations
    /// (in nanoseconds), persisted across launches and updated on `lifecycleQueue`
    /// at clean shutdown so subsequent starts balance heavy plugins (such as
    /// AI/ML processors) across worker shards accurately.
    /// Note: this reflects host render-call wall time and does not include
    /// out-of-band work performed on plugins' own internal helper threads.
    private var measuredTrackRenderNanosBySignature: [TrackRuntime.LoadSignature: UInt64] =
        MultiTrackAudioHostController.loadPersistedTrackRenderNanos()
    private static let persistedTrackRenderNanosKey = "SimpleAUHost.measuredTrackRenderNanos.v1"

    private struct PersistedTrackRenderMeasurement: Codable {
        let signature: TrackRuntime.LoadSignature
        let averageNanos: UInt64
    }

    private static func loadPersistedTrackRenderNanos() -> [TrackRuntime.LoadSignature: UInt64] {
        guard let data = UserDefaults.standard.data(forKey: persistedTrackRenderNanosKey),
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
        UserDefaults.standard.set(data, forKey: Self.persistedTrackRenderNanosKey)
    }
    /// Retains any worker shard or staged-output resources whose thread hung
    /// past the shutdown timeout so a wedged thread never accesses freed memory.
    private var detachedWedgedShards: [BufferedTrackWorkerShard] = []
    private var detachedWedgedStagedResources: [AnyObject] = []
    private var inputRingCapacityFrames = 0
    private var peakTrackOutputRingCapacityFrames = 0
    private var stagedOutputRingCapacityFrames = 0
    @MainActor private var pluginEditorSessions: [String: HostedPluginEditorSession] = [:]
    @MainActor private var pluginEditorWindows: [String: PluginEditorWindowController] = [:]

    deinit {
        stop()
    }

    func start(
        configuration: MultiTrackHostConfiguration,
        initialTuneBypassed: Bool? = nil,
        initialTuneKey: TuneKeySelection? = nil
    ) throws {
        try lifecycleQueue.sync {
            try startOnLifecycleQueue(
                configuration: configuration,
                initialTuneBypassed: initialTuneBypassed,
                initialTuneKey: initialTuneKey
            )
        }
    }

    private func startOnLifecycleQueue(
        configuration: MultiTrackHostConfiguration,
        initialTuneBypassed: Bool?,
        initialTuneKey: TuneKeySelection?
    ) throws {
        stopOnLifecycleQueue()
        audioDropoutCounter.reset()
        droppedFrameCounter.reset()
        resetTelemetry()
        nextExpectedInputSampleTime = nil
        nextExpectedOutputSampleTime = nil
        inputSampleTimeResetRequested.reset()
        outputSampleTimeResetRequested.reset()
        clearRuntimeStatus()
        priorityController.activate(reason: "Low-latency audio hosting")

        var previousBufferSizes: [(AudioDeviceID, Int)] = []
        do {
            let liveInputSampleRate: Float64 = (try? getAudioObjectScalarProperty(
                objectID: configuration.inputDevice.id,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            )) ?? configuration.inputDevice.nominalSampleRate
            let liveOutputSampleRate: Float64 = (try? getAudioObjectScalarProperty(
                objectID: configuration.outputDevice.id,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            )) ?? configuration.outputDevice.nominalSampleRate

            let sampleRateDifference = abs(liveInputSampleRate - liveOutputSampleRate)
            guard sampleRateDifference < 0.5 else {
                throw AudioHostError("Input and output sample rates must already match for multi track mode.")
            }

            if let currentInputBufferSize: UInt32 = try? getAudioObjectScalarProperty(
                objectID: configuration.inputDevice.id,
                selector: kAudioDevicePropertyBufferFrameSize,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            ) {
                previousBufferSizes.append((configuration.inputDevice.id, Int(currentInputBufferSize)))
            }
            try applyBufferSize(configuration.bufferSize, to: configuration.inputDevice.id)
            if configuration.outputDevice.id != configuration.inputDevice.id {
                if let currentOutputBufferSize: UInt32 = try? getAudioObjectScalarProperty(
                    objectID: configuration.outputDevice.id,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                ) {
                    previousBufferSizes.append((configuration.outputDevice.id, Int(currentOutputBufferSize)))
                }
                try applyBufferSize(configuration.bufferSize, to: configuration.outputDevice.id)
            }

            let actualAppliedBufferSize: Int
            if let currentAppliedBufferSize: UInt32 = try? getAudioObjectScalarProperty(
                objectID: configuration.inputDevice.id,
                selector: kAudioDevicePropertyBufferFrameSize,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            ) {
                actualAppliedBufferSize = Int(currentAppliedBufferSize)
            } else {
                actualAppliedBufferSize = configuration.bufferSize
            }

            activeHardwareBufferSize = actualAppliedBufferSize
            activeSampleRate = liveInputSampleRate
            runtimeStateLock.lock()
            self.configuration = configuration
            runtimeStateLock.unlock()
            let maxInternalFrames = max(
                actualAppliedBufferSize,
                max(configuration.latencyBufferSettings.bufferedFrames, configuration.latencyBufferSettings.broadcastFrames)
            )
            maxFramesPerSlice = UInt32(suggestedMaximumFramesPerSlice(for: maxInternalFrames, nominalBufferSize: actualAppliedBufferSize))
            let maximumRenderFrames = allocatedFrameCapacity(
                actualMaximumFrames: Int(maxFramesPerSlice),
                nominalBufferSize: actualAppliedBufferSize
            )

            let availablePlugins = try AudioHostController().availablePlugins()

            let createdTrackRuntimes = try configuration.tracks.map { track in
                let resolvedPlugins = track.plugins.compactMap { insert in
                    insert.pluginID.flatMap { id in
                        availablePlugins.first { $0.id == id }.map { (insert, $0) }
                    }
                }
                return try TrackRuntime(
                    configuration: track,
                    plugins: resolvedPlugins,
                    sampleRate: liveInputSampleRate,
                    hardwareBufferSize: actualAppliedBufferSize,
                    internalBufferFrames: configuration.latencyBufferSettings.internalFrames(
                        for: track.latencyClass,
                        hardwareBufferSize: actualAppliedBufferSize
                    ),
                    broadcastPrerollMultiplier: configuration.latencyBufferSettings.broadcastPrerollMultiplier,
                    maximumRenderFrames: maximumRenderFrames
                )
            }
            if let initialTuneBypassed {
                try applyTuneBypass(initialTuneBypassed, to: createdTrackRuntimes)
            }
            if let initialTuneKey {
                try applyTuneKey(initialTuneKey, to: createdTrackRuntimes)
            }
            for runtime in createdTrackRuntimes {
                runtime.captureInitialLoadSignatureBaseline()
            }
            runtimeStateLock.lock()
            trackRuntimes = createdTrackRuntimes
            bufferedTrackRuntimes = createdTrackRuntimes.filter { $0.configuration.latencyClass == .buffered }
            broadcastTrackRuntimes = createdTrackRuntimes.filter { $0.configuration.latencyClass == .broadcast }
            realtimeTrackRuntimes = createdTrackRuntimes.filter(\.isRealtime)
            peakTrackOutputRingCapacityFrames = createdTrackRuntimes.reduce(0) { partialResult, runtime in
                max(partialResult, runtime.outputRingCapacityFrames)
            }
            runtimeStateLock.unlock()
            try prepareBufferedWorkerShards()

            try createAndConfigureIOUnits(for: configuration, sampleRate: liveInputSampleRate)
            let actualInputMaxFrames = try actualMaximumFramesPerSlice(for: inputUnit)
            let actualOutputMaxFrames = try actualMaximumFramesPerSlice(for: outputUnit)
            callbackFrameCapacity = min(
                maximumRenderFrames,
                allocatedFrameCapacity(
                    actualMaximumFrames: max(actualInputMaxFrames, actualOutputMaxFrames),
                    nominalBufferSize: actualAppliedBufferSize
                )
            )
            try prepareCaptureBuffers(
                inputChannelCount: configuration.inputDevice.inputChannelCount,
                frameCapacity: callbackFrameCapacity
            )
            outputDeviceWorkgroup = AudioWorkgroupHandle.forOutputDevice(configuration.outputDevice.id)
            try prepareStagedOutputBuffers(
                outputChannelCount: configuration.outputDevice.outputChannelCount,
                hardwareBufferSize: actualAppliedBufferSize
            )
            installDeviceObservers(
                for: configuration,
                expectedBufferSize: actualAppliedBufferSize,
                expectedSampleRate: liveInputSampleRate
            )
            if !stagedOutputGroups.isEmpty {
                startStagedOutputWorker()
            }
            startBufferedWorkers()
            isAcceptingEditorsFlag.store(1)

            if let outputUnit {
                try checkStatus(AudioOutputUnitStart(outputUnit), "Failed to start multi-track output audio")
            }
            if let inputUnit {
                try checkStatus(AudioOutputUnitStart(inputUnit), "Failed to start multi-track input audio")
            }
        } catch {
            stopOnLifecycleQueue()
            for (deviceID, previousSize) in previousBufferSizes {
                try? applyBufferSize(previousSize, to: deviceID)
            }
            throw error
        }
    }

    func audioDropoutCount() -> UInt64 {
        let controllerCount = audioDropoutCounter.load()
        return currentTrackRuntimes().reduce(controllerCount) { partialResult, runtime in
            partialResult + runtime.audioDropoutCount()
        }
    }

    func droppedFrameCount() -> UInt64 {
        let controllerCount = droppedFrameCounter.load()
        return currentTrackRuntimes().reduce(controllerCount) { partialResult, runtime in
            partialResult + runtime.droppedFrameCount()
        }
    }

    func resetDropoutCounters() {
        audioDropoutCounter.reset()
        droppedFrameCounter.reset()
        // The expected sample times are owned by the audio callback threads;
        // request the reset there instead of racing them from this thread.
        inputSampleTimeResetRequested.storeMax(1)
        outputSampleTimeResetRequested.storeMax(1)
        for runtime in currentTrackRuntimes() {
            runtime.resetDropoutCounters()
        }
    }

    func runtimeStatusMessage() -> String? {
        runtimeStateLock.lock()
        let status = runtimeStatus
        runtimeStateLock.unlock()
        if let status {
            return status
        }
        if callbackFrameCapacityExceededFlag.load() != 0 {
            return "Audio stopped because the device changed its callback size beyond the allocated safety margin. Restart the engine."
        }
        return nil
    }

    private struct RuntimeCollectionsSnapshot {
        let trackRuntimes: [TrackRuntime]
        let bufferedTrackRuntimes: [TrackRuntime]
        let broadcastTrackRuntimes: [TrackRuntime]
        let realtimeTrackRuntimes: [TrackRuntime]
        let bufferedWorkerShards: [BufferedTrackWorkerShard]
        let inputRingCapacityFrames: Int
        let peakTrackOutputRingCapacityFrames: Int
        let stagedOutputRingCapacityFrames: Int
    }

    private func runtimeCollectionsSnapshot() -> RuntimeCollectionsSnapshot {
        runtimeStateLock.lock()
        defer { runtimeStateLock.unlock() }
        return RuntimeCollectionsSnapshot(
            trackRuntimes: trackRuntimes,
            bufferedTrackRuntimes: bufferedTrackRuntimes,
            broadcastTrackRuntimes: broadcastTrackRuntimes,
            realtimeTrackRuntimes: realtimeTrackRuntimes,
            bufferedWorkerShards: bufferedWorkerShards,
            inputRingCapacityFrames: inputRingCapacityFrames,
            peakTrackOutputRingCapacityFrames: peakTrackOutputRingCapacityFrames,
            stagedOutputRingCapacityFrames: stagedOutputRingCapacityFrames
        )
    }

    private func currentTrackRuntimes() -> [TrackRuntime] {
        runtimeStateLock.lock()
        defer { runtimeStateLock.unlock() }
        return trackRuntimes
    }

    func telemetrySnapshot() -> AudioEngineTelemetrySnapshot {
        let snapshot = runtimeCollectionsSnapshot()
        let realtimeTelemetry = latencyTelemetrySnapshot(
            tracks: snapshot.realtimeTrackRuntimes,
            shards: []
        )
        let bufferedTelemetry = latencyTelemetrySnapshot(
            tracks: snapshot.bufferedTrackRuntimes,
            shards: snapshot.bufferedWorkerShards.filter { $0.latencyClass == .buffered }
        )
        let broadcastTelemetry = latencyTelemetrySnapshot(
            tracks: snapshot.broadcastTrackRuntimes,
            shards: snapshot.bufferedWorkerShards.filter { $0.latencyClass == .broadcast }
        )
        let peakTrackOutputOccupancy = snapshot.trackRuntimes.reduce(UInt64(0)) { partialResult, runtime in
            max(partialResult, runtime.peakOutputRingOccupancy())
        }
        let peakTrackInputOccupancy = snapshot.realtimeTrackRuntimes.reduce(UInt64(0)) { partialResult, runtime in
            max(partialResult, runtime.peakInputRingOccupancy())
        }
        let peakShardInputOccupancy = snapshot.bufferedWorkerShards.reduce(UInt64(0)) { partialResult, shard in
            max(partialResult, shard.peakInputRingOccupancy())
        }
        let peakTrackRenderDuration = snapshot.trackRuntimes.reduce(UInt64(0)) { partialResult, runtime in
            max(partialResult, runtime.peakRenderDurationMicros())
        }
        let peakShardRenderDuration = snapshot.bufferedWorkerShards.reduce(UInt64(0)) { partialResult, shard in
            max(partialResult, shard.peakRenderDurationMicros())
        }
        let averageTrackRenderDuration = averageMicros(
            totals: snapshot.trackRuntimes.map { $0.averageRenderDurationMicros() },
            count: snapshot.trackRuntimes.count
        )
        let averageShardRenderDuration = averageMicros(
            totals: snapshot.bufferedWorkerShards.map { $0.averageRenderDurationMicros() },
            count: snapshot.bufferedWorkerShards.count
        )
        let peakOutputOccupancy = max(peakTrackOutputOccupancy, peakStagedOutputRingOccupancyFrames.load())
        return AudioEngineTelemetrySnapshot(
            peakInputCallbackFrames: peakInputCallbackFrames.load(),
            peakOutputCallbackFrames: peakOutputCallbackFrames.load(),
            peakEffectRenderFrames: 0,
            peakInputRingOccupancyFrames: max(peakTrackInputOccupancy, max(peakShardInputOccupancy, peakSharedInputRingOccupancyFrames.load())),
            peakOutputRingOccupancyFrames: peakOutputOccupancy,
            inputRingCapacityFrames: snapshot.inputRingCapacityFrames,
            outputRingCapacityFrames: max(snapshot.peakTrackOutputRingCapacityFrames, snapshot.stagedOutputRingCapacityFrames),
            peakTrackRenderDurationMicros: peakTrackRenderDuration,
            averageTrackRenderDurationMicros: averageTrackRenderDuration,
            peakShardRenderDurationMicros: peakShardRenderDuration,
            averageShardRenderDurationMicros: averageShardRenderDuration,
            peakShardUtilizationPercent: snapshot.bufferedWorkerShards.reduce(0) { max($0, $1.peakUtilization()) },
            peakWorkerWakeupsPerSecond: snapshot.bufferedWorkerShards.reduce(0) { max($0, $1.peakWakeups()) },
            workerShardCount: snapshot.bufferedWorkerShards.count,
            realtime: realtimeTelemetry,
            buffered: bufferedTelemetry,
            broadcast: broadcastTelemetry
        )
    }

    func pluginStateSnapshot() -> [UUID: [UUID: Data]] {
        Dictionary(uniqueKeysWithValues: currentTrackRuntimes().compactMap { runtime in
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

    private func hasActiveConfiguration() -> Bool {
        runtimeStateLock.lock()
        defer { runtimeStateLock.unlock() }
        return configuration != nil
    }

    func setTuneBypassed(_ isBypassed: Bool) throws -> Int {
        guard hasActiveConfiguration() else {
            throw AudioHostError("Start the engine before changing tune bypass.")
        }
        return try applyTuneBypass(isBypassed, to: currentTrackRuntimes())
    }

    func applyTuneKeySelection(_ selection: TuneKeySelection) throws -> Int {
        guard hasActiveConfiguration() else {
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
        guard hasActiveConfiguration() else {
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
        guard hasActiveConfiguration() else {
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

    func beginStop() {
        lifecycleQueue.sync {
            beginStopOnLifecycleQueue()
        }
    }

    func joinStopped() {
        lifecycleQueue.sync {
            joinStoppedOnLifecycleQueue()
        }
    }

    func stop() {
        lifecycleQueue.sync {
            stopOnLifecycleQueue()
        }
    }

    private func stopOnLifecycleQueue() {
        beginStopOnLifecycleQueue()
        joinStoppedOnLifecycleQueue()
    }

    private func beginStopOnLifecycleQueue() {
        recorder.stop()
        isAcceptingEditorsFlag.store(0)
        requestBufferedWorkersStop()
        requestStagedOutputWorkerStop()
        deviceObserver.stop()
        if let inputUnit {
            AudioOutputUnitStop(inputUnit)
        }
        if let outputUnit {
            AudioOutputUnitStop(outputUnit)
        }

        if let inputUnit {
            AudioUnitUninitialize(inputUnit)
            AudioComponentInstanceDispose(inputUnit)
        }
        if let outputUnit {
            AudioUnitUninitialize(outputUnit)
            AudioComponentInstanceDispose(outputUnit)
        }

        inputUnit = nil
        outputUnit = nil
    }

    private func joinStoppedOnLifecycleQueue() {
        let stopDeadline = DispatchTime.now() + .seconds(5)
        let bufferedExitedCleanly = joinBufferedWorkers(deadline: stopDeadline)
        let stagedExitedCleanly = joinStagedOutputWorker(deadline: stopDeadline)
        let hadWedgedWorker = !bufferedExitedCleanly || !stagedExitedCleanly

        // Record measured steady-state per-track render durations (only from
        // clean runs with unmutated, verified live plugin state and enough
        // post-warmup passes) so subsequent starts weight heavy plugin chains
        // accurately across worker shards.
        if !hadWedgedWorker {
            var didUpdateMeasurements = false
            for runtime in trackRuntimes where !runtime.isRealtime {
                guard let measurement = runtime.capturedSteadyStateLoadMeasurement() else {
                    continue
                }
                if measuredTrackRenderNanosBySignature.count >= 256,
                   measuredTrackRenderNanosBySignature[measurement.signature] == nil {
                    measuredTrackRenderNanosBySignature.removeAll(keepingCapacity: true)
                }
                measuredTrackRenderNanosBySignature[measurement.signature] = measurement.averageNanos
                didUpdateMeasurements = true
            }
            if didUpdateMeasurements {
                persistTrackRenderNanos()
            }
        }

        // Retire the runtime collections under the lock so concurrent readers
        // (e.g. the telemetry monitor task) never observe a mid-mutation array.
        // The local copies keep the runtimes alive until the end of this scope;
        // their deinits dispose the plugin Audio Units and free the ring buffers.
        runtimeStateLock.lock()
        let retiredTrackRuntimes = trackRuntimes
        let retiredWorkerShards = bufferedWorkerShards
        trackRuntimes = []
        bufferedTrackRuntimes = []
        broadcastTrackRuntimes = []
        realtimeTrackRuntimes = []
        bufferedWorkerShards = []
        inputRingCapacityFrames = 0
        peakTrackOutputRingCapacityFrames = 0
        stagedOutputRingCapacityFrames = 0
        runtimeStateLock.unlock()

        if !stagedExitedCleanly {
            detachedWedgedStagedResources.append(contentsOf: stagedOutputGroups)
            detachedWedgedStagedResources.append(stagedOutputWakeup)
            stagedOutputWakeup = AudioWorkerWakeup()
            stagedOutputExitGroup = DispatchGroup()
        }
        stagedOutputGroups.removeAll()
        outputDeviceWorkgroup = nil
        activeHardwareBufferSize = 0
        activeSampleRate = 0

        for pointer in captureChannelBuffers {
            pointer.deallocate()
        }
        captureChannelBuffers.removeAll()
        captureBufferList?.unsafeMutablePointer.deallocate()
        captureBufferList = nil

        runtimeStateLock.lock()
        configuration = nil
        runtimeStateLock.unlock()
        maxFramesPerSlice = 0
        callbackFrameCapacity = 0
        nextExpectedInputSampleTime = nil
        nextExpectedOutputSampleTime = nil
        if !hadWedgedWorker {
            clearRuntimeStatus()
        }
        priorityController.deactivate()
        withExtendedLifetime(retiredTrackRuntimes) {}
        withExtendedLifetime(retiredWorkerShards) {}
    }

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

    private func prepareCaptureBuffers(inputChannelCount: Int, frameCapacity: Int) throws {
        captureBufferList?.unsafeMutablePointer.deallocate()
        captureBufferList = nil
        for pointer in captureChannelBuffers {
            pointer.deallocate()
        }
        captureChannelBuffers.removeAll()

        guard frameCapacity > 0 else {
            throw AudioHostError("Failed to determine the input capture buffer capacity.")
        }

        captureBufferList = AudioBufferList.allocate(maximumBuffers: inputChannelCount)
        captureBufferList?.count = inputChannelCount

        for channelIndex in 0..<inputChannelCount {
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: frameCapacity)
            captureChannelBuffers.append(pointer)
            captureBufferList?[channelIndex].mNumberChannels = 1
            captureBufferList?[channelIndex].mDataByteSize = UInt32(frameCapacity * MemoryLayout<Float>.size)
            captureBufferList?[channelIndex].mData = UnsafeMutableRawPointer(pointer)
        }
    }

    private func prepareStagedOutputBuffers(
        outputChannelCount: Int,
        hardwareBufferSize: Int
    ) throws {
        stagedOutputGroups.removeAll()
        runtimeStateLock.lock()
        stagedOutputRingCapacityFrames = 0
        runtimeStateLock.unlock()

        guard let configuration else { return }
        guard !bufferedTrackRuntimes.isEmpty || !broadcastTrackRuntimes.isEmpty else { return }

        var groups: [StagedOutputChannelGroup] = []
        if !bufferedTrackRuntimes.isEmpty {
            let bufferedProcessing = bufferedTrackRuntimes.reduce(0) { max($0, $1.processingFrames) }
            let bufferedPreroll = max(hardwareBufferSize * 2, bufferedProcessing)
            let group = try StagedOutputChannelGroup(
                tracks: bufferedTrackRuntimes,
                outputChannelCount: outputChannelCount,
                hardwareBufferSize: hardwareBufferSize,
                prerollFrames: bufferedPreroll
            )
            if !group.rings.isEmpty {
                groups.append(group)
            }
        }
        if !broadcastTrackRuntimes.isEmpty {
            let broadcastProcessing = broadcastTrackRuntimes.reduce(0) { max($0, $1.processingFrames) }
            let broadcastPreroll = max(
                hardwareBufferSize * 2,
                broadcastProcessing * max(1, configuration.latencyBufferSettings.broadcastPrerollMultiplier)
            )
            let group = try StagedOutputChannelGroup(
                tracks: broadcastTrackRuntimes,
                outputChannelCount: outputChannelCount,
                hardwareBufferSize: hardwareBufferSize,
                prerollFrames: broadcastPreroll
            )
            if !group.rings.isEmpty {
                groups.append(group)
            }
        }

        stagedOutputGroups = groups
        let maxRingCapacity = groups.reduce(0) { max($0, $1.maxRingCapacityFrames) }
        runtimeStateLock.lock()
        stagedOutputRingCapacityFrames = maxRingCapacity
        runtimeStateLock.unlock()
    }

    private func createAndConfigureIOUnits(
        for configuration: MultiTrackHostConfiguration,
        sampleRate: Double
    ) throws {
        inputUnit = try createHALOutputUnit()
        outputUnit = try createHALOutputUnit()

        guard let inputUnit, let outputUnit else {
            throw AudioHostError("Failed to create Core Audio I/O units for multi track mode.")
        }

        var enableIO: UInt32 = 1
        var disableIO: UInt32 = 0
        var currentInputDevice = configuration.inputDevice.id
        var currentOutputDevice = configuration.outputDevice.id
        var inputFormat = streamFormat(channels: UInt32(configuration.inputDevice.inputChannelCount), sampleRate: sampleRate)
        var outputFormat = streamFormat(channels: UInt32(configuration.outputDevice.outputChannelCount), sampleRate: sampleRate)
        var inputCallback = AURenderCallbackStruct(inputProc: Self.inputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        var outputCallback = AURenderCallbackStruct(inputProc: Self.outputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        var maxFrames = maxFramesPerSlice

        try checkStatus(
            AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIO, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to enable multi-track input on AUHAL"
        )
        try checkStatus(
            AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableIO, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to disable multi-track output on input AUHAL"
        )
        try checkStatus(
            AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &currentInputDevice, UInt32(MemoryLayout<AudioDeviceID>.size)),
            "Failed to select multi-track input device"
        )
        try checkStatus(
            AudioUnitSetProperty(
                inputUnit,
                kAudioOutputUnitProperty_SetInputCallback,
                kAudioUnitScope_Global,
                0,
                &inputCallback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ),
            "Failed to install multi-track input callback"
        )
        try checkStatus(
            AudioUnitSetProperty(inputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &inputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
            "Failed to set multi-track input stream format"
        )
        try checkStatus(
            AudioUnitSetProperty(inputUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to set multi-track input maximum frames"
        )
        try checkStatus(AudioUnitInitialize(inputUnit), "Failed to initialize multi-track input AUHAL")

        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableIO, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to enable multi-track output on AUHAL"
        )
        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disableIO, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to disable multi-track input on output AUHAL"
        )
        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &currentOutputDevice, UInt32(MemoryLayout<AudioDeviceID>.size)),
            "Failed to select multi-track output device"
        )
        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &outputCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
            "Failed to install multi-track output callback"
        )
        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outputFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
            "Failed to set multi-track output stream format"
        )
        try checkStatus(
            AudioUnitSetProperty(outputUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, UInt32(MemoryLayout<UInt32>.size)),
            "Failed to set multi-track output maximum frames"
        )
        try checkStatus(AudioUnitInitialize(outputUnit), "Failed to initialize multi-track output AUHAL")
    }

    private func createHALOutputUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &description) else {
            throw AudioHostError("Could not find the system AUHAL component.")
        }

        var createdUnit: AudioComponentInstance?
        try checkStatus(AudioComponentInstanceNew(component, &createdUnit), "Failed to create AUHAL instance")

        guard let createdUnit else {
            throw AudioHostError("AUHAL creation returned no instance.")
        }

        return createdUnit
    }

    private func applyBufferSize(_ bufferSize: Int, to deviceID: AudioDeviceID) throws {
        var requestedSize = UInt32(bufferSize)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        try checkStatus(
            AudioObjectSetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &requestedSize
            ),
            "Failed to apply the requested multi-track buffer size"
        )
    }

    private func streamFormat(channels: UInt32, sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    private static let inputCallback: AURenderCallback = { inRefCon, ioActionFlags, inTimeStamp, _, inNumberFrames, _ in
        let controller = Unmanaged<MultiTrackAudioHostController>.fromOpaque(inRefCon).takeUnretainedValue()
        return controller.handleInputCallback(ioActionFlags: ioActionFlags, inTimeStamp: inTimeStamp, inNumberFrames: inNumberFrames)
    }

    private static let outputCallback: AURenderCallback = { inRefCon, _, inTimeStamp, _, inNumberFrames, ioData in
        let controller = Unmanaged<MultiTrackAudioHostController>.fromOpaque(inRefCon).takeUnretainedValue()
        return controller.handleOutputCallback(inTimeStamp: inTimeStamp, inNumberFrames: inNumberFrames, ioData: ioData)
    }

    private func handleInputCallback(
        ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>?,
        inTimeStamp: UnsafePointer<AudioTimeStamp>?,
        inNumberFrames: UInt32
    ) -> OSStatus {
        guard let inputUnit, let captureBufferList else { return noErr }
        if let status = statusForInvalidCallbackFrameCount(Int(inNumberFrames)) {
            return status
        }
        if runtimeInvalidatedFlag.load() != 0 {
            return noErr
        }
        peakInputCallbackFrames.storeMax(UInt64(inNumberFrames))
        if inputSampleTimeResetRequested.load() != 0 {
            inputSampleTimeResetRequested.reset()
            nextExpectedInputSampleTime = nil
        }
        updateExpectedSampleTime(
            with: inTimeStamp,
            frameCount: inNumberFrames,
            expectedSampleTime: &nextExpectedInputSampleTime
        )

        for index in 0..<captureBufferList.count {
            captureBufferList[index].mDataByteSize = inNumberFrames * UInt32(MemoryLayout<Float>.size)
        }

        var renderFlags = ioActionFlags?.pointee ?? []
        var timeStamp = inTimeStamp?.pointee ?? AudioTimeStamp()
        let status = AudioUnitRender(
            inputUnit,
            &renderFlags,
            &timeStamp,
            1,
            inNumberFrames,
            captureBufferList.unsafeMutablePointer
        )
        if status != noErr {
            recordDroppedFrames(inNumberFrames)
            return status
        }

        recorder.input.capture(captureBufferList, frames: inNumberFrames)
        for runtime in realtimeTrackRuntimes {
            let inputStart = runtime.inputStartChannelOffset
            guard inputStart < captureBufferList.count,
                  let source1 = captureBufferList[inputStart].mData?.assumingMemoryBound(to: Float.self) else {
                recordDroppedFrames(inNumberFrames)
                continue
            }
            let source2 = runtime.configuration.channelCount == 2 && inputStart + 1 < captureBufferList.count
                ? captureBufferList[inputStart + 1].mData?.assumingMemoryBound(to: Float.self)
                : nil
            runtime.enqueueRealtimeInput(source1: source1, source2: source2, frameCount: inNumberFrames)
        }

        for shard in bufferedWorkerShards {
            if shard.enqueueInput(from: captureBufferList, frameCount: inNumberFrames) {
                shard.signalWorkAvailable()
            }
        }

        return noErr
    }

    private func handleOutputCallback(
        inTimeStamp: UnsafePointer<AudioTimeStamp>?,
        inNumberFrames: UInt32,
        ioData: UnsafeMutablePointer<AudioBufferList>?
    ) -> OSStatus {
        guard let ioData else { return noErr }
        let frameCount = Int(inNumberFrames)
        let outputBuffers = UnsafeMutableAudioBufferListPointer(ioData)
        if let status = statusForInvalidCallbackFrameCount(frameCount) {
            for bufferIndex in 0..<outputBuffers.count {
                let capacityFrames = Int(outputBuffers[bufferIndex].mDataByteSize) / MemoryLayout<Float>.size
                let safeFrames = min(frameCount, capacityFrames)
                if safeFrames > 0, let destination = outputBuffers[bufferIndex].mData?.assumingMemoryBound(to: Float.self) {
                    clearAudioBuffer(destination, frameCount: safeFrames)
                }
            }
            return status
        }

        let bytes = UInt32(frameCount * MemoryLayout<Float>.size)
        for bufferIndex in 0..<outputBuffers.count where outputBuffers[bufferIndex].mData != nil {
            if outputBuffers[bufferIndex].mDataByteSize < bytes {
                for clearIndex in 0..<outputBuffers.count {
                    let safeFrames = min(
                        frameCount,
                        Int(outputBuffers[clearIndex].mDataByteSize) / MemoryLayout<Float>.size
                    )
                    if safeFrames > 0,
                       let destination = outputBuffers[clearIndex].mData?.assumingMemoryBound(to: Float.self) {
                        clearAudioBuffer(destination, frameCount: safeFrames)
                    }
                }
                recordDroppedFrames(inNumberFrames)
                return kAudioUnitErr_TooManyFramesToProcess
            }
        }
        for bufferIndex in 0..<outputBuffers.count {
            outputBuffers[bufferIndex].mDataByteSize = bytes
            if let destination = outputBuffers[bufferIndex].mData?.assumingMemoryBound(to: Float.self) {
                clearAudioBuffer(destination, frameCount: frameCount)
            }
        }
        if runtimeInvalidatedFlag.load() != 0 {
            return noErr
        }
        peakOutputCallbackFrames.storeMax(UInt64(inNumberFrames))
        if outputSampleTimeResetRequested.load() != 0 {
            outputSampleTimeResetRequested.reset()
            nextExpectedOutputSampleTime = nil
        }
        updateExpectedSampleTime(
            with: inTimeStamp,
            frameCount: inNumberFrames,
            expectedSampleTime: &nextExpectedOutputSampleTime
        )

        drainStagedOutput(into: outputBuffers, frameCount: frameCount)

        for runtime in bufferedTrackRuntimes {
            runtime.applyOutputMuteAndMeter(into: outputBuffers, frameCount: frameCount)
        }
        for runtime in broadcastTrackRuntimes {
            runtime.applyOutputMuteAndMeter(into: outputBuffers, frameCount: frameCount)
        }

        for runtime in realtimeTrackRuntimes {
            runtime.mixRealtimeOutput(into: outputBuffers, hardwareFrames: frameCount)
        }
        recorder.output.capture(outputBuffers, frames: inNumberFrames)
        if !stagedOutputGroups.isEmpty {
            stagedOutputWakeup.signal()
        }
        signalBufferedWorkersWaitingForOutputSpace()

        return noErr
    }

    @MainActor
    func closePluginEditorWindows() {
        closePluginEditorWindowsOnMainActor()
    }
}

private extension MultiTrackAudioHostController {
    func prepareBufferedWorkerShards() throws {
        stopBufferedWorkers()
        runtimeStateLock.lock()
        bufferedWorkerShards = []
        runtimeStateLock.unlock()
        var newInputRingCapacityFrames = realtimeTrackRuntimes.reduce(0) { max($0, $1.outputRingCapacityFrames) }

        let bufferedShards = try makeBufferedWorkerShards(
            tracks: bufferedTrackRuntimes,
            latencyClass: .buffered,
            suggestedCount: suggestedWorkerShardCount(for: .buffered, trackCount: bufferedTrackRuntimes.count)
        )
        let broadcastShards = try makeBufferedWorkerShards(
            tracks: broadcastTrackRuntimes,
            latencyClass: .broadcast,
            suggestedCount: suggestedWorkerShardCount(for: .broadcast, trackCount: broadcastTrackRuntimes.count)
        )
        let newShards = bufferedShards + broadcastShards
        newInputRingCapacityFrames = newShards.reduce(newInputRingCapacityFrames) { max($0, $1.inputRingCapacityFrames) }

        runtimeStateLock.lock()
        bufferedWorkerShards = newShards
        inputRingCapacityFrames = newInputRingCapacityFrames
        runtimeStateLock.unlock()
    }

    private func makeBufferedWorkerShards(
        tracks: [TrackRuntime],
        latencyClass: TrackLatencyClass,
        suggestedCount: Int
    ) throws -> [BufferedTrackWorkerShard] {
        guard !tracks.isEmpty else { return [] }

        let shardCount = max(1, min(suggestedCount, tracks.count))
        var buckets = Array(repeating: [TrackRuntime](), count: shardCount)
        var bucketLoads = Array(repeating: 0, count: shardCount)

        let measuredNanos = tracks.map { runtime in
            runtime.loadSignature.flatMap { measuredTrackRenderNanosBySignature[$0] }
        }
        let heuristicWeights = tracks.map { $0.estimatedLoadWeight() }
        let resolvedWeights = resolveShardTrackWeights(
            measuredNanos: measuredNanos,
            heuristicWeights: heuristicWeights
        )
        let weightedTracks = zip(tracks, resolvedWeights).map { (runtime: $0, weight: $1) }
        for entry in weightedTracks.sorted(by: { $0.weight > $1.weight }) {
            let lightestIndex = bucketLoads.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
            buckets[lightestIndex].append(entry.runtime)
            bucketLoads[lightestIndex] += entry.weight
        }

        let stagedWakeup = stagedOutputWakeup
        return try buckets.enumerated().compactMap { index, runtimes in
            guard !runtimes.isEmpty else { return nil }
            return try BufferedTrackWorkerShard(
                id: index,
                latencyClass: latencyClass,
                tracks: runtimes,
                recordDroppedFrames: { [weak self] in self?.recordDroppedFrames($0) },
                signalStagedOutput: { stagedWakeup.signal() },
                runtimeInvalidatedFlag: runtimeInvalidatedFlag
            )
        }
    }

    func startBufferedWorkers() {
        for shard in bufferedWorkerShards {
            shard.startWorker()
        }
    }

    func requestBufferedWorkersStop() {
        for shard in bufferedWorkerShards {
            shard.requestStop()
        }
    }

    @discardableResult
    func joinBufferedWorkers(deadline: DispatchTime = .now() + .seconds(5)) -> Bool {
        var allExitedCleanly = true
        for shard in bufferedWorkerShards {
            if !shard.joinStopped(deadline: deadline) {
                allExitedCleanly = false
                detachedWedgedShards.append(shard)
                invalidateRuntime("Audio worker shard \(shard.id) did not respond during stop. A plugin may be hung.")
            }
        }
        return allExitedCleanly
    }

    func stopBufferedWorkers() {
        requestBufferedWorkersStop()
        joinBufferedWorkers()
    }

    func signalBufferedWorkers() {
        for shard in bufferedWorkerShards {
            shard.signalWorkAvailable()
        }
    }

    func signalBufferedWorkersWaitingForOutputSpace() {
        for shard in bufferedWorkerShards {
            shard.signalOutputSpaceAvailableIfWaiting()
        }
    }

    func startStagedOutputWorker() {
        shouldRunStagedOutputFlag.store(1)
        let exitGroup = self.stagedOutputExitGroup
        exitGroup.enter()

        let stagedOutputThread = Thread { [weak self] in
            defer {
                exitGroup.leave()
            }
            self?.stagedOutputWorkerLoop()
        }
        stagedOutputThread.name = "SimpleAUHost.MultiTrackStagedOutput"
        stagedOutputThread.qualityOfService = .userInteractive
        self.stagedOutputThread = stagedOutputThread
        stagedOutputThread.start()
    }

    func requestStagedOutputWorkerStop() {
        shouldRunStagedOutputFlag.store(0)

        // See `BufferedTrackWorkerShard.requestStop()` for the shutdown invariant:
        // the wakeup signal (not `cancel()`) unblocks a parked worker, and the
        // loop re-checks its run flag after every wait.
        stagedOutputThread?.cancel()
        stagedOutputWakeup.signal()
    }

    @discardableResult
    func joinStagedOutputWorker(deadline: DispatchTime = .now() + .seconds(5)) -> Bool {
        var exitedCleanly = true
        if stagedOutputThread != nil {
            if stagedOutputExitGroup.wait(timeout: deadline) == .timedOut {
                NSLog("SimpleAUHost: staged output worker did not exit before deadline; detaching stalled worker.")
                invalidateRuntime("Audio staged output worker did not respond during stop.")
                exitedCleanly = false
            }
        }
        stagedOutputThread = nil
        return exitedCleanly
    }

    func stopStagedOutputWorker() {
        requestStagedOutputWorkerStop()
        joinStagedOutputWorker()
    }

    func shouldStagedOutputWorkerContinue() -> Bool {
        shouldRunStagedOutputFlag.load() != 0
    }

    func stagedOutputWorkerLoop() {
        let frames = activeHardwareBufferSize > 0 ? activeHardwareBufferSize : (configuration?.bufferSize ?? 0)
        let sampleRate = activeSampleRate
        let groups = stagedOutputGroups
        let wakeup = stagedOutputWakeup
        let workgroup = outputDeviceWorkgroup
        guard frames > 0, !groups.isEmpty else { return }
        let periodSeconds = sampleRate > 0 ? Double(frames) / sampleRate : 0
        promoteCurrentThreadToRealtime(periodSeconds: periodSeconds)
        let requestedFrames = UInt32(frames)

        let runLoop = {
            while self.shouldStagedOutputWorkerContinue() && !Thread.current.isCancelled {
                // Permanent exit: a non-zero flag means the engine was
                // invalidated (e.g. device change) and must be restarted.
                if self.runtimeInvalidatedFlag.load() != 0 {
                    return
                }

                var didWork = false
                for group in groups {
                    let hasRingSpace = group.rings.allSatisfy {
                        $0.availableWrite() >= requestedFrames
                    }
                    guard hasRingSpace else { continue }

                    let hasTrackOutput: Bool
                    if group.hasCompletedInitialPrime {
                        hasTrackOutput = group.tracks.contains { $0.hasBufferedOutput(frames: frames) }
                    } else {
                        hasTrackOutput = group.tracks.allSatisfy { $0.hasBufferedOutput(frames: frames) }
                        if hasTrackOutput {
                            group.hasCompletedInitialPrime = true
                        }
                    }
                    guard hasTrackOutput else { continue }

                    for pointer in group.scratchBuffers {
                        clearAudioBuffer(pointer, frameCount: frames)
                    }

                    for runtime in group.tracks {
                        let startOffset = runtime.configuration.outputStartChannel - 1
                        guard let idx1 = group.channelIndexMap[startOffset] else { continue }
                        let destination1 = group.scratchBuffers[idx1]
                        let destination2: UnsafeMutablePointer<Float>? = if runtime.configuration.channelCount == 2,
                            let idx2 = group.channelIndexMap[startOffset + 1] {
                            group.scratchBuffers[idx2]
                        } else {
                            nil
                        }
                        runtime.stageBufferedOutput(
                            destination1: destination1,
                            destination2: destination2,
                            frames: frames
                        )
                    }

                    var groupPeakOccupancy: UInt32 = 0
                    for (index, ring) in group.rings.enumerated() {
                        let result = ring.writeWithOccupancy(from: group.scratchBuffers[index], count: requestedFrames)
                        groupPeakOccupancy = max(groupPeakOccupancy, result.availableRead)
                        if result.written < requestedFrames {
                            self.recordDroppedFrames(requestedFrames - result.written)
                        }
                    }
                    self.peakStagedOutputRingOccupancyFrames.storeMax(UInt64(groupPeakOccupancy))
                    didWork = true
                }

                if didWork {
                    self.signalBufferedWorkersWaitingForOutputSpace()
                } else {
                    wakeup.wait()
                }
            }
        }

        if let workgroup {
            workgroup.withJoinedThread { _ in
                runLoop()
            }
        } else {
            runLoop()
        }
    }

    func drainStagedOutput(into outputBuffers: UnsafeMutableAudioBufferListPointer, frameCount: Int) {
        guard !stagedOutputGroups.isEmpty else { return }
        let requestedFrames = UInt32(frameCount)

        for group in stagedOutputGroups {
            let prerollFrames = UInt32(max(group.prerollFrames, frameCount * 2))
            let minAvailable = group.rings.reduce(UInt32.max) { partialResult, ring in
                min(partialResult, ring.availableRead())
            }

            if !group.isPrimed {
                guard minAvailable >= prerollFrames else {
                    continue
                }
                group.isPrimed = true
            }

            guard minAvailable >= requestedFrames else {
                group.isPrimed = false
                recordDroppedFrames(requestedFrames - minAvailable)
                continue
            }

            var droppedFrames: UInt32 = 0
            var groupPeakOccupancy: UInt32 = 0
            for (ringIndex, channelOffset) in group.outputChannelOffsets.enumerated() {
                guard channelOffset >= 0,
                      channelOffset < outputBuffers.count,
                      let destination = outputBuffers[channelOffset].mData?.assumingMemoryBound(to: Float.self) else {
                    continue
                }
                let result = group.rings[ringIndex].readWithOccupancy(into: destination, count: requestedFrames)
                groupPeakOccupancy = max(groupPeakOccupancy, result.availableRead)
                if result.read < requestedFrames {
                    droppedFrames = max(droppedFrames, requestedFrames - result.read)
                    destination.advanced(by: Int(result.read)).update(repeating: 0, count: frameCount - Int(result.read))
                }
            }
            peakStagedOutputRingOccupancyFrames.storeMax(UInt64(groupPeakOccupancy))

            if droppedFrames > 0 {
                group.isPrimed = false
                recordDroppedFrames(droppedFrames)
            }
        }
    }

    func resetTelemetry() {
        peakInputCallbackFrames.reset()
        peakOutputCallbackFrames.reset()
        peakSharedInputRingOccupancyFrames.reset()
        peakStagedOutputRingOccupancyFrames.reset()
        let snapshot = runtimeCollectionsSnapshot()
        for runtime in snapshot.trackRuntimes {
            runtime.resetTelemetry()
        }
        for shard in snapshot.bufferedWorkerShards {
            shard.resetTelemetry()
        }
    }

    func suggestedWorkerShardCount(for latencyClass: TrackLatencyClass, trackCount: Int) -> Int {
        guard trackCount > 0 else { return 0 }
        // Leave at least one performance core for Core Audio I/O and the staged output thread,
        // and split the remaining P-core budget across buffered and broadcast shards so total
        // worker threads do not oversubscribe performance cores.
        let totalBudget = max(1, estimatedPerformanceCoreCount() - 1)
        let hasBuffered = !bufferedTrackRuntimes.isEmpty
        let hasBroadcast = !broadcastTrackRuntimes.isEmpty

        switch latencyClass {
        case .realtime:
            return 0
        case .buffered:
            let broadcastReserve = hasBroadcast ? max(1, min(broadcastTrackRuntimes.count, totalBudget / 3)) : 0
            let bufferedBudget = max(1, totalBudget - broadcastReserve)
            return min(trackCount, bufferedBudget)
        case .broadcast:
            let broadcastBudget = hasBuffered ? max(1, totalBudget / 3) : totalBudget
            return min(trackCount, broadcastBudget)
        }
    }

    func actualMaximumFramesPerSlice(for unit: AudioUnit?) throws -> Int {
        guard let unit else { return 0 }
        var frames: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        try checkStatus(
            AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &frames,
                &dataSize
            ),
            "Failed to query multi-track maximum frames per slice"
        )
        return Int(frames)
    }

    func installDeviceObservers(
        for configuration: MultiTrackHostConfiguration,
        expectedBufferSize: Int,
        expectedSampleRate: Double
    ) {
        var observedDevices = [configuration.inputDevice.id]
        if configuration.outputDevice.id != configuration.inputDevice.id {
            observedDevices.append(configuration.outputDevice.id)
        }

        deviceObserver.startMonitoring(
            deviceIDs: observedDevices,
            expectedBufferSize: expectedBufferSize,
            expectedSampleRate: expectedSampleRate
        ) { [weak self] message in
            self?.invalidateRuntime(message)
        }
    }

    func invalidateRuntime(_ message: String) {
        runtimeStateLock.lock()
        if runtimeStatus == nil {
            runtimeStatus = message
        }
        let shards = bufferedWorkerShards
        runtimeStateLock.unlock()
        runtimeInvalidatedFlag.storeMax(1)
        for shard in shards {
            shard.signalWorkAvailable()
        }
        stagedOutputWakeup.signal()
    }

    func clearRuntimeStatus() {
        runtimeStateLock.lock()
        runtimeStatus = nil
        runtimeStateLock.unlock()
        runtimeInvalidatedFlag.reset()
        callbackFrameCapacityExceededFlag.reset()
    }

    func statusForInvalidCallbackFrameCount(_ frameCount: Int) -> OSStatus? {
        guard frameCount > callbackFrameCapacity else {
            return nil
        }
        // Realtime-safe invalidation: publish via atomics and lock-free wakeups
        // instead of acquiring `runtimeStateLock` or allocating a String on the IO thread.
        if callbackFrameCapacityExceededFlag.exchange(1) == 0 {
            runtimeInvalidatedFlag.storeMax(1)
            signalBufferedWorkers()
            stagedOutputWakeup.signal()
        }
        recordDroppedFrames(UInt32(frameCount))
        return noErr
    }

    func averageMicros(totals: [UInt64], count: Int) -> UInt64 {
        guard count > 0 else { return 0 }
        return totals.reduce(0, +) / UInt64(count)
    }

    private func latencyTelemetrySnapshot(
        tracks: [TrackRuntime],
        shards: [BufferedTrackWorkerShard]
    ) -> LatencyClassTelemetrySnapshot {
        LatencyClassTelemetrySnapshot(
            trackCount: tracks.count,
            workerShardCount: shards.count,
            peakTrackRenderDurationMicros: tracks.reduce(UInt64(0)) { partialResult, runtime in
                max(partialResult, runtime.peakRenderDurationMicros())
            },
            averageTrackRenderDurationMicros: averageMicros(
                totals: tracks.map { $0.averageRenderDurationMicros() },
                count: tracks.count
            ),
            peakShardRenderDurationMicros: shards.reduce(UInt64(0)) { partialResult, shard in
                max(partialResult, shard.peakRenderDurationMicros())
            },
            averageShardRenderDurationMicros: averageMicros(
                totals: shards.map { $0.averageRenderDurationMicros() },
                count: shards.count
            ),
            peakShardUtilizationPercent: shards.reduce(0) { max($0, $1.peakUtilization()) },
            peakWorkerWakeupsPerSecond: shards.reduce(0) { max($0, $1.peakWakeups()) }
        )
    }

    @MainActor
    func closePluginEditorWindowsOnMainActor() {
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
