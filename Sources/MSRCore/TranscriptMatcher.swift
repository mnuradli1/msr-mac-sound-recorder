import Foundation

/// Text folded exactly like the search index (`SearchFolding.fold`), with
/// every folded byte mapped back to the UTF-8 range of the character that
/// produced it, so matches found in folded text can be shown (and replaced)
/// in the original text.
///
/// ASCII is folded byte by byte (A–Z lowered, each whitespace run one space),
/// as `FoldBuffer` does; every other character goes through
/// `SearchFolding.fold` one `Character` at a time (results are cached per
/// character), so the folded bytes equal `SearchFolding.fold(text)` (tested).
public struct FoldedTextMap: Sendable {
    /// `SearchFolding.fold(text)`.
    public let bytes: [UInt8]
    /// UTF-8 offset in the source of the character that produced byte `i`.
    private let sourceStart: [Int32]
    /// End (exclusive) of that character; for a space, the end of the whole whitespace run.
    private let sourceEnd: [Int32]

    public init(_ text: String) {
        var text = text
        let built = text.withUTF8 { Self.build($0) }
        bytes = built.bytes
        sourceStart = built.starts
        sourceEnd = built.ends
    }

    /// The source UTF-8 range covering folded bytes `range` (non-empty).
    public func sourceRange(of range: Range<Int>) -> Range<Int> {
        Int(sourceStart[range.lowerBound])..<Int(sourceEnd[range.upperBound - 1])
    }

    /// Whether folded byte `index` is the first one its source character produced.
    func startsCharacter(_ index: Int) -> Bool {
        index == 0 || sourceStart[index] != sourceStart[index - 1]
    }

    /// Whether folded byte `end - 1` is the last one its source character produced.
    func endsCharacter(_ end: Int) -> Bool {
        end == bytes.count || sourceStart[end] != sourceStart[end - 1]
    }

    private struct Built {
        var bytes: [UInt8] = []
        var starts: [Int32] = []
        var ends: [Int32] = []
    }

    private static func build(_ input: UnsafeBufferPointer<UInt8>) -> Built {
        var out = Built()
        let total = input.count
        out.bytes.reserveCapacity(total)
        out.starts.reserveCapacity(total)
        out.ends.reserveCapacity(total)
        var pendingSpace = false
        var spaceStart = 0
        var spaceEnd = 0
        var cache: [Character: [UInt8]] = [:]

        func noteSpace(_ start: Int, _ end: Int) {
            guard !out.bytes.isEmpty else { return }
            if !pendingSpace {
                pendingSpace = true
                spaceStart = start
            }
            spaceEnd = end
        }
        func append(_ byte: UInt8, _ start: Int, _ end: Int) {
            if pendingSpace {
                pendingSpace = false
                out.bytes.append(0x20)
                out.starts.append(Int32(spaceStart))
                out.ends.append(Int32(spaceEnd))
            }
            out.bytes.append(byte)
            out.starts.append(Int32(start))
            out.ends.append(Int32(end))
        }

        var index = 0
        while index < total {
            let byte = input[index]
            // ASCII not followed by a non-ASCII byte (which could be a combining mark).
            if byte < 0x80, index + 1 >= total || input[index + 1] < 0x80 {
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    noteSpace(index, index + 1)
                } else {
                    append(byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte, index, index + 1)
                }
                index += 1
                continue
            }
            // A non-ASCII run, starting with the ASCII character before it (if any).
            var end = index + 1
            while end < total, input[end] >= 0x80 { end += 1 }
            let run = String(decoding: UnsafeBufferPointer(rebasing: input[index..<end]), as: UTF8.self)
            var offset = index
            for character in run {
                let length = character.utf8.count
                let folded: [UInt8]
                if let cached = cache[character] {
                    folded = cached
                } else {
                    folded = SearchFolding.fold(String(character))
                    cache[character] = folded
                }
                if folded.isEmpty {
                    if character.isWhitespace { noteSpace(offset, offset + length) }
                } else {
                    for unit in folded where unit != 0x20 { append(unit, offset, offset + length) }
                }
                offset += length
            }
            index = end
        }
        return out
    }
}

/// Find options of the transcript find bar.
public struct TranscriptFindOptions: Equatable, Hashable, Sendable {
    /// Off (default): case- and diacritic-insensitive, folded like search.
    /// On: the exact characters.
    public var caseSensitive: Bool
    /// Only matches not preceded or followed by a letter, digit, mark or `_`.
    public var wholeWord: Bool

    public init(caseSensitive: Bool = false, wholeWord: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
    }
}

/// What to highlight in a transcript: the sidebar search (every occurrence of
/// every token, folded like the search index) or the find bar's phrase.
public enum TranscriptPattern: Equatable, Hashable, Sendable {
    case search(String)
    case find(String, TranscriptFindOptions)

    public var isEmpty: Bool {
        switch self {
        case let .search(query): RecordingSearchQuery(query).isEmpty
        case let .find(term, _): term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// One match in Read mode: `range` is a UTF-8 offset range in the text of
/// segment `segment`.
public struct TranscriptMatch: Equatable, Hashable, Sendable {
    public let segment: Int
    public let range: Range<Int>

    public init(segment: Int, range: Range<Int>) {
        self.segment = segment
        self.range = range
    }
}

public struct TranscriptReplaceResult: Equatable, Sendable {
    public let text: String
    /// How many matches were replaced.
    public let count: Int

    public init(text: String, count: Int) {
        self.text = text
        self.count = count
    }
}

/// Pure matching, highlighting and replacing for the Notes tab. Ranges are
/// UTF-8 offset ranges in the text they were computed for.
public enum TranscriptMatcher {
    // MARK: Search highlighting

    /// Every occurrence of every token of `query` in `text`, folded like the
    /// search index (case- and diacritic-insensitive), widened to whole
    /// characters, sorted, overlapping ranges merged.
    public static func searchRanges(in text: String, query: RecordingSearchQuery) -> [Range<Int>] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        let map = FoldedTextMap(text)
        var found: [Range<Int>] = []
        map.bytes.withUnsafeBufferPointer { haystack in
            for token in query.tokens {
                for start in occurrences(of: token, in: haystack, overlapping: true) {
                    found.append(map.sourceRange(of: start..<(start + token.count)))
                }
            }
        }
        return merged(found)
    }

    // MARK: Find

    /// Non-overlapping matches of `term`, left to right. Case-insensitive
    /// (default) folds like search, so whitespace runs match any whitespace run.
    public static func findRanges(in text: String, term: String, options: TranscriptFindOptions) -> [Range<Int>] {
        guard !text.isEmpty, !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let map = options.caseSensitive ? nil : FoldedTextMap(text)
        var text = text
        return text.withUTF8 { source in
            guard let map else {
                return literalRanges(of: Array(term.utf8), in: source, wholeWord: options.wholeWord)
            }
            return foldedRanges(of: SearchFolding.fold(term), in: map, source: source, wholeWord: options.wholeWord)
        }
    }

    /// Read-mode matches: `pattern` in each of `segmentTexts`, in order.
    public static func matches(in segmentTexts: [String], pattern: TranscriptPattern) -> [TranscriptMatch] {
        guard !pattern.isEmpty else { return [] }
        var result: [TranscriptMatch] = []
        switch pattern {
        case let .search(query):
            let parsed = RecordingSearchQuery(query)
            for (index, text) in segmentTexts.enumerated() {
                for range in searchRanges(in: text, query: parsed) {
                    result.append(TranscriptMatch(segment: index, range: range))
                }
            }
        case let .find(term, options):
            for (index, text) in segmentTexts.enumerated() {
                for range in findRanges(in: text, term: term, options: options) {
                    result.append(TranscriptMatch(segment: index, range: range))
                }
            }
        }
        return result
    }

    // MARK: Replace

    /// The find matches that may be replaced: those not touching a speaker
    /// label line (`Speaker 1:`, `[00:01:02] Adli:`, the first line of a block).
    public static func editableRanges(in text: String, term: String, options: TranscriptFindOptions) -> [Range<Int>] {
        let ranges = findRanges(in: text, term: term, options: options)
        guard !ranges.isEmpty else { return [] }
        let protected = speakerLabelLineRanges(in: text)
        guard !protected.isEmpty else { return ranges }
        var cursor = 0
        return ranges.filter { range in
            while cursor < protected.count, protected[cursor].upperBound <= range.lowerBound { cursor += 1 }
            guard cursor < protected.count else { return true }
            return !protected[cursor].overlaps(range)
        }
    }

    /// Replaces every editable match (`editableRanges`) in one pass.
    public static func replacingAll(
        in text: String,
        term: String,
        with replacement: String,
        options: TranscriptFindOptions
    ) -> TranscriptReplaceResult {
        let ranges = editableRanges(in: text, term: term, options: options)
        return TranscriptReplaceResult(text: replacing(ranges, in: text, with: replacement), count: ranges.count)
    }

    /// Replaces editable match number `index` (0-based); `nil` when there is none.
    public static func replacing(
        matchAt index: Int,
        in text: String,
        term: String,
        with replacement: String,
        options: TranscriptFindOptions
    ) -> TranscriptReplaceResult? {
        let ranges = editableRanges(in: text, term: term, options: options)
        guard ranges.indices.contains(index) else { return nil }
        return TranscriptReplaceResult(text: replacing([ranges[index]], in: text, with: replacement), count: 1)
    }

    /// UTF-8 ranges of speaker label lines: the first line of each block
    /// (blocks are separated by a blank line) when `TranscriptParser` reads it
    /// as a label. Sorted.
    public static func speakerLabelLineRanges(in text: String) -> [Range<Int>] {
        var text = text
        return text.withUTF8 { bytes in
            var result: [Range<Int>] = []
            var lineStart = 0
            var blockStart = true
            let total = bytes.count
            while lineStart <= total {
                var lineEnd = lineStart
                while lineEnd < total, bytes[lineEnd] != 0x0A { lineEnd += 1 }
                var contentEnd = lineEnd
                if contentEnd > lineStart, bytes[contentEnd - 1] == 0x0D { contentEnd -= 1 }
                // Last non-whitespace byte, for a cheap "ends with ':'" pre-check.
                var last = contentEnd
                while last > lineStart, bytes[last - 1] == 0x20 || bytes[last - 1] == 0x09 { last -= 1 }
                if contentEnd == lineStart {
                    blockStart = true
                } else if last > lineStart {
                    if blockStart, bytes[last - 1] == 0x3A {
                        let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[lineStart..<contentEnd]), as: UTF8.self)
                        if TranscriptParser.speakerLabel(line) != nil {
                            result.append(lineStart..<contentEnd)
                        }
                    }
                    blockStart = false
                }
                lineStart = lineEnd + 1
            }
            return result
        }
    }

    /// `text` with each of `ranges` (sorted, non-overlapping UTF-8 ranges) replaced.
    public static func replacing(_ ranges: [Range<Int>], in text: String, with replacement: String) -> String {
        guard !ranges.isEmpty else { return text }
        var text = text
        let insert = Array(replacement.utf8)
        return text.withUTF8 { source in
            var out: [UInt8] = []
            out.reserveCapacity(source.count + ranges.count * max(0, insert.count))
            var cursor = 0
            for range in ranges {
                out.append(contentsOf: UnsafeBufferPointer(rebasing: source[cursor..<range.lowerBound]))
                out.append(contentsOf: insert)
                cursor = range.upperBound
            }
            out.append(contentsOf: UnsafeBufferPointer(rebasing: source[cursor..<source.count]))
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: Helpers

    /// Sorted, with overlapping or touching ranges joined.
    static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var result: [Range<Int>] = []
        for range in sorted {
            if let last = result.last, range.lowerBound <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Start offsets of `needle` in `haystack`.
    private static func occurrences(of needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, overlapping: Bool) -> [Int] {
        guard !needle.isEmpty, haystack.count >= needle.count, let base = haystack.baseAddress else { return [] }
        var result: [Int] = []
        needle.withUnsafeBufferPointer { pattern in
            var position = 0
            while position + pattern.count <= haystack.count,
                  let hit = memmem(base + position, haystack.count - position, pattern.baseAddress, pattern.count) {
                let offset = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                result.append(offset)
                position = offset + (overlapping ? 1 : pattern.count)
            }
        }
        return result
    }

    private static func foldedRanges(
        of needle: [UInt8],
        in map: FoldedTextMap,
        source: UnsafeBufferPointer<UInt8>,
        wholeWord: Bool
    ) -> [Range<Int>] {
        guard !needle.isEmpty else { return [] }
        var result: [Range<Int>] = []
        map.bytes.withUnsafeBufferPointer { haystack in
            var nextAllowed = 0
            for start in occurrences(of: needle, in: haystack, overlapping: true) where start >= nextAllowed {
                let end = start + needle.count
                // Never a part of one character ("ß" folds to "ss").
                guard map.startsCharacter(start), map.endsCharacter(end) else { continue }
                let range = map.sourceRange(of: start..<end)
                if wholeWord, !isWordBoundary(range, in: source) { continue }
                result.append(range)
                nextAllowed = end
            }
        }
        return result
    }

    private static func literalRanges(of needle: [UInt8], in source: UnsafeBufferPointer<UInt8>, wholeWord: Bool) -> [Range<Int>] {
        guard !needle.isEmpty else { return [] }
        var result: [Range<Int>] = []
        var nextAllowed = 0
        for start in occurrences(of: needle, in: source, overlapping: true) where start >= nextAllowed {
            let range = start..<(start + needle.count)
            // A combining mark right after the match belongs to its last character.
            if let next = scalar(at: range.upperBound, in: source), isMark(next) { continue }
            if wholeWord, !isWordBoundary(range, in: source) { continue }
            result.append(range)
            nextAllowed = range.upperBound
        }
        return result
    }

    private static func isWordBoundary(_ range: Range<Int>, in source: UnsafeBufferPointer<UInt8>) -> Bool {
        if let before = scalar(endingAt: range.lowerBound, in: source), isWordScalar(before) { return false }
        if let after = scalar(at: range.upperBound, in: source), isWordScalar(after) { return false }
        return true
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil || isMark(scalar)
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    /// The scalar starting at byte `offset`.
    private static func scalar(at offset: Int, in source: UnsafeBufferPointer<UInt8>) -> Unicode.Scalar? {
        guard offset >= 0, offset < source.count else { return nil }
        var end = offset + 1
        while end < source.count, end - offset < 4, source[end] & 0xC0 == 0x80 { end += 1 }
        return String(decoding: UnsafeBufferPointer(rebasing: source[offset..<end]), as: UTF8.self).unicodeScalars.first
    }

    /// The scalar ending just before byte `offset`.
    private static func scalar(endingAt offset: Int, in source: UnsafeBufferPointer<UInt8>) -> Unicode.Scalar? {
        guard offset > 0, offset <= source.count else { return nil }
        var start = offset - 1
        while start > 0, offset - start < 4, source[start] & 0xC0 == 0x80 { start -= 1 }
        return String(decoding: UnsafeBufferPointer(rebasing: source[start..<offset]), as: UTF8.self).unicodeScalars.first
    }
}
