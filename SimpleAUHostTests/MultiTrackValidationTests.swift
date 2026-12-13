import Observation
import XCTest
@testable import SimpleAUHost

final class MultiTrackValidationTests: XCTestCase {
    func testSanitizedTrackClampsInputAndOutputStartsToAvailableDeviceChannels() {
        let track = MultiTrackTrackConfiguration(
            name: "Stereo",
            layout: .stereo,
            inputStartChannel: 99,
            outputStartChannel: 0
        )

        let sanitized = MultiTrackValidation.sanitizedTrack(
            track,
            inputDevice: makeDevice(inputChannels: 4, outputChannels: 0),
            outputDevice: makeDevice(inputChannels: 0, outputChannels: 6)
        )

        XCTAssertEqual(sanitized.inputStartChannel, 3)
        XCTAssertEqual(sanitized.outputStartChannel, 1)
    }

    func testSanitizedTrackFallsBackToChannelOneWhenDevicesAreMissing() {
        let track = MultiTrackTrackConfiguration(
            name: "Track",
            layout: .mono,
            inputStartChannel: 8,
            outputStartChannel: 9
        )

        let sanitized = MultiTrackValidation.sanitizedTrack(
            track,
            inputDevice: nil,
            outputDevice: nil
        )

        XCTAssertEqual(sanitized.inputStartChannel, 1)
        XCTAssertEqual(sanitized.outputStartChannel, 1)
    }

    func testValidateExclusiveOutputRoutingRejectsOverlappingEnabledTracks() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "Lead", layout: .stereo, outputStartChannel: 1),
            MultiTrackTrackConfiguration(name: "BGV", layout: .mono, outputStartChannel: 2)
        ]

        let error = MultiTrackValidation.validateExclusiveOutputRouting(for: tracks)

        XCTAssertEqual(error, "BGV conflicts with Lead on output channel 2. Outputs are exclusive.")
    }

    func testOutputChannelsAreAvailableIgnoresDisabledTracks() {
        let activeTrack = MultiTrackTrackConfiguration(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "Active",
            layout: .stereo,
            outputStartChannel: 3
        )
        let disabledTrack = MultiTrackTrackConfiguration(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            name: "Disabled",
            layout: .stereo,
            outputStartChannel: 1,
            isEnabled: false
        )
        let proposedTrack = MultiTrackTrackConfiguration(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            name: "Proposed",
            layout: .stereo
        )

        XCTAssertTrue(
            MultiTrackValidation.outputChannelsAreAvailable(
                for: proposedTrack,
                proposedStartChannel: 1,
                tracks: [activeTrack, disabledTrack, proposedTrack]
            )
        )
        XCTAssertFalse(
            MultiTrackValidation.outputChannelsAreAvailable(
                for: proposedTrack,
                proposedStartChannel: 4,
                tracks: [activeTrack, disabledTrack, proposedTrack]
            )
        )
    }

    func testValidateLatencyBufferTextRequiresNumericHardwareMultipleWithinBounds() {
        XCTAssertNil(
            MultiTrackValidation.validateLatencyBufferText(
                "128",
                for: .buffered,
                hardwareBufferSize: 64
            )
        )
        XCTAssertEqual(
            MultiTrackValidation.validateLatencyBufferText(
                "abc",
                for: .buffered,
                hardwareBufferSize: 64
            ),
            "Buffered buffer must be numeric."
        )
        XCTAssertEqual(
            MultiTrackValidation.validateLatencyBufferText(
                "32",
                for: .buffered,
                hardwareBufferSize: 64
            ),
            "Buffered buffer must be at least the hardware buffer."
        )
        XCTAssertEqual(
            MultiTrackValidation.validateLatencyBufferText(
                "96",
                for: .buffered,
                hardwareBufferSize: 64
            ),
            "Buffered buffer must be a multiple of hardware buffer."
        )
        XCTAssertEqual(
            MultiTrackValidation.validateLatencyBufferText(
                "20000",
                for: .buffered,
                hardwareBufferSize: 64
            ),
            "Buffered buffer must not exceed 16384 frames."
        )
    }

    func testNormalizedInternalBufferSizeClampsAndRoundsToHardwareMultiple() {
        XCTAssertEqual(
            MultiTrackValidation.normalizedInternalBufferSize(1, hardwareBufferSize: 64),
            64
        )
        XCTAssertEqual(
            MultiTrackValidation.normalizedInternalBufferSize(65, hardwareBufferSize: 64),
            128
        )
        XCTAssertEqual(
            MultiTrackValidation.normalizedInternalBufferSize(20_000, hardwareBufferSize: 64),
            16_384
        )
    }

    func testValidateTrackRejectsUnavailablePluginIDs() {
        let track = MultiTrackTrackConfiguration(
            name: "Lead",
            layout: .mono,
            plugins: [.init(pluginID: "missing")]
        )

        let error = MultiTrackValidation.validateTrack(
            track,
            inputDevice: makeDevice(inputChannels: 2, outputChannels: 0),
            outputDevice: makeDevice(inputChannels: 0, outputChannels: 2),
            availablePluginIDs: []
        )

        XCTAssertEqual(
            error,
            "Lead: plugin not installed."
        )
    }

    func testFirstFreeOutputStartChannelSkipsChannelsUsedByOtherTracks() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "A", layout: .mono, outputStartChannel: 1),
            MultiTrackTrackConfiguration(name: "B", layout: .stereo, outputStartChannel: 2)
        ]
        let device = makeDevice(inputChannels: 0, outputChannels: 8)

        let mono = MultiTrackTrackConfiguration(name: "New", layout: .mono)
        let stereo = MultiTrackTrackConfiguration(name: "New", layout: .stereo)

        XCTAssertEqual(MultiTrackValidation.firstFreeOutputStartChannel(for: mono, tracks: tracks, outputDevice: device), 4)
        XCTAssertEqual(MultiTrackValidation.firstFreeOutputStartChannel(for: stereo, tracks: tracks, outputDevice: device), 4)
    }

    func testFirstFreeOutputStartChannelFallsBackToChannelsHeldOnlyByDisabledTracks() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "On", layout: .mono, outputStartChannel: 1),
            MultiTrackTrackConfiguration(name: "Off", layout: .mono, outputStartChannel: 2, isEnabled: false)
        ]
        let device = makeDevice(inputChannels: 0, outputChannels: 2)
        let track = MultiTrackTrackConfiguration(name: "New", layout: .mono)

        XCTAssertEqual(MultiTrackValidation.firstFreeOutputStartChannel(for: track, tracks: tracks, outputDevice: device), 2)
    }

    func testFirstFreeOutputStartChannelReturnsNilWhenEveryPlacementConflicts() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "A", layout: .mono, outputStartChannel: 1),
            MultiTrackTrackConfiguration(name: "B", layout: .mono, outputStartChannel: 3)
        ]
        let device = makeDevice(inputChannels: 0, outputChannels: 3)

        XCTAssertNil(
            MultiTrackValidation.firstFreeOutputStartChannel(
                for: MultiTrackTrackConfiguration(name: "Stereo", layout: .stereo),
                tracks: tracks,
                outputDevice: device
            )
        )
        XCTAssertEqual(
            MultiTrackValidation.firstFreeOutputStartChannel(
                for: MultiTrackTrackConfiguration(name: "Mono", layout: .mono),
                tracks: tracks,
                outputDevice: device
            ),
            2
        )
    }

    func testFirstFreeOutputStartChannelIgnoresUnassignedTracks() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "Empty", layout: .mono, outputStartChannel: 1, isOutputAssigned: false)
        ]
        let device = makeDevice(inputChannels: 0, outputChannels: 1)

        XCTAssertEqual(
            MultiTrackValidation.firstFreeOutputStartChannel(
                for: MultiTrackTrackConfiguration(name: "New", layout: .mono),
                tracks: tracks,
                outputDevice: device
            ),
            1
        )
    }

    func testValidateTrackRejectsEnabledTrackWithoutOutput() {
        let device = makeDevice(inputChannels: 2, outputChannels: 2)
        let enabled = MultiTrackTrackConfiguration(name: "Empty", layout: .mono, isOutputAssigned: false)
        var disabled = enabled
        disabled.isEnabled = false

        XCTAssertEqual(
            MultiTrackValidation.validateTrack(enabled, inputDevice: device, outputDevice: device, availablePluginIDs: []),
            "Empty has no output channel."
        )
        XCTAssertNil(
            MultiTrackValidation.validateTrack(disabled, inputDevice: device, outputDevice: device, availablePluginIDs: [])
        )
    }

    func testExclusiveOutputRoutingIgnoresUnassignedTracks() {
        let tracks = [
            MultiTrackTrackConfiguration(name: "Lead", layout: .mono, outputStartChannel: 1),
            MultiTrackTrackConfiguration(name: "Empty", layout: .mono, outputStartChannel: 1, isOutputAssigned: false)
        ]

        XCTAssertNil(MultiTrackValidation.validateExclusiveOutputRouting(for: tracks))
    }

    func testTrackDecodingDefaultsOutputToAssignedForLegacySessions() throws {
        let legacyJSON = """
        {"id":"00000000-0000-0000-0000-000000000001","name":"Old","layout":"mono",
         "inputStartChannel":1,"outputStartChannel":2,"latencyClass":"realtime",
         "plugins":[],"isEnabled":true}
        """
        let decoded = try JSONDecoder().decode(MultiTrackTrackConfiguration.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.isOutputAssigned)

        let unassigned = MultiTrackTrackConfiguration(name: "Empty", layout: .mono, isOutputAssigned: false)
        let roundTripped = try JSONDecoder().decode(
            MultiTrackTrackConfiguration.self,
            from: JSONEncoder().encode(unassigned)
        )
        XCTAssertFalse(roundTripped.isOutputAssigned)
    }

    func testPerformanceCoreCountSumsAllNonEfficiencyClusters() {
        // M4: 4 Performance + 6 Efficiency
        let appleM4 = [
            PerfLevelDescriptor(name: "Performance", physicalCPU: 4, logicalCPU: 4),
            PerfLevelDescriptor(name: "Efficiency", physicalCPU: 6, logicalCPU: 6)
        ]
        XCTAssertEqual(performanceCoreCount(from: appleM4, fallback: 10), 4)

        // M5 Pro: 5 Super + 10 Performance (no Efficiency)
        let appleM5Pro = [
            PerfLevelDescriptor(name: "Super", physicalCPU: 5, logicalCPU: 5),
            PerfLevelDescriptor(name: "Performance", physicalCPU: 10, logicalCPU: 10)
        ]
        XCTAssertEqual(performanceCoreCount(from: appleM5Pro, fallback: 5), 15)

        // M6: 2 Super + 4 Performance + 6 Efficiency
        let appleM6 = [
            PerfLevelDescriptor(name: "Super", physicalCPU: 2, logicalCPU: 2),
            PerfLevelDescriptor(name: "Performance", physicalCPU: 4, logicalCPU: 4),
            PerfLevelDescriptor(name: "efficiency", physicalCPU: 6, logicalCPU: 6)
        ]
        XCTAssertEqual(performanceCoreCount(from: appleM6, fallback: 2), 6)

        // Fallback when only Efficiency, nil/empty names, or empty levels are reported
        let efficiencyOnly = [
            PerfLevelDescriptor(name: "Efficiency", physicalCPU: 6, logicalCPU: 6)
        ]
        XCTAssertEqual(performanceCoreCount(from: efficiencyOnly, fallback: 6), 6)

        let unnamedLevel = [
            PerfLevelDescriptor(name: "Performance", physicalCPU: 4, logicalCPU: 4),
            PerfLevelDescriptor(name: nil, physicalCPU: 6, logicalCPU: 6)
        ]
        XCTAssertEqual(performanceCoreCount(from: unnamedLevel, fallback: 4), 4)

        let emptyNameLevel = [
            PerfLevelDescriptor(name: "", physicalCPU: 4, logicalCPU: 4)
        ]
        XCTAssertEqual(performanceCoreCount(from: emptyNameLevel, fallback: 4), 4)

        // Falls back to logicalCPU when physicalCPU is 0 or nil
        let logicalOnly = [
            PerfLevelDescriptor(name: "Performance", physicalCPU: 0, logicalCPU: 8),
            PerfLevelDescriptor(name: "Efficiency", physicalCPU: 4, logicalCPU: 4)
        ]
        XCTAssertEqual(performanceCoreCount(from: logicalOnly, fallback: 2), 8)

        let empty: [PerfLevelDescriptor] = []
        XCTAssertEqual(performanceCoreCount(from: empty, fallback: 8), 8)
    }

    func testPromoteCurrentThreadToRealtimeSucceedsAcrossSupportedBufferSizesAndSampleRates() {
        let bufferSizes = [64, 128, 256, 1024, 4096, 8192, 16_384]
        let sampleRates = [44_100.0, 48_000.0, 96_000.0, 192_000.0]
        let expectation = expectation(description: "RT thread policy promotion")
        let resultsLock = NSLock()
        final class ResultsBox: @unchecked Sendable {
            var failures: [String] = []
            var rejectedZero = false
            var rejectedNegative = false
            var rejectedSubQuantum = false
        }
        let resultsBox = ResultsBox()

        let thread = Thread {
            var localFailures: [String] = []
            for sampleRate in sampleRates {
                for frames in bufferSizes {
                    let period = Double(frames) / sampleRate
                    if !promoteCurrentThreadToRealtime(periodSeconds: period) {
                        localFailures.append("\(frames)@\(Int(sampleRate))")
                    }
                }
            }
            let zeroRejected = !promoteCurrentThreadToRealtime(periodSeconds: 0)
            let negativeRejected = !promoteCurrentThreadToRealtime(periodSeconds: -0.01)
            let subQuantumRejected = !promoteCurrentThreadToRealtime(periodSeconds: 0.000_001)
            resultsLock.lock()
            resultsBox.failures = localFailures
            resultsBox.rejectedZero = zeroRejected
            resultsBox.rejectedNegative = negativeRejected
            resultsBox.rejectedSubQuantum = subQuantumRejected
            resultsLock.unlock()
            expectation.fulfill()
        }
        thread.start()

        wait(for: [expectation], timeout: 5.0)
        resultsLock.lock()
        let failures = resultsBox.failures
        let rejectedZero = resultsBox.rejectedZero
        let rejectedNegative = resultsBox.rejectedNegative
        let rejectedSubQuantum = resultsBox.rejectedSubQuantum
        resultsLock.unlock()
        XCTAssertTrue(failures.isEmpty, "RT promotion failed for: \(failures)")
        XCTAssertTrue(rejectedZero)
        XCTAssertTrue(rejectedNegative)
        XCTAssertTrue(rejectedSubQuantum)
    }

    func testResolveShardTrackWeightsUsesConsistentScale() {
        // All measured -> uses measured nanoseconds
        let allMeasured = resolveShardTrackWeights(
            measuredNanos: [900_000, 450_000, 400],
            heuristicWeights: [8, 8, 4]
        )
        XCTAssertEqual(allMeasured, [900_000, 450_000, 400])

        // Fast/passthrough track measured at 0 ns still counts as measured (clamped to 1)
        let withFastPassthrough = resolveShardTrackWeights(
            measuredNanos: [900_000, 0, 40_000],
            heuristicWeights: [8, 12, 4]
        )
        XCTAssertEqual(withFastPassthrough, [900_000, 1, 40_000])

        // All unmeasured -> uses static heuristics
        let allUnmeasured = resolveShardTrackWeights(
            measuredNanos: [nil, nil, nil],
            heuristicWeights: [8, 12, 4]
        )
        XCTAssertEqual(allUnmeasured, [8, 12, 4])

        // Mixed measured + unmeasured -> keeps measured nanoseconds and scales
        // unmeasured tracks onto the same nanosecond scale
        // Measured total: 900_000 + 40_000 = 940_000 across heuristic 8 + 4 = 12
        // -> 78_333 ns per heuristic unit -> heuristic 12 scales to 939_996 ns
        let mixed = resolveShardTrackWeights(
            measuredNanos: [900_000, nil, 40_000],
            heuristicWeights: [8, 12, 4]
        )
        XCTAssertEqual(mixed, [900_000, 939_996, 40_000])
    }

    func testRenderTelemetryExcludesWarmupFailedRendersAndPreservesSubMicrosecondTracks() {
        let telemetry = RenderTelemetry()

        // Zero passes never traps even if minimumPasses is 0
        XCTAssertNil(telemetry.steadyStateAverageDurationNanos(minimumPasses: 0))

        // Record 10 warm-up passes with large durations
        for _ in 0..<RenderTelemetry.defaultWarmupPasses {
            telemetry.record(durationNanoseconds: 5_000_000)
        }
        XCTAssertNil(telemetry.steadyStateAverageDurationNanos())

        // Failed AU renders are excluded from steady-state averages
        for _ in 0..<RenderTelemetry.defaultMinimumSteadyStatePasses {
            telemetry.record(durationNanoseconds: 10, includeInSteadyState: false)
        }
        XCTAssertNil(telemetry.steadyStateAverageDurationNanos())

        // Record 10 steady-state sub-microsecond passes (400 ns)
        for _ in 0..<RenderTelemetry.defaultMinimumSteadyStatePasses {
            telemetry.record(durationNanoseconds: 400)
        }
        XCTAssertEqual(telemetry.steadyStateAverageDurationNanos(), 400)
        XCTAssertEqual(telemetry.peakDurationMicros(), 5_000)

        // Full reset restarts warm-up; 0 ns steady-state passes return 1 ns rather than nil
        telemetry.reset()
        XCTAssertNil(telemetry.steadyStateAverageDurationNanos())
        for _ in 0..<RenderTelemetry.defaultWarmupPasses {
            telemetry.record(durationNanoseconds: 9_000_000)
        }
        for _ in 0..<RenderTelemetry.defaultMinimumSteadyStatePasses {
            telemetry.record(durationNanoseconds: 0)
        }
        XCTAssertEqual(telemetry.steadyStateAverageDurationNanos(), 1)
    }

    func testCanonicalPropertyListDigestIsOrderIndependentAndTypeSensitive() {
        let fixedDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let blob = Data([0x01, 0x02, 0xFF])
        let baseEntries: [(String, Any)] = [
            ("manufacturer", NSNumber(value: 1_634_758_764)),
            ("subtype", NSNumber(value: 1_684_368_481)),
            ("type", NSNumber(value: 1_635_083_896)),
            ("version", NSNumber(value: 0)),
            ("name", "Default"),
            ("bypass", NSNumber(value: false)),
            ("gain", NSNumber(value: -0.0)),
            ("data", blob),
            ("timestamp", fixedDate),
            ("nested", ["zeta": 1, "alpha": [NSNumber(value: true), "x", NSNumber(value: 2.5)]] as [String: Any])
        ]

        var digests = Set<Data>()
        for iteration in 0..<50 {
            let rotated = Array(baseEntries[(iteration % baseEntries.count)...])
                + Array(baseEntries[..<(iteration % baseEntries.count)])
            let dict = NSMutableDictionary(capacity: rotated.count)
            for (key, value) in rotated {
                dict[key] = value
            }
            if let digest = canonicalPropertyListDigest(for: dict) {
                digests.insert(digest)
            } else {
                XCTFail("Expected non-nil canonical digest")
            }
        }
        XCTAssertEqual(digests.count, 1, "CFEqual dictionaries with different key orders must produce identical digests")

        // +0.0 and -0.0 normalize identically
        let positiveZero = canonicalPropertyListDigest(for: ["gain": NSNumber(value: 0.0)])
        let negativeZero = canonicalPropertyListDigest(for: ["gain": NSNumber(value: -0.0)])
        XCTAssertEqual(positiveZero, negativeZero)

        // Boolean vs integer and float vs integer must differ
        let boolTrue = canonicalPropertyListDigest(for: ["flag": NSNumber(value: true)])
        let intOne = canonicalPropertyListDigest(for: ["flag": NSNumber(value: 1)])
        let floatOne = canonicalPropertyListDigest(for: ["flag": NSNumber(value: 1.0)])
        XCTAssertNotEqual(boolTrue, intOne)
        XCTAssertNotEqual(intOne, floatOne)

        // Signed negative -1 vs unsigned UInt64.max must differ
        let signedMinusOne = canonicalPropertyListDigest(for: ["n": NSNumber(value: Int64(-1))])
        let unsignedMax = canonicalPropertyListDigest(for: ["n": NSNumber(value: UInt64.max)])
        XCTAssertNotNil(signedMinusOne)
        XCTAssertNotNil(unsignedMax)
        XCTAssertNotEqual(signedMinusOne, unsignedMax)

        // Nested dictionary key order is also canonicalized
        let nestedA = NSMutableDictionary()
        nestedA["b"] = 2
        nestedA["a"] = 1
        let nestedB = NSMutableDictionary()
        nestedB["a"] = 1
        nestedB["b"] = 2
        XCTAssertEqual(
            canonicalPropertyListDigest(for: ["outer": nestedA]),
            canonicalPropertyListDigest(for: ["outer": nestedB])
        )

        // Shared non-cyclic sub-container succeeds
        let shared: NSArray = [1, 2, 3]
        XCTAssertNotNil(canonicalPropertyListDigest(for: ["first": shared, "second": shared]))

        // Cyclic containers return nil without crashing
        let cyclicArray = NSMutableArray()
        cyclicArray.add(cyclicArray)
        XCTAssertNil(canonicalPropertyListDigest(for: cyclicArray))

        let cyclicDict = NSMutableDictionary()
        cyclicDict["self"] = cyclicDict
        XCTAssertNil(canonicalPropertyListDigest(for: cyclicDict))

        // Different value must differ
        let valueA = canonicalPropertyListDigest(for: ["mode": 1])
        let valueB = canonicalPropertyListDigest(for: ["mode": 2])
        XCTAssertNotEqual(valueA, valueB)

        // Non-plist object returns nil
        XCTAssertNil(canonicalPropertyListDigest(for: ["bad": NSObject()]))
    }

    private func makeDevice(
        inputChannels: Int,
        outputChannels: Int
    ) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: 1,
            uid: UUID().uuidString,
            name: "Unit Test Device",
            inputChannelCount: inputChannels,
            outputChannelCount: outputChannels,
            nominalSampleRate: 48_000,
            currentBufferSize: 64,
            bufferSizeRange: 32...512
        )
    }
}

final class MomentaryLoudnessTests: XCTestCase {
    func testOneKilohertzToneAndSilence() throws {
        for rate in [44_100, 48_000, 96_000] {
            let mono = MomentaryLoudness(sampleRate: Double(rate))
            let stereo = MomentaryLoudness(sampleRate: Double(rate))
            let tone = (0..<(rate / 10)).map { index in
                Float(0.1 * sin(2 * Double.pi * 1000 * Double(index) / Double(rate)))
            }
            for block in 0..<5 {
                tone.withUnsafeBufferPointer { samples in
                    guard let start = samples.baseAddress else { return }
                    mono.process(start, nil, count: 127)
                    mono.process(start + 127, nil, count: samples.count - 127)
                    stereo.process(start, start, count: samples.count)
                }
                if block < 3 { XCTAssertNil(mono.value) }
            }
            let level = try XCTUnwrap(mono.value)
            XCTAssertEqual(level, -23.0, accuracy: 0.1)
            XCTAssertEqual(try XCTUnwrap(stereo.value) - level, 3.01, accuracy: 0.01)
            let silence = [Float](repeating: 0, count: rate / 2)
            mono.process(silence, nil, count: silence.count)
            XCTAssertNil(mono.value)
        }
    }
}

final class TrackMeterTimingTests: XCTestCase {
    func testPeakHoldDecaysOnlyAfterExpiry() {
        var meter = TrackChannelMeterState()
        meter.update(withLinearPeak: 1, deltaTime: 0)
        meter.update(withLinearPeak: 0, deltaTime: 1.15)
        XCTAssertEqual(meter.peakHoldDB, 0, accuracy: 0.001)
        meter.update(withLinearPeak: 0, deltaTime: 0.1)
        XCTAssertEqual(meter.peakHoldDB, -1, accuracy: 0.001)
        meter.update(withLinearPeak: 0, deltaTime: 0.1)
        XCTAssertEqual(meter.peakHoldDB, -3, accuracy: 0.001)
    }

    func testHighFrequencyWeightingAndNonFiniteRecovery() throws {
        let meter = MomentaryLoudness(sampleRate: 48_000)
        let invalid: [Float] = [.nan, .infinity, -.infinity]
        meter.process(invalid, nil, count: invalid.count)
        let tone = (0..<24_000).map { Float(0.1 * sin(2 * Double.pi * 10_000 * Double($0) / 48_000)) }
        meter.process(tone, nil, count: tone.count)
        XCTAssertEqual(try XCTUnwrap(meter.value), -19.7, accuracy: 0.1)
    }
}

final class PerformUpdateTests: XCTestCase {
    func testTrimDragUsesAbsoluteDistanceAndClampsAtBothEnds() {
        let trim = MultiTrackTrackConfiguration.draggedTrimDB
        XCTAssertEqual(trim(1.5, -2), 2)
        XCTAssertEqual(trim(1.5, 6), 0)
        XCTAssertEqual(trim(1.5, 0), 1.5)
        XCTAssertEqual(trim(1.5, 100), -12)
        XCTAssertEqual(trim(1.5, -100), 12)
    }

    @MainActor
    func testPeakUpdatesAreIsolatedFromOtherTracksAndLoudness() {
        let store = TrackMeterStore()
        let first = UUID()
        let second = UUID()
        func sample(_ id: UUID, _ peak: Float, _ level: Double) -> RawTrackMeterSample {
            RawTrackMeterSample(trackID: id, channelCount: 1, inputPeakLeft: peak, inputPeakRight: nil,
                                outputPeakLeft: peak, outputPeakRight: nil, inputClipped: false,
                                outputClipped: false, momentaryLUFS: level)
        }
        let unchanged = sample(second, 0.1, -30)
        store.ingest([sample(first, 0.1, -23), unchanged])
        let firstChanged = AtomicCounter()
        let secondChanged = AtomicCounter()
        let loudnessChanged = AtomicCounter()
        withObservationTracking {
            _ = store.meterState(for: first, channelCount: 1)
        } onChange: { firstChanged.store(1) }
        withObservationTracking {
            _ = store.meterState(for: second, channelCount: 1)
        } onChange: { secondChanged.store(1) }
        withObservationTracking {
            _ = store.displayedLUFS(for: first)
        } onChange: { loudnessChanged.store(1) }

        store.ingest([sample(first, 0.8, -23.01), unchanged])
        XCTAssertEqual(firstChanged.load(), 1)
        XCTAssertEqual(secondChanged.load(), 0)
        XCTAssertEqual(loudnessChanged.load(), 0)
        store.ingest([sample(first, 0.8, -22.7), unchanged])
        XCTAssertEqual(loudnessChanged.load(), 1)
        XCTAssertEqual(store.displayedLUFS(for: first), -22.7)
        store.reset()
        XCTAssertEqual(secondChanged.load(), 1)
        XCTAssertNil(store.displayedLUFS(for: first))
    }
}
