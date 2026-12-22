import Foundation

/// Parsed lyrics for a track, either timestamped (LRC) or plain text.
struct Lyrics: Hashable, Sendable {
    struct Line: Hashable, Sendable, Identifiable {
        let id: Int
        /// Timestamp in seconds for synced lyrics, nil for plain lyrics.
        let time: TimeInterval?
        /// Empty text marks an instrumental break (synced) or stanza gap (plain).
        let text: String
    }

    /// Where playback sits in synced lyrics, distinguishing the opening intro
    /// from mid-song instrumental breaks.
    enum Position: Equatable, Sendable {
        case intro
        case line(Int)
        case instrumentalBreak(Int)
    }

    let lines: [Line]
    let isSynced: Bool

    /// Picks the first synced candidate, falling back to the first plain candidate.
    static func preferred(_ candidates: [Lyrics?]) -> Lyrics? {
        let valid = candidates.compactMap(\.self)
        return valid.first(where: \.isSynced) ?? valid.first
    }

    /// Reads a sibling `.lrc` (or `.LRC`) file beside the audio file, if one exists.
    static func loadSidecar(for audioURL: URL) -> Lyrics? {
        let base = audioURL.deletingPathExtension()
        for ext in ["lrc", "LRC"] {
            let candidate = base.appendingPathExtension(ext)
            guard let resolved = resolvedRegularFile(at: candidate),
                  let size = try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= 1_048_576,
                  let data = try? Data(contentsOf: resolved),
                  let raw = decodeText(data)
            else { continue }
            return parse(raw)
        }
        return nil
    }

    private static func resolvedRegularFile(at url: URL) -> URL? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return nil }
        guard values.isSymbolicLink == true else { return values.isRegularFile == true ? url : nil }
        let target = url.resolvingSymlinksInPath()
        return (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? target : nil
    }

    static func parse(_ raw: String) -> Lyrics? {
        let cleaned = raw
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = cleaned.split(separator: "\n", omittingEmptySubsequences: false)

        var offsetSeconds: TimeInterval = 0
        var syncedEntries: [(time: TimeInterval, order: Int, text: String)] = []
        var plainLines: [String] = []
        var order = 0

        for rawLine in rawLines {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let metadataTag = parseMetadataTag(trimmed) {
                if metadataTag.key == "offset", let ms = Int(metadataTag.value) {
                    offsetSeconds = Double(ms) / 1000.0
                }
                continue
            }

            let (timestamps, remainder) = extractLeadingTimestamps(from: trimmed)
            if !timestamps.isEmpty {
                let text = stripInlineTimestamps(from: remainder)
                    .trimmingCharacters(in: .whitespaces)
                for timestamp in timestamps {
                    syncedEntries.append((timestamp, order, text))
                    order += 1
                }
            } else {
                plainLines.append(trimmed)
            }
        }

        if syncedEntries.contains(where: { !$0.text.isEmpty }) {
            let adjusted = syncedEntries
                .map { (time: max(0, $0.time - offsetSeconds), order: $0.order, text: $0.text) }
                .sorted { lhs, rhs in
                    lhs.time != rhs.time ? lhs.time < rhs.time : lhs.order < rhs.order
                }

            var lines: [Line] = []
            for entry in adjusted {
                // Drop leading breaks and collapse consecutive breaks into one.
                if entry.text.isEmpty, lines.isEmpty || lines.last?.text.isEmpty == true {
                    continue
                }
                lines.append(Line(id: lines.count, time: entry.time, text: entry.text))
            }
            return lines.isEmpty ? nil : Lyrics(lines: lines, isSynced: true)
        }

        // Plain text fallback: trim outer blanks and collapse repeated blank lines.
        var lines: [Line] = []
        var pendingBlank = false
        for text in plainLines {
            if text.isEmpty {
                if !lines.isEmpty {
                    pendingBlank = true
                }
            } else {
                if pendingBlank {
                    lines.append(Line(id: lines.count, time: nil, text: ""))
                    pendingBlank = false
                }
                lines.append(Line(id: lines.count, time: nil, text: text))
            }
        }
        return lines.isEmpty ? nil : Lyrics(lines: lines, isSynced: false)
    }

    /// Returns where `time` falls in synced lyrics, or nil for plain lyrics or
    /// non-finite times.
    func position(at time: TimeInterval) -> Position? {
        guard isSynced, !lines.isEmpty, time.isFinite else { return nil }
        var low = 0
        var high = lines.count - 1
        var match: Int?
        while low <= high {
            let mid = low + (high - low) / 2
            if let lineTime = lines[mid].time, lineTime <= time {
                match = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let match else { return .intro }
        return lines[match].text.isEmpty ? .instrumentalBreak(match) : .line(match)
    }

    /// Returns the index of the active lyric line at `time`, or nil during intros
    /// and instrumental breaks.
    func activeLineIndex(at time: TimeInterval) -> Int? {
        if case let .line(index) = position(at: time) {
            return index
        }
        return nil
    }

    private static func decodeText(_ data: Data) -> String? {
        if data.count >= 2,
           (data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF),
           let utf16 = String(data: data, encoding: .utf16)
        {
            return utf16
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }

    private static let metadataTagKeys: Set<String> = [
        "ti", "ar", "al", "au", "lr", "length", "by", "offset", "re", "tool", "ve", "#",
    ]

    /// Matches standard LRC header tags such as `[ti:Title]` or `[offset:+500]`,
    /// leaving plain-lyrics section headers like `[Chorus: Artist]` intact.
    private static func parseMetadataTag(_ line: String) -> (key: String, value: String)? {
        guard line.hasPrefix("["), line.hasSuffix("]") else { return nil }
        let inner = line.dropFirst().dropLast()
        if inner.hasPrefix("#") {
            return ("#", String(inner.dropFirst()).trimmingCharacters(in: .whitespaces))
        }
        guard let colon = inner.firstIndex(of: ":") else { return nil }
        let key = inner[..<colon].lowercased()
        guard metadataTagKeys.contains(key) else { return nil }
        let value = inner[inner.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    private static func extractLeadingTimestamps(from line: String) -> ([TimeInterval], String) {
        var timestamps: [TimeInterval] = []
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, line[index] == " " || line[index] == "\t" {
                index = line.index(after: index)
            }
            guard index < line.endIndex, line[index] == "[",
                  let close = line[index...].firstIndex(of: "]") else { break }
            let token = line[line.index(after: index) ..< close]
            guard let seconds = parseTimestamp(token) else { break }
            timestamps.append(seconds)
            index = line.index(after: close)
        }
        return (timestamps, String(line[index...]))
    }

    /// Parses `mm:ss`, `mm:ss.x(xx)`, or `mm:ss:xx` timestamps.
    private static func parseTimestamp(_ token: Substring) -> TimeInterval? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              !parts[0].isEmpty, parts[0].allSatisfy(isASCIIDigit),
              let minutes = Double(parts[0])
        else { return nil }

        let seconds: Double
        let fraction: Double
        if parts.count == 3 {
            guard !parts[1].isEmpty, parts[1].allSatisfy(isASCIIDigit),
                  !parts[2].isEmpty, parts[2].allSatisfy(isASCIIDigit),
                  let sec = Double(parts[1]), let frac = Double(parts[2])
            else { return nil }
            seconds = sec
            fraction = frac / pow(10, Double(parts[2].count))
        } else {
            let secParts = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard secParts.count == 1 || secParts.count == 2,
                  !secParts[0].isEmpty, secParts[0].allSatisfy(isASCIIDigit),
                  let sec = Double(secParts[0])
            else { return nil }
            seconds = sec
            if secParts.count == 2 {
                guard !secParts[1].isEmpty, secParts[1].allSatisfy(isASCIIDigit),
                      let frac = Double(secParts[1])
                else { return nil }
                fraction = frac / pow(10, Double(secParts[1].count))
            } else {
                fraction = 0
            }
        }
        let total = minutes * 60 + seconds + fraction
        return total.isFinite ? total : nil
    }

    /// Removes enhanced-LRC inline word timestamps (`<mm:ss.xx>`) while leaving
    /// ordinary angle brackets intact.
    private static func stripInlineTimestamps(from text: String) -> String {
        guard text.contains("<") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "<",
               let close = text[index...].firstIndex(of: ">"),
               parseTimestamp(text[text.index(after: index) ..< close]) != nil
            {
                index = text.index(after: close)
                continue
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }
}
