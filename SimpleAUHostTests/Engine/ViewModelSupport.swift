import Foundation
import XCTest
@testable import SimpleAUHost

private final class MemoryTokenStorage: ChurchToolsTokenStorage {
    private let token = Locked("")
    func loadToken() throws -> String { token.withLock { $0 } }
    func saveToken(_ newToken: String) throws { token.withLock { $0 = newToken } }
}

extension MultiTrackViewModel {
    /// A view model that touches neither the user's settings nor the keychain.
    static func forTesting(
        controller: MultiTrackAudioHostController? = nil,
        devices: (@Sendable () throws -> [AudioDeviceInfo])? = nil,
        recoveryStore: SessionRecoveryStore? = nil
    ) -> MultiTrackViewModel {
        MultiTrackViewModel(
            userDefaults: UserDefaults(suiteName: "SimpleAUHostTests.\(UUID().uuidString)") ?? .standard,
            churchToolsTokenStorage: MemoryTokenStorage(),
            companionTokenStorage: MemoryTokenStorage(),
            controller: controller ?? MultiTrackAudioHostController(eventLog: EngineEventLog(), defaults: nil),
            availableDevices: devices ?? { try AudioHostController().availableDevices() },
            requestMicrophoneAccess: { true },
            recoveryStore: recoveryStore,
            crashRelauncher: nil
        )
    }
}

/// The app's view model on simulated interfaces that can be unplugged.
@MainActor
final class SimulatedStudio {
    let hardware = SimulatedHardware(channelCount: 8, sampleRate: 48_000)
    let eventLog = EngineEventLog()
    let devices: Locked<[AudioDeviceInfo]>
    let viewModel: MultiTrackViewModel

    init(recoveryStore: SessionRecoveryStore? = nil, tuning: EngineTuning = EngineSimulation.simulatedTuning) {
        let devices = Locked([SimulatedStudio.interface(id: 50), SimulatedStudio.interface(id: 51, uid: "built-in", name: "Built-in")])
        self.devices = devices
        let hardware = hardware
        viewModel = .forTesting(
            controller: MultiTrackAudioHostController(
                makeHardware: { hardware }, tuning: tuning, eventLog: eventLog, defaults: nil
            ),
            devices: { devices.withLock { $0 } },
            recoveryStore: recoveryStore
        )
        viewModel.recoveryDelays = [.milliseconds(20), .milliseconds(50)]
    }

    static func interface(
        id: AudioDeviceID, uid: String = "stage-box", name: String = "Stage Box", channels: Int = 8, buffers: ClosedRange<Int> = 16...4096
    ) -> AudioDeviceInfo {
        AudioDeviceInfo(
            id: id, uid: uid, name: name, inputChannelCount: channels, outputChannelCount: channels,
            nominalSampleRate: 48_000, currentBufferSize: 64, bufferSizeRange: buffers
        )
    }

    func connect(_ connected: [AudioDeviceInfo]) {
        devices.withLock { $0 = connected }
        viewModel.deviceListDidChange()
    }

    /// Opens a one-track show on the stage box and starts it.
    func start(with plugin: TestPluginScript? = nil) async throws {
        // Registers the plugin before the view model looks for installed ones.
        let insert = plugin?.insert
        await viewModel.loadAsync()
        viewModel.selectedAudioDeviceID = 50
        viewModel.selectedBufferSize = 64
        if let insert {
            viewModel.tracks[0].latencyClass = .buffered
            viewModel.tracks[0].plugins = [insert]
        }
        viewModel.startEngine()
        try await wait("the engine runs") { self.viewModel.isRunning && !self.viewModel.isBusy }
    }

    func stop() async throws {
        viewModel.stopEngine()
        try await wait("the engine stopped") { !self.viewModel.isRunning && !self.viewModel.isBusy }
    }

    func wait(_ description: String, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let state = "\(viewModel.statusMessage) \(viewModel.recordingError ?? "") \(eventLog.events.map(\.message))"
        XCTFail("Timed out waiting until \(description). \(state)", file: file, line: line)
        throw AudioHostError("Timed out")
    }
}
