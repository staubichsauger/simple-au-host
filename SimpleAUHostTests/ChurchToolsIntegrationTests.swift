import XCTest
@testable import SimpleAUHost

final class ChurchToolsIntegrationTests: XCTestCase {
    // MARK: - Key Parser

    func testParsesStandardChurchToolsSongKeys() {
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("G"),
            TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("Bb"),
            TuneKeySelection(scaleMode: .major, noteLetter: .b, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("B"),
            TuneKeySelection(scaleMode: .major, noteLetter: .b, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("F#m"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .f, accidental: .sharp)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("Bm"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .b, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("Bbm"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .b, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("E♭"),
            TuneKeySelection(scaleMode: .major, noteLetter: .e, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseSongKey("F♯m"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .f, accidental: .sharp)
        )
        // Uppercase "CM" must not parse as C minor
        XCTAssertNil(ChurchToolsKeyParser.parseSongKey("CM"))
    }

    func testParsesGermanNoteNamesAndMultiWordModes() {
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("H-Dur"),
            TuneKeySelection(scaleMode: .major, noteLetter: .b, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("B-Dur"),
            TuneKeySelection(scaleMode: .major, noteLetter: .b, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("b-Moll"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .b, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("Fis-Moll"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .f, accidental: .sharp)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("Es-Dur"),
            TuneKeySelection(scaleMode: .major, noteLetter: .e, accidental: .flat)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In Cis"),
            TuneKeySelection(scaleMode: .major, noteLetter: .c, accidental: .sharp)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("Key: A minor")?.key,
            TuneKeySelection(scaleMode: .minor, noteLetter: .a, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("Key: D minor")?.key,
            TuneKeySelection(scaleMode: .minor, noteLetter: .d, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("Tonart: E Moll")?.key,
            TuneKeySelection(scaleMode: .minor, noteLetter: .e, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("in D Dur")?.key,
            TuneKeySelection(scaleMode: .major, noteLetter: .d, accidental: .natural)
        )
    }

    func testParsesArrangementNameFallbackIncludingLowercaseMinorConvention() {
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In D"),
            TuneKeySelection(scaleMode: .major, noteLetter: .d, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("in F"),
            TuneKeySelection(scaleMode: .major, noteLetter: .f, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("G-Dur"),
            TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In A + Tag Würdig"),
            TuneKeySelection(scaleMode: .major, noteLetter: .a, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In a"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .a, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In e"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .e, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseArrangementKey("In b - Bm"),
            TuneKeySelection(scaleMode: .minor, noteLetter: .b, accidental: .natural)
        )

        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("OnSong"))
        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("Standard-Arrangement"))
        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("Neues Arrangement"))
        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("Numbersystem_All-Keys"))
        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("Deutsch und hebräisch"))
        XCTAssertNil(ChurchToolsKeyParser.parseArrangementKey("In a cappella"))
    }

    func testNoteOverrideDetectionAndFalsePositiveAvoidance() {
        let overrideResolution = ChurchToolsKeyParser.resolve(
            rawKey: "G",
            arrangementName: "In G",
            note: "in G#"
        )
        XCTAssertEqual(
            overrideResolution.baseKey,
            TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural)
        )
        XCTAssertEqual(overrideResolution.baseSource, .songKey)
        XCTAssertEqual(
            overrideResolution.noteOverrideKey,
            TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .sharp)
        )
        XCTAssertEqual(overrideResolution.effectiveSource, .noteOverride)

        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("spontan in e")?.key,
            TuneKeySelection(scaleMode: .minor, noteLetter: .e, accidental: .natural)
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.parseNoteKeyOverride("in a")?.key,
            TuneKeySelection(scaleMode: .minor, noteLetter: .a, accidental: .natural)
        )

        // Prose false positives must NOT match
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("nur Vers + Chorus"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("jeweils nur Ausschnitte aus dem Lied"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("Tief in mir"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("Einstieg in a cappella"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("Solo in E-Gitarre"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("in A-Teil"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("play it in a different order"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("Start in a quiet way"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("come in as one"))
        XCTAssertNil(ChurchToolsKeyParser.parseNoteKeyOverride("Check the key a day before rehearsal"))
    }

    func testRedundantNoteKeyMatchingBaseKeyIsNotFlaggedAsOverride() {
        let sameKeyResolution = ChurchToolsKeyParser.resolve(
            rawKey: "D",
            arrangementName: "In D",
            note: "in D\nLead Lisa"
        )
        XCTAssertEqual(
            sameKeyResolution.effectiveKey,
            TuneKeySelection(scaleMode: .major, noteLetter: .d, accidental: .natural)
        )
        XCTAssertEqual(sameKeyResolution.baseSource, .songKey)
        XCTAssertNil(sameKeyResolution.noteOverrideKey)
        XCTAssertEqual(sameKeyResolution.effectiveSource, .songKey)
    }

    func testFormatAgendaNotesStripsStandaloneKeyLinesAndFlattensMultilineNotes() {
        XCTAssertEqual(
            ChurchToolsKeyParser.formatAgendaNotes(
                itemTitle: "Song",
                songTitle: "Tochter Zion",
                note: "in D\nLead Lisa",
                bpm: 122
            ),
            "Lead Lisa · 122 BPM"
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.formatAgendaNotes(
                itemTitle: "Song",
                songTitle: "Morgenstern",
                note: "max. 2 min\nin Bm (Hm)\nLead Lisa",
                bpm: nil
            ),
            "max. 2 min · Lead Lisa"
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.formatAgendaNotes(
                itemTitle: "Song",
                songTitle: "So groß ist der Herr",
                note: "in G#",
                bpm: 76
            ),
            "76 BPM"
        )
        XCTAssertEqual(
            ChurchToolsKeyParser.formatAgendaNotes(
                itemTitle: "Intro - Medley",
                songTitle: "Komm jetzt ist die Zeit",
                note: "jeweils nur Ausschnitte",
                bpm: nil
            ),
            "Intro - Medley · jeweils nur Ausschnitte"
        )
    }

    // MARK: - Merger

    func testRefreshTwoPassMatchingPreventsDuplicateSongFromStealingExistingOccurrence() {
        let existingID = UUID()
        let existing = TuneSongEntry(
            id: existingID,
            title: "Bless the Lord",
            key: TuneKeySelection(scaleMode: .major, noteLetter: .a, accidental: .natural),
            notes: "Soundcheck note",
            churchTools: ChurchToolsSongMetadata(
                agendaItemId: 200,
                songId: 42,
                rawKey: "G",
                keySource: .songKey,
                keyModifiedLocally: true,
                notesModifiedLocally: true
            )
        )

        // A new occurrence of songId=42 (agendaItemId=150) is inserted BEFORE agendaItemId=200.
        let incoming: [ChurchToolsParsedSongPreview] = [
            makePreview(agendaItemId: 150, songId: 42, title: "Bless the Lord", key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural)),
            makePreview(agendaItemId: 200, songId: 42, title: "Bless the Lord", key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural))
        ]

        let result = ChurchToolsSetlistMerger.refresh(
            existingSongs: [existing],
            selectedSongID: existingID,
            incoming: incoming
        )

        XCTAssertEqual(result.songs.count, 2)
        // New occurrence gets a fresh UUID and CT's G Major
        XCTAssertNotEqual(result.songs[0].id, existingID)
        XCTAssertEqual(result.songs[0].key, TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))
        // Original occurrence at item 200 keeps its UUID, selection, local key A Major, and local notes
        XCTAssertEqual(result.songs[1].id, existingID)
        XCTAssertEqual(result.selectedSongID, existingID)
        XCTAssertEqual(result.songs[1].key, TuneKeySelection(scaleMode: .major, noteLetter: .a, accidental: .natural))
        XCTAssertEqual(result.songs[1].notes, "Soundcheck note")
    }

    func testRefreshDoesNotCarryLocalKeyWhenAgendaSlotReassignedToDifferentSong() {
        let oldID = UUID()
        let existing = TuneSongEntry(
            id: oldID,
            title: "Old Song",
            key: TuneKeySelection(scaleMode: .major, noteLetter: .a, accidental: .natural),
            churchTools: ChurchToolsSongMetadata(
                agendaItemId: 101,
                songId: 1,
                keySource: .songKey,
                keyModifiedLocally: true
            )
        )

        // Same agendaItemId=101, but now songId=2 ("New Song" in D Major)
        let incoming = [
            makePreview(agendaItemId: 101, songId: 2, title: "New Song", key: .init(scaleMode: .major, noteLetter: .d, accidental: .natural))
        ]

        let result = ChurchToolsSetlistMerger.refresh(
            existingSongs: [existing],
            selectedSongID: oldID,
            incoming: incoming
        )

        XCTAssertEqual(result.songs.count, 1)
        XCTAssertNotEqual(result.songs[0].id, oldID)
        XCTAssertEqual(result.songs[0].key, TuneKeySelection(scaleMode: .major, noteLetter: .d, accidental: .natural))
        XCTAssertNil(result.selectedSongID)
        XCTAssertTrue(result.selectedSongWasRemoved)
    }

    func testRefreshPreservesDeclinedNoteOverride() {
        let previewAtImport = ChurchToolsParsedSongPreview(
            agendaItemId: 50,
            songId: 9,
            arrangementId: 1,
            title: "So groß ist der Herr",
            arrangementName: "In G",
            rawKey: "G",
            formattedNotes: "in G#",
            baseKey: TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural),
            baseSource: .songKey,
            noteOverrideKey: TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .sharp),
            noteOverrideSnippet: "in G#",
            useNoteOverride: false // Operator unticked the note override
        )

        let imported = ChurchToolsSetlistMerger.replace(with: [previewAtImport], selectFirstSong: true)
        XCTAssertEqual(imported.songs[0].churchTools?.noteOverrideDeclined, true)

        // On refresh, preview defaults useNoteOverride = true, but merger must honor noteOverrideDeclined
        var refreshedPreview = previewAtImport
        refreshedPreview.useNoteOverride = true
        let refreshed = ChurchToolsSetlistMerger.refresh(
            existingSongs: imported.songs,
            selectedSongID: imported.selectedSongID,
            incoming: [refreshedPreview]
        )

        XCTAssertEqual(refreshed.songs[0].key, TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))
        XCTAssertEqual(refreshed.songs[0].churchTools?.noteOverrideDeclined, true)
    }

    // MARK: - URL Validation & Client HTTP Tests

    func testBaseURLValidationRejectsInsecureOrMalformedURLs() throws {
        let valid = try ChurchToolsClient.resolveBaseAPIURL("https://example.church.tools/")
        XCTAssertEqual(valid.apiURL.absoluteString, "https://example.church.tools/api")
        XCTAssertEqual(valid.serverOrigin, "https://example.church.tools/api")

        let explicit443 = try ChurchToolsClient.resolveBaseAPIURL("https://example.church.tools:443/")
        XCTAssertEqual(explicit443.serverOrigin, valid.serverOrigin)

        let subPath = try ChurchToolsClient.resolveBaseAPIURL("https://example.church.tools/church-a")
        XCTAssertNotEqual(subPath.serverOrigin, valid.serverOrigin)

        let bareHost = try ChurchToolsClient.resolveBaseAPIURL("Example.Church.Tools/api/")
        XCTAssertEqual(bareHost.apiURL.absoluteString, "https://Example.Church.Tools/api")
        XCTAssertEqual(bareHost.serverOrigin, "https://example.church.tools/api")

        XCTAssertThrowsError(try ChurchToolsClient.resolveBaseAPIURL("http://example.church.tools")) { error in
            XCTAssertEqual(error as? ChurchToolsClientError, .insecureBaseURL)
        }
        XCTAssertThrowsError(try ChurchToolsClient.resolveBaseAPIURL("https://example.church.tools?foo=bar")) { error in
            XCTAssertEqual(error as? ChurchToolsClientError, .invalidBaseURL)
        }
        XCTAssertThrowsError(try ChurchToolsClient.resolveBaseAPIURL("https://user:pass@example.church.tools")) { error in
            XCTAssertEqual(error as? ChurchToolsClientError, .invalidBaseURL)
        }
    }

    func testClientWhoAmISendsOnlyAllowAuthenticatedAndLoginHeader() async throws {
        let session = makeStubbedSession { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Login secret-token")
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.path.hasSuffix("/api/whoami"))
            XCTAssertTrue(url.query?.contains("only_allow_authenticated=true") == true)
            let body = #"{"data":{"id":7,"firstName":"Tim","lastName":"S"}}"#
            return (200, Data(body.utf8))
        }

        let client = try ChurchToolsClient(
            baseURLString: "https://example.church.tools",
            apiToken: "secret-token",
            session: session
        )
        let user = try await client.fetchCurrentUser()
        XCTAssertEqual(user, ChurchToolsUser(id: 7, firstName: "Tim", lastName: "S"))
    }

    func testClientAgendaDecodesFlexibleBpmAndStartTimesAndSkipsHiddenItems() async throws {
        let agendaJSON = """
        {
          "data": {
            "id": 4009,
            "items": [
              {
                "id": 1,
                "type": "song",
                "title": "Song",
                "note": "",
                "startTimes": { "20191": "2026-10-25T09:30:00Z" },
                "song": { "songId": 10, "title": "Visible Song", "arrangementId": 1, "arrangement": "In D", "key": "D", "bpm": "84" }
              },
              {
                "id": 2,
                "type": "song",
                "title": "Song",
                "note": "",
                "startTimes": { "20191": null },
                "song": { "songId": 11, "title": "Hidden Song", "arrangementId": 2, "arrangement": "In G", "key": "G", "bpm": 72 }
              },
              {
                "id": 3,
                "type": "song",
                "title": "TAG",
                "note": "",
                "startTimes": [],
                "song": { "songId": 12, "title": "Empty Array StartTimes", "arrangementId": 3, "arrangement": "In e", "key": null, "bpm": 1e30 }
              }
            ]
          }
        }
        """

        let session = makeStubbedSession { _ in (200, Data(agendaJSON.utf8)) }
        let client = try ChurchToolsClient(
            baseURLString: "https://example.church.tools",
            apiToken: "token",
            session: session
        )

        let items = try await client.fetchAgendaSongs(eventId: 20191)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].songTitle, "Visible Song")
        XCTAssertEqual(items[0].bpm, 84)
        XCTAssertEqual(items[1].songTitle, "Empty Array StartTimes")
        XCTAssertNil(items[1].bpm)
    }

    func testClientEventsDecodeOptionalEndDates() async throws {
        let session = makeStubbedSession { _ in
            (200, Data("""
            {"data":[
              {"id":1,"name":"A","startDate":"2026-10-25T09:30:00Z","endDate":"2026-10-25T11:00:00Z"},
              {"id":2,"name":"B","startDate":"2026-10-25T10:30:00Z"}
            ]}
            """.utf8))
        }
        let client = try ChurchToolsClient(baseURLString: "https://example.church.tools", apiToken: "t", session: session)
        let day = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-25T09:30:00Z"))
        let events = try await client.fetchEvents(from: day, to: day.addingTimeInterval(86_400))
        XCTAssertEqual(events.map(\.parsedEndDate), [day.addingTimeInterval(5400), nil])
    }

    @MainActor
    func testAutoRecordLoadsServiceTimesAndWarnsWhenItCannotRecord() async throws {
        let suiteName = "AutoRecordViewModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let formatter = ISO8601DateFormatter()
        let start = formatter.string(from: Date().addingTimeInterval(-600))
        let end = formatter.string(from: Date().addingTimeInterval(3600))
        let session = makeStubbedSession { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Login saved")
            return (200, Data(#"{"data":[{"id":1,"name":"Sunday","startDate":"\#(start)","endDate":"\#(end)"}]}"#.utf8))
        }
        let viewModel = MultiTrackViewModel(
            userDefaults: defaults,
            churchToolsTokenStorage: InMemoryTokenStorage(token: "saved"),
            churchToolsURLSession: session
        )
        XCTAssertNil(viewModel.autoRecordStatus)
        viewModel.churchToolsBaseURLString = "https://example.church.tools"
        // A take stopped or failed while auto record is off must not affect it later.
        viewModel.recordingPhase = .active(.now)
        viewModel.stopRecordingByOperator()
        viewModel.recordingPhase = .idle
        viewModel.autoRecordScheduler.didFail(now: Date())
        // An unsaved token must neither be sent nor confirm the server for the saved one.
        viewModel.churchToolsAPIToken = "typing"
        viewModel.autoRecordSettings.isEnabled = true
        XCTAssertNil(viewModel.autoRecordScheduler.retryAfter)
        viewModel.confirmAutoRecordServer()
        viewModel.autoRecordTick(now: Date())
        XCTAssertNil(viewModel.autoRecordFetch.task)
        viewModel.churchToolsAPIToken = "saved"
        viewModel.confirmAutoRecordServer()
        viewModel.autoRecordTick(now: Date())
        await viewModel.autoRecordFetch.task?.value
        viewModel.autoRecordTick(now: Date())

        XCTAssertEqual(viewModel.autoRecordStatus?.isWarning, true)
        XCTAssertEqual(viewModel.autoRecordStatus?.message, "Sunday is not being recorded. Start the audio engine.")
        XCTAssertTrue(viewModel.recordingPhase == .idle)

        // Companion keeps showing an earlier failure while a retry records.
        viewModel.recordingError = "Overflow"
        viewModel.recordingPhase = .active(.now)
        XCTAssertEqual(viewModel.recordingSnapshot.error, "Overflow")
        viewModel.recordingPhase = .idle

        // Companion Stop cancels a pending retry.
        viewModel.autoRecordScheduler.didFail(now: Date())
        viewModel.stopRecordingByOperator()
        XCTAssertNil(viewModel.autoRecordScheduler.retryAfter)
        XCTAssertTrue(viewModel.autoRecordScheduler.windows(settings: viewModel.autoRecordSettings).isEmpty)

        // The same source keeps its times when a refresh fails.
        StubURLProtocol.setHandler { _ in (500, Data()) }
        viewModel.autoRecordTick(now: Date().addingTimeInterval(400))
        await viewModel.autoRecordFetch.task?.value
        XCTAssertEqual(viewModel.autoRecordScheduler.events.count, 1)
        XCTAssertNotNil(viewModel.autoRecordFetch.error)

        // A changed server drops them and gets no request until the operator confirms it.
        viewModel.churchToolsBaseURLString = "https://other.church.tools"
        viewModel.autoRecordTick(now: Date())
        viewModel.autoRecordTick(now: Date().addingTimeInterval(60))
        XCTAssertNil(viewModel.autoRecordFetch.task)
        XCTAssertTrue(viewModel.autoRecordScheduler.events.isEmpty)
        XCTAssertEqual(viewModel.autoRecordStatus?.isWarning, true)
        viewModel.confirmAutoRecordServer()
        viewModel.autoRecordTick(now: Date().addingTimeInterval(120))
        XCTAssertNotNil(viewModel.autoRecordFetch.task)

        // Saving another server's token must not leave the previous server confirmed.
        viewModel.churchToolsBaseURLString = "https://third.church.tools"
        viewModel.churchToolsAPIToken = "third"
        viewModel.saveChurchToolsTokenIfNeeded()
        viewModel.churchToolsBaseURLString = "https://other.church.tools"
        viewModel.autoRecordTick(now: Date().addingTimeInterval(180))
        viewModel.autoRecordTick(now: Date().addingTimeInterval(240))
        XCTAssertNil(viewModel.autoRecordFetch.task)

        // Neither saving on leaving Setup nor enabling with an unsaved token confirms a server.
        viewModel.confirmAutoRecordServer()
        viewModel.autoRecordSettings.isEnabled = false
        viewModel.churchToolsAPIToken = "fourth"
        viewModel.saveChurchToolsTokenIfNeeded()
        XCTAssertNil(viewModel.autoRecordSettings.confirmedServerURL)
        viewModel.autoRecordSettings.confirmedServerURL = "https://other.church.tools"
        viewModel.churchToolsAPIToken = "typing"
        viewModel.autoRecordSettings.isEnabled = true
        XCTAssertNil(viewModel.autoRecordSettings.confirmedServerURL)
        viewModel.churchToolsAPIToken = "fourth"

        // An upcoming service warns ahead of time while the engine is stopped.
        viewModel.tracks = [MultiTrackTrackConfiguration(name: "Vox", layout: .mono)]
        viewModel.tracks[0].isEnabled = true
        viewModel.tracks[0].isRecordArmed = true
        viewModel.confirmAutoRecordServer()
        let upcoming = Date().addingTimeInterval(86_400)
        viewModel.autoRecordTick(now: Date())
        viewModel.autoRecordScheduler.events = [ChurchToolsEventSummary(
            id: 9, title: "Next Sunday", startDate: "", parsedStartDate: upcoming,
            calendarId: nil, calendarTitle: nil, parsedEndDate: upcoming.addingTimeInterval(3600)
        )]
        viewModel.autoRecordTick(now: Date())
        XCTAssertEqual(viewModel.autoRecordStatus?.message.contains("Next: Next Sunday"), true)
        XCTAssertEqual(viewModel.autoRecordStatus?.isWarning, true)

        viewModel.autoRecordSettings.isEnabled = false
        XCTAssertNil(viewModel.autoRecordStatus)
        XCTAssertNil(viewModel.autoRecordMonitorTask)
    }

    func testRefreshKeepsManualSongAnchoredBetweenChurchToolsSongs() {
        let ct1ID = UUID()
        let manualID = UUID()
        let ct2ID = UUID()

        let existing: [TuneSongEntry] = [
            TuneSongEntry(
                id: ct1ID,
                title: "Song 1",
                key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural),
                churchTools: ChurchToolsSongMetadata(agendaItemId: 1, songId: 10, keySource: .songKey)
            ),
            TuneSongEntry(
                id: manualID,
                title: "Manual Interlude",
                key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural)
            ),
            TuneSongEntry(
                id: ct2ID,
                title: "Song 2",
                key: .init(scaleMode: .major, noteLetter: .d, accidental: .natural),
                churchTools: ChurchToolsSongMetadata(agendaItemId: 2, songId: 20, keySource: .songKey)
            )
        ]

        let incoming = [
            makePreview(agendaItemId: 1, songId: 10, title: "Song 1", key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural)),
            makePreview(agendaItemId: 2, songId: 20, title: "Song 2", key: .init(scaleMode: .major, noteLetter: .d, accidental: .natural))
        ]

        let result = ChurchToolsSetlistMerger.refresh(
            existingSongs: existing,
            selectedSongID: manualID,
            incoming: incoming
        )

        XCTAssertEqual(result.songs.map(\.id), [ct1ID, manualID, ct2ID])
        XCTAssertEqual(result.selectedSongID, manualID)
    }

    func testClientAgendaThrowsWhenItemsFieldIsMissing() async throws {
        let session = makeStubbedSession { _ in (200, Data(#"{"data":{"id":4009}}"#.utf8)) }
        let client = try ChurchToolsClient(
            baseURLString: "https://example.church.tools",
            apiToken: "token",
            session: session
        )

        do {
            _ = try await client.fetchAgendaSongs(eventId: 20191)
            XCTFail("Expected invalidResponse when items is missing")
        } catch let error as ChurchToolsClientError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

    // MARK: - ViewModel Live Safety & Session Serialization

    @MainActor
    func testViewModelImportArmsKeyWhenStoppedAndProtectsAppliedKeyWhenRunning() throws {
        let suiteName = "ChurchToolsViewModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sentinelToken = "SUPER_SECRET_SENTINEL_TOKEN"
        let tokenStore = InMemoryTokenStorage(token: sentinelToken)
        let viewModel = MultiTrackViewModel(
            userDefaults: defaults,
            churchToolsTokenStorage: tokenStore
        )
        viewModel.churchToolsBaseURLString = "https://example.church.tools"

        let event = ChurchToolsEventSummary(
            id: 20191,
            title: "Gottesdienst",
            startDate: "2026-10-25T09:30:00Z",
            parsedStartDate: nil,
            calendarId: 1,
            calendarTitle: "10:30"
        )
        let songG = makePreview(agendaItemId: 1, songId: 10, title: "Song G", key: .init(scaleMode: .major, noteLetter: .g, accidental: .natural))
        let songD = makePreview(agendaItemId: 2, songId: 11, title: "Song D", key: .init(scaleMode: .major, noteLetter: .d, accidental: .natural))

        // Stopped import: arms Song 1 (both stagedKey and appliedKey)
        viewModel.isRunning = false
        viewModel.importChurchToolsSetlist(event: event, songs: [songG, songD])
        XCTAssertEqual(viewModel.tuneState.selectedSongID, viewModel.tuneState.songs.first?.id)
        XCTAssertEqual(viewModel.tuneState.appliedKey, TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))
        XCTAssertEqual(viewModel.tuneState.stagedKey, TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))

        // Unchanged key update must NOT flip keyModifiedLocally
        let firstID = try XCTUnwrap(viewModel.tuneState.songs.first?.id)
        viewModel.updateTuneSongKey(firstID, key: TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))
        XCTAssertEqual(viewModel.tuneState.songs.first?.churchTools?.keyModifiedLocally, false)

        // Running import: leaves selectedSongID nil and appliedKey untouched
        viewModel.isRunning = true
        viewModel.importChurchToolsSetlist(event: event, songs: [songD])
        XCTAssertNil(viewModel.tuneState.selectedSongID)
        XCTAssertEqual(viewModel.tuneState.appliedKey, TuneKeySelection(scaleMode: .major, noteLetter: .g, accidental: .natural))

        // Serialized tune state must never contain the login token
        let encoded = try JSONEncoder().encode(viewModel.tuneState)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains(sentinelToken))
    }

    func testTuneModelsDecodeLegacyJSONWithoutChurchToolsFields() throws {
        let legacyJSON = """
        {
          "isEnabled": true,
          "stagedKey": { "scaleMode": "major", "noteLetter": "g", "accidental": "natural" },
          "appliedKey": { "scaleMode": "major", "noteLetter": "g", "accidental": "natural" },
          "songs": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "title": "Legacy Song",
              "key": { "scaleMode": "major", "noteLetter": "d", "accidental": "natural" }
            }
          ]
        }
        """

        let decoded = try JSONDecoder().decode(MultiTrackTuneState.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.churchToolsEvent)
        XCTAssertEqual(decoded.songs.count, 1)
        XCTAssertEqual(decoded.songs[0].title, "Legacy Song")
        XCTAssertNil(decoded.songs[0].churchTools)
    }

    // MARK: - Helpers

    private func makePreview(
        agendaItemId: Int,
        songId: Int,
        title: String,
        key: TuneKeySelection
    ) -> ChurchToolsParsedSongPreview {
        ChurchToolsParsedSongPreview(
            agendaItemId: agendaItemId,
            songId: songId,
            arrangementId: 1,
            title: title,
            arrangementName: nil,
            rawKey: nil,
            formattedNotes: "",
            baseKey: key,
            baseSource: .songKey,
            noteOverrideKey: nil,
            noteOverrideSnippet: nil,
            useNoteOverride: false
        )
    }

    private func makeStubbedSession(
        handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)
    ) -> URLSession {
        StubURLProtocol.setHandler(handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

private final class InMemoryTokenStorage: ChurchToolsTokenStorage {
    var token: String

    init(token: String) {
        self.token = token
    }

    func loadToken() throws -> String { token }
    func saveToken(_ token: String) throws { self.token = token }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?

    static func setHandler(_ newHandler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (statusCode, data) = try currentHandler(request)
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
