import AVFoundation
import Combine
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

    struct SessionReloadRetryContext {
        let sessionURL: URL
        let reopensAsTemplate: Bool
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
    @Published var selectedInputDeviceID: AudioDeviceID?
    @Published var selectedOutputDeviceID: AudioDeviceID?
    @Published var selectedBufferSize: Int = DefaultBufferSizes.hardwareFrames
    @Published var customBufferSizeText = String(DefaultBufferSizes.hardwareFrames)
    @Published var bufferedInternalBufferText = String(DefaultBufferSizes.bufferedFrames)
    @Published var broadcastInternalBufferText = String(DefaultBufferSizes.broadcastFrames)
    @Published var broadcastPrerollMultiplier = DefaultBufferSizes.broadcastPrerollMultiplier
    @Published var tracks: [MultiTrackTrackConfiguration] = []
    @Published var isRunning = false
    private let recordingDefaults: UserDefaults
    @Published var recordingSettings: RecordingSettings {
        didSet { recordingSettings.save(to: recordingDefaults) }
    }
    @Published var recordingPhase: RecordingPhase = .idle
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
    @Published private(set) var telemetrySummary = "0 / 0 frames"
    @Published private(set) var ringTelemetrySummary = "0 / 0 frames"
    @Published private(set) var workerTelemetrySummary = "0 shards · avg 0/0 µs · peak 0/0 µs · 0% · 0/s"
    @Published private(set) var realtimeTelemetrySummary = "0 tracks · avg 0 µs · peak 0 µs"
    @Published private(set) var bufferedTelemetrySummary = "0 tracks · 0 shards · avg 0/0 µs · peak 0/0 µs · 0% · 0/s"
    @Published private(set) var broadcastTelemetrySummary = "0 tracks · 0 shards · avg 0/0 µs · peak 0/0 µs · 0% · 0/s"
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
    @Published private var trackPluginLatencyFrames: [UUID: Int] = [:]

    private let catalog = AudioHostController()
    let controller = MultiTrackAudioHostController()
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
    private var audioDropoutMonitorTask: Task<Void, Never>?
    private var startupDropoutResetTask: Task<Void, Never>?
    var trackMeterPollTimer: Timer?
    var currentSessionURL: URL?
    private var telemetryPublishingEnabled = false
    private let telemetryPublishingEnabledFlag = AtomicCounter()
    private var startupSessionExistenceTask: Task<Void, Never>?
    var copiedTrackProcessing: CopiedTrackProcessing?
    private var persistenceCancellables = Set<AnyCancellable>()
    var isApplyingSessionState = false
    var sessionEditRevision: UInt64 = 0
    var sessionLoadGeneration: UInt64 = 0
    var sessionLoadAttemptToken: UInt64 = 0
    private var isLoadingCatalog = false
    private var needsCatalogReload = false
    private var isStoppingEngine = false
    var hasAppliedStartupSessionPreference = false
    private var hasAppliedStartupEnginePreference = false
    var isCurrentSessionStartupTemplate = false
    var sessionReloadRetryContext: SessionReloadRetryContext?

    init(
        userDefaults: UserDefaults = .standard,
        churchToolsTokenStorage: ChurchToolsTokenStorage = ChurchToolsKeychainStore(),
        churchToolsURLSession: URLSession = .shared,
        companionControlServer: CompanionControlServer = CompanionControlServer(),
        companionTokenStorage: ChurchToolsTokenStorage = ChurchToolsKeychainStore(
            service: "dev.staubichsauger.SimpleAUHost.companion",
            account: "networkAccessToken"
        ),
        companionInterfaceSource: @escaping () -> [CompanionNetworkInterface] = CompanionNetworkInterface.current
    ) {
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
        loadPersistedCompanionNetworkAccess()
        startCompanionControlServer()
        updateCompanionNetworkMonitoring()
        updateAutoRecordMonitoring()
    }

    deinit {
        audioDropoutMonitorTask?.cancel()
        startupDropoutResetTask?.cancel()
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
            let (allDevices, availablePlugins, sessions) = try await Task.detached(priority: .userInitiated) { [catalog] in
                _ = try? SAHManagedSessionStore.ensureDirectories()
                let devices = try catalog.availableDevices()
                let plugins = try catalog.availablePlugins()
                let managed = (try? SAHManagedSessionStore.managedSessions()) ?? []
                return (devices, plugins, managed)
            }.value

            isApplyingSessionState = true
            let duplexDevices = allDevices.filter { $0.inputChannelCount > 0 && $0.outputChannelCount > 0 }
            inputDevices = duplexDevices
            outputDevices = duplexDevices
            plugins = availablePlugins

            if selectedInputDeviceID == nil {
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

    func applyStartupEnginePreferenceIfNeeded() {
        guard !hasAppliedStartupEnginePreference else { return }
        hasAppliedStartupEnginePreference = true

        guard startsEngineOnLaunch else { return }
        startEngine()
    }

    func handleDeviceSelectionChange() {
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
        embeddedPluginEditorSession?.invalidate()
        embeddedPluginEditorSession = nil
        embeddedPluginEditorTrackID = nil
        embeddedPluginEditorPluginID = nil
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

    func internalBufferDescription(for track: MultiTrackTrackConfiguration) -> String {
        let internalFrames = latencyBufferSettings.internalFrames(
            for: track.latencyClass,
            hardwareBufferSize: selectedBufferSize
        )
        return "\(track.latencyClass.title): \(internalFrames) internal frames"
    }

    func latencyReadout(for track: MultiTrackTrackConfiguration) -> String {
        let internalFrames = latencyBufferSettings.internalFrames(
            for: track.latencyClass,
            hardwareBufferSize: selectedBufferSize
        )
        let latencyClassFrames = max(0, internalFrames - selectedBufferSize)
        let broadcastSafetyFrames = track.latencyClass == .broadcast
            ? max(0, latencyBufferSettings.broadcastPrerollMultiplier - 1) * internalFrames
            : 0
        let pluginLatencyFrames = trackPluginLatencyFrames[track.id] ?? 0
        let addedFrames = latencyClassFrames + broadcastSafetyFrames + pluginLatencyFrames
        let sampleRate = selectedInputDevice?.nominalSampleRate ?? selectedOutputDevice?.nominalSampleRate ?? 0
        guard sampleRate > 0 else {
            return "+\(addedFrames) fr"
        }
        let milliseconds = Double(addedFrames) / sampleRate * 1_000
        return "+\(addedFrames) fr / \(Self.latencyFormatter.string(from: NSNumber(value: milliseconds)) ?? "0.0") ms"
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

    func toggleStartStop() {
        if isRunning {
            stopEngine()
            return
        }

        startEngine()
    }

    func startEngine() {
        guard canStart else {
            if presentSessionDeviceResolutionAlertIfNeeded() {
                return
            }
            presentStartFailureAlert(messages: startValidationFailureMessages())
            return
        }

        sessionLoadAttemptToken &+= 1
        isBusy = true
        statusMessage = "Requesting microphone access..."

        Task { [weak self] in
            guard let self else { return }

            let granted = await self.requestMicrophoneAccessIfNeeded()
            guard granted else {
                self.isBusy = false
                self.presentStartFailureAlert(messages: ["Microphone access was not granted."])
                return
            }

            do {
                let configuration = try self.makeConfiguration()
                let initialTuneBypassed = !self.tuneState.isEnabled
                let initialTuneKey = self.tuneState.appliedKey.normalized
                self.statusMessage = "Starting audio engine..."
                let controller = self.controller
                try await Task.detached(priority: .userInitiated) {
                    try controller.start(
                        configuration: configuration,
                        initialTuneBypassed: initialTuneBypassed,
                        initialTuneKey: initialTuneKey
                    )
                }.value
                let currentTuneBypassed = !self.tuneState.isEnabled
                if currentTuneBypassed != initialTuneBypassed {
                    _ = try self.controller.setTuneBypassed(currentTuneBypassed)
                }
                let currentTuneKey = self.tuneState.appliedKey.normalized
                if currentTuneKey != initialTuneKey {
                    _ = try self.controller.applyTuneKeySelection(currentTuneKey)
                }
                self.syncTrackSignalControlsToRunningEngine()
                self.syncTuneStrengthSelectionsFromRunningEngine()
                self.isRunning = true
                // Capture baseline state for untouched inserts without marking dirty so
                // subsequent live knob edits can be accurately detected on Stop or Quit.
                self.captureLivePluginStates(marksSessionDirty: false)
                self.refreshTrackPluginLatencyFrames()
                self.refreshPublishedTelemetry()
                self.startTrackMeterPolling()
                self.startAudioDropoutMonitoring()
                self.scheduleStartupDropoutReset()
                self.statusMessage = "Running."
            } catch {
                self.stopTrackMeterPolling(resetMeters: true)
                self.audioDropoutMonitorTask?.cancel()
                self.audioDropoutMonitorTask = nil
                self.startupDropoutResetTask?.cancel()
                self.startupDropoutResetTask = nil
                self.refreshPublishedTelemetry()
                self.clearEmbeddedPluginEditor()
                let controller = self.controller
                await Task.detached(priority: .userInitiated) {
                    controller.stop()
                }.value
                self.isRunning = false
                self.trackPluginLatencyFrames = [:]
                self.presentStartFailureAlert(messages: [error.localizedDescription])
            }

            self.isBusy = false
        }
    }

    private func presentStartFailureAlert(messages: [String]) {
        let normalizedMessages = messages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let displayMessages = normalizedMessages.isEmpty
            ? ["Please complete the device and track configuration."]
            : normalizedMessages

        startFailureAlert = StartFailureAlert(messages: displayMessages)
        statusMessage = displayMessages.first ?? "Engine failed to start."
    }

    private func startValidationFailureMessages() -> [String] {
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

    private func stopEngine() {
        beginStoppingEngine(finalStatusMessage: "Stopped.")
    }

    private func beginStoppingEngine(
        finalStatusMessage: String,
        interimStatusMessage: String = "Stopping..."
    ) {
        guard !isStoppingEngine else { return }
        isStoppingEngine = true
        stopRecording()
        clearEmbeddedPluginEditor()
        controller.closePluginEditorWindows()
        stopTrackMeterPolling(resetMeters: true)
        audioDropoutMonitorTask?.cancel()
        audioDropoutMonitorTask = nil
        startupDropoutResetTask?.cancel()
        startupDropoutResetTask = nil
        refreshPublishedTelemetry()
        captureLivePluginStates()
        isRunning = false
        isBusy = true
        trackPluginLatencyFrames = [:]
        statusMessage = interimStatusMessage

        let controller = self.controller
        Task { [weak self, controller] in
            await Task.detached(priority: .userInitiated) {
                controller.beginStop()
                controller.joinStopped()
            }.value

            guard let self else { return }
            self.refreshPublishedTelemetry()
            self.isStoppingEngine = false
            self.isBusy = false
            self.statusMessage = controller.runtimeStatusMessage() ?? finalStatusMessage
        }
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

        let inputUnavailable = (sessionReloadRetryContext != nil && selectedInputDevice == nil)
            || (selectedInputDeviceID != nil && !inputDevices.contains(where: { $0.id == selectedInputDeviceID }))
        let outputUnavailable = (sessionReloadRetryContext != nil && selectedOutputDevice == nil)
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

    private func makeConfiguration() throws -> MultiTrackHostConfiguration {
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

    private func scheduleStartupDropoutReset() {
        startupDropoutResetTask?.cancel()
        startupDropoutResetTask = Task { [weak self] in
            try? await Task.sleep(for: Self.startupDropoutGracePeriod)
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.controller.resetDropoutCounters()
            self.refreshPublishedTelemetry()
            self.startupDropoutResetTask = nil
        }
    }

    func setTelemetryPublishingEnabled(_ enabled: Bool) {
        telemetryPublishingEnabled = enabled
        telemetryPublishingEnabledFlag.store(enabled ? 1 : 0)
        guard enabled else { return }
        refreshPublishedTelemetry()
    }

    private func requestMicrophoneAccessIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private func startAudioDropoutMonitoring() {
        audioDropoutMonitorTask?.cancel()
        audioDropoutMonitorTask = nil
        let controller = self.controller
        let telemetryFlag = self.telemetryPublishingEnabledFlag
        audioDropoutMonitorTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }

                let runtimeStatus = controller.runtimeStatusMessage()
                if let runtimeStatus {
                    let dropoutCount = controller.audioDropoutCount()
                    let droppedFrameCount = controller.droppedFrameCount()
                    let telemetry = controller.telemetrySnapshot()
                    await MainActor.run {
                        self.applyTelemetrySnapshot(
                            dropoutCount: dropoutCount,
                            droppedFrameCount: droppedFrameCount,
                            telemetry: telemetry
                        )
                        self.beginStoppingEngine(
                            finalStatusMessage: runtimeStatus,
                            interimStatusMessage: runtimeStatus
                        )
                    }
                    return
                }

                if telemetryFlag.load() != 0 {
                    let dropoutCount = controller.audioDropoutCount()
                    let droppedFrameCount = controller.droppedFrameCount()
                    let telemetry = controller.telemetrySnapshot()
                    await MainActor.run {
                        guard self.telemetryPublishingEnabled else { return }
                        self.applyTelemetrySnapshot(
                            dropoutCount: dropoutCount,
                            droppedFrameCount: droppedFrameCount,
                            telemetry: telemetry
                        )
                    }
                }

                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    static let templateDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private static let latencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        return formatter
    }()
    private static let startupDropoutGracePeriod: Duration = .seconds(1)
}

private extension MultiTrackViewModel {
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
        let formattedTelemetry = EngineTelemetryFormatter.strings(for: telemetry)
        if telemetrySummary != formattedTelemetry.telemetrySummary {
            telemetrySummary = formattedTelemetry.telemetrySummary
        }
        if ringTelemetrySummary != formattedTelemetry.ringTelemetrySummary {
            ringTelemetrySummary = formattedTelemetry.ringTelemetrySummary
        }
        if workerTelemetrySummary != formattedTelemetry.workerTelemetrySummary {
            workerTelemetrySummary = formattedTelemetry.workerTelemetrySummary
        }
        if realtimeTelemetrySummary != formattedTelemetry.realtimeTelemetrySummary {
            realtimeTelemetrySummary = formattedTelemetry.realtimeTelemetrySummary
        }
        if bufferedTelemetrySummary != formattedTelemetry.bufferedTelemetrySummary {
            bufferedTelemetrySummary = formattedTelemetry.bufferedTelemetrySummary
        }
        if broadcastTelemetrySummary != formattedTelemetry.broadcastTelemetrySummary {
            broadcastTelemetrySummary = formattedTelemetry.broadcastTelemetrySummary
        }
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
