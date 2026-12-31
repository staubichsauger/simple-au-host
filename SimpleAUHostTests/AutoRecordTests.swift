import XCTest
@testable import SimpleAUHost

final class AutoRecordTests: XCTestCase {
    private let settings = AutoRecordSettings(isEnabled: true, startBufferMinutes: 5, stopBufferMinutes: 15)

    /// Times are minutes relative to the first service's start.
    private func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60) }

    private func event(_ id: Int, _ start: Double, _ end: Double?) -> ChurchToolsEventSummary {
        ChurchToolsEventSummary(
            id: id, title: "Service \(id)", startDate: "", parsedStartDate: at(start),
            calendarId: nil, calendarTitle: nil, parsedEndDate: end.map(at)
        )
    }

    private func action(
        _ scheduler: inout AutoRecordScheduler, _ minutes: Double, isIdle: Bool = true, canRecord: Bool = true
    ) -> AutoRecordScheduler.Action {
        scheduler.nextAction(now: at(minutes), settings: settings, isIdle: isIdle, canRecord: canRecord)
    }

    private func start(_ scheduler: inout AutoRecordScheduler, _ minutes: Double) throws {
        guard case .start(let window) = action(&scheduler, minutes) else {
            return XCTFail("Expected a start at \(minutes)")
        }
        scheduler.didStart(window)
    }

    func testStartsAndStopsWithBuffers() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        XCTAssertEqual(action(&scheduler, -6), .none)
        try start(&scheduler, -5)
        XCTAssertEqual(action(&scheduler, 104, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 105, isIdle: false), .stop)
        scheduler.didStop()
        XCTAssertEqual(action(&scheduler, 105), .none)
    }

    func testWaitsUntilRecordingIsPossibleAndIgnoresUnusableTimes() {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        XCTAssertEqual(action(&scheduler, 0, canRecord: false), .none)
        XCTAssertNotEqual(action(&scheduler, 10), .none)
        scheduler.events = [event(1, 0, nil), event(2, 0, 0)]
        XCTAssertEqual(action(&scheduler, 0), .none)
    }

    func testOverlappingBuffersShareOneTake() {
        let scheduler = AutoRecordScheduler(events: [event(2, 100, 160), event(1, 0, 90), event(3, 300, 360)])
        let windows = scheduler.windows(settings: settings)
        XCTAssertEqual(windows.map(\.eventIDs), [[1, 2], [3]])
        XCTAssertEqual(windows[0].start, at(-5))
        XCTAssertEqual(windows[0].end, at(175))
    }

    func testFollowsEndChangesButSurvivesRemovalAndPostponement() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        try start(&scheduler, 0)
        scheduler.events = [event(1, 0, 120)]
        XCTAssertEqual(action(&scheduler, 110, isIdle: false), .none)
        scheduler.events = []
        XCTAssertEqual(action(&scheduler, 134, isIdle: false), .none)
        scheduler.events = [event(1, 300, 400)]
        XCTAssertEqual(action(&scheduler, 134, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 135, isIdle: false), .stop)
    }

    func testNeverStopsAnOperatorTake() {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        XCTAssertEqual(action(&scheduler, 0, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 200, isIdle: false), .none)
    }

    func testOperatorStopDismissesCurrentServiceButNotTheNext() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90), event(2, 100, 160)])
        try start(&scheduler, 0)
        scheduler.dismissCurrentServices(now: at(92), settings: settings)
        scheduler.didStop()
        XCTAssertEqual(action(&scheduler, 93), .none)
        try start(&scheduler, 95)
        // Stopping during the lead-in dismisses the upcoming service too.
        scheduler.dismissCurrentServices(now: at(96), settings: settings)
        scheduler.didStop()
        XCTAssertEqual(action(&scheduler, 110), .none)
    }

    func testOperatorStopWhileServicesOverlapKeepsTheNext() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90), event(2, 100, 160)])
        try start(&scheduler, 0)
        scheduler.dismissCurrentServices(now: at(96), settings: settings)
        scheduler.didStop()
        try start(&scheduler, 97)
        XCTAssertEqual(scheduler.take?.eventIDs, [2])
    }

    func testMergedTakeSurvivesPartialRemoval() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 60), event(2, 60, 120)])
        try start(&scheduler, 0)
        scheduler.events = [event(1, 0, 60)]
        XCTAssertEqual(action(&scheduler, 90, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 135, isIdle: false), .stop)
    }

    func testOperatorStopDuringReloadKeepsTheNextService() throws {
        let events = [event(1, 0, 90), event(2, 100, 160)]
        var scheduler = AutoRecordScheduler(events: events)
        try start(&scheduler, 0)
        scheduler.events = []
        scheduler.dismissCurrentServices(now: at(50), settings: settings)
        scheduler.didStop()
        scheduler.events = events
        XCTAssertEqual(action(&scheduler, 51), .none)
        try start(&scheduler, 95)
    }

    func testOperatorStopCancelsARetryDuringReload() throws {
        let events = [event(1, 0, 90)]
        var scheduler = AutoRecordScheduler(events: events)
        try start(&scheduler, 0)
        scheduler.didFail(now: at(10))
        scheduler.events = []
        scheduler.dismissCurrentServices(now: at(10.1), settings: settings)
        scheduler.events = events
        XCTAssertEqual(action(&scheduler, 11), .none)
    }

    func testStoppingAManualTakeDuringReloadDismissesTheService() {
        let events = [event(1, 0, 90)]
        var scheduler = AutoRecordScheduler(events: events)
        XCTAssertEqual(action(&scheduler, 10, isIdle: false), .none)
        scheduler.events = []
        XCTAssertEqual(action(&scheduler, 11, isIdle: false), .none)
        scheduler.dismissCurrentServices(now: at(11), settings: settings)
        scheduler.didStop()
        scheduler.events = events
        XCTAssertEqual(action(&scheduler, 12), .none)
    }

    func testDismissedServiceDoesNotShieldTheNextLeadIn() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90), event(2, 100, 160)])
        try start(&scheduler, 0)
        scheduler.dismissCurrentServices(now: at(96), settings: settings)
        scheduler.didFail(now: at(96.5))
        scheduler.dismissCurrentServices(now: at(97), settings: settings)
        XCTAssertEqual(action(&scheduler, 98), .none)
        XCTAssertEqual(action(&scheduler, 110), .none)
    }

    func testOperatorStopBeforeTheFirstLoadStillDismissesTheService() throws {
        var scheduler = AutoRecordScheduler()
        scheduler.dismissCurrentServices(now: at(45), settings: settings)
        scheduler.events = [event(1, 0, 90), event(2, 200, 260)]
        XCTAssertEqual(action(&scheduler, 46), .none)
        try start(&scheduler, 195)
    }

    func testReplacementServiceContinuesTheSameTake() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 55)])
        try start(&scheduler, 0)
        scheduler.events = [event(2, 60, 120)]
        XCTAssertEqual(action(&scheduler, 56, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 70, isIdle: false), .none)
        XCTAssertEqual(action(&scheduler, 135, isIdle: false), .stop)
    }

    func testStoppingASoundcheckInTheLeadInKeepsTheService() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        XCTAssertEqual(action(&scheduler, -4, isIdle: false), .none)
        scheduler.dismissCurrentServices(now: at(-3), settings: settings)
        scheduler.didStop()
        try start(&scheduler, -2)

        // The same applies when the schedule loads only afterwards.
        scheduler = AutoRecordScheduler()
        scheduler.dismissCurrentServices(now: at(-3), settings: settings)
        scheduler.events = [event(1, 0, 90)]
        try start(&scheduler, -2)
    }

    func testManualTakeAfterAFailureDoesNotSkipTheService() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        try start(&scheduler, -5)
        scheduler.didFail(now: at(-4.9))
        scheduler.clearRetry()
        XCTAssertEqual(action(&scheduler, -4, isIdle: false), .none)
        scheduler.dismissCurrentServices(now: at(-3), settings: settings)
        scheduler.didStop()
        try start(&scheduler, -2.9)
    }

    func testReloadKeepsThePendingRetry() {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        scheduler.didFail(now: at(10))
        scheduler.events = []
        XCTAssertEqual(action(&scheduler, 10.1), .none)
        scheduler.events = [event(1, 0, 90)]
        XCTAssertEqual(action(&scheduler, 10.2), .none)
        XCTAssertNotEqual(action(&scheduler, 10.5), .none)
    }

    func testRetryEndsWithItsServiceOrAnOperatorStop() {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90), event(2, 300, 360)])
        scheduler.didFail(now: at(104.9))
        XCTAssertEqual(action(&scheduler, 105), .none)
        XCTAssertNil(scheduler.retryAfter)

        scheduler.didFail(now: at(310))
        scheduler.dismissCurrentServices(now: at(310.1), settings: settings)
        XCTAssertNil(scheduler.retryAfter)
        XCTAssertEqual(action(&scheduler, 311), .none)
    }

    func testRetriesAfterFailureAndResumesAfterEngineRestart() throws {
        var scheduler = AutoRecordScheduler(events: [event(1, 0, 90)])
        try start(&scheduler, 0)
        scheduler.didFail(now: at(10))
        XCTAssertEqual(action(&scheduler, 10.4), .none)
        try start(&scheduler, 10.5)
        XCTAssertNil(scheduler.retryAfter)
        scheduler.didStop()
        XCTAssertNotEqual(action(&scheduler, 12), .none)
    }

    func testSettingsPersistAndRejectInvalidValues() throws {
        let suite = "AutoRecordTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(AutoRecordSettings.load(from: defaults).isEnabled)
        let saved = AutoRecordSettings(isEnabled: true, startBufferMinutes: 10, stopBufferMinutes: 30)
        saved.save(to: defaults)
        XCTAssertEqual(AutoRecordSettings.load(from: defaults), saved)
        AutoRecordSettings(isEnabled: true, startBufferMinutes: -1, stopBufferMinutes: 30).save(to: defaults)
        XCTAssertEqual(AutoRecordSettings.load(from: defaults), AutoRecordSettings())
    }
}
