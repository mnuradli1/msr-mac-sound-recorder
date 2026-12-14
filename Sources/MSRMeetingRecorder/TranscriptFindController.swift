import AppKit
import Combine
import Foundation
import MSRCore

/// Search highlighting (#14) and find & replace (#15) for the Notes tab.
///
/// Matches are computed off the main actor, debounced, and cached per
/// (recording, transcript text, Read-mode segments, pattern): views only read
/// the published results, never match during a render.
@MainActor
final class TranscriptFindController: ObservableObject {
    enum BarMode: Equatable {
        case find
        case replace
    }

    /// One replace (or Replace All) that "Undo Replace" can take back.
    struct ReplaceRecord: Equatable {
        let recordingID: UUID
        let previousText: String
        let resultText: String
        let count: Int
    }

    struct ScrollRequest: Equatable {
        let segment: Int
        let serial: Int
    }

    /// `nil`: the find bar is closed.
    @Published var barMode: BarMode?
    @Published var findText = ""
    @Published var replaceText = ""
    @Published var caseSensitive = false
    @Published var wholeWord = false
    /// Mirrors the Notes tab's Read/Edit switch (set by the panel).
    @Published var isEditMode = false

    /// Read mode: matches in `readModeSegments` order.
    @Published private(set) var readMatches: [TranscriptMatch] = []
    /// Read mode: `readMatches` grouped by segment (index into `readMatches` of each).
    @Published private(set) var readMatchesBySegment: [Int: [Int]] = [:]
    /// Edit mode: replaceable matches in `transcriptText` (UTF-8 ranges).
    @Published private(set) var editRanges: [Range<Int>] = []
    @Published private(set) var currentIndex = 0
    @Published private(set) var scrollRequest: ScrollRequest?
    /// A speaker label of the Read-mode segments that equals the find text.
    @Published private(set) var matchingSpeakerLabel: String?
    @Published private(set) var isReplacing = false
    @Published private(set) var lastReplace: ReplaceRecord?
    /// Bumped to move keyboard focus to the find field.
    @Published private(set) var focusRequest = 0

    private weak var owner: AppViewModel?
    private var cancellables = Set<AnyCancellable>()
    private var computeTask: Task<Void, Never>?
    private var lastKey: Key?
    private var scrollSerial = 0

    private struct Key: Equatable {
        let recordingID: UUID?
        let pattern: TranscriptPattern?
        let segments: [String]
        let text: String
    }

    private struct Result: Sendable {
        let readMatches: [TranscriptMatch]
        let editRanges: [Range<Int>]
    }

    init(owner: AppViewModel) {
        self.owner = owner
        let triggers: [AnyPublisher<Void, Never>] = [
            owner.$transcriptText.map { _ in () }.eraseToAnyPublisher(),
            owner.$transcriptSegments.map { _ in () }.eraseToAnyPublisher(),
            owner.$recordingSearchQuery.map { _ in () }.eraseToAnyPublisher(),
            owner.$selectedRecording.map { _ in () }.eraseToAnyPublisher(),
            $findText.map { _ in () }.eraseToAnyPublisher(),
            $caseSensitive.map { _ in () }.eraseToAnyPublisher(),
            $wholeWord.map { _ in () }.eraseToAnyPublisher(),
            $barMode.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(triggers)
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] in self?.recompute() }
            .store(in: &cancellables)
    }

    // MARK: State

    var options: TranscriptFindOptions {
        TranscriptFindOptions(caseSensitive: caseSensitive, wholeWord: wholeWord)
    }

    var isBarOpen: Bool { barMode != nil }

    private var trimmedFind: String { findText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What is highlighted: the find bar's text when the bar is open and has
    /// one, else the sidebar search.
    var activePattern: TranscriptPattern? {
        if barMode != nil, !trimmedFind.isEmpty { return .find(findText, options) }
        guard let owner, owner.isSearchingRecordings else { return nil }
        return .search(owner.recordingSearchQuery)
    }

    /// Matches in the visible mode (Edit mode counts only find-bar matches).
    var matchCount: Int { isEditMode ? editRanges.count : readMatches.count }
    var hasMatches: Bool { matchCount > 0 }
    /// Highlighting or a find is active for the selected recording.
    var isActive: Bool { activePattern != nil && owner?.selectedRecording != nil }

    /// "3 of 12 matches", "No matches", or `nil` when nothing is searched.
    var countText: String? {
        guard let owner, activePattern != nil else { return nil }
        if isEditMode, barMode == nil { return nil }
        guard matchCount > 0 else { return owner.L("No matches") }
        return owner.L("%@ of %@ matches", "\(min(currentIndex, matchCount - 1) + 1)", "\(matchCount)")
    }

    /// Replace needs a transcript and no transcription or summary in progress
    /// for this recording (they would overwrite the text).
    var canReplace: Bool {
        guard let owner, owner.selectedRecording != nil, owner.hasTranscript else { return false }
        return !owner.isPrimaryActionBusy && !isReplacing
    }

    var canUndoReplace: Bool {
        guard let record = lastReplace, let owner, canReplace else { return false }
        return owner.selectedRecording?.id == record.recordingID && owner.transcriptText == record.resultText
    }

    // MARK: Bar

    /// Opens the bar (Recording → Find in Transcript… / Find and Replace…).
    func open(_ mode: BarMode) {
        guard let owner, owner.selectedRecording != nil else { return }
        owner.selectedDetailTab = .notes
        barMode = mode
        focusRequest &+= 1
    }

    func close() {
        barMode = nil
        lastReplace = nil
    }

    // MARK: Navigation

    func next() { move(by: 1) }
    func previous() { move(by: -1) }

    private func move(by step: Int) {
        let count = matchCount
        guard count > 0 else { return }
        currentIndex = ((min(currentIndex, count - 1) + step) % count + count) % count
        reveal()
    }

    /// Scrolls Read mode to the current match, or selects it in the editor.
    func reveal() {
        if isEditMode {
            guard let owner, editRanges.indices.contains(currentIndex) else { return }
            TranscriptEditorLocator.select(editRanges[currentIndex], in: owner.transcriptText)
        } else {
            guard readMatches.indices.contains(currentIndex) else { return }
            scrollSerial &+= 1
            scrollRequest = ScrollRequest(segment: readMatches[currentIndex].segment, serial: scrollSerial)
        }
    }

    /// The segment of the current match (for "Jump to audio").
    var currentSegment: TranscriptSegment? {
        guard !isEditMode, let owner, readMatches.indices.contains(currentIndex) else { return nil }
        let segments = owner.readModeSegments
        let index = readMatches[currentIndex].segment
        return segments.indices.contains(index) ? segments[index] : nil
    }

    /// Seeks playback to the current match's segment (starts playback).
    func jumpToAudio() {
        guard let owner, let segment = currentSegment, segment.startTime != nil else { return }
        owner.jumpToTranscriptSegment(segment)
    }

    // MARK: Replace

    /// Replaces the current match (Edit mode).
    func replaceCurrent() {
        guard canReplace, editRanges.indices.contains(currentIndex) else { return }
        let index = currentIndex
        let term = findText
        let replacement = replaceText
        let options = options
        run { text in
            TranscriptMatcher.replacing(matchAt: index, in: text, term: term, with: replacement, options: options)
        }
    }

    /// Replaces every match in one pass off the main actor, applied once.
    func replaceAll() {
        guard canReplace, !trimmedFind.isEmpty else { return }
        let term = findText
        let replacement = replaceText
        let options = options
        run { text in
            TranscriptMatcher.replacingAll(in: text, term: term, with: replacement, options: options)
        }
    }

    /// Takes back the last replace when the text has not changed since.
    func undoReplace() {
        guard canUndoReplace, let owner, let record = lastReplace else { return }
        lastReplace = nil
        owner.transcriptText = record.previousText
        owner.scheduleTranscriptAutosave()
        owner.statusMessage = owner.L("Replace undone")
    }

    /// Renames the speaker whose label is the find text (Read-mode segments)
    /// to the replacement, everywhere (`renameSpeaker`).
    func renameSpeakerInstead() {
        guard let owner, let label = matchingSpeakerLabel else { return }
        owner.renameSpeaker(label: label, to: replaceText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func run(_ transform: @escaping @Sendable (String) -> TranscriptReplaceResult?) {
        guard let owner, let recordingID = owner.selectedRecording?.id else { return }
        let snapshot = owner.transcriptText
        isReplacing = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { transform(snapshot) }.value
            guard let self else { return }
            self.isReplacing = false
            guard let owner = self.owner else { return }
            guard owner.selectedRecording?.id == recordingID, owner.transcriptText == snapshot else {
                owner.statusMessage = owner.L("The transcript changed; nothing was replaced.")
                return
            }
            guard let result, result.count > 0 else {
                owner.statusMessage = owner.L("No matches")
                return
            }
            self.lastReplace = ReplaceRecord(recordingID: recordingID, previousText: snapshot, resultText: result.text, count: result.count)
            owner.transcriptText = result.text
            owner.scheduleTranscriptAutosave()
            owner.statusMessage = result.count == 1
                ? owner.L("Replaced 1 match")
                : owner.L("Replaced %@ matches", "\(result.count)")
            self.recompute()
        }
    }

    // MARK: Matching

    /// Recomputes the matches when an input changed (debounced trigger).
    func recompute() {
        guard let owner else { return }
        let pattern = owner.selectedRecording == nil ? nil : activePattern
        let segments = owner.readModeSegments
        let key = Key(
            recordingID: owner.selectedRecording?.id,
            pattern: pattern,
            segments: segments.map(\.text),
            text: owner.transcriptText
        )
        guard key != lastKey else { return }
        let patternChanged = key.pattern != lastKey?.pattern || key.recordingID != lastKey?.recordingID
        lastKey = key
        computeTask?.cancel()

        let label = trimmedFind
        matchingSpeakerLabel = barMode != nil && !label.isEmpty && segments.contains { $0.speaker == label } ? label : nil

        guard let pattern else {
            apply(Result(readMatches: [], editRanges: []), resetIndex: true)
            return
        }
        computeTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.compute(pattern: pattern, segments: key.segments, text: key.text)
            }.value
            guard !Task.isCancelled, let self, self.lastKey == key else { return }
            self.apply(result, resetIndex: patternChanged)
        }
    }

    nonisolated private static func compute(pattern: TranscriptPattern, segments: [String], text: String) -> Result {
        let read = TranscriptMatcher.matches(in: segments, pattern: pattern)
        var edit: [Range<Int>] = []
        if case let .find(term, options) = pattern {
            edit = TranscriptMatcher.editableRanges(in: text, term: term, options: options)
        }
        return Result(readMatches: read, editRanges: edit)
    }

    private func apply(_ result: Result, resetIndex: Bool) {
        readMatches = result.readMatches
        var bySegment: [Int: [Int]] = [:]
        for (index, match) in result.readMatches.enumerated() {
            bySegment[match.segment, default: []].append(index)
        }
        readMatchesBySegment = bySegment
        editRanges = result.editRanges
        if resetIndex {
            currentIndex = 0
            if hasMatches, !isEditMode { reveal() }
        } else if currentIndex >= max(1, matchCount) {
            currentIndex = max(0, matchCount - 1)
        }
    }
}

/// Finds the Notes tab's transcript editor (an `NSTextView` holding exactly
/// the transcript text) to select and show a match in Edit mode.
@MainActor
enum TranscriptEditorLocator {
    static func select(_ range: Range<Int>, in text: String) {
        let utf8 = text.utf8
        guard range.upperBound <= utf8.count,
              let window = MainWindowLocator.existing(),
              let root = window.contentView,
              let textView = find(in: root, text: text) else { return }
        let lower = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
        let upper = utf8.index(utf8.startIndex, offsetBy: range.upperBound)
        let selection = NSRange(lower..<upper, in: text)
        textView.setSelectedRange(selection)
        textView.scrollRangeToVisible(selection)
        textView.showFindIndicator(for: selection)
    }

    private static func find(in view: NSView, text: String) -> NSTextView? {
        if let textView = view as? NSTextView, textView.isEditable, textView.string == text { return textView }
        for subview in view.subviews {
            if let found = find(in: subview, text: text) { return found }
        }
        return nil
    }
}
