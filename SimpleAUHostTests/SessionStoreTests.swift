import XCTest
@testable import SimpleAUHost

final class SessionStoreTests: XCTestCase {
    private var temporaryRoots: [URL] = []

    override func tearDownWithError() throws {
        let roots = temporaryRoots
        temporaryRoots = []
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testManagedSessionsOnlyListsSessionFiles() throws {
        let fileManager = FileManager.default
        let root = makeTemporaryManagedStorageRoot()
        let sessions = try SAHManagedSessionStore.sessionsDirectoryURL(
            rootDirectoryURL: root,
            fileManager: fileManager
        )
        let suffix = UUID().uuidString
        let validSession = sessions.appendingPathComponent("UnitTest-\(suffix).sahsession")
        let ignoredFile = sessions.appendingPathComponent("UnitTest-\(suffix).txt")
        let ignoredDirectory = sessions.appendingPathComponent("UnitTest-\(suffix)-Folder.sahsession", isDirectory: true)
        try Data("{}".utf8).write(to: validSession)
        try Data("{}".utf8).write(to: ignoredFile)
        try fileManager.createDirectory(at: ignoredDirectory, withIntermediateDirectories: true)

        let managedSessions = try SAHManagedSessionStore.managedSessions(
            rootDirectoryURL: root,
            fileManager: fileManager
        )
        let managedNames = Set(managedSessions.map(\.url.lastPathComponent))

        XCTAssertTrue(managedNames.contains(validSession.lastPathComponent))
        XCTAssertFalse(managedNames.contains(ignoredFile.lastPathComponent))
        XCTAssertFalse(managedNames.contains(ignoredDirectory.lastPathComponent))
    }

    func testTuneSongNotesDecodeAsEmptyForOlderFiles() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "title": "Song",
          "key": {
            "scaleMode": "major",
            "noteLetter": "c",
            "accidental": "natural"
          }
        }
        """

        let song = try JSONDecoder().decode(TuneSongEntry.self, from: Data(json.utf8))

        XCTAssertEqual(song.notes, "")
        XCTAssertEqual(song.key.title, "C Major")
    }

    func testLatencyBufferSettingsDecodeBroadcastPrerollAsOneForOlderFiles() throws {
        let json = """
        {
          "bufferedFrames": 128,
          "broadcastFrames": 512
        }
        """

        let settings = try JSONDecoder().decode(MultiTrackLatencyBufferSettings.self, from: Data(json.utf8))

        XCTAssertEqual(settings.bufferedFrames, 128)
        XCTAssertEqual(settings.broadcastFrames, 512)
        XCTAssertEqual(settings.broadcastPrerollMultiplier, 1)
    }

    func testSessionFileRejectsFutureFormatVersion() throws {
        var session = MultiTrackSessionFile(
            name: "Future",
            inputDeviceUID: nil,
            outputDeviceUID: nil,
            bufferSize: 128,
            latencyBufferSettings: .init(bufferedFrames: 256, broadcastFrames: 512),
            tracks: [],
            tuneState: nil
        )
        session.formatVersion = MultiTrackSessionFile.currentFormatVersion + 1

        XCTAssertThrowsError(try session.validateFormatVersion()) { error in
            XCTAssertTrue(error.localizedDescription.contains("newer version of SimpleAUHost"))
        }
    }

    func testPresetFilesRejectFutureFormatVersion() throws {
        var chainPreset = MultiTrackChainPresetFile(
            name: "Future Chain",
            layout: .mono,
            plugins: []
        )
        chainPreset.formatVersion = MultiTrackChainPresetFile.currentFormatVersion + 1

        XCTAssertThrowsError(try chainPreset.validateFormatVersion()) { error in
            XCTAssertTrue(error.localizedDescription.contains("newer version of SimpleAUHost"))
        }

        var parameterPreset = MultiTrackParameterPresetFile(
            name: "Future Params",
            plugins: []
        )
        parameterPreset.formatVersion = MultiTrackParameterPresetFile.currentFormatVersion + 1

        XCTAssertThrowsError(try parameterPreset.validateFormatVersion()) { error in
            XCTAssertTrue(error.localizedDescription.contains("newer version of SimpleAUHost"))
        }
    }

    func testCurrentFormatVersionsAreDefaulted() throws {
        let session = MultiTrackSessionFile(
            name: "Current",
            inputDeviceUID: nil,
            outputDeviceUID: nil,
            bufferSize: 128,
            latencyBufferSettings: .init(bufferedFrames: 256, broadcastFrames: 512),
            tracks: [],
            tuneState: nil
        )
        let chainPreset = MultiTrackChainPresetFile(
            name: "Current Chain",
            layout: .mono,
            plugins: []
        )
        let parameterPreset = MultiTrackParameterPresetFile(
            name: "Current Params",
            plugins: []
        )

        XCTAssertEqual(session.formatVersion, MultiTrackSessionFile.currentFormatVersion)
        XCTAssertEqual(MultiTrackSessionFile.currentFormatVersion, 4)
        XCTAssertEqual(chainPreset.formatVersion, MultiTrackChainPresetFile.currentFormatVersion)
        XCTAssertEqual(parameterPreset.formatVersion, MultiTrackParameterPresetFile.currentFormatVersion)
    }

    func testReplacingPluginClearsStateOwnedByPreviousPlugin() {
        let savedState = Data([0x01, 0x02, 0x03])
        var insert = MultiTrackTrackConfiguration.PluginInsert(
            pluginID: "old-plugin",
            pluginStateData: savedState
        )

        insert.selectPlugin("new-plugin")

        XCTAssertEqual(insert.pluginID, "new-plugin")
        XCTAssertNil(insert.pluginStateData)
    }

    func testReselectingSamePluginPreservesItsState() {
        let savedState = Data([0x01, 0x02, 0x03])
        var insert = MultiTrackTrackConfiguration.PluginInsert(
            pluginID: "same-plugin",
            pluginStateData: savedState
        )

        insert.selectPlugin("same-plugin")

        XCTAssertEqual(insert.pluginStateData, savedState)
    }

    func testAtomicCounterOperations() {
        let counter = AtomicCounter()
        XCTAssertEqual(counter.load(), 0)

        counter.increment()
        counter.add(41)
        XCTAssertEqual(counter.load(), 42)

        counter.storeMax(10)
        XCTAssertEqual(counter.load(), 42)
        counter.storeMax(100)
        XCTAssertEqual(counter.load(), 100)

        counter.reset()
        XCTAssertEqual(counter.load(), 0)
    }

    func testTrackConfigurationDecodesTrimAndMuteDefaultsForOlderSessions() throws {
        let json = """
        {
          "id": "00000000-0000-0000-0000-000000000010",
          "name": "Lead Vocal",
          "layout": "mono",
          "inputStartChannel": 1,
          "outputStartChannel": 1,
          "latencyClass": "realtime",
          "plugins": [],
          "isEnabled": true
        }
        """

        let track = try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: Data(json.utf8))

        XCTAssertEqual(track.inputTrimDB, 0.0)
        XCTAssertFalse(track.isMuted)
    }

    func testTrackConfigurationRoundTripsAndClampsTrimAndMute() throws {
        let original = MultiTrackTrackConfiguration(
            name: "Stereo Keys",
            layout: .stereo,
            inputTrimDB: 6.5,
            isMuted: true
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: data)

        XCTAssertEqual(decoded.inputTrimDB, 6.5)
        XCTAssertTrue(decoded.isMuted)

        let outOfRangeJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000011",
          "name": "Hot Mic",
          "layout": "mono",
          "inputStartChannel": 1,
          "outputStartChannel": 1,
          "latencyClass": "realtime",
          "inputTrimDB": 24.0,
          "isMuted": false,
          "plugins": [],
          "isEnabled": true
        }
        """
        let clamped = try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: Data(outOfRangeJSON.utf8))
        XCTAssertEqual(clamped.inputTrimDB, 12.0)
    }

    func testAtomicFloatOperations() {
        let slot = AtomicFloat(0.25)
        XCTAssertEqual(slot.load(), 0.25, accuracy: 1e-6)

        slot.storeMax(0.1)
        XCTAssertEqual(slot.load(), 0.25, accuracy: 1e-6)

        slot.storeMax(0.85)
        XCTAssertEqual(slot.load(), 0.85, accuracy: 1e-6)

        slot.storeMax(Float.nan)
        XCTAssertEqual(slot.load(), 0.85, accuracy: 1e-6)

        let previous = slot.exchange(0.0)
        XCTAssertEqual(previous, 0.85, accuracy: 1e-6)
        XCTAssertEqual(slot.load(), 0.0, accuracy: 1e-6)
    }

    func testRealtimeGainSmootherRampsSmoothlyWithoutSteps() {
        var smoother = RealtimeGainSmoother(initialGain: 1.0, sampleRate: 1000, rampDurationSeconds: 0.004)
        XCTAssertEqual(smoother.rampFrames, 4)
        XCTAssertTrue(smoother.prepare(targetGain: 1.0))

        XCTAssertFalse(smoother.prepare(targetGain: 0.0))
        let samples = (0..<4).map { _ in smoother.nextSampleGain() }
        XCTAssertEqual(samples[0], 0.75, accuracy: 1e-5)
        XCTAssertEqual(samples[1], 0.50, accuracy: 1e-5)
        XCTAssertEqual(samples[2], 0.25, accuracy: 1e-5)
        XCTAssertEqual(samples[3], 0.0, accuracy: 1e-5)
        XCTAssertTrue(smoother.prepare(targetGain: 0.0))
    }

    @MainActor
    func testTrackMeterStoreBallisticsPeakHoldAndClipLatch() {
        let store = TrackMeterStore()
        let trackID = UUID()

        store.ingest([
            RawTrackMeterSample(
                trackID: trackID,
                channelCount: 2,
                inputPeakLeft: 0.5,
                inputPeakRight: 1.05,
                outputPeakLeft: 0.25,
                outputPeakRight: 0.5,
                inputClipped: true,
                outputClipped: false
            )
        ], deltaTime: 0.04)

        let initial = store.meterState(for: trackID, channelCount: 2)
        XCTAssertEqual(initial.inputLeft.levelLinear, 0.5, accuracy: 1e-5)
        XCTAssertEqual(initial.inputRight?.levelLinear ?? 0, 1.05, accuracy: 1e-5)
        XCTAssertTrue(initial.isClipped)
        XCTAssertTrue(initial.hasSignal)

        // A slightly lower peak must never decay below the measured peak.
        store.ingest([
            RawTrackMeterSample(
                trackID: trackID,
                channelCount: 2,
                inputPeakLeft: 0.49,
                inputPeakRight: 0.49,
                outputPeakLeft: 0.24,
                outputPeakRight: 0.49,
                inputClipped: false,
                outputClipped: false
            )
        ], deltaTime: 0.04)
        XCTAssertEqual(store.meterState(for: trackID, channelCount: 2).inputLeft.levelLinear, 0.49, accuracy: 1e-5)

        // Feed silence: level should decay while peak hold stays pinned and clip stays latched.
        store.ingest([
            RawTrackMeterSample(
                trackID: trackID,
                channelCount: 2,
                inputPeakLeft: 0,
                inputPeakRight: 0,
                outputPeakLeft: 0,
                outputPeakRight: 0,
                inputClipped: false,
                outputClipped: false
            )
        ], deltaTime: 0.04)

        let decayed = store.meterState(for: trackID, channelCount: 2)
        XCTAssertLessThan(decayed.inputLeft.levelLinear, 0.5)
        XCTAssertEqual(decayed.inputLeft.peakHoldLinear, 0.5, accuracy: 1e-5)
        XCTAssertTrue(decayed.isClipped)

        store.clearClip(for: trackID)
        XCTAssertFalse(store.meterState(for: trackID, channelCount: 2).isClipped)

        // A stale peak >= 1.0 arriving with authoritative clip flags false must not re-latch clip.
        store.ingest([
            RawTrackMeterSample(
                trackID: trackID,
                channelCount: 2,
                inputPeakLeft: 1.1,
                inputPeakRight: 0.2,
                outputPeakLeft: 1.0,
                outputPeakRight: 0.0,
                inputClipped: false,
                outputClipped: false
            )
        ], deltaTime: 0.04)
        XCTAssertFalse(store.meterState(for: trackID, channelCount: 2).isClipped)
    }

    func testFloatRingBufferRoundTripAndWraparound() {
        let ring = FloatRingBuffer()
        XCTAssertTrue(ring.initialize(minimumCapacity: 60))
        XCTAssertEqual(ring.capacity, 64)
        XCTAssertEqual(ring.availableRead(), 0)
        XCTAssertEqual(ring.availableWrite(), 64)

        var input: [Float] = (0..<48).map(Float.init)
        var output = [Float](repeating: -1, count: 48)

        XCTAssertEqual(input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 48) }, 48)
        XCTAssertEqual(ring.availableRead(), 48)
        XCTAssertEqual(output.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 48) }, 48)
        XCTAssertEqual(output, input)

        // Second pass wraps around the end of storage.
        input = (100..<148).map(Float.init)
        XCTAssertEqual(input.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 48) }, 48)

        // An overflowing write is truncated to the remaining space.
        let extra: [Float] = (0..<32).map(Float.init)
        XCTAssertEqual(extra.withUnsafeBufferPointer { ring.write(from: $0.baseAddress!, count: 32) }, 16)

        XCTAssertEqual(output.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: 48) }, 48)
        XCTAssertEqual(output, input)
    }

    func testFloatRingBufferSingleProducerSingleConsumerIntegrity() {
        let ring = FloatRingBuffer()
        XCTAssertTrue(ring.initialize(minimumCapacity: 1024))

        let totalSamples = 1 << 18
        let chunk = 240
        let producerDone = expectation(description: "producer finished")
        let consumerDone = expectation(description: "consumer finished")

        DispatchQueue.global(qos: .userInitiated).async {
            var next = 0
            var buffer = [Float](repeating: 0, count: chunk)
            while next < totalSamples {
                let count = min(chunk, totalSamples - next)
                for index in 0..<count {
                    buffer[index] = Float(next + index)
                }
                let written = buffer.withUnsafeBufferPointer {
                    ring.write(from: $0.baseAddress!, count: UInt32(count))
                }
                next += Int(written)
                if written == 0 {
                    sched_yield()
                }
            }
            producerDone.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var next = 0
            var corrupted = false
            var buffer = [Float](repeating: 0, count: chunk)
            while next < totalSamples {
                let requested = min(chunk, totalSamples - next)
                let read = buffer.withUnsafeMutableBufferPointer {
                    ring.read(into: $0.baseAddress!, count: UInt32(requested))
                }
                if read == 0 {
                    sched_yield()
                    continue
                }
                for index in 0..<Int(read) where buffer[index] != Float(next + index) {
                    corrupted = true
                }
                next += Int(read)
            }
            XCTAssertFalse(corrupted, "Ring buffer lost, duplicated, or reordered samples")
            consumerDone.fulfill()
        }

        wait(for: [producerDone, consumerDone], timeout: 30)
    }

    private func makeTemporaryManagedStorageRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "SimpleAUHostTests-\(UUID().uuidString)",
            isDirectory: true
        )
        temporaryRoots.append(root)
        return root
    }
}
