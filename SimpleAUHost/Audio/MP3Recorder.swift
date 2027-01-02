import AudioToolbox
import Darwin
import Foundation

/// A single AUHAL callback produces each tap. Only the recording worker publishes
/// or retires routes. The callback never waits or releases the last ring reference.
final class RecordingTap: @unchecked Sendable {
    private let state: AtomicCounter

    fileprivate init(state: AtomicCounter) { self.state = state }

    private let gate = AtomicCounter() // 0 offline, 1 ready, 2 copying
    private var routes: [RecordingRoute] = []

    fileprivate func install(_ newRoutes: [RecordingRoute]) {
        guard !newRoutes.isEmpty else { return }
        routes = newRoutes
        gate.store(1)
    }

    fileprivate func retire() {
        guard gate.load() != 0 else { return }
        while !gate.compareExchange(expected: 1, desired: 0) {
            Thread.sleep(forTimeInterval: 0.0001)
        }
        routes.removeAll()
    }

    @inline(__always)
    func capture(_ buffers: UnsafeMutableAudioBufferListPointer, frames: UInt32) {
        guard gate.load() == 1, state.load() == MP3Recorder.capturing,
              gate.compareExchange(expected: 1, desired: 2) else { return }
        defer { gate.store(1) }
        for route in routes { route.copy(buffers, frames: frames) }
    }
}

/// One track's way from the audio callback to its file. A route that fails stays silent, all others
/// continue.
private final class RecordingRoute: Sendable {
    /// How long a disk may stall before audio is lost. At 48 kHz this is 4 MB per channel.
    static let bufferedSeconds = 20

    let source: RecordingSource
    let offset: Int
    let rings: [FloatRingBuffer]
    private let failed = AtomicCounter()
    var didFail: Bool { failed.load() != 0 }
    /// Nobody reads this route anymore.
    func close() { failed.store(1) }

    init(track: MultiTrackTrackConfiguration, rate: Int) throws {
        source = track.recordingSource
        offset = (source == .preFX ? track.inputStartChannel : track.outputStartChannel) - 1
        rings = try (0..<track.channelCount).map { _ in
            let ring = FloatRingBuffer()
            guard ring.initialize(minimumCapacity: UInt32(rate * Self.bufferedSeconds)) else {
                throw AudioHostError("Could not allocate recording buffers.")
            }
            return ring
        }
    }

    func copy(_ buffers: UnsafeMutableAudioBufferListPointer, frames: UInt32) {
        guard !didFail else { return }
        if !write(buffers, frames: frames) { failed.store(1) }
    }

    private func write(_ buffers: UnsafeMutableAudioBufferListPointer, frames: UInt32) -> Bool {
        guard offset >= 0, offset + rings.count <= buffers.count else { return false }
        for index in rings.indices {
            let buffer = buffers[offset + index]
            guard buffer.mDataByteSize / UInt32(MemoryLayout<Float>.size) >= frames, buffer.mData != nil,
                  rings[index].availableWrite() >= frames else { return false }
        }
        for index in rings.indices {
            guard let samples = buffers[offset + index].mData?.assumingMemoryBound(to: Float.self) else { return false }
            _ = rings[index].write(from: samples, count: frames)
        }
        return true
    }
}

/// Only used on the dedicated recording thread. The lower threshold prevents
/// repeated priority changes when occupancy hovers near half full.
struct RecordingWorkerPriority {
    private(set) var catchingUp = false

    mutating func update(for rings: [FloatRingBuffer]) {
        let needsBoost = rings.contains { ring in
            ring.availableRead() > ring.capacity / (catchingUp ? 4 : 2)
        }
        guard needsBoost != catchingUp else { return }
        let target = needsBoost ? QOS_CLASS_UTILITY : QOS_CLASS_BACKGROUND
        if pthread_set_qos_class_self_np(target, 0) == 0 {
            catchingUp = needsBoost
        }
    }
}

private extension RecordingSettings {
    func configure(_ handle: lame_t, channels: Int, inputRate: Int) throws {
        let channelMode = switch stereo {
        case .automatic: NOT_SET
        case .joint: JOINT_STEREO
        case .stereo: STEREO
        case .mono: MONO
        }
        let failure = AudioHostError("Cannot configure the MP3 encoder at \(inputRate) Hz.")
        guard isValid,
              lame_set_num_channels(handle, Int32(channels)) == 0,
              lame_set_in_samplerate(handle, Int32(inputRate)) == 0,
              lame_set_out_samplerate(handle, Int32(outputRate(inputRate: inputRate))) == 0,
              stereo == .automatic || lame_set_mode(handle, channelMode) == 0,
              lame_set_quality(handle, Int32(algorithmQuality)) == 0,
              lame_set_scale(handle, pow(10, Float(gainDB) / 20)) == 0,
              lame_set_lowpassfreq(handle, Int32(lowPass)) == 0,
              lame_set_highpassfreq(handle, Int32(highPass)) == 0 else { throw failure }
        switch mode {
        case .cbr:
            guard lame_set_brate(handle, Int32(bitrate)) == 0 else { throw failure }
        case .abr:
            guard lame_set_VBR(handle, vbr_abr) == 0,
                  lame_set_VBR_mean_bitrate_kbps(handle, Int32(bitrate)) == 0 else { throw failure }
        case .vbr:
            guard lame_set_VBR(handle, vbr_default) == 0,
                  lame_set_VBR_q(handle, Int32(vbrQuality)) == 0 else { throw failure }
        }
        // Keep the Xing placeholder at byte zero for final duration and seek data.
        lame_set_write_id3tag_automatic(handle, 0)
        guard lame_set_bWriteVbrTag(handle, mode == .cbr ? 0 : 1) == 0,
              lame_init_params(handle) == 0 else { throw failure }
    }
}

/// All encoder and file operations are confined to the recording thread.
private final class MP3Writer {
    let route: RecordingRoute
    let name: String
    private(set) var failure: String?
    private var canWrite = true
    private let encoder: lame_t
    private let file: FileHandle
    private static let block = 4096
    private var left = [Float](repeating: 0, count: block)
    private var right = [Float](repeating: 0, count: block)
    private var bytes: [UInt8]

    init(track: MultiTrackTrackConfiguration, rate: Int, settings: RecordingSettings, url: URL) throws {
        route = try RecordingRoute(track: track, rate: rate)
        name = track.name
        guard let handle = lame_init() else { throw AudioHostError("Cannot initialize LAME.") }
        do {
            try settings.configure(handle, channels: track.channelCount, inputRate: rate)
            // LAME's 1.25 × frames + 7200 bound must cover upsampling too.
            let outputFrames = (Self.block * Int(lame_get_out_samplerate(handle)) + rate - 1) / rate
            bytes = [UInt8](repeating: 0, count: (max(Self.block, outputFrames) * 5 + 3) / 4 + 7200)
            let descriptor = try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
                let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o644))
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return descriptor
            }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            encoder = handle
        } catch {
            lame_close(handle)
            throw error
        }
    }

    deinit { lame_close(encoder) }

    private static func readPCM(from ring: FloatRingBuffer, into samples: inout [Float], count: Int) {
        _ = ring.read(into: &samples, count: UInt32(count))
        // LAME rejects a block with a NaN, infinity or extremely loud sample, which would end the
        // file. Repair only the worker's copy. Normal overs up to +24 dBFS stay untouched.
        for index in 0..<count where !(abs(samples[index]) <= 16) {
            samples[index] = samples[index].isFinite ? (samples[index] < 0 ? -16 : 16) : 0
        }
    }

    /// Encodes what arrived since the last call. Returns false once this track has failed.
    func encodeAvailable() -> Bool {
        guard failure == nil else { return false }
        do {
            try drain()
            noteLostAudio()
        } catch {
            failure = error.localizedDescription
            canWrite = false
            route.close()
        }
        return failure == nil
    }

    private func noteLostAudio() {
        if failure == nil, route.didFail { failure = "The disk was too slow, or the audio channel is missing." }
    }

    /// Closes the file. A track that lost audio keeps everything up to there, and one that cannot be
    /// written keeps what was written until then.
    func close() {
        do {
            if canWrite { try finish() } else { try file.close() }
        } catch {
            failure = failure ?? error.localizedDescription
        }
        noteLostAudio()
    }

    private func drain() throws {
        // Snapshot the shared readable prefix so a slow encoder cannot starve the next track.
        let rings = route.rings
        var remaining = Int(rings.map { $0.availableRead() }.min() ?? 0)
        while remaining > 0 {
            let count = min(Self.block, remaining)
            Self.readPCM(from: rings[0], into: &left, count: count)
            if rings.count == 2 {
                Self.readPCM(from: rings[1], into: &right, count: count)
            }
            let capacity = Int32(bytes.count)
            let size = lame_encode_buffer_ieee_float(encoder, left, right, Int32(count), &bytes, capacity)
            try write(size)
            remaining -= count
        }
    }

    private func finish() throws {
        try drain()
        let capacity = Int32(bytes.count)
        let size = lame_encode_flush(encoder, &bytes, capacity)
        try write(size)
        if lame_get_bWriteVbrTag(encoder) != 0 {
            let count = lame_get_lametag_frame(encoder, &bytes, Int(capacity))
            guard count > 0, count <= bytes.count else { throw AudioHostError("Cannot finalize the MP3 seek table.") }
            try file.seek(toOffset: 0)
            try write(Int32(count))
        }
        try file.synchronize()
        try file.close()
    }

    private func write(_ size: Int32) throws {
        guard size >= 0 else { throw AudioHostError("MP3 encoding failed (\(size)).") }
        if size > 0 { try file.write(contentsOf: Data(bytes.prefix(Int(size)))) }
    }
}

final class MP3Recorder: @unchecked Sendable {
    private static let idle: UInt64 = 0
    private static let preparing: UInt64 = 1
    fileprivate static let capturing: UInt64 = 2
    private static let stopping: UInt64 = 3

    let input: RecordingTap
    let output: RecordingTap
    private let workerLifetime = DispatchGroup()
    private let state = AtomicCounter()

    init() {
        input = RecordingTap(state: state)
        output = RecordingTap(state: state)
    }

    // Start/stop commands are serialized by the main actor. The worker retains
    // the recorder until both taps have retired and all files have closed.
    @MainActor
    func start(
        tracks: [MultiTrackTrackConfiguration],
        sampleRate: Double,
        settings: RecordingSettings = RecordingSettings(),
        root: URL? = nil,
        started: @escaping @MainActor @Sendable (URL) -> Void,
        trackFailed: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        completed: @escaping @MainActor @Sendable (String?) -> Void
    ) throws {
        let armed = tracks.filter { $0.isEnabled && $0.isRecordArmed }
        guard !armed.isEmpty else { throw AudioHostError("Arm an enabled track in Rack first.") }
        guard (8000...192000).contains(sampleRate) else { throw AudioHostError("Invalid recording sample rate.") }
        guard state.compareExchange(expected: Self.idle, desired: Self.preparing) else { throw AudioHostError("Recording already active.") }
        // Never change the priority of a thread borrowed from a dispatch pool.
        workerLifetime.enter()
        let worker = Thread { [self] in
            defer { workerLifetime.leave() }
            let failure: String?
            do {
                failure = try prepareAndRecord(
                    tracks: armed, rate: Int(sampleRate.rounded()), settings: settings, root: root, started: started, trackFailed: trackFailed
                )
            } catch {
                failure = error.localizedDescription
            }
            state.store(Self.idle)
            DispatchQueue.main.async { completed(failure) }
        }
        worker.name = "SimpleAUHost.MP3Recorder"
        worker.qualityOfService = settings.scheduling == .utility ? .utility : .background
        worker.start()
    }

    static func recordingFilename(for track: MultiTrackTrackConfiguration, number: Int) -> String {
        // Leave room for the index and suffix on volumes with a 255-byte component limit.
        // Keep composed characters intact and exclude separators invalid on external drives.
        let invalid = CharacterSet(charactersIn: #"/:\?*<>"|"#).union(.controlCharacters)
        var name = ""
        for character in track.name.prefix(48) {
            let replace = character.unicodeScalars.contains { scalar in
                // Preserve script joining controls and emoji tag sequences.
                switch scalar.value {
                case 0x200C, 0x200D, 0xE0020...0xE007F: return false
                default: return invalid.contains(scalar)
                }
            }
            let safe: Character = replace ? "-" : character
            guard name.utf8.count + safe.utf8.count <= 200 else { break }
            name.append(safe)
        }
        let prefix = String(format: "%02ld - ", number)
        return prefix + (name.isEmpty ? "Track" : name) + " (\(track.recordingSource.rawValue)).mp3"
    }

    private func prepareAndRecord(
        tracks: [MultiTrackTrackConfiguration],
        rate: Int,
        settings: RecordingSettings,
        root: URL?,
        started: @escaping @MainActor @Sendable (URL) -> Void,
        trackFailed: @escaping @MainActor @Sendable (String) -> Void
    ) throws -> String? {
        guard state.load() == Self.preparing else { return nil }
        let folder = try SAHManagedSessionStore.createRecordingDirectory(rootDirectoryURL: root, destination: settings.directory)
        var created: [URL] = []
        var published = false
        defer {
            // Roll back only our own empty files. Never remove a take once audio can reach it.
            if !published {
                for url in created {
                    url.withUnsafeFileSystemRepresentation { if let path = $0 { unlink(path) } }
                }
                folder.withUnsafeFileSystemRepresentation { if let path = $0 { rmdir(path) } }
            }
        }
        var writers: [MP3Writer] = []
        for (index, track) in tracks.enumerated() {
            guard state.load() == Self.preparing else { return nil }
            let filename = Self.recordingFilename(for: track, number: index + 1)
            let url = folder.appendingPathComponent(filename)
            writers.append(try MP3Writer(track: track, rate: rate, settings: settings.resolved(for: track), url: url))
            created.append(url)
        }
        input.install(writers.map(\.route).filter { $0.source == .preFX })
        output.install(writers.map(\.route).filter { $0.source == .postFX })
        guard state.compareExchange(expected: Self.preparing, desired: Self.capturing) else {
            input.retire()
            output.retire()
            return nil
        }
        published = true
        DispatchQueue.main.async { started(folder) }
        return record(writers, scheduling: settings.scheduling, trackFailed: trackFailed)
    }

    func stop() {
        // Disable both callbacks immediately, even when the writer is blocked.
        if !state.compareExchange(expected: Self.preparing, desired: Self.stopping) {
            _ = state.compareExchange(expected: Self.capturing, desired: Self.stopping)
        }
    }

    @MainActor
    func finishBeforeExit(_ completion: @escaping @MainActor @Sendable () -> Void) {
        stop()
        workerLifetime.notify(queue: .main) { completion() }
    }

    /// Runs until the take is stopped or no track is left. Returns what went wrong, if anything.
    private func record(
        _ writers: [MP3Writer],
        scheduling: RecordingSettings.Scheduling,
        trackFailed: @escaping @MainActor @Sendable (String) -> Void
    ) -> String? {
        var priority = RecordingWorkerPriority()
        var active = writers
        while state.load() == Self.capturing, !active.isEmpty {
            if !priority.catchingUp { Thread.sleep(forTimeInterval: 0.02) }
            if scheduling == .adaptive { priority.update(for: active.flatMap(\.route.rings)) }
            autoreleasepool {
                active.removeAll { writer in
                    guard !writer.encodeAvailable() else { return false }
                    let message = Self.failureMessage([writer])
                    DispatchQueue.main.async { trackFailed(message) }
                    return true
                }
            }
        }
        stop()
        input.retire()
        output.retire()
        for writer in writers { writer.close() }
        let failed = writers.filter { $0.failure != nil }
        return failed.isEmpty ? nil : Self.failureMessage(failed)
    }

    private static func failureMessage(_ writers: [MP3Writer]) -> String {
        writers.map { "The recording of \($0.name) is incomplete. \($0.failure ?? "")" }.joined(separator: "\n")
    }
}
