import AVFoundation
import XCTest
@testable import SimpleAUHost

final class MP3RecordingTests: XCTestCase {
    private let foh = MultiTrackTrackConfiguration(
        name: "Main/FOH", layout: .stereo, inputStartChannel: 3, recordingSource: .preFX, isRecordArmed: true
    )
    private let broadcast = MultiTrackTrackConfiguration(
        name: "Broadcast", layout: .stereo, outputStartChannel: 3, recordingSource: .postFX, isRecordArmed: true
    )

    func testWorkerBoostsForAnyRingAndReturnsToBackgroundAfterCatchUp() {
        let finished = expectation(description: "Recording worker changed QoS")
        let worker = Thread {
            defer { finished.fulfill() }
            let rings = [FloatRingBuffer(), FloatRingBuffer()]
            for ring in rings { XCTAssertTrue(ring.initialize(minimumCapacity: 16)) }
            var priority = RecordingWorkerPriority()
            var samples = [Float](repeating: 0, count: 16)

            _ = rings[1].write(from: samples, count: 8)
            priority.update(for: rings)
            XCTAssertEqual(qos_class_self(), QOS_CLASS_BACKGROUND)

            _ = rings[1].write(from: samples, count: 1)
            priority.update(for: rings)
            XCTAssertEqual(qos_class_self(), QOS_CLASS_UTILITY)

            _ = rings[0].write(from: samples, count: 5)
            _ = rings[1].read(into: &samples, count: 9)
            priority.update(for: rings)
            XCTAssertEqual(qos_class_self(), QOS_CLASS_UTILITY)

            _ = rings[0].read(into: &samples, count: 1)
            priority.update(for: rings)
            XCTAssertEqual(qos_class_self(), QOS_CLASS_BACKGROUND)
        }
        worker.qualityOfService = .background
        worker.start()
        wait(for: [finished], timeout: 5)
    }

    func testRecordingFilenamePreservesWholeCharactersWithinByteLimit() {
        var track = foh
        let family = "👨‍👩‍👧‍👦"
        track.name = String(repeating: family, count: 48)
        let filename = MP3Recorder.recordingFilename(for: track, number: 1)
        XCTAssertLessThanOrEqual(filename.utf8.count, 255)
        XCTAssertEqual(filename, "01 - " + String(repeating: family, count: 8) + " (Pre-FX).mp3")
        track.name = "FOH: Main / L|R?"
        XCTAssertEqual(MP3Recorder.recordingFilename(for: track, number: 12), "12 - FOH- Main - L-R- (Pre-FX).mp3")
    }

    func testRecordingFilenamePreservesScriptJoiningAndFlagTags() {
        var track = foh
        let flag = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"
        track.name = "می\u{200C}رود \(flag)\nFOH"
        let filename = MP3Recorder.recordingFilename(for: track, number: 2)
        XCTAssertEqual(filename, "02 - می\u{200C}رود \(flag)-FOH (Pre-FX).mp3")
    }

    func testAutomaticSampleRatePreservesNativeMP3Rates() {
        var settings = RecordingSettings()
        for rate in [32000, 44100, 48000] {
            XCTAssertEqual(settings.outputRate(inputRate: rate), rate)
        }
        settings.sampleRate = 48000
        XCTAssertEqual(settings.outputRate(inputRate: 32000), 48000)
    }

    @MainActor
    func testFailedSecondWriterRemovesUnstartedFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        var invalid = broadcast
        invalid.recordingBitrate = 999
        let error = try await withCheckedThrowingContinuation { continuation in
            do {
                try recorder.start(tracks: [foh, invalid], sampleRate: 48000, root: root) { _ in
                    XCTFail("Published a partially prepared take")
                    recorder.stop()
                } completed: { error in
                    continuation.resume(returning: error)
                }
            } catch { continuation.resume(throwing: error) }
        }
        XCTAssertNotNil(error)
        let folders = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Recordings"), includingPropertiesForKeys: nil)
        XCTAssertTrue(folders.isEmpty)
    }

    func testSessionRoundTripAndLegacyDefaults() throws {
        var customized = foh
        customized.recordingBitrate = 192
        let data = try JSONEncoder().encode(customized)
        XCTAssertEqual(try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: data), customized)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "recordingBitrate")
        legacy.removeValue(forKey: "isRecordArmed")
        legacy.removeValue(forKey: "recordingSource")
        let track = try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(track.recordingBitrate)
        XCTAssertFalse(track.isRecordArmed)
        XCTAssertEqual(track.recordingSource, .postFX)
    }

    @MainActor
    func testStereoTapsEncodeDifferentSignalsAndFinishOnStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        var disabled = foh
        disabled.isEnabled = false
        var main = foh
        main.recordingBitrate = 192
        let tracks = [main, broadcast, disabled, MultiTrackTrackConfiguration(name: "Unarmed", layout: .mono)]
        let result = await withCheckedContinuation { continuation in
            do {
                try recorder.start(tracks: tracks, sampleRate: 48000, root: root) { _ in
                    Self.sendTones([100, 200, 400, 800], to: recorder.input)
                    Self.sendTones([300, 500, 1200, 1600], to: recorder.output, injectNonFinite: true)
                    recorder.stop()
                    // These callbacks can run before the asynchronous drain finishes.
                    Self.sendTones([100, 200, 400, 800], to: recorder.input)
                    Self.sendTones([300, 500, 1200, 1600], to: recorder.output)
                } completed: { error in
                    continuation.resume(returning: error)
                }
            } catch {
                continuation.resume(returning: error.localizedDescription)
            }
        }
        XCTAssertNil(result)
        let folders = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Recordings"), includingPropertiesForKeys: nil)
        let folder = try XCTUnwrap(folders.first)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
        XCTAssertEqual(files.map(\.lastPathComponent), ["01 - Main-FOH (Pre-FX).mp3", "02 - Broadcast (Post-FX).mp3"])
        for (file, expected) in zip(files, [[400, 800], [1200, 1600]]) {
            let size = try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            XCTAssertEqual(size, file == files.first ? 24000 : 40000, accuracy: 2400)
            let audio = try AVAudioFile(forReading: file)
            XCTAssertEqual(audio.processingFormat.channelCount, 2)
            XCTAssertEqual(audio.processingFormat.sampleRate, 48000)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 54000))
            try audio.read(into: pcm)
            XCTAssertEqual(Double(pcm.frameLength), 48000, accuracy: 2400)
            guard pcm.frameLength > 36000, let channels = pcm.floatChannelData else { return XCTFail("Missing PCM") }
            for channel in 0..<2 {
                let samples = channels[channel]
                let cycles = (12000..<36000).filter { samples[$0] <= 0 && samples[$0 + 1] > 0 }.count
                XCTAssertEqual(cycles * 2, expected[channel], accuracy: 2)
            }
        }
    }

    @MainActor
    func testMissingInputFailsTakeAndAllowsNewPostOnlyTake() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        for track in [foh, broadcast] {
            let error = try await withCheckedThrowingContinuation { continuation in
                do {
                    try recorder.start(tracks: [track], sampleRate: 48000, root: root) { _ in
                        Self.sendTones([100, 200], to: recorder.input)
                        Self.sendTones([100, 200, 300, 400], to: recorder.output)
                        recorder.stop()
                    } completed: { error in
                        continuation.resume(returning: error)
                    }
                } catch { continuation.resume(throwing: error) }
            }
            XCTAssertEqual(error != nil, track.recordingSource == .preFX)
        }
    }

    /// One track whose channel is missing must not end the others.
    @MainActor
    func testFailedTrackLeavesTheOthersRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        var missing = broadcast
        missing.name = "Missing"
        missing.outputStartChannel = 9
        let warned = expectation(description: "Warned during the take")
        let error = try await withCheckedThrowingContinuation { continuation in
            do {
                try recorder.start(tracks: [missing, broadcast], sampleRate: 48000, root: root, started: { _ in
                    Self.sendTones([100, 200, 300, 400], to: recorder.output)
                }, trackFailed: { message in
                    XCTAssertTrue(message.contains("Missing"))
                    warned.fulfill()
                    Self.sendTones([100, 200, 300, 400], to: recorder.output)
                    recorder.stop()
                }, completed: { continuation.resume(returning: $0) })
            } catch { continuation.resume(throwing: error) }
        }
        await fulfillment(of: [warned], timeout: 1)
        XCTAssertTrue(try XCTUnwrap(error).contains("Missing"))
        XCTAssertFalse(try XCTUnwrap(error).contains("Broadcast"))
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Recordings"), includingPropertiesForKeys: nil
        ).first)
        let audio = try AVAudioFile(forReading: folder.appendingPathComponent("02 - Broadcast (Post-FX).mp3"))
        XCTAssertEqual(Double(audio.length), 96000, accuracy: 2400)
    }

    /// The buffer holds 20 seconds. All of it must reach the file when the disk falls behind.
    @MainActor
    func testTakeKeepsWhatWasCapturedBeforeTheDiskFellBehind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        let error = try await withCheckedThrowingContinuation { continuation in
            do {
                // Audio for four files arrives much faster than one thread can encode it.
                try recorder.start(tracks: Array(repeating: broadcast, count: 4), sampleRate: 48000, root: root, started: { _ in
                    for _ in 0..<70 { Self.sendTones([100, 200, 300, 400], to: recorder.output) }
                }, trackFailed: { _ in recorder.stop() }, completed: { continuation.resume(returning: $0) })
            } catch { continuation.resume(throwing: error) }
        }
        XCTAssertTrue(try XCTUnwrap(error).contains("too slow"))
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Recordings"), includingPropertiesForKeys: nil
        ).first)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 4)
        for file in files {
            XCTAssertGreaterThan(Double(try AVAudioFile(forReading: file).length) / 48000, 20, file.lastPathComponent)
        }
    }

    @MainActor
    func testCompanionRecordingCommandsAndFeedback() throws {
        let model = MultiTrackViewModel()
        func command(_ action: String) -> CompanionControlHTTPResponse {
            model.companionControlHTTPResponse(for: CompanionControlHTTPRequest(
                method: "POST", path: "/api/v1/actions/recording/" + action,
                headers: ["content-type": "application/json"], body: Data("{}".utf8)
            ))
        }
        XCTAssertEqual(command("start").statusCode, 400)
        model.recordingPhase = .active(.now - .seconds(67))
        let snapshot = model.companionControlStateSnapshot()
        XCTAssertTrue(snapshot.recording.active)
        XCTAssertEqual(snapshot.recording.duration, "00:01:07")
        XCTAssertEqual(command("stop").statusCode, 200)
        XCTAssertFalse(model.companionControlStateSnapshot().recording.active)
        model.recordingPhase = .idle
        model.recordingError = "Disk full"
        XCTAssertEqual(model.companionControlStateSnapshot().recording.error, "Disk full")
    }

    private static func sendTones(_ frequencies: [Int], to tap: RecordingTap, rate: Int = 48000, injectNonFinite: Bool = false) {
        let buffers = AudioBufferList.allocate(maximumBuffers: frequencies.count)
        defer { free(buffers.unsafeMutablePointer) }
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: rate * frequencies.count)
        defer { storage.deallocate() }
        for (index, frequency) in frequencies.enumerated() {
            let samples = storage.advanced(by: index * rate)
            buffers[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rate * 4), mData: samples)
            for frame in 0..<rate {
                samples[frame] = Float(0.3 * sin(2 * Double.pi * Double(frequency * frame) / Double(rate)))
            }
        }
        // Simulate an AU producing invalid samples on both stereo channels, including the final partial block.
        if injectNonFinite {
            storage[2 * rate + 1] = .nan
            storage[3 * rate + 2] = .infinity
            storage[3 * rate + 9] = 1e9
            storage[4 * rate - 1] = -.infinity
        }
        tap.capture(buffers, frames: UInt32(rate))
        if injectNonFinite {
            XCTAssertTrue(storage[2 * rate + 1].isNaN)
            XCTAssertEqual(storage[3 * rate + 2], .infinity)
            XCTAssertEqual(storage[4 * rate - 1], -.infinity)
        }
    }

    @MainActor
    func testUpsamplingFullBlocksAtMaximumBitrate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = MP3Recorder()
        let failure = try await withCheckedThrowingContinuation { continuation in
            do {
                try recorder.start(tracks: [foh], sampleRate: 8000, root: root) { _ in
                    Self.sendTones([100, 200, 400, 800], to: recorder.input, rate: 8000)
                    recorder.stop()
                } completed: { error in
                    continuation.resume(returning: error)
                }
            } catch { continuation.resume(throwing: error) }
        }
        XCTAssertNil(failure)
        let takes = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Recordings"), includingPropertiesForKeys: nil)
        let folder = try XCTUnwrap(takes.first)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        let audio = try AVAudioFile(forReading: file)
        XCTAssertEqual(audio.processingFormat.sampleRate, 48000)
        XCTAssertEqual(Double(audio.length), 48000, accuracy: 2400)
    }

    @MainActor
    func testRecordingRejectsUnarmedAndReportsStorageFailure() async throws {
        let recorder = MP3Recorder()
        XCTAssertThrowsError(try recorder.start(
            tracks: [], sampleRate: 48000, started: { _ in }, completed: { _ in }
        ))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let error = try await withCheckedThrowingContinuation { continuation in
            do {
                try recorder.start(tracks: [foh], sampleRate: 48000, root: file) { _ in
                    XCTFail("Started despite a file blocking directory creation")
                    recorder.stop()
                } completed: { error in
                    continuation.resume(returning: error)
                }
            } catch { continuation.resume(throwing: error) }
        }
        XCTAssertNotNil(error)
    }
}

extension MP3RecordingTests {
    @MainActor
    func testRecordingPreferencesAndTrackResolution() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MultiTrackViewModel(userDefaults: defaults)
        XCTAssertEqual(model.recordingSettings, RecordingSettings())
        model.recordingSettings.mode = .vbr
        model.recordingSettings.stereo = .stereo
        model.recordingSettings.vbrQuality = 4
        model.recordingSettings.algorithmQuality = 5
        model.recordingSettings.scheduling = .utility
        model.recordingSettings.directory = FileManager.default.temporaryDirectory
        let saved = RecordingSettings.load(from: defaults)
        XCTAssertEqual(model.recordingSettings, saved)
        XCTAssertEqual(saved.resolved(for: broadcast).mode, .vbr)
        var track = foh
        track.recordingBitrate = 192
        XCTAssertEqual(saved.resolved(for: track).mode, .cbr)
        XCTAssertEqual(saved.resolved(for: track).bitrate, 192)
        track.layout = .mono
        XCTAssertEqual(saved.resolved(for: track).stereo, .mono)
        var average = saved
        average.mode = .abr
        XCTAssertEqual(average.resolved(for: track).mode, .abr)
        XCTAssertEqual(average.resolved(for: track).bitrate, 192)
    }

    @MainActor
    func testVariableAndAverageBitrateTakesHaveSeekTablesAndUseChosenDirectory() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        let recorder = MP3Recorder()
        for mode in [RecordingSettings.Mode.vbr, .abr] {
            var settings = RecordingSettings()
            settings.directory = destination
            settings.mode = mode
            settings.bitrate = 160
            settings.sampleRate = 44100
            settings.gainDB = -6
            settings.stereo = .mono
            settings.lowPass = 14000
            settings.highPass = -1
            settings.scheduling = mode == .abr ? .utility : .background
            let closed = XCTestExpectation(description: "MP3 files finalized before exit")
            let error = try await withCheckedThrowingContinuation { continuation in
                do {
                    try recorder.start(tracks: [broadcast], sampleRate: 48000, settings: settings) { _ in
                        Self.sendTones([100, 200, 1200, 1200], to: recorder.output)
                        recorder.finishBeforeExit { closed.fulfill() }
                    } completed: { error in
                        continuation.resume(returning: error)
                    }
                } catch { continuation.resume(throwing: error) }
            }
            XCTAssertNil(error)
            let result = await XCTWaiter.fulfillment(of: [closed], timeout: 5)
            XCTAssertEqual(result, .completed)
        }
        let folders = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 2)
        for folder in folders {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let file = try XCTUnwrap(files.first)
            let header = try Data(contentsOf: file).prefix(256)
            XCTAssertNotNil(header.range(of: Data("Xing".utf8)))
            let audio = try AVAudioFile(forReading: file)
            XCTAssertEqual(audio.processingFormat.channelCount, 1)
            XCTAssertEqual(audio.processingFormat.sampleRate, 44100)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 50000))
            try audio.read(into: pcm)
            XCTAssertEqual(Double(pcm.frameLength), 44100, accuracy: 2400)
            let samples = try XCTUnwrap(pcm.floatChannelData?[0])
            guard pcm.frameLength > 30000 else { return XCTFail("Truncated MP3") }
            let peak = (10000..<30000).map { abs(samples[$0]) }.max() ?? 0
            XCTAssertEqual(peak, 0.15, accuracy: 0.03)
        }
    }
}
