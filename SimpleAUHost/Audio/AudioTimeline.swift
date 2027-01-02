import CoreAudio
import Foundation

/// Audio addressed by its position since the engine started, instead of a first-in first-out queue.
///
/// One thread writes, and any number of threads read. Readers ask for an exact position, so audio
/// that arrives late is simply missed. It cannot queue up and turn into extra delay.
final class AudioTimeline: @unchecked Sendable {
    let channelCount: Int
    let capacity: Int
    private let mask: Int
    private let channels: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    /// Everything before this position has been written.
    private let writtenThrough = AtomicCounter()
    /// Start of the newest stretch without holes. A writer that skips ahead leaves old samples behind.
    private let contiguousFrom = AtomicCounter()
    private let gapEndPosition = AtomicCounter()

    init(channelCount: Int, minimumCapacity: Int) {
        var capacity = 1024
        while capacity < minimumCapacity { capacity *= 2 }
        self.channelCount = channelCount
        self.capacity = capacity
        mask = capacity - 1
        channels = .allocate(capacity: max(1, channelCount))
        for index in 0..<channelCount {
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            samples.initialize(repeating: 0, count: capacity)
            (channels + index).initialize(to: samples)
        }
    }

    deinit {
        for index in 0..<channelCount { channels[index].deallocate() }
        channels.deallocate()
    }

    var end: Int { Int(writtenThrough.load()) }
    /// End of the newest stretch nobody captured. Visible before `end` moves past it.
    var gapEnd: Int { Int(gapEndPosition.load()) }

    /// Writer only. Call `publish` once every channel is written.
    func write(_ source: UnsafePointer<Float>, channel: Int, at position: Int, count: Int) {
        let offset = position & mask
        let first = min(count, capacity - offset)
        (channels[channel] + offset).update(from: source, count: first)
        if count > first { channels[channel].update(from: source + first, count: count - first) }
    }

    /// Writer only.
    func clear(channel: Int, at position: Int, count: Int) {
        let offset = position & mask
        let first = min(count, capacity - offset)
        clearAudioBuffer(channels[channel] + offset, frameCount: first)
        clearAudioBuffer(channels[channel], frameCount: count - first)
    }

    /// Writer only. Appends silence for frames that never arrived.
    func appendGap(count: Int, channels: [Int]) {
        let position = end
        let written = min(count, capacity)
        for channel in channels { clear(channel: channel, at: position + count - written, count: written) }
        gapEndPosition.store(UInt64(position + count))
        publish(from: position, count: count)
    }

    /// Makes `count` written frames visible to readers.
    func publish(from position: Int, count: Int) {
        if position != end { contiguousFrom.store(UInt64(position)) }
        writtenThrough.store(UInt64(position + count))
    }

    /// Copies up to `count` frames and returns how many were available from `position` on. A channel
    /// that does not exist has none.
    func read(into destination: UnsafeMutablePointer<Float>, channel: Int, at position: Int, count: Int) -> Int {
        guard (0..<channelCount).contains(channel) else { return 0 }
        let end = end
        // Older audio may already be in the process of being overwritten.
        guard position >= end - capacity / 2, position >= Int(contiguousFrom.load()) else { return 0 }
        let available = min(count, end - position)
        guard available > 0 else { return 0 }
        let offset = position & mask
        let first = min(available, capacity - offset)
        destination.update(from: channels[channel] + offset, count: first)
        if available > first { (destination + first).update(from: channels[channel], count: available - first) }
        return available
    }
}

/// Decides which input position the output plays. Used by the output callback only.
///
/// Input and output both move with the hardware's own time, so a missed callback on either side is
/// a gap of that length and the delay stays the same before, during and after it. Corrections are
/// only needed for what the hardware did not report.
struct PlaybackClock {
    struct Slice: Equatable {
        /// Input position that plays now. Delayed tracks play their delay before it.
        let position: Int
        /// Frames at the end that Realtime tracks have no input for yet.
        let missingFrames: Int
        /// Input frames passed over, or negative if playback had to step back.
        let correction: Int
    }

    /// Long enough to tell callbacks that arrive in pairs from a lasting offset.
    static let observedCallbacks = 16

    private(set) var hasStarted = false
    /// The device lastingly asks for output before it delivers the input for it. Realtime tracks
    /// then have nothing to play. Playing later would hide that, but change their delay.
    private(set) var isInputLate = false
    private var next = 0
    private var firstBacklog = 0
    private var smallestBacklog = Int.max
    private var largestBacklog = Int.min
    private var observations = 0
    /// Time stamps that made no sense may hide a gap, also one that only shows in the next window.
    private var hadUnreliableTime = (current: false, previous: false)

    /// Returns nil until the first input has arrived. `outputGap` is how many frames the hardware
    /// left out before this callback.
    mutating func advance(capturedFrames: Int, frameCount: Int, outputGap: Int = 0, isTimeReliable: Bool = true) -> Slice? {
        if hasStarted {
            next += outputGap
        } else {
            guard capturedFrames >= frameCount else { return nil }
            hasStarted = true
            next = capturedFrames - frameCount
        }
        if !isTimeReliable { hadUnreliableTime.current = true }
        let correction = correction(backlog: capturedFrames - (next + frameCount), frameCount: frameCount)
        next += correction
        let slice = Slice(
            position: next,
            missingFrames: max(0, min(frameCount, next + frameCount - capturedFrames)),
            correction: correction
        )
        next += frameCount
        return slice
    }

    /// `backlog` is how much newer input there is than what plays now. It is zero in step.
    private mutating func correction(backlog: Int, frameCount: Int) -> Int {
        if observations == 0 {
            (firstBacklog, smallestBacklog, largestBacklog) = (backlog, backlog, backlog)
        }
        smallestBacklog = min(smallestBacklog, backlog)
        largestBacklog = max(largestBacklog, backlog)
        observations += 1
        if backlog >= frameCount * 8 {
            finishObservation()
            isInputLate = false
            return backlog
        }
        guard observations >= Self.observedCallbacks else { return 0 }
        let mayHideGap = hadUnreliableTime.current || hadUnreliableTime.previous
        finishObservation()
        isInputLate = largestBacklog < 0
        if smallestBacklog >= 0 { return smallestBacklog }
        // If no input arrives at all, waiting for it is pointless.
        guard isInputLate, mayHideGap, backlog > firstBacklog - frameCount else { return 0 }
        isInputLate = false
        return largestBacklog
    }

    private mutating func finishObservation() {
        observations = 0
        hadUnreliableTime = (false, hadUnreliableTime.current)
    }
}

/// Finds callbacks the system left out by comparing the time stamps of those that arrived.
struct CallbackClock {
    private var expected: Double?
    /// False if the last time stamp was missing or did not continue the ones before it.
    private(set) var isReliable = true

    /// Frames missing before this callback.
    mutating func gap(before timeStamp: UnsafePointer<AudioTimeStamp>?, frameCount: Int, sampleRate: Double) -> Int {
        guard let timeStamp, timeStamp.pointee.mFlags.contains(.sampleTimeValid) else {
            expected = nil
            isReliable = false
            return 0
        }
        let current = timeStamp.pointee.mSampleTime
        defer { expected = current + Double(frameCount) }
        guard let expected else { return 0 }
        // A device may restart its time line anywhere. That says nothing about lost audio.
        let gap = current - expected
        isReliable = gap >= -0.5 && gap <= sampleRate * 10
        return isReliable && gap > 0.5 ? Int(gap.rounded()) : 0
    }

    mutating func skip(frameCount: Int) { expected = expected.map { $0 + Double(frameCount) } }
}
