import AVFoundation
import CoreAudio
import XCTest
@testable import SimpleAUHost

/// Measures the delay on a real Core Audio device that returns its outputs as inputs, such as
/// BlackHole or an interface with cables. Only runs through `make loopback`.
///
/// A second client of the same device plays one click, which the engine picks up, and records what
/// the engine sends back. The Realtime track is the reference for the hardware round trip.
final class HardwareLoopbackTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        private let device: AudioDeviceID
        private var ioProc: AudioDeviceIOProcID?
        private let lock = NSLock()
        private var pendingClick = false
        private var playedAt: Double?
        private var heardAt: [Int: Double] = [:]
        private let listenChannels: [Int]

        init(device: AudioDeviceID, listenChannels: [Int]) throws {
            self.device = device
            self.listenChannels = listenChannels
            let status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, nil) { [weak self] _, input, inputTime, output, outputTime in
                self?.process(
                    UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), inputTime.pointee.mSampleTime,
                    UnsafeMutableAudioBufferListPointer(output), outputTime.pointee.mSampleTime
                )
            }
            try checkStatus(status, "Could not open the probe")
            try checkStatus(AudioDeviceStart(device, ioProc), "Could not start the probe")
        }

        deinit { stop() }

        func stop() {
            guard let ioProc else { return }
            AudioDeviceStop(device, ioProc)
            AudioDeviceDestroyIOProcID(device, ioProc)
            self.ioProc = nil
        }

        /// Plays a click on channel 1 and returns how long each channel took to return it.
        func measure() -> [Int: Int] {
            lock.withLock { (pendingClick, playedAt, heardAt) = (true, nil, [:]) }
            Thread.sleep(forTimeInterval: 0.25)
            return lock.withLock {
                guard let playedAt else { return [:] }
                return heardAt.mapValues { Int(($0 - playedAt).rounded()) }
            }
        }

        /// Interfaces may spread their channels over several streams, each interleaved on its own.
        private static func samples(
            of channel: Int, in buffers: UnsafeMutableAudioBufferListPointer
        ) -> (UnsafeMutablePointer<Float>, stride: Int, frames: Int)? {
            var offset = channel - 1
            for buffer in buffers {
                let stride = Int(buffer.mNumberChannels)
                if offset < stride {
                    guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                    return (data + offset, stride, Int(buffer.mDataByteSize) / 4 / stride)
                }
                offset -= stride
            }
            return nil
        }

        private func process(
            _ input: UnsafeMutableAudioBufferListPointer, _ inputTime: Double,
            _ output: UnsafeMutableAudioBufferListPointer, _ outputTime: Double
        ) {
            lock.withLock {
                for channel in listenChannels where heardAt[channel] == nil {
                    guard let (samples, stride, frames) = Self.samples(of: channel, in: input) else { continue }
                    if let frame = (0..<frames).first(where: { samples[$0 * stride] > 0.02 }) {
                        heardAt[channel] = inputTime + Double(frame)
                    }
                }
                if pendingClick, let (samples, _, _) = Self.samples(of: 1, in: output) {
                    // Quiet, in case the device also feeds speakers.
                    samples[0] = 0.05
                    playedAt = outputTime
                    pendingClick = false
                }
            }
        }
    }

    private var device: AudioDeviceInfo!

    override func setUp() async throws {
        guard let name = ProcessInfo.processInfo.environment["SAH_LOOPBACK_DEVICE"] else { throw XCTSkip("Run `make loopback`.") }
        // macOS asks for every new build of the test app, because its signature changes.
        guard await MicrophoneAccess.request() else {
            throw XCTSkip("SimpleAUHost has no microphone access. Allow it under System Settings > Privacy & Security > Microphone.")
        }
        guard let device = try AudioHostController().availableDevices().first(where: { $0.name.contains(name) }) else {
            throw XCTSkip("No device named \(name).")
        }
        guard min(device.inputChannelCount, device.outputChannelCount) >= 8 else { throw XCTSkip("The device needs 8 channels.") }
        self.device = device
    }

    func testDelayOnRealHardwareMatchesThePlan() throws {
        let hardware = CoreAudioHardwareIO()
        addTeardownBlock { [device] in
            // Leaves the device as it was.
            guard let device else { return }
            var size = UInt32(device.currentBufferSize)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectSetPropertyData(device.id, &address, 0, nil, 4, &size)
        }
        for (hardwareFrames, buffered, broadcast, preroll) in [(32, 128, 512, 1), (64, 256, 1024, 2), (256, 256, 512, 1)] {
            let settings = MultiTrackLatencyBufferSettings(
                bufferedFrames: buffered, broadcastFrames: broadcast, broadcastPrerollMultiplier: preroll
            )
            // Channel 1 in, channels 5 to 8 out. Nothing returns to channel 1, so there is no feedback.
            let classes: [TrackLatencyClass] = [.realtime, .buffered, .buffered, .broadcast]
            let configuration = MultiTrackHostConfiguration(
                inputDevice: device, outputDevice: device, bufferSize: hardwareFrames, latencyBufferSettings: settings,
                tracks: classes.enumerated().map { index, latencyClass in
                    MultiTrackTrackConfiguration(
                        name: "Track \(index + 1)", layout: .mono, inputStartChannel: 1, outputStartChannel: 5 + index,
                        latencyClass: latencyClass, plugins: [TestPluginScript { _, _ in 0.000_05 }.insert]
                    )
                }
            )
            nonisolated(unsafe) let sharedHardware = hardware
            let eventLog = EngineEventLog()
            let controller = MultiTrackAudioHostController(
                makeHardware: { sharedHardware }, eventLog: eventLog, defaults: nil
            )
            try controller.start(configuration: configuration)
            let probe = try Probe(device: device.id, listenChannels: [5, 6, 7, 8])
            Thread.sleep(forTimeInterval: 1)
            print("LOOPBACK dropouts while starting \(controller.audioDropoutCount())")
            let clicks = ProcessInfo.processInfo.environment["SAH_LOOPBACK_CLICKS"].flatMap(Int.init) ?? 5
            for _ in 0..<clicks {
                let delays = probe.measure()
                print("LOOPBACK hw \(hardwareFrames) buffered \(buffered) broadcast \(broadcast)x\(preroll): \(delays.sorted { $0.key < $1.key })")
                let realtime = try XCTUnwrap(delays[5])
                for (index, latencyClass) in classes.enumerated() {
                    let plan = TrackLatencyPlan(latencyClass: latencyClass, settings: settings, hardwareBufferSize: hardwareFrames)
                    XCTAssertEqual(try XCTUnwrap(delays[5 + index]) - realtime, plan.delayFrames, "\(latencyClass)")
                }
            }
            probe.stop()
            XCTAssertNil(controller.fault)
            print("LOOPBACK dropouts in total \(controller.audioDropoutCount())")
            controller.stop()
            for event in eventLog.events { print("LOOPBACK log \(event.date.formatted(.iso8601.time(includingFractionalSeconds: true))) \(event.message)") }
        }
    }
}
