import Foundation

enum ChurchToolsSetlistMerger {
    struct MergeResult: Equatable {
        let songs: [TuneSongEntry]
        let selectedSongID: UUID?
        let selectedSongWasRemoved: Bool
        let preservedLocalKeyOverrideCount: Int
        let preservedManualSongCount: Int
    }

    static func replace(
        with incoming: [ChurchToolsParsedSongPreview],
        selectFirstSong: Bool
    ) -> MergeResult {
        let songs = incoming.map(makeSongEntry(from:))
        return MergeResult(
            songs: songs,
            selectedSongID: selectFirstSong ? songs.first?.id : nil,
            selectedSongWasRemoved: false,
            preservedLocalKeyOverrideCount: 0,
            preservedManualSongCount: 0
        )
    }

    static func refresh(
        existingSongs: [TuneSongEntry],
        selectedSongID: UUID?,
        incoming: [ChurchToolsParsedSongPreview],
        preserveLocalKeyOverrides: Bool = true
    ) -> MergeResult {
        var existingByItemAndSong: [ItemSongKey: TuneSongEntry] = [:]
        var churchToolsExisting: [TuneSongEntry] = []
        // Anchor each manual song to the preceding ChurchTools song's UUID (nil = before the first CT song).
        var manualSongsAfterAnchor: [UUID?: [TuneSongEntry]] = [:]
        var manualSongCount = 0
        var lastChurchToolsID: UUID?

        for song in existingSongs {
            if let metadata = song.churchTools {
                churchToolsExisting.append(song)
                existingByItemAndSong[ItemSongKey(agendaItemId: metadata.agendaItemId, songId: metadata.songId)] = song
                lastChurchToolsID = song.id
            } else {
                manualSongsAfterAnchor[lastChurchToolsID, default: []].append(song)
                manualSongCount += 1
            }
        }

        let matchedByIncomingIndex = matchIncomingSongs(
            incoming: incoming,
            churchToolsExisting: churchToolsExisting,
            existingByItemAndSong: existingByItemAndSong
        )

        var mergedSongs: [TuneSongEntry] = []
        var preservedLocalKeyOverrideCount = 0
        var emittedAnchors = Set<UUID?>()

        if let leadingManual = manualSongsAfterAnchor[nil] {
            mergedSongs.append(contentsOf: leadingManual)
            emittedAnchors.insert(nil)
        }

        for (index, preview) in incoming.enumerated() {
            let entry: TuneSongEntry
            if let existing = matchedByIncomingIndex[index] {
                let existingMeta = existing.churchTools
                let declinedNoteOverride = existingMeta?.noteOverrideDeclined ?? false
                let effectiveIncomingKey = (declinedNoteOverride && preview.noteOverrideKey != nil)
                    ? preview.baseKey
                    : preview.resolvedKey
                let effectiveIncomingSource = (declinedNoteOverride && preview.noteOverrideKey != nil)
                    ? preview.baseSource
                    : preview.resolvedSource

                let keepLocalKey = preserveLocalKeyOverrides && (existingMeta?.keyModifiedLocally ?? false)
                if keepLocalKey {
                    preservedLocalKeyOverrideCount += 1
                }
                let finalKey = keepLocalKey ? existing.key : effectiveIncomingKey
                let finalSource = keepLocalKey ? (existingMeta?.keySource ?? effectiveIncomingSource) : effectiveIncomingSource
                let keepLocalTitle = existingMeta?.titleModifiedLocally ?? false
                let keepLocalNotes = existingMeta?.notesModifiedLocally ?? false

                let metadata = ChurchToolsSongMetadata(
                    agendaItemId: preview.agendaItemId,
                    songId: preview.songId,
                    arrangementId: preview.arrangementId,
                    rawKey: preview.rawKey,
                    arrangementName: preview.arrangementName,
                    keySource: finalSource,
                    keyModifiedLocally: keepLocalKey,
                    noteOverrideDeclined: declinedNoteOverride,
                    titleModifiedLocally: keepLocalTitle,
                    notesModifiedLocally: keepLocalNotes
                )
                entry = TuneSongEntry(
                    id: existing.id,
                    title: keepLocalTitle ? existing.title : preview.title,
                    key: finalKey.normalized,
                    notes: keepLocalNotes ? existing.notes : preview.formattedNotes,
                    churchTools: metadata
                )
            } else {
                entry = makeSongEntry(from: preview)
            }

            mergedSongs.append(entry)
            if let anchoredManual = manualSongsAfterAnchor[entry.id] {
                mergedSongs.append(contentsOf: anchoredManual)
                emittedAnchors.insert(entry.id)
            }
        }

        // Append any manual songs whose anchor CT song was removed in the refresh.
        for song in existingSongs where song.churchTools == nil {
            if !mergedSongs.contains(where: { $0.id == song.id }) {
                mergedSongs.append(song)
            }
        }

        let nextSelectedSongID: UUID?
        let selectedSongWasRemoved: Bool
        if let selectedSongID {
            if mergedSongs.contains(where: { $0.id == selectedSongID }) {
                nextSelectedSongID = selectedSongID
                selectedSongWasRemoved = false
            } else {
                // Never jump selection to song 1 when the active song disappears;
                // leaving selection nil prevents Companion/Next from disagreeing with appliedKey.
                nextSelectedSongID = nil
                selectedSongWasRemoved = true
            }
        } else {
            nextSelectedSongID = nil
            selectedSongWasRemoved = false
        }

        return MergeResult(
            songs: mergedSongs,
            selectedSongID: nextSelectedSongID,
            selectedSongWasRemoved: selectedSongWasRemoved,
            preservedLocalKeyOverrideCount: preservedLocalKeyOverrideCount,
            preservedManualSongCount: manualSongCount
        )
    }

    static func makeSongEntry(from preview: ChurchToolsParsedSongPreview) -> TuneSongEntry {
        TuneSongEntry(
            title: preview.title,
            key: preview.resolvedKey.normalized,
            notes: preview.formattedNotes,
            churchTools: ChurchToolsSongMetadata(
                agendaItemId: preview.agendaItemId,
                songId: preview.songId,
                arrangementId: preview.arrangementId,
                rawKey: preview.rawKey,
                arrangementName: preview.arrangementName,
                keySource: preview.resolvedSource,
                keyModifiedLocally: false,
                noteOverrideDeclined: preview.noteOverrideKey != nil && !preview.useNoteOverride,
                titleModifiedLocally: false,
                notesModifiedLocally: false
            )
        )
    }

    private static func matchIncomingSongs(
        incoming: [ChurchToolsParsedSongPreview],
        churchToolsExisting: [TuneSongEntry],
        existingByItemAndSong: [ItemSongKey: TuneSongEntry]
    ) -> [Int: TuneSongEntry] {
        // Pass 1: Match exact (agendaItemId, songId) pairs first so a newly inserted duplicate
        // cannot steal an existing occurrence's UUID or soundcheck key.
        var matchedByIncomingIndex: [Int: TuneSongEntry] = [:]
        var usedExistingIDs = Set<UUID>()

        for (index, preview) in incoming.enumerated() {
            let key = ItemSongKey(agendaItemId: preview.agendaItemId, songId: preview.songId)
            if let exact = existingByItemAndSong[key], !usedExistingIDs.contains(exact.id) {
                matchedByIncomingIndex[index] = exact
                usedExistingIDs.insert(exact.id)
            }
        }

        // Pass 2: For remaining unmatched items, match by songId only when unambiguous
        // (exactly one remaining existing song and one remaining incoming item share that songId).
        var unmatchedExistingBySongID: [Int: [TuneSongEntry]] = [:]
        for song in churchToolsExisting where !usedExistingIDs.contains(song.id) {
            if let songId = song.churchTools?.songId {
                unmatchedExistingBySongID[songId, default: []].append(song)
            }
        }

        var unmatchedIncomingIndicesBySongID: [Int: [Int]] = [:]
        for (index, preview) in incoming.enumerated() where matchedByIncomingIndex[index] == nil {
            unmatchedIncomingIndicesBySongID[preview.songId, default: []].append(index)
        }

        for (songId, incomingIndices) in unmatchedIncomingIndicesBySongID {
            guard incomingIndices.count == 1,
                  let candidates = unmatchedExistingBySongID[songId],
                  candidates.count == 1 else {
                continue
            }
            matchedByIncomingIndex[incomingIndices[0]] = candidates[0]
            usedExistingIDs.insert(candidates[0].id)
        }

        return matchedByIncomingIndex
    }

    private struct ItemSongKey: Hashable {
        let agendaItemId: Int
        let songId: Int
    }
}
