import Foundation
import Testing
@testable import MSRCore

/// Search highlighting, find and replace in transcripts (#14, #15).
@Suite("Transcript matcher")
struct TranscriptMatcherTests {
    /// The substrings of `text` at UTF-8 offset `ranges`.
    private func strings(_ ranges: [Range<Int>], in text: String) -> [String] {
        let bytes = Array(text.utf8)
        return ranges.map { String(decoding: bytes[$0], as: UTF8.self) }
    }

    // MARK: Folding

    @Test(arguments: [
        "Rapat koordinasi hari Senin membahas anggaran.",
        "Café crème, naïve résumé — ÉLAN über Straße",
        "Decomposed: e\u{301}te\u{301} and Cafe\u{301}!",
        "  leading\t\ttabs\n\nand   runs  \u{00A0}nbsp\u{2003}em ",
        "Speaker 1:\nHalo semua.\n\n[00:01:02] Adli:\nTerima kasih 👍🏽 ok",
        "日本語のテキスト と English",
        "İstanbul DİKKAT ı i I",
        ""
    ])
    func foldedBytesEqualTheSearchIndexFolding(_ text: String) {
        #expect(FoldedTextMap(text).bytes == SearchFolding.fold(text))
    }

    @Test func foldedBytesMapBackToWholeCharacters() {
        let text = "Résumé  ÉTÉ"
        let map = FoldedTextMap(text)
        #expect(String(decoding: map.bytes, as: UTF8.self) == "resume ete")
        // "é" (2 UTF-8 bytes) folds to "e" (1 byte) and maps back to both bytes.
        #expect(strings([map.sourceRange(of: 0..<6)], in: text) == ["Résumé"])
        // The one folded space stands for the whole two-space run.
        #expect(strings([map.sourceRange(of: 6..<7)], in: text) == ["  "])
        #expect(strings([map.sourceRange(of: 7..<10)], in: text) == ["ÉTÉ"])
    }

    // MARK: Search highlighting

    @Test func searchHighlightsEveryTokenCaseAndDiacriticInsensitive() {
        let text = "Rapat anggaran: CAFÉ dibuka. Kafe dan café, lalu rapat lagi."
        let ranges = TranscriptMatcher.searchRanges(in: text, query: RecordingSearchQuery("cafe RAPAT"))
        #expect(strings(ranges, in: text) == ["Rapat", "CAFÉ", "café", "rapat"])
    }

    @Test func searchMatchesDecomposedDiacriticsAsWholeCharacters() {
        let text = "Cafe\u{301} buka"
        let ranges = TranscriptMatcher.searchRanges(in: text, query: RecordingSearchQuery("café"))
        #expect(strings(ranges, in: text) == ["Cafe\u{301}"])
    }

    @Test func overlappingTokensMergeIntoOneHighlight() {
        let text = "membahas pembahasan"
        // "bahas" and "ahasan" overlap inside "pembahasan"; "mem" touches "bahas".
        let ranges = TranscriptMatcher.searchRanges(in: text, query: RecordingSearchQuery("bahas ahasan mem"))
        #expect(strings(ranges, in: text) == ["membahas", "bahasan"])
        // Overlapping occurrences of one token ("aa" in "aaa") are one highlight.
        #expect(strings(TranscriptMatcher.searchRanges(in: "aaa b", query: RecordingSearchQuery("aa")), in: "aaa b") == ["aaa"])
    }

    @Test func multiTokenQueryHighlightsEachTokenAndPhrasesAcrossWhitespace() {
        let text = "The release plan.\nRelease notes ready; the plan is final."
        let ranges = TranscriptMatcher.searchRanges(in: text, query: RecordingSearchQuery("release   plan"))
        #expect(strings(ranges, in: text) == ["release", "plan", "Release", "plan"])
    }

    @Test func emptyQueryOrTextHasNoMatches() {
        #expect(TranscriptMatcher.searchRanges(in: "anything", query: RecordingSearchQuery("   ")).isEmpty)
        #expect(TranscriptMatcher.searchRanges(in: "", query: RecordingSearchQuery("a")).isEmpty)
        #expect(TranscriptMatcher.findRanges(in: "anything", term: " \n", options: .init()).isEmpty)
        #expect(TranscriptMatcher.matches(in: ["a"], pattern: .search("")).isEmpty)
    }

    @Test func segmentMatchesKeepTheSegmentIndex() {
        let segments = ["Halo semua.", "Tidak ada.", "Semua setuju, SEMUA!"]
        let matches = TranscriptMatcher.matches(in: segments, pattern: .search("semua"))
        #expect(matches.map(\.segment) == [0, 2, 2])
        let found = TranscriptMatcher.matches(in: segments, pattern: .find("semua", .init(caseSensitive: true)))
        #expect(found.map(\.segment) == [0])
    }

    // MARK: Find

    @Test func findIsCaseAndDiacriticInsensitiveByDefault() {
        let text = "Résumé, resume, RESUME and résumés."
        let ranges = TranscriptMatcher.findRanges(in: text, term: "resume", options: .init())
        #expect(strings(ranges, in: text) == ["Résumé", "resume", "RESUME", "résumé"])
    }

    @Test func caseSensitiveFindIsExact() {
        let text = "Résumé, resume, RESUME and résumés."
        let ranges = TranscriptMatcher.findRanges(in: text, term: "résumé", options: .init(caseSensitive: true))
        #expect(strings(ranges, in: text) == ["résumé"])
        // A combining mark after the match belongs to the match's last character.
        let decomposed = "Cafe\u{301} Cafe"
        #expect(strings(TranscriptMatcher.findRanges(in: decomposed, term: "Cafe", options: .init(caseSensitive: true)), in: decomposed) == ["Cafe"])
        #expect(TranscriptMatcher.findRanges(in: decomposed, term: "Cafe", options: .init(caseSensitive: true)).first?.lowerBound == 7)
    }

    @Test func wholeWordRespectsIndonesianAndEnglishBoundaries() {
        let indonesian = "Kami berjalan; jalan-jalan ke Jalan Sudirman, jalanan macet, jalan_tol."
        let whole = TranscriptMatcher.findRanges(in: indonesian, term: "jalan", options: .init(wholeWord: true))
        #expect(strings(whole, in: indonesian) == ["jalan", "jalan", "Jalan"])
        let any = TranscriptMatcher.findRanges(in: indonesian, term: "jalan", options: .init())
        #expect(any.count == 6)

        let anak = "anak-anak dan beranak"
        #expect(strings(TranscriptMatcher.findRanges(in: anak, term: "anak", options: .init(wholeWord: true)), in: anak) == ["anak", "anak"])

        let english = "The cat scattered; cat's toy, CAT, concat, cat2"
        let cats = TranscriptMatcher.findRanges(in: english, term: "cat", options: .init(wholeWord: true))
        #expect(strings(cats, in: english) == ["cat", "cat", "CAT"])
        // Accented neighbours are letters too.
        #expect(TranscriptMatcher.findRanges(in: "écat caté", term: "cat", options: .init(wholeWord: true)).isEmpty)
    }

    @Test func overlappingFindMatchesDoNotOverlap() {
        let text = "aaaa"
        #expect(TranscriptMatcher.findRanges(in: text, term: "aa", options: .init()) == [0..<2, 2..<4])
        #expect(TranscriptMatcher.findRanges(in: text, term: "aa", options: .init(caseSensitive: true)) == [0..<2, 2..<4])
        // A rejected whole-word candidate does not hide a later overlapping one.
        #expect(strings(TranscriptMatcher.findRanges(in: "xab ab", term: "ab", options: .init(wholeWord: true)), in: "xab ab") == ["ab"])
    }

    @Test func foldedFindNeverMatchesPartOfOneCharacter() {
        // "ß" folds to "ss": a search for "s" must not match half of it.
        let text = "Straße so"
        let ranges = TranscriptMatcher.findRanges(in: text, term: "s", options: .init())
        #expect(strings(ranges, in: text) == ["S", "s"])
    }

    @Test func phraseFindMatchesAnyWhitespaceRun() {
        let text = "Pak  Budi\nSantoso hadir"
        let ranges = TranscriptMatcher.findRanges(in: text, term: "budi santoso", options: .init())
        #expect(strings(ranges, in: text) == ["Budi\nSantoso"])
    }

    // MARK: Replace

    private static let labelled = """
    [00:00] Adli:
    Adli membuka rapat. Rapat dimulai.

    Speaker 2:
    Terima kasih Adli. Adli's plan is good.

    [00:00:41] Adli:
    Oke.
    """

    @Test func speakerLabelLinesAreFound() {
        let ranges = TranscriptMatcher.speakerLabelLineRanges(in: Self.labelled)
        #expect(strings(ranges, in: Self.labelled) == ["[00:00] Adli:", "Speaker 2:", "[00:00:41] Adli:"])
        // A colon line inside a block, or a sentence, is not a label.
        let text = "Adli:\nNote: this\nAgenda:\n\nThis is a sentence, really:\nyes"
        #expect(strings(TranscriptMatcher.speakerLabelLineRanges(in: text), in: text) == ["Adli:"])
        // CRLF and blank lines with only spaces between blocks.
        let crlf = "A:\r\nhi\r\n\r\nB:\r\nyo"
        #expect(strings(TranscriptMatcher.speakerLabelLineRanges(in: crlf), in: crlf) == ["A:", "B:"])
    }

    @Test func replaceAllLeavesSpeakerLabelLinesAlone() {
        let result = TranscriptMatcher.replacingAll(in: Self.labelled, term: "Adli", with: "Budi", options: .init())
        #expect(result.count == 3)
        #expect(result.text == """
        [00:00] Adli:
        Budi membuka rapat. Rapat dimulai.

        Speaker 2:
        Terima kasih Budi. Budi's plan is good.

        [00:00:41] Adli:
        Oke.
        """)
        // A term that only occurs in labels changes nothing.
        let none = TranscriptMatcher.replacingAll(in: Self.labelled, term: "Speaker 2", with: "X", options: .init())
        #expect(none.count == 0)
        #expect(none.text == Self.labelled)
    }

    @Test func replaceAllHandlesCaseOptions() {
        let text = "Rapat, rapat, RAPAT."
        let folded = TranscriptMatcher.replacingAll(in: text, term: "rapat", with: "pertemuan", options: .init())
        #expect(folded == TranscriptReplaceResult(text: "pertemuan, pertemuan, pertemuan.", count: 3))
        let exact = TranscriptMatcher.replacingAll(in: text, term: "rapat", with: "pertemuan", options: .init(caseSensitive: true))
        #expect(exact == TranscriptReplaceResult(text: "Rapat, pertemuan, RAPAT.", count: 1))
    }

    @Test func replaceAllWholeWordAndEmptyReplacement() {
        let text = "di rumah, dia di sini, dibawa"
        let result = TranscriptMatcher.replacingAll(in: text, term: "di", with: "", options: .init(wholeWord: true))
        #expect(result == TranscriptReplaceResult(text: " rumah, dia  sini, dibawa", count: 2))
        let english = "the theme of the day"
        #expect(TranscriptMatcher.replacingAll(in: english, term: "the", with: "a", options: .init(wholeWord: true)).text == "a theme of a day")
    }

    @Test func replaceAllWithOverlappingMatchesAndReplacementContainingTheTerm() {
        #expect(TranscriptMatcher.replacingAll(in: "aaaa", term: "aa", with: "b", options: .init()).text == "bb")
        #expect(TranscriptMatcher.replacingAll(in: "aaa", term: "aa", with: "b", options: .init()).text == "ba")
        // The replacement is not searched again.
        #expect(TranscriptMatcher.replacingAll(in: "cat cat", term: "cat", with: "cats", options: .init()) == TranscriptReplaceResult(text: "cats cats", count: 2))
    }

    @Test func replaceOneReplacesOnlyThatMatch() {
        let text = "one two one two one"
        let second = TranscriptMatcher.replacing(matchAt: 1, in: text, term: "one", with: "1", options: .init())
        #expect(second == TranscriptReplaceResult(text: "one two 1 two one", count: 1))
        #expect(TranscriptMatcher.replacing(matchAt: 3, in: text, term: "one", with: "1", options: .init()) == nil)
        // Label lines are skipped when counting.
        let labelled = TranscriptMatcher.replacing(matchAt: 0, in: Self.labelled, term: "adli", with: "Budi", options: .init())
        #expect(labelled?.text.hasPrefix("[00:00] Adli:\nBudi membuka") == true)
    }

    @Test func replaceAllKeepsReadModeSegmentsInStep() {
        let saved = [
            TranscriptSegment(speaker: "Speaker 1", startTime: 0, text: "We review the relase plan."),
            TranscriptSegment(speaker: "Speaker 2", startTime: 4, text: "The relase is Friday.")
        ]
        let transcript = "[00:00] Speaker 1:\nWe review the relase plan.\n\n[00:04] Speaker 2:\nThe relase is Friday."
        let result = TranscriptMatcher.replacingAll(in: transcript, term: "relase", with: "release", options: .init())
        #expect(result.count == 2)
        let readable = TranscriptParser.readableTranscript(saved: saved, transcript: result.text)
        #expect(readable.isEdited)
        #expect(readable.segments.map(\.speaker) == ["Speaker 1", "Speaker 2"])
        #expect(readable.segments.map(\.text) == ["We review the release plan.", "The release is Friday."])
    }

    // MARK: Performance

    /// A 5-hour transcript is about 300,000 characters; matching must stay far
    /// below a frame budget (target < 30 ms in release; the assertion leaves a
    /// wide margin for debug builds and busy CI machines).
    @Test func longTranscriptMatchesQuickly() {
        let lines = [
            "Speaker 1:\nBaik, kita mulai rapat koordinasi anggaran untuk kuartal berikutnya.",
            "Speaker 2:\nThe release plan depends on the café vendor and the résumé review.",
            "[01:02:03] Adli:\nSaya setuju, tetapi jadwal pengiriman harus dipastikan minggu ini."
        ]
        var text = ""
        var index = 0
        while text.utf8.count < 300_000 {
            text += lines[index % lines.count] + "\n\n"
            index += 1
        }
        let segments = TranscriptParser.untimedSegments(from: text).map(\.text)
        let clock = ContinuousClock()

        var searchCount = 0
        let search = clock.measure {
            searchCount = TranscriptMatcher.matches(in: segments, pattern: .search("cafe anggaran")).count
        }
        var findCount = 0
        let find = clock.measure {
            findCount = TranscriptMatcher.findRanges(in: text, term: "release plan", options: .init(wholeWord: true)).count
        }
        var replaced = 0
        let replace = clock.measure {
            replaced = TranscriptMatcher.replacingAll(in: text, term: "rapat", with: "pertemuan", options: .init()).count
        }
        #expect(searchCount > 2_000)
        #expect(findCount > 1_000)
        #expect(replaced > 1_000)
        #expect(search < .milliseconds(300), "search highlight took \(search)")
        #expect(find < .milliseconds(300), "find took \(find)")
        #expect(replace < .milliseconds(300), "replace all took \(replace)")
    }
}
