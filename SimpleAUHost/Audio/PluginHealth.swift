import Foundation

/// Notices plugins that hang or produce invalid audio. The render thread reports, the engine's
/// monitor reads. All shared state is atomic.
final class PluginHealth: @unchecked Sendable {
    private static let resetInterval: UInt64 = 1_000_000_000
    private static let longestRender: UInt64 = 1_000_000_000

    private let renderStart = AtomicCounter()
    private let renderingPlugin = AtomicCounter()
    private let audioThread = AtomicCounter()
    private let stalled = AtomicCounter()
    /// One bit per insert. Plugins beyond the 64th share the last bit.
    private let invalidPlugins = AtomicCounter()
    /// Render thread only.
    private var lastReset: UInt64 = 0

    /// True from the moment the engine gave up on a render until the plugin finally returns.
    var isStalled: Bool { stalled.load() != 0 }
    func markStalled() { stalled.store(1) }
    /// True if asking the plugin anything now could block the caller for good. Waits for a render in
    /// progress, usually far less than a millisecond, to tell it from one that hangs.
    var isUnresponsive: Bool {
        let deadline = currentUptimeNanoseconds() + Self.longestRender
        while !isStalled {
            let start = renderStart.load()
            guard start != 0 else { return false }
            // The next plugin of the chain may hang as well, so this waits until none is rendering.
            let now = currentUptimeNanoseconds()
            if now >= deadline || now >= start + Self.longestRender { return true }
            usleep(200)
        }
        return true
    }
    /// Returns true if the render that just ended had been given up on, so its audio is worthless.
    func endStall() -> Bool { stalled.exchange(0) != 0 }

    /// True if the hardware callback renders this track itself.
    var isOnAudioThread: Bool {
        get { audioThread.load() != 0 }
        set { audioThread.store(newValue ? 1 : 0) }
    }

    func beginRendering(plugin index: Int) {
        renderingPlugin.store(UInt64(index))
        renderStart.store(currentUptimeNanoseconds())
    }

    func endRendering() { renderStart.store(0) }

    func pluginRendering(forLongerThan limit: Duration) -> Int? {
        let start = renderStart.load()
        guard start != 0 else { return nil }
        let index = Int(renderingPlugin.load())
        let now = currentUptimeNanoseconds()
        guard now > start, Duration.nanoseconds(Int64(now - start)) > limit else { return nil }
        // Another plugin may have started since. Only report a render that is still the same one.
        return renderStart.load() == start ? index : nil
    }

    /// Returns true when the plugin should be reset now. Limited so a plugin that stays broken
    /// does not spend the whole callback resetting.
    func noteInvalidOutput(plugin index: Int) -> Bool {
        let bit = UInt64(1) << UInt64(min(index, 63))
        var current = invalidPlugins.load()
        while current & bit == 0, !invalidPlugins.compareExchange(expected: current, desired: current | bit) {
            current = invalidPlugins.load()
        }
        let now = currentUptimeNanoseconds()
        guard lastReset == 0 || now - lastReset >= Self.resetInterval else { return false }
        lastReset = now
        return true
    }

    func consumeInvalidPlugins(count: Int) -> [Int] {
        let bits = invalidPlugins.exchange(0)
        guard bits != 0 else { return [] }
        return (0..<min(count, 64)).filter { bits & (UInt64(1) << UInt64($0)) != 0 }
    }
}
