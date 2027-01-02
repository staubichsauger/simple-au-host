import AudioToolbox
import AVFoundation
import Foundation
@testable import SimpleAUHost

/// What a test plugin does. Tracks reference it through their saved plugin state, so the engine
/// loads, renders and disposes the plugin exactly like an installed one.
final class TestPluginScript: @unchecked Sendable {
    let id = UUID()
    /// Render time of the n-th call, in simulated frames or in real seconds, see `clock`.
    var cost: @Sendable (_ call: Int, _ frames: Int) -> Double = { _, _ in 0 }
    /// Nil burns real CPU time instead of waiting for the simulated clock.
    var clock: VirtualClock?
    var latencyFrames = 0
    var gain: Float = 1
    var producesInvalidAudio: @Sendable (_ call: Int) -> Bool = { _ in false }
    /// Keeps the matching call from returning until `releaseHang()`.
    var hangsAtCall: Int?
    /// Makes the matching calls return an error.
    var failsAtCalls = 0..<0
    /// Runs when somebody reads the plugin's state.
    var onStateRead: (@Sendable () -> Void)?
    private let hang = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storedBlockSizes: [Int] = []
    private var storedResets = 0
    private var activeCalls = 0
    private var storedOverlap = false

    init(clock: VirtualClock? = nil, cost: @escaping @Sendable (Int, Int) -> Double = { _, _ in 0 }) {
        self.clock = clock
        self.cost = cost
        Self.registry.withLock { $0[id] = self }
    }

    var blockSizes: [Int] { lock.withLock { storedBlockSizes } }
    var resets: Int { lock.withLock { storedResets } }
    /// True if two threads ever were inside this plugin at the same time.
    var wasEnteredTwice: Bool { lock.withLock { storedOverlap } }
    func releaseHang() { hang.signal() }
    /// Counts calls from zero again.
    func restart() { lock.withLock { storedBlockSizes = [] } }

    fileprivate func begin(frames: Int) -> Int {
        lock.withLock {
            activeCalls += 1
            if activeCalls > 1 { storedOverlap = true }
            storedBlockSizes.append(frames)
            return storedBlockSizes.count - 1
        }
    }

    fileprivate func finish() { lock.withLock { activeCalls -= 1 } }
    fileprivate func noteReset() { lock.withLock { storedResets += 1 } }

    fileprivate func spend(call: Int, frames: Int) {
        if hangsAtCall == call { hang.wait() }
        let cost = cost(call, frames)
        guard cost > 0 else { return }
        if let clock {
            clock.sleep(frames: cost)
        } else {
            let end = currentUptimeNanoseconds() + UInt64(cost * 1_000_000_000)
            while currentUptimeNanoseconds() < end {}
        }
    }

    // MARK: Lookup

    private static let registry = Locked<[UUID: TestPluginScript]>([:])
    fileprivate static func find(_ id: UUID) -> TestPluginScript? { registry.withLock { $0[id] } }

    static let description = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x53_41_54_31, componentManufacturer: 0x53_41_48_54,
        componentFlags: 0, componentFlagsMask: 0
    )
    private static let register: Void = {
        AUAudioUnit.registerSubclass(TestPluginUnit.self, as: description, name: "SAH: Test Plugin", version: 1)
        AudioHostController.invalidatePluginCache()
    }()

    var insert: MultiTrackTrackConfiguration.PluginInsert {
        Self.register
        let description = Self.description
        let state: [String: Any] = [
            "version": 0, "name": "Test", "type": Int(description.componentType), "subtype": Int(description.componentSubType),
            "manufacturer": Int(description.componentManufacturer), "data": Data(), TestPluginUnit.scriptKey: id.uuidString
        ]
        return .init(
            pluginID: "\(description.componentType):\(description.componentSubType):\(description.componentManufacturer)",
            pluginStateData: try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        )
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

/// Simulated time in audio frames. Plugins on worker threads sleep until the test moves it forward,
/// so a test decides exactly how long every render takes.
final class VirtualClock: @unchecked Sendable {
    private let condition = NSCondition()
    private var time = 0.0
    private var deadlines: [Int: Double] = [:]
    private var nextSleeper = 0
    private var released = false
    /// The simulated audio thread. It moves the clock and must never wait for it.
    var audioThread: Thread?

    /// Lets every plugin return at once, so the engine can stop.
    var isReleased: Bool {
        get { condition.withLock { released } }
        set {
            condition.withLock {
                released = newValue
                condition.broadcast()
            }
        }
    }

    var frames: Double { condition.withLock { time } }
    var sleeperCount: Int { condition.withLock { deadlines.count } }

    func sleep(frames: Double) {
        guard Thread.current !== audioThread else { return }
        condition.withLock {
            let sleeper = nextSleeper
            nextSleeper += 1
            let deadline = time + frames
            deadlines[sleeper] = deadline
            while time < deadline, !released { condition.wait() }
            deadlines[sleeper] = nil
        }
    }

    func advance(to newTime: Double) {
        condition.withLock {
            time = newTime
            deadlines = deadlines.filter { $0.value > newTime }
            condition.broadcast()
        }
    }

    /// Wakes the thread that is due next, if any is due by `limit`.
    func nextDeadline(before limit: Double) -> Double? {
        condition.withLock { deadlines.values.filter { $0 <= limit }.min() }
    }
}

final class TestPluginUnit: AUAudioUnit {
    static let scriptKey = "testScript"

    private final class State: @unchecked Sendable {
        var script: TestPluginScript?
        /// Held while rendering. Like many plugins, one that hangs also blocks whoever asks for its state.
        let lock = NSLock()
        var buffers: [UnsafeMutablePointer<Float>] = []
        var history: [[Float]] = [[], []]
        var historyIndex = 0
        deinit { buffers.forEach { $0.deallocate() } }
    }

    private let state = State()
    private var inputs: AUAudioUnitBusArray?
    private var outputs: AUAudioUnitBusArray?

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw AudioHostError("No test format.")
        }
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
        maximumFramesToRender = 4096
    }

    override var inputBusses: AUAudioUnitBusArray { inputs ?? super.inputBusses }
    override var outputBusses: AUAudioUnitBusArray { outputs ?? super.outputBusses }
    override var channelCapabilities: [NSNumber]? { [1, 1, 2, 2] }
    override var latency: TimeInterval {
        state.lock.withLock {}
        return Double(state.script?.latencyFrames ?? 0) / outputBusses[0].format.sampleRate
    }

    override var fullState: [String: Any]? {
        get {
            state.script?.onStateRead?()
            var full = super.fullState ?? [:]
            state.lock.withLock {}
            if let script = state.script { full[Self.scriptKey] = script.id.uuidString }
            return full
        }
        set {
            super.fullState = newValue
            if let text = newValue?[Self.scriptKey] as? String, let id = UUID(uuidString: text) {
                state.script = TestPluginScript.find(id)
                state.history = [[], []].map { _ in [Float](repeating: 0, count: max(1, state.script?.latencyFrames ?? 0)) }
            }
        }
    }

    override func reset() {
        super.reset()
        state.script?.noteReset()
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        state.buffers.forEach { $0.deallocate() }
        state.buffers = (0..<2).map { _ in .allocate(capacity: Int(maximumFramesToRender)) }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let state = state
        return { flags, timestamp, frameCount, _, output, _, pullInput in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            for index in 0..<buffers.count where buffers[index].mData == nil {
                buffers[index].mData = UnsafeMutableRawPointer(state.buffers[index])
                buffers[index].mDataByteSize = frameCount * 4
            }
            let status = pullInput?(flags, timestamp, frameCount, 0, output) ?? kAudioUnitErr_NoConnection
            guard status == noErr, let script = state.script else { return status }
            let frames = Int(frameCount)
            let call = script.begin(frames: frames)
            defer { script.finish() }
            if script.failsAtCalls.contains(call) { return kAudioUnitErr_CannotDoInCurrentContext }
            state.lock.withLock { script.spend(call: call, frames: frames) }
            let isInvalid = script.producesInvalidAudio(call)
            let start = state.historyIndex
            for index in 0..<buffers.count {
                guard let samples = buffers[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<frames {
                    var sample = samples[frame] * script.gain
                    if script.latencyFrames > 0 {
                        let slot = (start + frame) % script.latencyFrames
                        (sample, state.history[index][slot]) = (state.history[index][slot], sample)
                    }
                    samples[frame] = isInvalid ? .nan : sample
                }
            }
            if script.latencyFrames > 0 { state.historyIndex = (start + frames) % script.latencyFrames }
            return noErr
        }
    }
}
