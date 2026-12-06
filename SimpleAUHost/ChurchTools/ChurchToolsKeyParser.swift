import Foundation

enum ChurchToolsKeyParser {
    private static let nonKeyArrangementTokens: Set<String> = [
        "onsong",
        "standard-arrangement",
        "standard",
        "neues arrangement",
        "numbersystem_all-keys",
        "numbersystem",
        "lyrics",
        "text",
        "default"
    ]

    // Root token: German named accidentals (Cis/Des/Dis/Es/Fis/Ges/Gis/As) OR single letter A-H with optional #/b/♯/♭.
    // Followed by optional mode suffix (allowing whitespace before multi-char words like "minor"/"Moll"/"Dur",
    // and requiring lowercase "m" for the 1-letter minor suffix so "CM" does not parse as C minor).
    private static let keyTokenPattern =
        "(?:(?:[CcDdFfGg]is|[DdGg]es|[EeAa]s|[A-Ha-h][#b♯♭]?)(?:(?i:(?:\\s*-?\\s*(?:dur|moll)|\\s+min(?:or)?|\\s+maj(?:or)?|min(?:or)?|maj(?:or)?))|m)?)"

    // Boundary after a key token: end of string, whitespace, punctuation, or hyphen NOT followed by a letter
    // (so "E-Gitarre" and "A-Teil" are rejected).
    private static let tokenBoundaryLookahead = "(?=$|[\\s,;)/+–—.!]|-(?!\\p{L}))"

    private static let explicitLabelRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?i)\\b(?:tonart|key)\\s*[:=]\\s*(?-i)(\(keyTokenPattern))\(tokenBoundaryLookahead)"
    )

    private static let inPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?i)\\bin\\s+(?-i)(\(keyTokenPattern))\(tokenBoundaryLookahead)"
    )

    private static let durMollRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|[\\s(/+\\-])((?:[CcDdFfGg]is|[DdGg]es|[EeAa]s|[A-Ha-h][#b♯♭]?)(?i:\\s*-?\\s*(?:dur|moll)))\(tokenBoundaryLookahead)"
    )

    private static let standaloneKeyLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "^(?i:(?:(?:tonart|key)\\s*[:=]\\s*|in\\s+))?(?-i)(\(keyTokenPattern))(?:\\s*(?:\\(\\s*(\(keyTokenPattern))\\s*\\)|[/\\-–]\\s*(\(keyTokenPattern))))?\\s*[.!]?$"
    )

    static func resolve(
        rawKey: String?,
        arrangementName: String?,
        note: String?
    ) -> ChurchToolsKeyResolution {
        let baseKey: TuneKeySelection
        let baseSource: ChurchToolsKeyResolutionSource

        if let parsedSongKey = parseSongKey(rawKey) {
            baseKey = parsedSongKey
            baseSource = .songKey
        } else if let parsedArrangementKey = parseArrangementKey(arrangementName) {
            baseKey = parsedArrangementKey
            baseSource = .arrangementName
        } else {
            baseKey = TuneKeySelection(scaleMode: .chromatic)
            baseSource = .none
        }

        let parsedNoteOverride = parseNoteKeyOverride(note)
        let isRedundantNoteKey = baseSource != .none &&
            parsedNoteOverride?.key.normalized == baseKey.normalized
        let noteOverride = isRedundantNoteKey ? nil : parsedNoteOverride

        return ChurchToolsKeyResolution(
            baseKey: baseKey,
            baseSource: baseSource,
            noteOverrideKey: noteOverride?.key,
            noteOverrideSnippet: noteOverride?.snippet
        )
    }

    /// Parses ChurchTools `keyOfArrangement` / `song.key` values (e.g. `G`, `Bb`, `F#m`, `Bm`, `H-Dur`).
    static func parseSongKey(_ rawKey: String?) -> TuneKeySelection? {
        guard let rawKey else { return nil }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return parseKeyToken(trimmed, allowLowercaseMinor: true)
    }

    /// Parses key hints from arrangement names like `In D`, `in F`, `G-Dur`, `In a`, `In b - Bm`, `In A + Tag Würdig`.
    static func parseArrangementKey(_ arrangementName: String?) -> TuneKeySelection? {
        guard let arrangementName else { return nil }
        let trimmed = arrangementName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if nonKeyArrangementTokens.contains(lowered) {
            return nil
        }

        if let direct = parseKeyToken(trimmed, allowLowercaseMinor: true) {
            return direct
        }

        if let match = firstRegexMatch(explicitLabelRegex, in: trimmed, rejectBareLowercaseWordInProse: false) {
            return match.key
        }

        if let match = firstRegexMatch(inPrefixRegex, in: trimmed, rejectBareLowercaseWordInProse: true) {
            return match.key
        }

        if let match = firstRegexMatch(durMollRegex, in: trimmed, rejectBareLowercaseWordInProse: false) {
            return match.key
        }

        return nil
    }

    /// Detects explicit key overrides inside an agenda item's note, e.g. `in G#`, `in e`, `Key: D minor`, `Tonart: E Moll`.
    static func parseNoteKeyOverride(_ note: String?) -> (key: TuneKeySelection, snippet: String)? {
        guard let note else { return nil }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Explicit `Key:` / `Tonart:` labels take priority over bare `in <note>` prose cues.
        if let match = firstRegexMatch(explicitLabelRegex, in: trimmed, rejectBareLowercaseWordInProse: false) {
            return match
        }
        if let match = firstRegexMatch(durMollRegex, in: trimmed, rejectBareLowercaseWordInProse: false) {
            return match
        }
        if let match = firstRegexMatch(inPrefixRegex, in: trimmed, rejectBareLowercaseWordInProse: true) {
            return match
        }
        return nil
    }

    /// Parses a standalone key token.
    /// Supports English (`G`, `Gm`, `Bb`, `F#m`, `A minor`), German (`H`, `H-Dur`, `Fis-Moll`, `Es-Dur`, `Cis`),
    /// Unicode accidentals (`♭`, `♯`), and lowercase-minor convention (`a` -> `A Minor`, `b` -> `B Minor`).
    static func parseKeyToken(_ token: String, allowLowercaseMinor: Bool) -> TuneKeySelection? {
        let cleaned = token
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "b")

        guard !cleaned.isEmpty else { return nil }

        guard let (noteLetter, accidental, isLowercaseRoot, consumedCount) = parseRoot(from: cleaned) else {
            return nil
        }

        let rawRemainder = String(cleaned.dropFirst(consumedCount))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredRemainder = rawRemainder.lowercased()

        let scaleMode: TuneScaleMode
        var resolvedAccidental = accidental
        if rawRemainder.isEmpty {
            scaleMode = (allowLowercaseMinor && isLowercaseRoot) ? .minor : .major
        } else if rawRemainder == "m" {
            // Case-sensitive 1-letter "m" so uppercase "CM" doesn't parse as C minor.
            scaleMode = .minor
        } else {
            let normalizedSuffix = loweredRemainder.replacingOccurrences(of: " ", with: "")
            let isGermanModeSuffix = normalizedSuffix == "-dur" || normalizedSuffix == "dur" ||
                normalizedSuffix == "-moll" || normalizedSuffix == "moll"
            // In unambiguously German "-Dur"/"-Moll" notation, bare "B"/"b" means B♭ (whereas "H" is B natural).
            if isGermanModeSuffix,
               noteLetter == .b,
               accidental == .natural,
               cleaned.first?.lowercased() == "b" {
                resolvedAccidental = .flat
            }

            switch normalizedSuffix {
            case "min", "minor", "-moll", "moll":
                scaleMode = .minor
            case "maj", "major", "-dur", "dur":
                scaleMode = .major
            default:
                return nil
            }
        }

        return normalizedEnharmonic(
            noteLetter: noteLetter,
            accidental: resolvedAccidental,
            scaleMode: scaleMode
        )
    }

    // MARK: - Formatting helpers

    static func formatAgendaNotes(
        itemTitle: String,
        songTitle: String,
        note: String,
        bpm: Int?
    ) -> String {
        var parts: [String] = []

        let trimmedItemTitle = itemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSongTitle = songTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedItemTitle.isEmpty,
           trimmedItemTitle.caseInsensitiveCompare("Song") != .orderedSame,
           trimmedItemTitle.caseInsensitiveCompare(trimmedSongTitle) != .orderedSame {
            parts.append(trimmedItemTitle)
        }

        let noteLines = note
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isStandaloneKeyNoteLine($0) }
        parts.append(contentsOf: noteLines)

        if let bpm, bpm > 0 {
            parts.append("\(bpm) BPM")
        }

        return parts.joined(separator: " · ")
    }

    /// Returns true when a single note line only states a key (e.g. `in D`, `in Bm (Hm)`, `Key: G`)
    /// so it does not clutter the setlist notes beside the key column.
    static func isStandaloneKeyNoteLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let regex = standaloneKeyLineRegex else { return false }
        let nsLine = trimmed as NSString
        guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)),
              match.numberOfRanges >= 2 else {
            return false
        }
        let primaryRange = match.range(at: 1)
        guard primaryRange.location != NSNotFound else { return false }
        let primaryToken = nsLine.substring(with: primaryRange)
        return parseKeyToken(primaryToken, allowLowercaseMinor: true) != nil
    }

    // MARK: - Private helpers

    private static let proseAmbiguousLowercaseTokens: Set<String> = ["a", "as", "es", "des", "h"]

    private static func firstRegexMatch(
        _ regex: NSRegularExpression?,
        in text: String,
        rejectBareLowercaseWordInProse: Bool
    ) -> (key: TuneKeySelection, snippet: String)? {
        guard let regex else { return nil }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches {
            guard match.numberOfRanges >= 2 else { continue }
            let tokenRange = match.range(at: 1)
            guard tokenRange.location != NSNotFound else { continue }
            let token = nsText.substring(with: tokenRange)

            if rejectBareLowercaseWordInProse && proseAmbiguousLowercaseTokens.contains(token) {
                // Reject prose like "in a cappella", "come in as one", "in a different order",
                // while still allowing standalone trailing "in a", "in a.", or "in a - Am".
                let afterIndex = tokenRange.location + tokenRange.length
                let trailing = nsText.substring(from: afterIndex)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let isStandaloneOrDelimitedKey = trailing.isEmpty ||
                    trailing == "." ||
                    trailing == "!" ||
                    trailing.hasPrefix("-") ||
                    trailing.hasPrefix("+")
                if !isStandaloneOrDelimitedKey {
                    continue
                }
            }

            if let key = parseKeyToken(token, allowLowercaseMinor: true) {
                let snippet = nsText.substring(with: match.range).trimmingCharacters(in: .whitespacesAndNewlines)
                return (key, snippet)
            }
        }
        return nil
    }

    private static func parseRoot(
        from text: String
    ) -> (noteLetter: TuneNoteLetter, accidental: TuneAccidental, isLowercaseRoot: Bool, consumedCount: Int)? {
        let lowered = text.lowercased()
        let firstChar = text[text.startIndex]
        let isLowercaseRoot = firstChar.isLowercase

        // Check German named accidentals first (3-char then 2-char).
        let germanPrefixes: [(String, TuneNoteLetter, TuneAccidental)] = [
            ("cis", .c, .sharp),
            ("des", .d, .flat),
            ("dis", .d, .sharp),
            ("fis", .f, .sharp),
            ("ges", .g, .flat),
            ("gis", .g, .sharp),
            ("es", .e, .flat),
            ("as", .a, .flat)
        ]

        for (prefix, letter, accidental) in germanPrefixes where lowered.hasPrefix(prefix) {
            return (letter, accidental, isLowercaseRoot, prefix.count)
        }

        guard let noteLetter = noteLetter(from: firstChar) else {
            return nil
        }

        let chars = Array(text)
        var consumed = 1
        var accidental: TuneAccidental = .natural
        if chars.count > 1 {
            if chars[1] == "#" {
                accidental = .sharp
                consumed = 2
            } else if chars[1] == "b" {
                accidental = .flat
                consumed = 2
            }
        }
        return (noteLetter, accidental, isLowercaseRoot, consumed)
    }

    private static func noteLetter(from character: Character) -> TuneNoteLetter? {
        switch character.lowercased() {
        case "c": .c
        case "d": .d
        case "e": .e
        case "f": .f
        case "g": .g
        case "a": .a
        case "b", "h": .b
        default: nil
        }
    }

    private static func normalizedEnharmonic(
        noteLetter: TuneNoteLetter,
        accidental: TuneAccidental,
        scaleMode: TuneScaleMode
    ) -> TuneKeySelection {
        switch (noteLetter, accidental) {
        case (.c, .flat):
            TuneKeySelection(scaleMode: scaleMode, noteLetter: .b, accidental: .natural)
        case (.e, .sharp):
            TuneKeySelection(scaleMode: scaleMode, noteLetter: .f, accidental: .natural)
        case (.f, .flat):
            TuneKeySelection(scaleMode: scaleMode, noteLetter: .e, accidental: .natural)
        case (.b, .sharp):
            TuneKeySelection(scaleMode: scaleMode, noteLetter: .c, accidental: .natural)
        default:
            TuneKeySelection(scaleMode: scaleMode, noteLetter: noteLetter, accidental: accidental).normalized
        }
    }
}
