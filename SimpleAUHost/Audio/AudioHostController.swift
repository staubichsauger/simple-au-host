import AudioToolbox
import CoreAudio
import Foundation

typealias AudioDeviceID = AudioObjectID

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannelCount: Int
    let outputChannelCount: Int
    let nominalSampleRate: Double
    let currentBufferSize: Int
    let bufferSizeRange: ClosedRange<Int>

    var displayName: String {
        "\(name) — \(Int(nominalSampleRate)) Hz"
    }
}

struct AudioUnitPluginInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let componentDescription: AudioComponentDescription

    static func == (lhs: AudioUnitPluginInfo, rhs: AudioUnitPluginInfo) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct AudioHostError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

extension Notification.Name {
    /// Posted by AudioToolbox when Audio Unit components are registered or
    /// unregistered while the app runs.
    static let audioComponentRegistrationsChanged = Notification.Name(
        kAudioComponentRegistrationsChangedNotification as String
    )
}

final class AudioHostController: @unchecked Sendable {
    private static let pluginCatalogLock = NSLock()
    private nonisolated(unsafe) static var cachedPlugins: [AudioUnitPluginInfo]?
    /// Clears the plugin catalog cache whenever the system's Audio Unit
    /// registrations change, so newly installed (or removed) plugins are picked
    /// up without an app restart. Lazily registered on first catalog access.
    /// `nonisolated(unsafe)` is acceptable: the token is written once during
    /// lazy static initialization and only ever read to force registration.
    private nonisolated(unsafe) static let registrationsChangedObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: .audioComponentRegistrationsChanged,
        object: nil,
        queue: nil
    ) { _ in
        AudioHostController.invalidatePluginCache()
    }

    static func invalidatePluginCache() {
        pluginCatalogLock.lock()
        cachedPlugins = nil
        pluginCatalogLock.unlock()
    }

    func availableDevices() throws -> [AudioDeviceInfo] {
        let devices: [AudioDeviceID] = try getAudioObjectProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain
        )

        return devices.compactMap { deviceID in
            do {
                let name = try getCFStringProperty(
                    objectID: deviceID,
                    selector: kAudioObjectPropertyName,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                )
                let uid = try getCFStringProperty(
                    objectID: deviceID,
                    selector: kAudioDevicePropertyDeviceUID,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                )
                let inputChannels = try channelCount(deviceID: deviceID, scope: kAudioObjectPropertyScopeInput)
                let outputChannels = try channelCount(deviceID: deviceID, scope: kAudioObjectPropertyScopeOutput)
                let sampleRate: Float64 = try getAudioObjectScalarProperty(
                    objectID: deviceID,
                    selector: kAudioDevicePropertyNominalSampleRate,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                )
                let currentBufferSize: UInt32 = try getAudioObjectScalarProperty(
                    objectID: deviceID,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                )
                let range: AudioValueRange = try getAudioObjectScalarProperty(
                    objectID: deviceID,
                    selector: kAudioDevicePropertyBufferFrameSizeRange,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain
                )

                return AudioDeviceInfo(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    inputChannelCount: inputChannels,
                    outputChannelCount: outputChannels,
                    nominalSampleRate: sampleRate,
                    currentBufferSize: Int(currentBufferSize),
                    bufferSizeRange: Int(range.mMinimum)...Int(range.mMaximum)
                )
            } catch {
                NSLog("Skipping unavailable Core Audio device \(deviceID): \(error.localizedDescription)")
                return nil
            }
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func availablePlugins() throws -> [AudioUnitPluginInfo] {
        _ = Self.registrationsChangedObserver
        Self.pluginCatalogLock.lock()
        if let cachedPlugins = Self.cachedPlugins {
            Self.pluginCatalogLock.unlock()
            return cachedPlugins
        }
        Self.pluginCatalogLock.unlock()

        var plugins: [AudioUnitPluginInfo] = []
        var seenIDs = Set<String>()

        for componentType in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            var searchDescription = AudioComponentDescription(
                componentType: componentType,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )

            var currentComponent: AudioComponent?
            while true {
                let nextComponent = AudioComponentFindNext(currentComponent, &searchDescription)
                guard let component = nextComponent else { break }

                var description = AudioComponentDescription()
                try checkStatus(
                    AudioComponentGetDescription(component, &description),
                    "Failed to read Audio Unit description"
                )

                var nameRef: Unmanaged<CFString>?
                try checkStatus(
                    AudioComponentCopyName(component, &nameRef),
                    "Failed to read Audio Unit name"
                )
                let rawName = nameRef?.takeRetainedValue() as String? ?? "Unknown Audio Unit"
                let pluginID = [
                    String(description.componentType),
                    String(description.componentSubType),
                    String(description.componentManufacturer)
                ].joined(separator: ":")

                if seenIDs.insert(pluginID).inserted {
                    plugins.append(
                        AudioUnitPluginInfo(
                            id: pluginID,
                            name: rawName,
                            componentDescription: description
                        )
                    )
                }

                currentComponent = component
            }
        }

        let sortedPlugins = plugins.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        Self.pluginCatalogLock.lock()
        Self.cachedPlugins = sortedPlugins
        Self.pluginCatalogLock.unlock()
        return sortedPlugins
    }

    func defaultInputDeviceID() throws -> AudioDeviceID {
        try getAudioObjectScalarProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultInputDevice,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain
        )
    }

    func defaultOutputDeviceID() throws -> AudioDeviceID {
        try getAudioObjectScalarProperty(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal,
            element: kAudioObjectPropertyElementMain
        )
    }

    private func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) throws -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        try checkStatus(
            AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize),
            "Failed to inspect device stream configuration"
        )

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPointer.deallocate() }

        try checkStatus(
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawPointer),
            "Failed to read device stream configuration"
        )

        let bufferList = UnsafeMutableAudioBufferListPointer(
            rawPointer.assumingMemoryBound(to: AudioBufferList.self)
        )

        return bufferList.reduce(into: 0) { partialResult, buffer in
            partialResult += Int(buffer.mNumberChannels)
        }
    }
}

func getAudioObjectProperty<T>(
    objectID: AudioObjectID,
    selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope,
    element: AudioObjectPropertyElement
) throws -> [T] {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: element
    )

    var dataSize: UInt32 = 0
    try checkStatus(
        AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &dataSize),
        "Failed to inspect Core Audio property"
    )

    let count = Int(dataSize) / MemoryLayout<T>.stride
    if count == 0 {
        return []
    }

    return try Array<T>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
        guard let baseAddress = buffer.baseAddress else {
            throw AudioHostError("Failed to read Core Audio property.")
        }
        try checkStatus(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, baseAddress),
            "Failed to read Core Audio property"
        )
        initializedCount = min(count, Int(dataSize) / MemoryLayout<T>.stride)
    }
}

func getAudioObjectScalarProperty<T>(
    objectID: AudioObjectID,
    selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope,
    element: AudioObjectPropertyElement
) throws -> T {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: element
    )
    let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { pointer.deallocate() }

    var dataSize = UInt32(MemoryLayout<T>.size)
    try checkStatus(
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, pointer),
        "Failed to read Core Audio scalar property"
    )

    return pointer.move()
}

func getCFStringProperty(
    objectID: AudioObjectID,
    selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope,
    element: AudioObjectPropertyElement
) throws -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: element
    )
    var value: CFString?
    var dataSize = UInt32(MemoryLayout<CFString?>.size)

    try checkStatus(
        withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, pointer)
        },
        "Failed to read Core Audio string property"
    )

    return (value as String?) ?? "Unknown"
}

@discardableResult
func checkStatus(_ status: OSStatus, _ message: String) throws -> OSStatus {
    guard status == noErr else {
        throw AudioHostError("\(message) (\(describe(status: status))).")
    }
    return status
}

func describe(status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let chars = [
        Character(UnicodeScalar((n >> 24) & 0xFF)!),
        Character(UnicodeScalar((n >> 16) & 0xFF)!),
        Character(UnicodeScalar((n >> 8) & 0xFF)!),
        Character(UnicodeScalar(n & 0xFF)!)
    ]
    let fourCC = String(chars)
    if fourCC.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value <= 126 }) {
        return "'\(fourCC)'"
    }
    return String(status)
}

final class AudioHostingPriorityController {
    private var activityToken: NSObjectProtocol?

    func activate(reason: String) {
        guard activityToken == nil else { return }

        var options: ProcessInfo.ActivityOptions = [
            .userInitiated,
            .idleSystemSleepDisabled,
            .suddenTerminationDisabled,
            .automaticTerminationDisabled
        ]
        options.insert(.latencyCritical)
        activityToken = ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
    }

    func deactivate() {
        guard let activityToken else { return }
        ProcessInfo.processInfo.endActivity(activityToken)
        self.activityToken = nil
    }
}

/// Realtime-safe wakeup latch backed by a Mach semaphore and a 3-state atomic
/// state machine (`0 = idle`, `1 = signaled`, `2 = waiting`).
///
/// `signal()` is lock-free and only calls `semaphore_signal` when transitioning
/// `waiting (2) -> signaled (1)`, ensuring an exact 1-to-1 pairing between
/// `semaphore_signal` and `semaphore_wait` with zero token accumulation and
/// zero mutexes on Core Audio I/O threads.
final class AudioWorkerWakeup: @unchecked Sendable {
    private static let stateIdle: UInt64 = 0
    private static let stateSignaled: UInt64 = 1
    private static let stateWaiting: UInt64 = 2

    private var semaphore: semaphore_t = 0
    private let state = AtomicCounter()
    private let hasSemaphore: Bool

    init() {
        var created: semaphore_t = 0
        let status = semaphore_create(mach_task_self_, &created, SYNC_POLICY_FIFO, 0)
        if status == KERN_SUCCESS {
            semaphore = created
            hasSemaphore = true
        } else {
            hasSemaphore = false
        }
    }

    deinit {
        if hasSemaphore {
            semaphore_destroy(mach_task_self_, semaphore)
        }
    }

    /// True while a thread is parked in `wait()` and nothing has woken it.
    var isWaiting: Bool { state.load() == Self.stateWaiting }

    func signal() {
        let previous = state.exchange(Self.stateSignaled)
        if hasSemaphore, previous == Self.stateWaiting {
            semaphore_signal(semaphore)
        }
    }

    func wait() {
        if !hasSemaphore {
            if !state.compareExchange(expected: Self.stateSignaled, desired: Self.stateIdle) {
                usleep(250)
            }
            return
        }

        while true {
            if state.compareExchange(expected: Self.stateSignaled, desired: Self.stateIdle) {
                return
            }
            if state.compareExchange(expected: Self.stateIdle, desired: Self.stateWaiting) {
                var waitResult = semaphore_wait(semaphore)
                while waitResult == KERN_ABORTED {
                    waitResult = semaphore_wait(semaphore)
                }
                if waitResult != KERN_SUCCESS {
                    _ = state.compareExchange(expected: Self.stateWaiting, desired: Self.stateIdle)
                }
                _ = state.compareExchange(expected: Self.stateSignaled, desired: Self.stateIdle)
                return
            }
        }
    }
}

/// Owns a heap-allocated `SAHAtomicCounter` so its `_Atomic` value always has a
/// stable shared address. Do not pass class stored properties inout to the C
/// atomics API — Swift may materialize a temporary copy.
final class AtomicCounter: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<SAHAtomicCounter>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: SAHAtomicCounter())
        SAHAtomicCounterReset(pointer)
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    @inline(__always)
    func reset() {
        SAHAtomicCounterReset(pointer)
    }

    @inline(__always)
    func load() -> UInt64 {
        SAHAtomicCounterLoad(pointer)
    }

    @inline(__always)
    func store(_ value: UInt64) {
        SAHAtomicCounterStore(pointer, value)
    }

    @inline(__always)
    func exchange(_ value: UInt64) -> UInt64 {
        SAHAtomicCounterExchange(pointer, value)
    }

    @inline(__always)
    func compareExchange(expected: UInt64, desired: UInt64) -> Bool {
        SAHAtomicCounterCompareExchange(pointer, expected, desired)
    }

    @inline(__always)
    func increment() {
        SAHAtomicCounterIncrement(pointer)
    }

    @inline(__always)
    func add(_ amount: UInt64) {
        SAHAtomicCounterAdd(pointer, amount)
    }

    @inline(__always)
    func storeMax(_ candidate: UInt64) {
        SAHAtomicCounterStoreMax(pointer, candidate)
    }
}

/// Owns a heap-allocated `SAHAtomicFloat` so its `_Atomic` value always has a
/// stable shared address for lock-free audio-thread parameter and meter access.
final class AtomicFloat: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<SAHAtomicFloat>

    init(_ initialValue: Float = 0) {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: SAHAtomicFloat())
        SAHAtomicFloatStore(pointer, initialValue)
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    @inline(__always)
    func load() -> Float {
        SAHAtomicFloatLoad(pointer)
    }

    @inline(__always)
    func store(_ value: Float) {
        SAHAtomicFloatStore(pointer, value)
    }

    @inline(__always)
    func exchange(_ value: Float) -> Float {
        SAHAtomicFloatExchange(pointer, value)
    }

    @inline(__always)
    func storeMax(_ candidate: Float) {
        SAHAtomicFloatStoreMax(pointer, candidate)
    }
}

final class RenderTelemetry: @unchecked Sendable {
    static let defaultWarmupPasses: UInt64 = 10
    static let defaultMinimumSteadyStatePasses: UInt64 = 10

    private let peakRenderDurationNanoseconds = AtomicCounter()
    private let totalRenderDurationNanoseconds = AtomicCounter()
    private let renderPassCount = AtomicCounter()
    private let steadyStateTotalPasses = AtomicCounter()
    private let steadyStateRecordedPasses = AtomicCounter()
    private let steadyStateTotalNanoseconds = AtomicCounter()

    func record(durationNanoseconds: UInt64, includeInSteadyState: Bool = true) {
        peakRenderDurationNanoseconds.storeMax(durationNanoseconds)
        totalRenderDurationNanoseconds.add(durationNanoseconds)
        renderPassCount.increment()

        if includeInSteadyState {
            steadyStateTotalPasses.increment()
            if steadyStateTotalPasses.load() > Self.defaultWarmupPasses {
                steadyStateTotalNanoseconds.add(durationNanoseconds)
                steadyStateRecordedPasses.increment()
            }
        }
    }

    func peakDurationMicros() -> UInt64 {
        peakRenderDurationNanoseconds.load() / 1_000
    }

    func averageDurationMicros() -> UInt64 { (averageDurationNanoseconds() ?? 0) / 1_000 }

    func averageDurationNanoseconds() -> UInt64? {
        let passes = renderPassCount.load()
        guard passes > 0 else { return nil }
        return totalRenderDurationNanoseconds.load() / passes
    }

    func peakDurationNanoseconds() -> UInt64 { peakRenderDurationNanoseconds.load() }

    func steadyStateAverageDurationNanos(
        minimumPasses: UInt64 = RenderTelemetry.defaultMinimumSteadyStatePasses
    ) -> UInt64? {
        let passes = steadyStateRecordedPasses.load()
        guard passes > 0, passes >= minimumPasses else { return nil }
        return max(1, steadyStateTotalNanoseconds.load() / passes)
    }

    func reset() {
        peakRenderDurationNanoseconds.reset()
        totalRenderDurationNanoseconds.reset()
        renderPassCount.reset()
        steadyStateTotalPasses.reset()
        steadyStateRecordedPasses.reset()
        steadyStateTotalNanoseconds.reset()
    }
}

/// Owns a heap-allocated `SAHFloatRingBuffer` so its `_Atomic` read/write
/// indices always share one stable address across the producer and consumer
/// threads. See `AtomicCounter` for why inout access is not safe.
final class FloatRingBuffer: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<SAHFloatRingBuffer>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: SAHFloatRingBuffer())
    }

    deinit {
        SAHFloatRingBufferDeinit(pointer)
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    var capacity: UInt32 {
        pointer.pointee.capacity
    }

    @discardableResult
    func initialize(minimumCapacity: UInt32) -> Bool {
        SAHFloatRingBufferInit(pointer, minimumCapacity)
    }

    @inline(__always)
    func clear() {
        SAHFloatRingBufferClear(pointer)
    }

    @inline(__always)
    func availableRead() -> UInt32 {
        SAHFloatRingBufferAvailableRead(pointer)
    }

    @inline(__always)
    func availableWrite() -> UInt32 {
        SAHFloatRingBufferAvailableWrite(pointer)
    }

    @inline(__always)
    func read(into output: UnsafeMutablePointer<Float>, count: UInt32) -> UInt32 {
        SAHFloatRingBufferRead(pointer, output, count)
    }

    @inline(__always)
    func readWithOccupancy(into output: UnsafeMutablePointer<Float>, count: UInt32) -> (read: UInt32, availableRead: UInt32) {
        var available: UInt32 = 0
        let read = SAHFloatRingBufferReadWithOccupancy(pointer, output, count, &available)
        return (read, available)
    }

    @inline(__always)
    func write(from input: UnsafePointer<Float>, count: UInt32) -> UInt32 {
        SAHFloatRingBufferWrite(pointer, input, count)
    }

    @inline(__always)
    func writeWithOccupancy(from input: UnsafePointer<Float>, count: UInt32) -> (written: UInt32, availableRead: UInt32) {
        var available: UInt32 = 0
        let written = SAHFloatRingBufferWriteWithOccupancy(pointer, input, count, &available)
        return (written, available)
    }
}

final class AudioHardwareChangeObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SimpleAUHost.AudioHardwareChangeObserver")
    private let stateLock = NSLock()
    private struct Registration {
        let deviceID: AudioDeviceID
        var address: AudioObjectPropertyAddress
        let queue: DispatchQueue?
        let block: AudioObjectPropertyListenerBlock

        mutating func add() -> Bool { AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block) == noErr }
        mutating func remove() { AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, block) }
    }

    private var registrations: [Registration] = []
    private var generation: UInt64 = 0

    /// `onOverload` runs on the audio thread.
    func startMonitoring(
        deviceIDs: [AudioDeviceID],
        expectedBufferSize: Int? = nil,
        expectedSampleRate: Double? = nil,
        onOverload: @escaping @Sendable () -> Void,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) {
        stop()

        stateLock.lock()
        generation &+= 1
        let activeGeneration = generation
        stateLock.unlock()

        let addresses = [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
        ]

        var newRegistrations: [Registration] = []
        for deviceID in Set(deviceIDs) {
            // Core Audio calls this one from its IO thread and waits for it, so no queue and no lock.
            var overload = Registration(
                deviceID: deviceID,
                address: AudioObjectPropertyAddress(
                    mSelector: kAudioDeviceProcessorOverload,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                ),
                queue: nil,
                block: { _, _ in onOverload() }
            )
            if overload.add() { newRegistrations.append(overload) }
            for address in addresses {
                let selector = address.mSelector
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    guard let self, self.currentGeneration() == activeGeneration else { return }
                    if !Self.shouldInvalidate(
                        deviceID: deviceID,
                        selector: selector,
                        expectedBufferSize: expectedBufferSize,
                        expectedSampleRate: expectedSampleRate
                    ) {
                        return
                    }
                    onConfigurationChange()
                }
                var registration = Registration(deviceID: deviceID, address: address, queue: queue, block: block)
                if registration.add() { newRegistrations.append(registration) }
            }
        }

        stateLock.lock()
        if generation == activeGeneration {
            registrations = newRegistrations
            stateLock.unlock()
        } else {
            stateLock.unlock()
            for var registration in newRegistrations { registration.remove() }
        }
    }

    func stop() {
        stateLock.lock()
        generation &+= 1
        let existing = registrations
        registrations.removeAll()
        stateLock.unlock()

        for var registration in existing { registration.remove() }
    }

    private func currentGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation
    }

    private static func shouldInvalidate(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        expectedBufferSize: Int?,
        expectedSampleRate: Double?
    ) -> Bool {
        switch selector {
        case kAudioDevicePropertyDeviceIsAlive:
            if let isAlive: UInt32 = try? getAudioObjectScalarProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
            ) {
                return isAlive == 0
            }
            return true
        case kAudioDevicePropertyBufferFrameSize:
            if let expectedBufferSize,
               let currentSize: UInt32 = try? getAudioObjectScalarProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyBufferFrameSize,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
               ) {
                return Int(currentSize) != expectedBufferSize
            }
            return true
        case kAudioDevicePropertyNominalSampleRate:
            if let expectedSampleRate,
               let currentRate: Float64 = try? getAudioObjectScalarProperty(
                objectID: deviceID,
                selector: kAudioDevicePropertyNominalSampleRate,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain
               ) {
                return abs(currentRate - expectedSampleRate) >= 0.5
            }
            return true
        default:
            return true
        }
    }

    deinit {
        stop()
    }
}

/// Reports devices being connected or disconnected.
final class AudioDeviceListObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SimpleAUHost.AudioDeviceListObserver")
    private let block: AudioObjectPropertyListenerBlock
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    init(onChange: @escaping @Sendable () -> Void) {
        block = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
    }
}

func clearAudioBuffer(_ pointer: UnsafeMutablePointer<Float>, frameCount: Int) {
    guard frameCount > 0 else { return }
    memset(pointer, 0, frameCount * MemoryLayout<Float>.size)
}

func suggestedMaximumFramesPerSlice(for processingFrames: Int, nominalBufferSize: Int) -> Int {
    max(processingFrames, nominalBufferSize * 4)
}

func allocatedFrameCapacity(actualMaximumFrames: Int, nominalBufferSize: Int) -> Int {
    max(actualMaximumFrames, nominalBufferSize) + nominalBufferSize
}

func promoteCurrentThreadToAudioWorkerQoS(_ qosClass: qos_class_t = QOS_CLASS_USER_INITIATED) {
    pthread_set_qos_class_self_np(qosClass, 0)
}
