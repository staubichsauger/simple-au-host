import Combine
import CoreAudio
import SwiftUI

enum StartupSavedSessionSelection: String, CaseIterable, Identifiable {
    case lastSaved
    case specific

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lastSaved:
            "Last Saved"
        case .specific:
            "Specific"
        }
    }
}

@MainActor
final class MultiTrackViewModel: ObservableObject {
    struct SessionDeviceResolutionAlert: Identifiable {
        let id = UUID()
        let message: String
    }

    struct StartFailureAlert: Identifiable {
        let id = UUID()
        let messages: [String]

        var message: String {
            messages.joined(separator: "\n")
        }
    }

    @Published private(set) var inputDevices: [AudioDeviceInfo] = []
    @Published private(set) var outputDevices: [AudioDeviceInfo] = []
    @Published private(set) var plugins: [AudioUnitPluginInfo] = [] {
        didSet {
            pluginsByID = Dictionary(uniqueKeysWithValues: plugins.map { ($0.id, $0) })
            availablePluginIDs = Set(pluginsByID.keys)
        }
    }
    private(set) var pluginsByID: [String: AudioUnitPluginInfo] = [:]
    private(set) var availablePluginIDs: Set<String> = []
    @Published var selectedInputDeviceID: AudioDeviceID? {
        didSet {
            if let device = selectedInputDevice { preferredDevice = PreferredAudioDevice(uid: device.uid, name: device.name) }
        }
    }
    /// The interface the show belongs to, remembered while it is disconnected.
    var preferredDevice: PreferredAudioDevice?
    @Published var selectedOutputDeviceID: AudioDeviceID?
    @Published var selectedBufferSize: Int = DefaultBufferSizes.hardwareFrames
    @Published var customBufferSizeText = String(DefaultBufferSizes.hardwareFrames)
    @Published var bufferedInternalBufferText = String(DefaultBufferSizes.bufferedFrames)
    @Published var broadcastInternalBufferText = String(DefaultBufferSizes.broadcastFrames)
    @Published var broadcastPrerollMultiplier = DefaultBufferSizes.broadcastPrerollMultiplier
    @Published var tracks: [MultiTrackTrackConfiguration] = []
    @Published var isRunning = false {
        didSet { if isRunning != oldValue { scheduleRecoverySnapshot() } }
    }
    /// Set while the app tries to bring the audio back on its own.
    @Published var recovery: EngineRecovery? {
        didSet { if (recovery == nil) != (oldValue == nil) { scheduleRecoverySnapshot() } }
    }
    var recoveryTask: Task<Void, Never>?
    /// The operator's take was interrupted and continues once the audio is back.
    @Published var resumesRecording = false
    /// Set while the engine starts.
    @Published var engineStart: EngineStart?
    /// The engine uses the show as it was when it began to start, so nobody may edit it from then on.
    var isSetupLocked: Bool { isRunning || engineStart != nil }
    /// Waits for the files of an interrupted take, to continue it in a new one.
    var recordingResumeTask: Task<Void, Never>?
    var recoveryAttempt = 0
    var recoveryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30)]
    var engineStartedAt: ContinuousClock.Instant?
    var deviceListRevision = 0
    private var deviceListObserver: AudioDeviceListObserver?
    var deviceRefreshTask: Task<Void, Never>?
    private let recordingDefaults: UserDefaults
    @Published var recordingSettings: RecordingSettings {
        didSet { recordingSettings.save(to: recordingDefaults) }
    }
    @Published var recordingPhase: RecordingPhase = .idle {
        didSet { if recordingPhase != oldValue { scheduleRecoverySnapshot() } }
    }
    @Published var recordingError: String?
    @Published var lastRecordingFolder: URL?
    @Published var autoRecordSettings: AutoRecordSettings {
        didSet {
            if autoRecordSettings.isEnabled, !oldValue.isEnabled {
                autoRecordSettings.confirmedServerURL = hasUnsavedChurchToolsToken ? nil : trimmedChurchToolsURL
            }
            autoRecordSettings.save(to: recordingDefaults)
            updateAutoRecordMonitoring()
        }
    }
    @Published var autoRecordStatus: AutoRecordStatus?
    var autoRecordScheduler = AutoRecordScheduler()
    var autoRecordFetch = AutoRecordFetchState()
    var autoRecordMonitorTask: Task<Void, Never>?
    @Published var isBusy = false
    @Published var statusMessage = "Ready."
    @Published private(set) var embeddedPluginEditorSession: MultiTrackAudioHostController.HostedPluginEditorSession?
    @Published private(set) var embeddedPluginEditorTrackID: UUID?
    @Published private(set) var embeddedPluginEditorPluginID: UUID?
    @Published private(set) var audioDropoutCount: UInt64 = 0
    @Published private(set) var droppedFrameCount: UInt64 = 0
    @Published private(set) var engineTelemetry = EngineTelemetryStrings()
    @Published var currentSessionName = "Untitled Show"
    @Published var sessionWarnings: [String] = []
    @Published var managedSessions: [ManagedSessionFile] = []
    @Published var hasUnsavedChanges = false
    @Published var sessionDeviceResolutionAlert: SessionDeviceResolutionAlert?
    @Published var startFailureAlert: StartFailureAlert?
    @Published var launchesIntoPerformViewOnStartup = false
    @Published var loadsSavedSessionOnStartup = false
    @Published var startsEngineOnLaunch = false
    @Published var startupSavedSessionSelection: StartupSavedSessionSelection = .lastSaved
    @Published var startupSpecificSessionURL: URL? {
        didSet {
            refreshStartupSessionExistence()
        }
    }
    @Published var opensStartupSpecificSessionAsTemplate = false
    @Published var lastSavedSessionURL: URL? {
        didSet {
            refreshStartupSessionExistence()
        }
    }
    @Published private(set) var lastSavedSessionExists = false
    @Published private(set) var startupSpecificSessionExists = false
    @Published var companionControlEndpointURLString = CompanionControlDefaults.baseURLString
    @Published var companionControlStatus = "Starting…"
    @Published var allowsCompanionNetworkAccess = false
    @Published var companionNetworkToken = ""
    @Published var companionNetworkError: String?
    /// Connected interfaces plus selected ones that are currently disconnected.
    @Published var companionNetworkInterfaces: [CompanionNetworkInterface] = []
    /// Selected BSD names with their display names, so disconnected ones stay recognizable.
    @Published var selectedCompanionInterfaces: [String: String] = [:]
    @Published var companionListeningAddresses: Set<String> = []
    @Published var churchToolsBaseURLString = ""
    @Published var churchToolsAPIToken = ""
    @Published var churchToolsCalendarFilterText = ""
    @Published var churchToolsExcludeTermsText = ChurchToolsSettings.defaultExcludeTermsText
    @Published var churchToolsConnectionStatus: String?
    @Published var churchToolsConnectionSucceeded = false
    @Published var churchToolsTokenError: String?
    @Published var churchToolsLastSyncedAt: Date?
    @Published var isTestingChurchToolsConnection = false
    @Published var isRefreshingChurchToolsSetlist = false
    @Published var tuneState = MultiTrackTuneState()
    @Published var trackPluginLatencyFrames: [UUID: Int] = [:]

    private let catalog = AudioHostController()
    let availableDevices: @Sendable () throws -> [AudioDeviceInfo]
    let requestMicrophoneAccess: @Sendable () async -> Bool
    /// Nil where nothing may be written, as in tests.
    let recoveryStore: SessionRecoveryStore?
    let crashRelauncher: CrashRelauncher?
    var recoverySnapshotTask: Task<Void, Never>?
    /// How the app ended last time, until the show is open.
    var lastExit: SessionRecoverySnapshot?
    var launch = CrashRelauncher.Launch.normal
    var hasCheckedLastExit = false
    /// Unsaved changes from before an unexpected exit, offered to the operator.
    @Published var recoveredSession: SessionRecoverySnapshot?
    @Published var relaunchesAfterCrash = true
    @Published var usesParallelRealtime = true
    let controller: MultiTrackAudioHostController
    let meterStore = TrackMeterStore()
    let companionControlServer: CompanionControlServer
    let companionUserDefaults: UserDefaults
    let companionTokenStorage: ChurchToolsTokenStorage
    let companionInterfaceSource: () -> [CompanionNetworkInterface]
    var companionInterfaceNames: [String: String] = [:]
    var companionNetworkMonitorTask: Task<Void, Never>?
    let startupPreferencesStore: StartupPreferencesStore
    let churchToolsPreferencesStore: ChurchToolsPreferencesStore
    let churchToolsURLSession: URLSession
    var churchToolsSavedToken = ""
    var churchToolsRefreshGeneration: UInt64 = 0
    var churchToolsRefreshTask: Task<Void, Never>?
    var churchToolsConnectionTestTask: Task<Void, Never>?
    var latencyBufferSettings = MultiTrackLatencyBufferSettings(hardwareBufferSize: DefaultBufferSizes.hardwareFrames)
    var audioDropoutMonitorTask: Task<Void, Never>?
    var trackMeterPollTimer: Timer?
    var currentSessionURL: URL?
    private(set) var telemetryPublishingEnabled = false
    let telemetryPublishingEnabledFlag = AtomicCounter()
    private var startupSessionExistenceTask: Task<Void, Never>?
    var copiedTrackProcessing: CopiedTrackProcessing?
    private var persistenceCancellables = Set<AnyCancellable>()
    var isApplyingSessionState = false
    var sessionEditRevision: UInt64 = 0
    var sessionLoadGeneration: UInt64 = 0
    var sessionLoadAttemptToken: UInt64 = 0
    private var isLoadingCatalog = false
    private var needsCatalogReload = false
    var isStoppingEngine = false
    var hasAppliedStartupSessionPreference = false
    var hasAppliedStartupEnginePreference = false
    var isCurrentSessionStartupTemplate = false

    init(
        userDefaults: UserDefaults = .standard,
        churchToolsTokenStorage: ChurchToolsTokenStorage = ChurchToolsKeychainStore(),
        churchToolsURLSession: URLSession = .shared,
        companionControlServer: CompanionControlServer = CompanionControlServer(),
        companionTokenStorage: ChurchToolsTokenStorage = ChurchToolsKeychainStore(
            service: "dev.staubichsauger.SimpleAUHost.companion",
            account: "networkAccessToken"
        ),
        companionInterfaceSource: @escaping () -> [CompanionNetworkInterface] = CompanionNetworkInterface.current,
        controller: MultiTrackAudioHostController = MultiTrackAudioHostController(),
        availableDevices: @escaping @Sendable () throws -> [AudioDeviceInfo] = { try AudioHostController().availableDevices() },
        requestMicrophoneAccess: @escaping @Sendable () async -> Bool = MicrophoneAccess.request,
        recoveryStore: SessionRecoveryStore? = .shared,
        crashRelauncher: CrashRelauncher? = .shared
    ) {
        self.controller = controller
        self.availableDevices = availableDevices
        self.requestMicrophoneAccess = requestMicrophoneAccess
        self.recoveryStore = recoveryStore
        self.crashRelauncher = crashRelauncher
        self.companionInterfaceSource = companionInterfaceSource
        self.companionControlServer = companionControlServer
        self.companionUserDefaults = userDefaults
        self.companionTokenStorage = companionTokenStorage
        recordingDefaults = userDefaults
        recordingSettings = RecordingSettings.load(from: userDefaults)
        autoRecordSettings = AutoRecordSettings.load(from: userDefaults)
        self.startupPreferencesStore = StartupPreferencesStore(userDefaults: userDefaults)
        self.churchToolsPreferencesStore = ChurchToolsPreferencesStore(
            userDefaults: userDefaults,
            tokenStorage: churchToolsTokenStorage
        )
        self.churchToolsURLSession = churchToolsURLSession
        loadPersistedStartupPreferences()
        loadPersistedChurchToolsSettings()
        setupSessionChangeObservers()
        setupPluginRegistrationObserver()
        controller.editorDidClose = { [weak self] trackID in self?.captureLivePluginStates(of: trackID) }
        loadRecoveryPreferences()
        loadEnginePreferences()
        deviceListObserver = AudioDeviceListObserver { [weak self] in
            Task { @MainActor [weak self] in self?.deviceListDidChange() }
        }
        loadPersistedCompanionNetworkAccess()
        startCompanionControlServer()
        updateCompanionNetworkMonitoring()
        updateAutoRecordMonitoring()
    }

    deinit {
        audioDropoutMonitorTask?.cancel()
        recoveryTask?.cancel()
        recordingResumeTask?.cancel()
        deviceRefreshTask?.cancel()
        recoverySnapshotTask?.cancel()
        startupSessionExistenceTask?.cancel()
        churchToolsRefreshTask?.cancel()
        churchToolsConnectionTestTask?.cancel()
        companionNetworkMonitorTask?.cancel()
        autoRecordMonitorTask?.cancel()
        autoRecordFetch.task?.cancel()
        companionControlServer.stop()
        let controller = controller
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                trackMeterPollTimer?.invalidate()
                trackMeterPollTimer = nil
                embeddedPluginEditorSession?.invalidate()
                embeddedPluginEditorSession = nil
                controller.closePluginEditorWindows()
            }
            controller.stop()
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    trackMeterPollTimer?.invalidate()
                    trackMeterPollTimer = nil
                    embeddedPluginEditorSession?.invalidate()
                    embeddedPluginEditorSession = nil
                    controller.closePluginEditorWindows()
                }
            }
            controller.stop()
        }
    }

    var selectedInputDevice: AudioDeviceInfo? {
        guard let selectedInputDeviceID else { return nil }
        return inputDevices.first { $0.id == selectedInputDeviceID }
    }

    var selectedOutputDevice: AudioDeviceInfo? {
        guard let selectedOutputDeviceID else { return nil }
        return outputDevices.first { $0.id == selectedOutputDeviceID }
    }

    var selectedAudioDeviceID: AudioDeviceID? {
        get { selectedInputDeviceID }
        set {
            selectedInputDeviceID = newValue
            selectedOutputDeviceID = newValue
        }
    }

    var hasStoredSessionFile: Bool {
        currentSessionURL != nil
    }

    var currentSessionDisplayName: String {
        currentSessionName + (hasUnsavedChanges ? " *" : "")
    }

    var lastSavedSessionDisplayName: String {
        guard let lastSavedSessionURL else { return "None saved yet" }
        return sessionDisplayName(for: lastSavedSessionURL)
    }

    var lastSavedSessionPath: String? {
        lastSavedSessionURL?.path
    }

    var startupSpecificSessionDisplayName: String {
        guard let startupSpecificSessionURL else { return "No show selected" }
        return sessionDisplayName(for: startupSpecificSessionURL)
    }

    var startupSpecificSessionPath: String? {
        startupSpecificSessionURL?.path
    }

    func refreshStartupSessionExistence() {
        let lastSavedURL = lastSavedSessionURL
        let startupSpecificURL = startupSpecificSessionURL
        startupSessionExistenceTask?.cancel()
        startupSessionExistenceTask = Task.detached(priority: .utility) { [weak self] in
            let lastExists = lastSavedURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let specificExists = startupSpecificURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.lastSavedSessionURL == lastSavedURL, self.lastSavedSessionExists != lastExists {
                    self.lastSavedSessionExists = lastExists
                }
                if self.startupSpecificSessionURL == startupSpecificURL, self.startupSpecificSessionExists != specificExists {
                    self.startupSpecificSessionExists = specificExists
                }
            }
        }
    }

    var commonBufferSizeRange: ClosedRange<Int>? {
        guard let input = selectedInputDevice, let output = selectedOutputDevice else { return nil }
        let lowerBound = max(input.bufferSizeRange.lowerBound, output.bufferSizeRange.lowerBound)
        let upperBound = min(input.bufferSizeRange.upperBound, output.bufferSizeRange.upperBound)
        guard lowerBound <= upperBound else { return nil }
        return lowerBound...upperBound
    }

    var availableBufferSizes: [Int] {
        guard let range = commonBufferSizeRange else { return [] }

        let candidates: Set<Int> = [
            range.lowerBound,
            range.upperBound,
            selectedInputDevice?.currentBufferSize ?? selectedBufferSize,
            selectedOutputDevice?.currentBufferSize ?? selectedBufferSize,
            16, 32, 64, 128, 256, 512, 1024, 2048, 4096
        ]

        return candidates
            .filter { range.contains($0) }
            .sorted()
    }

    var isSelectedBufferSizeValid: Bool {
        guard let range = commonBufferSizeRange else { return false }
        return range.contains(selectedBufferSize)
    }

    var bufferSizeHelpText: String {
        guard let range = commonBufferSizeRange else {
            return "No compatible buffer sizes"
        }
        return "\(range.lowerBound)–\(range.upperBound) frames"
    }

    var canStart: Bool {
        selectedInputDevice != nil &&
        selectedOutputDevice != nil &&
        isSelectedBufferSizeValid &&
        latencyBufferValidationMessages.isEmpty &&
        tracks.contains(where: \.isEnabled) &&
        invalidTrackMessages.isEmpty &&
        !isBusy
    }

    var invalidTrackMessages: [String] {
        let trackMessages = tracks.compactMap { validateTrack($0) }
        if let overlapMessage = validateExclusiveOutputRouting(for: tracks.filter(\.isEnabled)) {
            return trackMessages + [overlapMessage]
        }
        return trackMessages
    }

    var latencyBufferValidationMessages: [String] {
        [
            validateLatencyBufferText(bufferedInternalBufferText, for: .buffered),
            validateLatencyBufferText(broadcastInternalBufferText, for: .broadcast)
        ]
        .compactMap { $0 }
    }

    func load() {
        Task {
            await loadAsync()
        }
    }

    func loadAsync() async {
        if isLoadingCatalog {
            needsCatalogReload = true
            return
        }
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }

        repeat {
            needsCatalogReload = false
            await performCatalogLoadOnce()
        } while needsCatalogReload
    }

    private func performCatalogLoadOnce() async {
        let existingHasUnsavedChanges = hasUnsavedChanges
        let existingEditRevision = sessionEditRevision
        let wasBusy = isBusy
        isBusy = true
        defer {
            if !wasBusy && !isStoppingEngine {
                isBusy = false
            }
        }

        do {
            let (allDevices, availablePlugins, sessions) = try await Task.detached(priority: .userInitiated) { [catalog, availableDevices] in
                _ = try? SAHManagedSessionStore.ensureDirectories()
                let devices = try availableDevices()
                let plugins = try catalog.availablePlugins()
                let managed = (try? SAHManagedSessionStore.managedSessions()) ?? []
                return (devices, plugins, managed)
            }.value

            isApplyingSessionState = true
            applyDevices(allDevices)
            plugins = availablePlugins

            // A show whose interface is missing keeps waiting for it instead of moving to another one.
            if selectedInputDeviceID == nil, preferredDevice == nil {
                let defaultInputID = try? catalog.defaultInputDeviceID()
                let defaultOutputID = try? catalog.defaultOutputDeviceID()
                selectedAudioDeviceID =
                    inputDevices.first(where: { $0.id == defaultInputID })?.id ??
                    inputDevices.first(where: { $0.id == defaultOutputID })?.id ??
                    inputDevices.first?.id
            }
            selectedOutputDeviceID = selectedInputDeviceID

            if tracks.isEmpty {
                addTrack(layout: .mono)
            }

            sanitizeTracks(clampTrackRouting: false)
            sanitizeLatencyBufferSettings()
            tuneState.normalize()
            updateSessionWarnings()
            managedSessions = sessions
            updateSessionNameIfNeeded()
            if !isRunning {
                audioDropoutCount = 0
                droppedFrameCount = 0
            }
            statusMessage = isRunning ? "Running." : "Ready."
            isApplyingSessionState = false
            if sessionEditRevision == existingEditRevision {
                hasUnsavedChanges = existingHasUnsavedChanges
            }
        } catch {
            isApplyingSessionState = false
            statusMessage = error.localizedDescription
        }
    }

    /// Updates the device lists and finds the chosen interface again. Its ID changes with every connection.
    func applyDevices(_ devices: [AudioDeviceInfo]) {
        let wasApplying = isApplyingSessionState
        isApplyingSessionState = true
        defer { isApplyingSessionState = wasApplying }
        let duplexDevices = devices.filter { $0.inputChannelCount > 0 && $0.outputChannelCount > 0 }
        if inputDevices != duplexDevices {
            inputDevices = duplexDevices
            outputDevices = duplexDevices
        }
        guard let preferredDevice else { return }
        let found = duplexDevices.first { $0.uid == preferredDevice.uid }?.id
        if selectedInputDeviceID != found || selectedOutputDeviceID != found { selectedAudioDeviceID = found }
    }

    func applyStartupEnginePreferenceIfNeeded() {
        guard !hasAppliedStartupEnginePreference else { return }
        hasAppliedStartupEnginePreference = true

        guard startsEngineOnLaunch else { return }
        startEngineUnattended(resumesRecording: false)
    }

    func handleDeviceSelectionChange() {
        // A reconnected interface must not change the settings of the show.
        guard !isRunning, !isRecovering else { return }
        selectedOutputDeviceID = selectedInputDeviceID
        sanitizeTracks(clampTrackRouting: false)
        updateSessionWarnings()
    }

    func openPluginEditor(for trackID: UUID) {
        openPluginEditor(for: trackID, pluginID: nil)
    }

    func openPluginEditor(for trackID: UUID, pluginID: UUID?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await controller.openPluginEditor(for: trackID, pluginID: pluginID)
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    func showEmbeddedPluginEditor(for trackID: UUID, pluginID: UUID?) {
        guard isRunning else {
            clearEmbeddedPluginEditor()
            return
        }
        guard embeddedPluginEditorTrackID != trackID || embeddedPluginEditorPluginID != pluginID || embeddedPluginEditorSession == nil else {
            return
        }

        captureEmbeddedPluginEditorState()
        let previousSession = embeddedPluginEditorSession
        embeddedPluginEditorSession = nil
        embeddedPluginEditorTrackID = trackID
        embeddedPluginEditorPluginID = pluginID
        previousSession?.invalidate()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let session = try await controller.makeHostedPluginEditorSession(for: trackID, pluginID: pluginID)
                guard self.embeddedPluginEditorTrackID == trackID,
                      self.embeddedPluginEditorPluginID == pluginID else {
                    session.invalidate()
                    return
                }
                self.embeddedPluginEditorSession = session
            } catch {
                guard self.embeddedPluginEditorTrackID == trackID,
                      self.embeddedPluginEditorPluginID == pluginID else {
                    return
                }
                self.embeddedPluginEditorTrackID = nil
                self.embeddedPluginEditorPluginID = nil
                self.embeddedPluginEditorSession = nil
                self.statusMessage = error.localizedDescription
            }
        }
    }

    func clearEmbeddedPluginEditor() {
        captureEmbeddedPluginEditorState()
        embeddedPluginEditorSession?.invalidate()
        embeddedPluginEditorSession = nil
        embeddedPluginEditorTrackID = nil
        embeddedPluginEditorPluginID = nil
    }

    /// Somebody may just have changed this plugin, so the recovery snapshot needs its new state.
    private func captureEmbeddedPluginEditorState() {
        if embeddedPluginEditorSession != nil { captureLivePluginStates(of: embeddedPluginEditorTrackID) }
    }

    func popOutEmbeddedPluginEditor() {
        guard let trackID = embeddedPluginEditorTrackID else { return }
        let pluginID = embeddedPluginEditorPluginID
        clearEmbeddedPluginEditor()
        openPluginEditor(for: trackID, pluginID: pluginID)
    }

    func canOpenPluginEditor(for track: MultiTrackTrackConfiguration) -> Bool {
        isRunning && track.hasPlugins
    }

    func canOpenPluginEditor(for plugin: MultiTrackTrackConfiguration.PluginInsert) -> Bool {
        isRunning && plugin.pluginID != nil
    }

    func addPluginInsert(to trackID: UUID) {
        guard let trackIndex = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        tracks[trackIndex].plugins.append(.init())
        updateSessionWarnings()
    }

    func removePluginInsert(trackID: UUID, pluginID: UUID) {
        guard let trackIndex = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        tracks[trackIndex].plugins.removeAll { $0.id == pluginID }
        updateSessionWarnings()
    }

    func movePluginInsert(trackID: UUID, pluginID: UUID, direction: Int) {
        guard let trackIndex = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        guard let pluginIndex = tracks[trackIndex].plugins.firstIndex(where: { $0.id == pluginID }) else { return }
        let targetIndex = pluginIndex + direction
        guard tracks[trackIndex].plugins.indices.contains(targetIndex) else { return }
        let plugin = tracks[trackIndex].plugins.remove(at: pluginIndex)
        tracks[trackIndex].plugins.insert(plugin, at: targetIndex)
    }

    func pluginInsertLabel(for plugin: MultiTrackTrackConfiguration.PluginInsert, index: Int) -> String {
        if let pluginID = plugin.pluginID,
           let pluginInfo = pluginsByID[pluginID] {
            return "\(index + 1). \(pluginInfo.name)"
        }
        return "\(index + 1). Empty insert"
    }

    /// Adds a track that inherits the last track's channel layout; layout stays switchable per track.
    func addTrack() {
        addTrack(layout: tracks.last?.layout ?? .mono)
    }

    func removeTrack(id: UUID) {
        tracks.removeAll { $0.id == id }
        if tracks.isEmpty {
            addTrack(layout: .mono)
        }
    }

    func sanitizeTrack(id: UUID) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[index] = sanitizedTrack(tracks[index])
        updateSessionWarnings()
    }

    func availableInputStartChannels(for track: MultiTrackTrackConfiguration) -> [Int] {
        guard let selectedInputDevice else { return [track.inputStartChannel] }
        let maxStart = max(1, selectedInputDevice.inputChannelCount - track.channelCount + 1)
        return Array(Set(Array(1...maxStart) + [track.inputStartChannel])).sorted()
    }

    func availableOutputStartChannels(for track: MultiTrackTrackConfiguration) -> [Int] {
        let current = track.isOutputAssigned ? [track.outputStartChannel] : []
        guard let selectedOutputDevice else { return current }
        let maxStart = selectedOutputDevice.outputChannelCount - track.channelCount + 1
        // A device with fewer outputs than the layout needs offers no placement at all.
        guard maxStart >= 1 else { return current }
        let availableChannels = Array(1...maxStart).filter { candidate in
            outputChannelsAreAvailable(
                for: sanitizedTrack(track),
                proposedStartChannel: candidate
            )
        }
        return Array(Set(availableChannels + current)).sorted()
    }

    func inputRoutingIsValid(for track: MultiTrackTrackConfiguration) -> Bool {
        guard let selectedInputDevice else { return false }
        return track.inputStartChannel >= 1 &&
            track.inputStartChannel + track.channelCount - 1 <= selectedInputDevice.inputChannelCount
    }

    func outputRoutingIsValid(for track: MultiTrackTrackConfiguration) -> Bool {
        guard let selectedOutputDevice, track.isOutputAssigned else { return false }
        guard track.outputStartChannel >= 1,
              track.outputStartChannel + track.channelCount - 1 <= selectedOutputDevice.outputChannelCount else {
            return false
        }
        return outputChannelsAreAvailable(for: track, proposedStartChannel: track.outputStartChannel)
    }

    /// What the engine does now, or would do with the current settings.
    func latencyPlan(for latencyClass: TrackLatencyClass) -> TrackLatencyPlan {
        controller.currentRuntime?.plan(for: latencyClass)
            ?? TrackLatencyPlan(latencyClass: latencyClass, settings: latencyBufferSettings, hardwareBufferSize: selectedBufferSize)
    }

    func classDelayReadout(_ latencyClass: TrackLatencyClass) -> String {
        EngineTelemetryFormatter.delay(latencyPlan(for: latencyClass).delayFrames, sampleRate: activeSampleRate)
    }

    private var activeSampleRate: Double {
        controller.currentRuntime?.format.sampleRate ?? selectedInputDevice?.nominalSampleRate ?? 0
    }

    /// The delay the engine really applies, on top of the hardware round trip.
    func latencyReadout(for track: MultiTrackTrackConfiguration) -> String {
        let addedFrames = latencyPlan(for: track.latencyClass).delayFrames + (trackPluginLatencyFrames[track.id] ?? 0)
        return "+" + EngineTelemetryFormatter.delay(addedFrames, sampleRate: activeSampleRate)
    }

    func applyCustomBufferSize() {
        let trimmed = customBufferSizeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed) else {
            statusMessage = "Enter a numeric buffer size."
            customBufferSizeText = String(selectedBufferSize)
            return
        }

        guard let range = commonBufferSizeRange else {
            statusMessage = "No shared buffer size range is available for the selected devices."
            customBufferSizeText = String(selectedBufferSize)
            return
        }

        guard range.contains(value) else {
            statusMessage = "Buffer size must be within \(range.lowerBound)-\(range.upperBound) frames."
            customBufferSizeText = String(selectedBufferSize)
            return
        }

        selectedBufferSize = value
        customBufferSizeText = String(value)
        sanitizeLatencyBufferSettings()
        statusMessage = "Ready."
    }

    func applyBufferedInternalBufferSize() {
        applyLatencyBufferText(bufferedInternalBufferText, for: .buffered)
    }

    func applyBroadcastInternalBufferSize() {
        applyLatencyBufferText(broadcastInternalBufferText, for: .broadcast)
    }

    func setBroadcastPrerollMultiplier(_ multiplier: Int) {
        let sanitizedMultiplier = normalizedBroadcastPrerollMultiplier(multiplier)
        broadcastPrerollMultiplier = sanitizedMultiplier
        latencyBufferSettings.broadcastPrerollMultiplier = sanitizedMultiplier
        statusMessage = "Ready."
    }

    func presentStartFailureAlert(messages: [String]) {
        let normalizedMessages = messages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let displayMessages = normalizedMessages.isEmpty
            ? ["Please complete the device and track configuration."]
            : normalizedMessages

        startFailureAlert = StartFailureAlert(messages: displayMessages)
        statusMessage = displayMessages.first ?? "Engine failed to start."
    }

    func startValidationFailureMessages() -> [String] {
        var messages: [String] = []

        if selectedInputDevice == nil {
            messages.append("Select an input interface.")
        }
        if selectedOutputDevice == nil {
            messages.append("Select an output interface.")
        }
        if !isSelectedBufferSizeValid {
            messages.append(bufferSizeHelpText)
        }

        messages.append(contentsOf: latencyBufferValidationMessages)

        if !tracks.contains(where: \.isEnabled) {
            messages.append("Enable at least one track.")
        }

        messages.append(contentsOf: invalidTrackMessages)
        return messages
    }

    func hasUnsavedChangesIncludingLivePlugins() -> Bool {
        if hasUnsavedChanges {
            return true
        }
        guard isRunning else {
            return false
        }
        let liveStatesByTrackID = controller.pluginStateSnapshot()
        for track in tracks {
            guard let liveStatesByInsertID = liveStatesByTrackID[track.id] else { continue }
            for insert in track.plugins {
                if let liveData = liveStatesByInsertID[insert.id],
                   let savedData = insert.pluginStateData,
                   liveData != savedData {
                    return true
                }
            }
        }
        return false
    }

    func addTrack(layout: TrackChannelLayout) {
        let trackNumber = tracks.count + 1
        var track = MultiTrackTrackConfiguration(
            name: "Track \(trackNumber)",
            layout: layout
        )
        if let selectedOutputDevice {
            // Allocate against the positions existing tracks will have after sanitizing for this
            // device, otherwise clamping them afterwards could collide with the chosen output.
            if let start = MultiTrackValidation.firstFreeOutputStartChannel(
                for: track,
                tracks: tracks.map(sanitizedTrack),
                outputDevice: selectedOutputDevice
            ) {
                track.outputStartChannel = start
            } else {
                // No conflict-free output left: leave it empty and keep the track off so the
                // engine can still start with the existing tracks.
                track.isOutputAssigned = false
                track.isEnabled = false
            }
        }
        tracks.append(track)
        sanitizeTracks()
    }

    func normalizedBroadcastPrerollMultiplier(_ value: Int) -> Int {
        MultiTrackValidation.normalizedBroadcastPrerollMultiplier(value)
    }

    func updateSessionWarnings() {
        var warnings: [String] = []

        let inputUnavailable = (preferredDevice != nil && selectedInputDevice == nil)
            || (selectedInputDeviceID != nil && !inputDevices.contains(where: { $0.id == selectedInputDeviceID }))
        let outputUnavailable = (preferredDevice != nil && selectedOutputDevice == nil)
            || (selectedOutputDeviceID != nil && !outputDevices.contains(where: { $0.id == selectedOutputDeviceID }))

        if inputUnavailable || outputUnavailable {
            warnings.append("Saved audio interface unavailable. Reconnect or select another.")
        }

        for track in tracks where track.isEnabled {
            for insert in track.plugins {
                if let pluginID = insert.pluginID, !availablePluginIDs.contains(pluginID) {
                    warnings.append("\(track.name): plugin not installed (\(pluginID)).")
                }
            }
        }

        sessionWarnings = warnings
    }

    func normalizedInternalBufferSize(_ value: Int) -> Int {
        MultiTrackValidation.normalizedInternalBufferSize(
            value,
            hardwareBufferSize: selectedBufferSize
        )
    }

    private func validateLatencyBufferText(
        _ text: String,
        for latencyClass: TrackLatencyClass
    ) -> String? {
        MultiTrackValidation.validateLatencyBufferText(
            text,
            for: latencyClass,
            hardwareBufferSize: selectedBufferSize
        )
    }

    private func applyLatencyBufferText(
        _ text: String,
        for latencyClass: TrackLatencyClass
    ) {
        if let error = validateLatencyBufferText(text, for: latencyClass) {
            statusMessage = error
            switch latencyClass {
            case .realtime:
                break
            case .buffered:
                bufferedInternalBufferText = String(latencyBufferSettings.bufferedFrames)
            case .broadcast:
                broadcastInternalBufferText = String(latencyBufferSettings.broadcastFrames)
            }
            return
        }

        let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? selectedBufferSize
        switch latencyClass {
        case .realtime:
            break
        case .buffered:
            latencyBufferSettings.bufferedFrames = value
            bufferedInternalBufferText = String(value)
        case .broadcast:
            latencyBufferSettings.broadcastFrames = value
            broadcastInternalBufferText = String(value)
        }
        statusMessage = "Ready."
    }

    func sanitizedTrack(_ track: MultiTrackTrackConfiguration) -> MultiTrackTrackConfiguration {
        MultiTrackValidation.sanitizedTrack(
            track,
            inputDevice: selectedInputDevice,
            outputDevice: selectedOutputDevice
        )
    }

    private func validateTrack(_ track: MultiTrackTrackConfiguration) -> String? {
        MultiTrackValidation.validateTrack(
            track,
            inputDevice: selectedInputDevice,
            outputDevice: selectedOutputDevice,
            availablePluginIDs: availablePluginIDs
        )
    }

    private func validateExclusiveOutputRouting(
        for tracks: [MultiTrackTrackConfiguration]
    ) -> String? {
        MultiTrackValidation.validateExclusiveOutputRouting(for: tracks)
    }

    private func outputChannelsAreAvailable(
        for track: MultiTrackTrackConfiguration,
        proposedStartChannel: Int
    ) -> Bool {
        MultiTrackValidation.outputChannelsAreAvailable(
            for: track,
            proposedStartChannel: proposedStartChannel,
            tracks: tracks
        )
    }

    func makeConfiguration() throws -> MultiTrackHostConfiguration {
        guard
            let inputDevice = selectedInputDevice,
            let outputDevice = selectedOutputDevice
        else {
            throw AudioHostError("Select both an input and an output interface before starting.")
        }

        let sanitizedTracks = tracks.filter(\.isEnabled)

        guard !sanitizedTracks.isEmpty else {
            throw AudioHostError("Enable at least one track before starting.")
        }
        if let firstLatencyError = latencyBufferValidationMessages.first {
            throw AudioHostError(firstLatencyError)
        }

        if let firstError = sanitizedTracks.compactMap(validateTrack).first {
            throw AudioHostError(firstError)
        }
        if let overlapError = validateExclusiveOutputRouting(for: sanitizedTracks) {
            throw AudioHostError(overlapError)
        }

        return MultiTrackHostConfiguration(
            inputDevice: inputDevice,
            outputDevice: outputDevice,
            bufferSize: selectedBufferSize,
            latencyBufferSettings: latencyBufferSettings,
            tracks: sanitizedTracks
        )
    }

    func resetDropoutCounters() {
        controller.resetDropoutCounters()
        refreshPublishedTelemetry()
    }

    func setTelemetryPublishingEnabled(_ enabled: Bool) {
        telemetryPublishingEnabled = enabled
        telemetryPublishingEnabledFlag.store(enabled ? 1 : 0)
        guard enabled else { return }
        refreshPublishedTelemetry()
    }

    static let templateDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

extension MultiTrackViewModel {
    func refreshPublishedTelemetry() {
        refreshTrackPluginLatencyFrames()
        applyTelemetrySnapshot(
            dropoutCount: controller.audioDropoutCount(),
            droppedFrameCount: controller.droppedFrameCount(),
            telemetry: controller.telemetrySnapshot()
        )
    }

    func refreshTrackPluginLatencyFrames() {
        guard isRunning else {
            trackPluginLatencyFrames = [:]
            return
        }

        trackPluginLatencyFrames = Dictionary(
            controller.trackPluginLatencySnapshot().map { snapshot in
                (snapshot.trackID, snapshot.pluginLatencyFrames)
            },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    func applyTelemetrySnapshot(
        dropoutCount: UInt64,
        droppedFrameCount: UInt64,
        telemetry: AudioEngineTelemetrySnapshot
    ) {
        if audioDropoutCount != dropoutCount {
            audioDropoutCount = dropoutCount
        }
        if self.droppedFrameCount != droppedFrameCount {
            self.droppedFrameCount = droppedFrameCount
        }
        let strings = EngineTelemetryFormatter.strings(for: telemetry)
        if engineTelemetry != strings { engineTelemetry = strings }
    }

    func setupSessionChangeObservers() {
        $selectedInputDeviceID
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $selectedOutputDeviceID
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $selectedBufferSize
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $bufferedInternalBufferText
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $broadcastInternalBufferText
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $broadcastPrerollMultiplier
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $tracks
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)

        $tuneState
            .dropFirst()
            .sink { [weak self] _ in
                self?.markSessionAsEdited()
            }
            .store(in: &persistenceCancellables)
    }

    func markSessionAsEdited() {
        guard !isApplyingSessionState else { return }
        sessionEditRevision &+= 1
        hasUnsavedChanges = true
        scheduleRecoverySnapshot()
    }

    /// Reloads the device/plugin catalog when Audio Unit registrations change
    /// (e.g. a plugin was installed while the app runs). The cache itself is
    /// invalidated by `AudioHostController`; this refresh updates the published
    /// plugin list, track validation, and session warnings. Debounced because
    /// the system can post the notification in bursts.
    func setupPluginRegistrationObserver() {
        NotificationCenter.default
            .publisher(for: .audioComponentRegistrationsChanged)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.load()
                }
            }
            .store(in: &persistenceCancellables)
    }
}
