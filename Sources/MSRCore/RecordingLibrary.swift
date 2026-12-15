import Foundation
import os

/// Library diagnostics (journal replay, metadata recovery); never user content beyond file names.
enum LibraryLog {
    private static let logger = Logger(subsystem: "app.msr.MSRMeetingRecorder", category: "library")

    static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }
}

public enum RecordingLibraryError: Error, LocalizedError, Equatable {
    case audioMissing(String)
    case unsupportedAudioType(String)
    case duplicateRecordingID(UUID)
    case invalidMetadata(String)
    case recordingNotFound(UUID)
    case speakerNotFound(String)
    case speakerNameInUse(String)
    /// "Delete Audio, Keep Notes" needs a non-empty transcript: without one the
    /// recording would keep nothing worth keeping.
    case transcriptRequiredToRemoveAudio

    public var errorDescription: String? {
        switch self {
        case let .audioMissing(name): "The audio file is missing: \(name)"
        case let .unsupportedAudioType(ext): "Only WAV, MP3, and M4A files can be imported (received .\(ext))."
        case let .duplicateRecordingID(id): "A recording with ID \(id.uuidString) already exists."
        case let .invalidMetadata(message): message
        case .recordingNotFound: "The recording is no longer in the library."
        case let .speakerNotFound(label): "\(label) is not a speaker in this transcript."
        case let .speakerNameInUse(name): "Another speaker is already called \(name)."
        case .transcriptRequiredToRemoveAudio: "The audio can only be removed from a recording that has a transcript."
        }
    }
}

public protocol RecordingLibraryServing: Sendable {
    var folderURL: URL { get }
    func loadRecordings() throws -> [RecordingItem]
    func finishRecording(
        temporaryAudioURL: URL, requestedName: String, source: AudioSource,
        startedAt: Date, endedAt: Date, durationSecondsOverride: TimeInterval?,
        recoveredAt: Date?, recoveryNote: String?, segmentCount: Int?,
        confidenceReport: RecordingConfidenceReport?, recordingID: UUID?
    ) throws -> RecordingItem
    /// `finishRecording` that also records the apps excluded from system audio (1.5).
    func finishRecording(
        temporaryAudioURL: URL, requestedName: String, source: AudioSource,
        startedAt: Date, endedAt: Date, durationSecondsOverride: TimeInterval?,
        recoveredAt: Date?, recoveryNote: String?, segmentCount: Int?,
        confidenceReport: RecordingConfidenceReport?, recordingID: UUID?,
        excludedApplications: [String]?
    ) throws -> RecordingItem
    func importRecording(
        sourceURL: URL, requestedName: String, source: AudioSource,
        startedAt: Date, durationSeconds: TimeInterval, importedAt: Date,
        confidenceReport: RecordingConfidenceReport?
    ) throws -> RecordingItem
    /// Renames as the user (`titleSource = .user`). See `rename(_:to:source:)`.
    func rename(_ recording: RecordingItem, to requestedName: String) throws -> RecordingItem
    /// Re-reads the recording from disk, applies the new title and its provenance
    /// on top of the on-disk metadata, and writes it durably. Renaming to the
    /// current name is a no-op that keeps `titleSource`.
    @discardableResult
    func rename(_ recording: RecordingItem, to requestedName: String, source: RecordingTitleSource) throws -> RecordingItem
    /// Cleans `newName` with `MeetingTitleGenerator.cleaned(_:fallback:)` and renames
    /// with `source: .generated` only when the on-disk title is still a default
    /// one; returns `nil` and changes nothing otherwise.
    @discardableResult
    func renameIfTitleIsDefault(_ recording: RecordingItem, to newName: String) throws -> RecordingItem?
    /// Moves a legacy recording to immutable storage if needed and returns it.
    @discardableResult
    func migrateIfNeeded(_ recording: RecordingItem) throws -> RecordingItem
    func writeTranscript(_ transcript: String, for recording: RecordingItem) throws -> RecordingItem
    func writeTranscriptBundle(_ transcript: String, segments: [TranscriptSegment], for recording: RecordingItem) throws -> RecordingItem
    func loadTranscriptSegments(for recording: RecordingItem) -> [TranscriptSegment]
    func writeSummary(_ summary: String, for recording: RecordingItem) throws -> RecordingItem
    func clearSummary(for recording: RecordingItem) throws -> RecordingItem
    /// Gives a diarized speaker a display name. See `RecordingLibrary.renameSpeaker(_:label:to:)`.
    @discardableResult
    func renameSpeaker(_ recording: RecordingItem, label: String, to name: String) throws -> RecordingItem
    /// Drops all speaker display names from the metadata without touching the
    /// transcript (used when a new transcript replaces the old one).
    @discardableResult
    func resetSpeakerNames(for recording: RecordingItem) throws -> RecordingItem
    /// Reverts every renamed speaker to its original label in the transcript,
    /// segments and metadata. See `RecordingLibrary.resetAllSpeakerNames(for:)`.
    @discardableResult
    func resetAllSpeakerNames(for recording: RecordingItem) throws -> RecordingItem
    func delete(_ recording: RecordingItem) throws
    /// Removes only the audio file (and its waveform cache) and marks the
    /// metadata with `audioRemovedAt`. See `RecordingLibrary.deleteAudioKeepingNotes(_:)`.
    @discardableResult
    func deleteAudioKeepingNotes(_ recording: RecordingItem) throws -> RecordingItem
    /// The cached review waveform (`bucketCount` peaks) of `recording`, or `nil`
    /// when there is none or it was made from a different audio file (size or
    /// modification date changed). See `WaveformCacheFile`.
    func loadWaveformCache(for recording: RecordingItem, bucketCount: Int) -> [Float]?
    /// Stores `samples` as the review waveform of the recording's audio file as
    /// it is now (`RecordingItem.waveformURL`).
    func storeWaveformCache(_ samples: [Float], for recording: RecordingItem) throws
    /// Stores `samples` only when the audio file still matches `scannedAudio`
    /// (its stamp taken before the scan); returns whether it stored.
    @discardableResult
    func storeWaveformCache(_ samples: [Float], for recording: RecordingItem, scannedAudio: WaveformCacheFile.AudioStamp) throws -> Bool
}

/// Which editor's text a conflict copy keeps (`writeEditorConflictCopy`).
public enum EditorConflictKind: String, Sendable {
    case transcript
    case summary
}

public extension RecordingItem {
    /// File-name prefix of this recording's conflict copies of `kind`
    /// (`<base>.transcript.conflict-<time>.txt`, `<base>.summary.conflict-<time>.md`).
    func editorConflictFilePrefix(_ kind: EditorConflictKind) -> String {
        "\(storageBaseName).\(kind.rawValue).conflict-"
    }

    /// Whether `fileName` is one of this recording's conflict copies.
    func ownsEditorConflictFile(_ fileName: String) -> Bool {
        fileName.hasPrefix(editorConflictFilePrefix(.transcript)) || fileName.hasPrefix(editorConflictFilePrefix(.summary))
    }
}

public extension RecordingLibraryServing {
    /// Writes editor text that could not be saved over a file changed
    /// meanwhile next to the recording, as
    /// `<base>.transcript.conflict-<yyyyMMdd-HHmmss>.txt` (or `.summary…md`);
    /// `delete(_:)` removes these with the recording. Never overwrites a file.
    @discardableResult
    func writeEditorConflictCopy(_ text: String, kind: EditorConflictKind, for recording: RecordingItem, at date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        let fileExtension = kind == .transcript ? "txt" : "md"
        let prefix = recording.editorConflictFilePrefix(kind)
        var url = recording.folderURL.appendingPathComponent("\(prefix)\(stamp).\(fileExtension)")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = recording.folderURL.appendingPathComponent("\(prefix)\(stamp)-\(index).\(fileExtension)")
            index += 1
        }
        LibraryIO.begin(); defer { LibraryIO.end() }
        try DurableFile.write(Data(text.utf8), to: url, fileManager: .default)
        return url
    }

    /// Libraries that cannot remove audio (test doubles) refuse.
    @discardableResult
    func deleteAudioKeepingNotes(_ recording: RecordingItem) throws -> RecordingItem {
        throw RecordingLibraryError.invalidMetadata("This library cannot remove audio.")
    }

    // Each conformer implements one of the two `finishRecording` forms; the
    // other forwards to it. (`RecordingLibrary` implements the full one; older
    // conformers such as test doubles implement the one without exclusions.)
    func finishRecording(
        temporaryAudioURL: URL, requestedName: String, source: AudioSource,
        startedAt: Date, endedAt: Date, durationSecondsOverride: TimeInterval?,
        recoveredAt: Date?, recoveryNote: String?, segmentCount: Int?,
        confidenceReport: RecordingConfidenceReport?, recordingID: UUID?,
        excludedApplications: [String]?
    ) throws -> RecordingItem {
        try finishRecording(
            temporaryAudioURL: temporaryAudioURL, requestedName: requestedName, source: source,
            startedAt: startedAt, endedAt: endedAt, durationSecondsOverride: durationSecondsOverride,
            recoveredAt: recoveredAt, recoveryNote: recoveryNote, segmentCount: segmentCount,
            confidenceReport: confidenceReport, recordingID: recordingID
        )
    }

    func loadWaveformCache(for recording: RecordingItem, bucketCount: Int) -> [Float]? {
        WaveformCacheFile.read(for: recording, bucketCount: bucketCount)
    }

    func storeWaveformCache(_ samples: [Float], for recording: RecordingItem) throws {
        try WaveformCacheFile.write(samples, for: recording)
    }

    @discardableResult
    func storeWaveformCache(_ samples: [Float], for recording: RecordingItem, scannedAudio: WaveformCacheFile.AudioStamp) throws -> Bool {
        try WaveformCacheFile.write(samples, for: recording, scannedAudio: scannedAudio)
    }
}

public final class RecordingLibrary: RecordingLibraryServing, @unchecked Sendable {
    public let folderURL: URL
    private let fileManager: FileManager

    public init(folderURL: URL, fileManager: FileManager = .default) {
        self.folderURL = folderURL.standardizedFileURL
        self.fileManager = fileManager
    }

    public func loadRecordings() throws -> [RecordingItem] {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try ensureFolderExists()
        resumePendingOperations()
        // Taken before the listing: a change landing during the load leaves
        // the index stale, so the next check reloads.
        let folderStamp = FileStamp(path: folderURL.path)
        let urls = try fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let jsonURLs = urls.filter { $0.pathExtension.lowercased() == "json" }
        // Hidden files (job, session and journal JSON) are already skipped by
        // `.skipsHiddenFiles`. A recording's segments sidecar is never metadata:
        // skip it by name instead of failing to decode it (three reads each).
        let jsonNames = Set(jsonURLs.map(\.lastPathComponent))
        var stamps: [UUID: StampedFile] = [:]
        let candidates = jsonURLs
            .filter { !Self.isSegmentsSidecar($0.lastPathComponent, among: jsonNames) }
            .compactMap { url -> RecordingItem? in
                // Stamped before the read, so a write racing the read shows as a change.
                let path = url.path
                let stamp = FileStamp(path: path)
                guard let item = readRecording(url) else { return nil }
                if let stamp { stamps[item.id] = StampedFile(path: path, stamp: stamp) }
                return item
            }
        let duplicateIDs = Dictionary(grouping: candidates, by: \.id)
            .filter { $0.value.count > 1 }
            .keys
        let recordings = candidates
            .filter { !duplicateIDs.contains($0.id) }
            .sorted { $0.startedAt > $1.startedAt }
        if let folderStamp, recordings.allSatisfy({ stamps[$0.id] != nil }) {
            MetadataIndex.store(
                MetadataIndex(
                    folderStamp: folderStamp,
                    recordings: recordings,
                    metadataFiles: stamps.filter { !duplicateIDs.contains($0.key) }
                ),
                for: folderURL
            )
        } else {
            MetadataIndex.drop(for: folderURL)
        }
        return recordings
    }

    /// The library as `loadRecordings()` would return it, from the in-memory
    /// index when nothing changed since it was built: no journal was written
    /// (journals are new folder entries), and no metadata file was added,
    /// removed or modified. Otherwise a full load (journal replay included).
    private func currentRecordings() throws -> [RecordingItem] {
        if let index = validIndex() { return index.recordings }
        return try loadRecordings()
    }

    /// The process-wide index of this folder when the folder (`stat` of the
    /// directory) and every indexed metadata file (`stat`) are unchanged since
    /// it was built or patched. About 1,000 `stat` calls at N=1000, no listing.
    private func validIndex() -> MetadataIndex? {
        guard let index = MetadataIndex.stored(for: folderURL),
              FileStamp(path: folderURL.path) == index.folderStamp else { return nil }
        guard index.metadataFiles.count == index.recordings.count else { return nil }
        for file in index.metadataFiles.values where FileStamp(path: file.path) != file.stamp {
            return nil
        }
        return index
    }

    /// Runs a write made by this library. When the index matched the folder
    /// just before (the folder `stat` only; `LibraryIO` keeps in-process
    /// writers out), it is patched to the state after: `changed` recordings
    /// are replaced (or added) and re-stamped, `removed` ones dropped, and the
    /// folder re-stamped. Otherwise, or when the write throws, it is dropped.
    /// An external change landing during the write itself is absorbed; the
    /// folder watcher's reload rebuilds the index for it.
    ///
    /// The `changed` items are never stored as given: a sidecar write returns
    /// the caller's copy, which may predate a rename made through another
    /// instance. With `preservesMetadata` (transcript, segments, summary) an
    /// indexed entry whose metadata file is unchanged is kept as it is;
    /// everything else is re-read from its metadata file before it is stored.
    private func indexedWrite<T>(
        removed: [UUID] = [],
        preservesMetadata: Bool = false,
        changed: (T) -> [RecordingItem],
        _ body: () throws -> T
    ) throws -> T {
        let before = FileStamp(path: folderURL.path)
        let wasCurrent = before != nil && MetadataIndex.stored(for: folderURL)?.folderStamp == before
        let result: T
        do {
            result = try body()
        } catch {
            MetadataIndex.drop(for: folderURL)
            throw error
        }
        guard wasCurrent, var index = MetadataIndex.stored(for: folderURL), let after = FileStamp(path: folderURL.path) else {
            MetadataIndex.drop(for: folderURL)
            return result
        }
        index.folderStamp = after
        for id in removed {
            index.recordings.removeAll { $0.id == id }
            index.metadataFiles[id] = nil
        }
        for item in changed(result) {
            let path = item.metadataURL.path
            let stamp = FileStamp(path: path)
            if preservesMetadata, let stamp,
               let indexed = index.metadataFiles[item.id], indexed.path == path, indexed.stamp == stamp,
               index.recordings.contains(where: { $0.id == item.id }) {
                continue
            }
            // Stamped before the read, as in `loadRecordings()`.
            guard let stamp, let stored = readRecording(item.metadataURL), stored.id == item.id else {
                MetadataIndex.drop(for: folderURL)
                return result
            }
            if let position = index.recordings.firstIndex(where: { $0.id == item.id }) {
                index.recordings[position] = stored
            } else {
                index.recordings.append(stored)
            }
            index.recordings.sort { $0.startedAt > $1.startedAt }
            index.metadataFiles[item.id] = StampedFile(path: path, stamp: stamp)
        }
        MetadataIndex.store(index, for: folderURL)
        return result
    }

    /// `<base>.transcript.segments.json` next to a `<base>.json`: the segments
    /// file of that recording. Without the sibling (an orphan, or a legacy
    /// recording literally named `… .transcript.segments`) it is still decoded
    /// and ignored when it is not valid metadata, as before.
    static func isSegmentsSidecar(_ fileName: String, among jsonNames: Set<String>) -> Bool {
        let suffix = ".transcript.segments.json"
        guard fileName.hasSuffix(suffix), fileName.count > suffix.count else { return false }
        return jsonNames.contains(String(fileName.dropLast(suffix.count)) + ".json")
    }

    /// Publishes a finished capture. The title is recorded as
    /// `RecordingTitleSource.default`: captures (and crash recoveries) are named
    /// by the app, so auto-title may later replace the name.
    @discardableResult
    public func finishRecording(
        temporaryAudioURL: URL, requestedName: String, source: AudioSource,
        startedAt: Date, endedAt: Date, durationSecondsOverride: TimeInterval?,
        recoveredAt: Date?, recoveryNote: String?, segmentCount: Int?,
        confidenceReport: RecordingConfidenceReport?, recordingID: UUID?
    ) throws -> RecordingItem {
        try finishRecording(
            temporaryAudioURL: temporaryAudioURL, requestedName: requestedName, source: source,
            startedAt: startedAt, endedAt: endedAt, durationSecondsOverride: durationSecondsOverride,
            recoveredAt: recoveredAt, recoveryNote: recoveryNote, segmentCount: segmentCount,
            confidenceReport: confidenceReport, recordingID: recordingID, excludedApplications: nil
        )
    }

    public func finishRecording(
        temporaryAudioURL: URL,
        requestedName: String,
        source: AudioSource,
        startedAt: Date,
        endedAt: Date,
        durationSecondsOverride: TimeInterval? = nil,
        recoveredAt: Date? = nil,
        recoveryNote: String? = nil,
        segmentCount: Int? = nil,
        confidenceReport: RecordingConfidenceReport? = nil,
        recordingID: UUID? = nil,
        excludedApplications: [String]? = nil
    ) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try ensureFolderExists()
        guard fileManager.fileExists(atPath: temporaryAudioURL.path) else {
            throw RecordingLibraryError.audioMissing(temporaryAudioURL.lastPathComponent)
        }
        // One listing (or the unchanged index) serves both checks; nothing is
        // written in between.
        let existing = try currentRecordings()
        let displayName = uniqueDisplayName(FileNameSanitizer.sanitizedBaseName(requestedName), excluding: nil, among: existing)
        let id = recordingID ?? UUID()
        try ensureRecordingIDAvailable(id, among: existing)
        let storageKey = Self.storageKey(for: id)
        let ext = temporaryAudioURL.pathExtension.isEmpty ? "m4a" : temporaryAudioURL.pathExtension.lowercased()
        let destination = try StoragePath.containedURL(in: folderURL, fileName: "\(storageKey).\(ext)")
        let now = Date()
        let metadata = RecordingMetadata(
            id: id,
            storageKey: storageKey,
            displayName: displayName,
            source: source,
            audioFileName: destination.lastPathComponent,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: max(0, durationSecondsOverride ?? endedAt.timeIntervalSince(startedAt)),
            createdAt: now,
            updatedAt: now,
            recoveredAt: recoveredAt,
            recoveryNote: recoveryNote?.trimmingCharacters(in: .whitespacesAndNewlines),
            segmentCount: segmentCount,
            confidenceReport: confidenceReport,
            titleSource: .default,
            excludedApplications: excludedApplications?.isEmpty == false ? excludedApplications : nil
        )
        let item = RecordingItem(metadata: metadata, folderURL: folderURL)
        return try indexedWrite(changed: { [$0] }) {
            try publish(item, from: temporaryAudioURL, to: destination)
        }
    }

    /// The journaled part of `finishRecording`: journal, audio move, metadata.
    private func publish(_ item: RecordingItem, from temporaryAudioURL: URL, to destination: URL) throws -> RecordingItem {
        let metadata = item.metadata
        let journal = PublicationJournal(metadata: metadata, sourcePath: temporaryAudioURL.path)
        let journalURL = try publicationJournalURL(metadata.id)
        try write(journal, to: journalURL)
        var moved = false
        do {
            if temporaryAudioURL.standardizedFileURL != destination.standardizedFileURL {
                guard !fileManager.fileExists(atPath: destination.path) else {
                    throw StorageIntegrityError.destinationExists(destination.lastPathComponent)
                }
                try fileManager.moveItem(at: temporaryAudioURL, to: destination)
                moved = true
            }
            try write(metadata: metadata, to: item.metadataURL)
            try? fileManager.removeItem(at: journalURL)
            return item
        } catch {
            if moved,
               !fileManager.fileExists(atPath: temporaryAudioURL.path),
               fileManager.fileExists(atPath: destination.path) {
                try? fileManager.moveItem(at: destination, to: temporaryAudioURL)
            }
            if !fileManager.fileExists(atPath: destination.path) {
                try? fileManager.removeItem(at: journalURL)
            }
            throw error
        }
    }

    /// Copies an external audio file into the library. The title (the source
    /// file name) is recorded as `RecordingTitleSource.user`, because the file
    /// name is the user's choice; auto-title never replaces it.
    @discardableResult
    public func importRecording(
        sourceURL: URL,
        requestedName: String,
        source: AudioSource,
        startedAt: Date,
        durationSeconds: TimeInterval,
        importedAt: Date = Date(),
        confidenceReport: RecordingConfidenceReport? = nil
    ) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try ensureFolderExists()
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw RecordingLibraryError.audioMissing(sourceURL.lastPathComponent)
        }
        let ext = sourceURL.pathExtension.lowercased()
        guard ["wav", "mp3", "m4a"].contains(ext) else {
            throw RecordingLibraryError.unsupportedAudioType(ext)
        }
        let displayName = uniqueDisplayName(FileNameSanitizer.sanitizedBaseName(requestedName), excluding: nil, among: try currentRecordings())
        let id = UUID()
        let storageKey = Self.storageKey(for: id)
        let destination = try StoragePath.containedURL(in: folderURL, fileName: "\(storageKey).\(ext)")
        let metadata = RecordingMetadata(
            id: id,
            storageKey: storageKey,
            displayName: displayName,
            source: source,
            audioFileName: destination.lastPathComponent,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(max(0, durationSeconds)),
            durationSeconds: max(0, durationSeconds),
            createdAt: importedAt,
            updatedAt: importedAt,
            importedAt: importedAt,
            confidenceReport: confidenceReport,
            titleSource: .user
        )
        let item = RecordingItem(metadata: metadata, folderURL: folderURL)
        return try indexedWrite(changed: { [$0] }) {
            let journalURL = try publicationJournalURL(id)
            try write(PublicationJournal(metadata: metadata, sourcePath: nil), to: journalURL)
            do {
                guard !fileManager.fileExists(atPath: destination.path) else {
                    throw StorageIntegrityError.destinationExists(destination.lastPathComponent)
                }
                try fileManager.copyItem(at: sourceURL, to: destination)
                try write(metadata: metadata, to: item.metadataURL)
                try? fileManager.removeItem(at: journalURL)
                return item
            } catch {
                try? fileManager.removeItem(at: destination)
                try? fileManager.removeItem(at: journalURL)
                throw error
            }
        }
    }

    /// Renames on behalf of the user; equivalent to `rename(_:to:source: .user)`.
    @discardableResult
    public func rename(_ recording: RecordingItem, to requestedName: String) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try rename(recording, to: requestedName, source: .user)
    }

    /// Renames `recording` and records who chose the title.
    ///
    /// Only `recording.id` (and its folder) is taken from the caller: the
    /// metadata is re-read from disk and the rename is applied on top of it, so
    /// a stale in-memory snapshot can never overwrite newer on-disk edits. The
    /// recording is moved to immutable storage first if needed. Renaming to the
    /// current on-disk name (after sanitizing) is a no-op that returns the
    /// stored recording: no " 2" suffix, no write, and `titleSource` is kept.
    /// Otherwise the name is made unique among the other recordings (matched by
    /// ID, case-insensitively) and `titleSource` is set to `source`.
    ///
    /// - Throws: `RecordingLibraryError.recordingNotFound` when the recording is
    ///   no longer in the library.
    @discardableResult
    public func rename(
        _ recording: RecordingItem,
        to requestedName: String,
        source: RecordingTitleSource
    ) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let (current, recordings) = try onDiskRecording(for: recording)
        return try indexedWrite(changed: { [$0] }) {
            try applyRename(try ensureImmutableStorage(current), to: requestedName, source: source, among: recordings)
        }
    }

    /// Auto-title entry point: renames with `source: .generated` only when the
    /// title on disk is still a default one (`effectiveTitleSource == .default`).
    ///
    /// `newName` is first normalized with `MeetingTitleGenerator.cleaned(_:fallback:)`
    /// (quotes, `Title:` prefixes, trailing periods, 8-word / 80-character cap).
    /// Returns `nil`, without touching disk, when the user (or an earlier
    /// auto-title) already chose a title, for example a manual rename made while
    /// the transcription was running, or when the cleaned name is empty or
    /// itself a default-looking name.
    ///
    /// - Throws: `RecordingLibraryError.recordingNotFound` when the recording is
    ///   no longer in the library.
    @discardableResult
    public func renameIfTitleIsDefault(_ recording: RecordingItem, to newName: String) throws -> RecordingItem? {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let sanitized = MeetingTitleGenerator.cleaned(newName, fallback: "")
        guard !sanitized.isEmpty, !MeetingTitleGenerator.isDefaultName(sanitized) else { return nil }
        let (current, recordings) = try onDiskRecording(for: recording)
        guard current.effectiveTitleSource == .default else { return nil }
        return try indexedWrite(changed: { [$0] }) {
            try applyRename(try ensureImmutableStorage(current), to: sanitized, source: .generated, among: recordings)
        }
    }

    /// Moves a legacy (name-keyed) recording to immutable storage if needed and
    /// returns the recording as stored. Use this instead of renaming a recording
    /// to its own name just to obtain stable file URLs.
    @discardableResult
    public func migrateIfNeeded(_ recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(changed: { [$0] }) { try ensureImmutableStorage(recording) }
    }

    @discardableResult
    public func writeTranscript(_ transcript: String, for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(preservesMetadata: true, changed: { [$0] }) {
            let item = try ensureImmutableStorage(recording)
            try DurableFile.write(Data(transcript.utf8), to: item.transcriptURL, fileManager: fileManager)
            return item
        }
    }

    @discardableResult
    public func writeTranscriptSegments(_ segments: [TranscriptSegment], for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(preservesMetadata: true, changed: { [$0] }) {
            let item = try ensureImmutableStorage(recording)
            try DurableFile.write(segments, to: item.transcriptSegmentsURL, encoder: Self.makeEncoder(), fileManager: fileManager)
            return item
        }
    }

    @discardableResult
    public func writeTranscriptBundle(_ transcript: String, segments: [TranscriptSegment], for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(preservesMetadata: true, changed: { [$0] }) {
            let item = try ensureImmutableStorage(recording)
            try DurableFile.write(Data(transcript.utf8), to: item.transcriptURL, fileManager: fileManager)
            do {
                try DurableFile.write(segments, to: item.transcriptSegmentsURL, encoder: Self.makeEncoder(), fileManager: fileManager)
            } catch {
                restoreBackup(of: item.transcriptURL)
                throw error
            }
            return item
        }
    }

    public func loadTranscriptSegments(for recording: RecordingItem) -> [TranscriptSegment] {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return DurableFile.readRecoveringBackup(
            [TranscriptSegment].self,
            from: recording.transcriptSegmentsURL,
            decoder: Self.makeDecoder(),
            fileManager: fileManager
        ) ?? []
    }

    @discardableResult
    public func writeSummary(_ summary: String, for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(preservesMetadata: true, changed: { [$0] }) {
            let item = try ensureImmutableStorage(recording)
            try DurableFile.write(Data(summary.utf8), to: item.summaryURL, fileManager: fileManager)
            return item
        }
    }

    @discardableResult
    public func clearSummary(for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(preservesMetadata: true, changed: { [$0] }) {
            let item = try ensureImmutableStorage(recording)
            let files = [item.summaryURL, DurableFile.backupURL(for: item.summaryURL)]
            for url in files where fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
            OwnFileWrites.record(files)
            return item
        }
    }

    /// Renames a diarized speaker everywhere it appears for `recording`.
    ///
    /// `label` may be the provider's original label (`"Speaker 1"`) or the
    /// speaker's current display name (`"Sarah"`); either resolves to the
    /// original label, which is the key stored in `RecordingMetadata.speakerNames`,
    /// so a re-rename updates the mapping instead of chaining it. `name` is
    /// cleaned with `SpeakerNames.sanitized(_:)`; an empty result (or the
    /// original label itself) reverts the speaker to its original label.
    ///
    /// Metadata is re-read from disk (like `rename`). The transcript text
    /// (`Label:` block headers) and the segments file (`TranscriptSegment.speaker`)
    /// are rewritten first and the metadata last, so Read mode, Edit mode,
    /// search and exports agree, and a failed write never leaves metadata
    /// claiming a rename the transcript does not show. Headers still showing
    /// either the original label or the previous display name are rewritten,
    /// so an interrupted rename is completed by the next one, including a
    /// retry with the name the metadata already holds. Renaming to the current
    /// name is otherwise a no-op.
    ///
    /// - Throws: `RecordingLibraryError.speakerNotFound` when `label` is neither
    ///   a stored speaker nor a label in the transcript/segments;
    ///   `.speakerNameInUse` when another speaker already uses the name (or has
    ///   it as its original label), compared case-insensitively;
    ///   `.recordingNotFound` when the recording was deleted.
    @discardableResult
    public func renameSpeaker(_ recording: RecordingItem, label: String, to name: String) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let (onDisk, _) = try onDiskRecording(for: recording)
        return try indexedWrite(changed: { [$0] }) {
            try renameSpeaker(inStored: try ensureImmutableStorage(onDisk), label: label, to: name)
        }
    }

    /// Reverts every renamed speaker of `recording` to its original label
    /// (transcript, segments and metadata), then drops the mapping: the same as
    /// `renameSpeaker(_:label:to: "")` for each original label in sorted order
    /// followed by `resetSpeakerNames(for:)`, but reading the library once
    /// instead of once per speaker.
    @discardableResult
    public func resetAllSpeakerNames(for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let (onDisk, _) = try onDiskRecording(for: recording)
        return try indexedWrite(changed: { [$0] }) {
            var current = try ensureImmutableStorage(onDisk)
            for original in current.speakerNames.keys.sorted() {
                current = try renameSpeaker(inStored: current, label: original, to: "")
            }
            guard current.metadata.speakerNames != nil else { return current }
            var metadata = current.metadata
            metadata.speakerNames = nil
            metadata.updatedAt = Date()
            let updated = RecordingItem(metadata: metadata, folderURL: folderURL)
            try write(metadata: metadata, to: updated.metadataURL)
            return updated
        }
    }

    /// `renameSpeaker(_:label:to:)` on `current`, the recording as just read
    /// from disk (in immutable storage).
    private func renameSpeaker(inStored current: RecordingItem, label: String, to name: String) throws -> RecordingItem {
        var names = current.speakerNames
        let transcriptExists = fileManager.fileExists(atPath: current.transcriptURL.path)
        let transcript = transcriptExists ? ((try? String(contentsOf: current.transcriptURL, encoding: .utf8)) ?? "") : ""
        let segmentsExist = fileManager.fileExists(atPath: current.transcriptSegmentsURL.path)
        let segments = loadTranscriptSegments(for: current)

        let requested = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let original: String
        if names[requested] != nil {
            original = requested
        } else if let key = names.filter({ $0.value == requested }).keys.sorted().first {
            original = key
        } else {
            original = requested
        }
        let currentDisplay = names[original] ?? original
        let present = Set(SpeakerNames.labels(in: transcript)).union(segments.map(\.speaker).filter { !$0.isEmpty })
        guard !original.isEmpty, names[original] != nil || present.contains(original) else {
            throw RecordingLibraryError.speakerNotFound(requested)
        }

        let cleaned = SpeakerNames.sanitized(name)
        let newDisplay = cleaned.isEmpty ? original : cleaned
        // Same name again: still finish an interrupted rename whose headers or
        // segments kept the original label.
        let completesInterruptedRename = newDisplay == currentDisplay
            && original != newDisplay
            && present.contains(original)
        guard newDisplay != currentDisplay || completesInterruptedRename else { return current }

        var reserved = Set<String>()
        for (key, value) in names where key != original {
            reserved.insert(key.lowercased())
            reserved.insert(value.lowercased())
        }
        for other in present where other != currentDisplay && other != original {
            reserved.insert(other.lowercased())
        }
        guard !reserved.contains(newDisplay.lowercased()) else {
            throw RecordingLibraryError.speakerNameInUse(newDisplay)
        }

        if newDisplay == original {
            names.removeValue(forKey: original)
        } else {
            names[original] = newDisplay
        }
        var metadata = current.metadata
        metadata.speakerNames = names.isEmpty ? nil : names
        metadata.updatedAt = Date()
        let updated = RecordingItem(metadata: metadata, folderURL: folderURL)

        let replaced: Set<String> = [currentDisplay, original]
        let newTranscript = SpeakerNames.renaming(replaced, to: newDisplay, in: transcript)
        let newSegments = segments.map { segment -> TranscriptSegment in
            guard replaced.contains(segment.speaker) else { return segment }
            var renamed = segment
            renamed.speaker = newDisplay
            return renamed
        }
        let transcriptChanged = transcriptExists && newTranscript != transcript
        let segmentsChanged = segmentsExist && newSegments != segments
        if transcriptChanged, segmentsChanged {
            try writeTranscriptBundle(newTranscript, segments: newSegments, for: updated)
        } else if transcriptChanged {
            try writeTranscript(newTranscript, for: updated)
        } else if segmentsChanged {
            try writeTranscriptSegments(newSegments, for: updated)
        }
        try write(metadata: metadata, to: updated.metadataURL)
        return updated
    }

    @discardableResult
    public func resetSpeakerNames(for recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let (onDisk, _) = try onDiskRecording(for: recording)
        return try indexedWrite(changed: { [$0] }) {
            let current = try ensureImmutableStorage(onDisk)
            guard current.metadata.speakerNames != nil else { return current }
            var metadata = current.metadata
            metadata.speakerNames = nil
            metadata.updatedAt = Date()
            let updated = RecordingItem(metadata: metadata, folderURL: folderURL)
            try write(metadata: metadata, to: updated.metadataURL)
            return updated
        }
    }

    public func delete(_ recording: RecordingItem) throws {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try indexedWrite(removed: [recording.id], changed: { _ in [] }) {
            let item = try ensureImmutableStorage(recording)
            var files = ownedURLs(for: item).flatMap { [$0.lastPathComponent, DurableFile.backupURL(for: $0).lastPathComponent] }
            // Conflict copies of the editors (`writeEditorConflictCopy`) go too.
            let listing = (try? fileManager.contentsOfDirectory(atPath: folderURL.path)) ?? []
            files += listing.filter { name in
                (item.ownsEditorConflictFile(name) || recording.ownsEditorConflictFile(name)) && !files.contains(name)
            }
            let operation = DeleteJournal(recordingID: item.id, fileNames: files)
            let journalURL = try deleteJournalURL(item.id)
            try write(operation, to: journalURL)
            try completeDelete(operation, journalURL: journalURL)
        }
    }

    /// "Delete Audio, Keep Notes": removes the recording's audio file and its
    /// waveform cache (each with its `DurableFile` backup) and records
    /// `audioRemovedAt` in the metadata. The transcript, segments, summary and
    /// metadata stay; `audioFileName` is kept, so the item's ID, storage key
    /// and file names do not change.
    ///
    /// Journaled like `delete(_:)`: a `.delete-<id>.json` journal lists only
    /// the audio and waveform files and carries `audioRemovedAt`. Completing
    /// it (now, or on the next load after a crash) writes the flagged metadata
    /// durably BEFORE removing any file, so the audio is never gone while the
    /// metadata still says it exists (such an item would not load).
    ///
    /// Allowed only when the transcript on disk is non-empty (whitespace
    /// ignored). Calling it for a recording whose audio is already removed
    /// returns the stored recording unchanged.
    ///
    /// - Throws: `RecordingLibraryError.transcriptRequiredToRemoveAudio`
    ///   without a transcript; `.recordingNotFound` when it was deleted.
    @discardableResult
    public func deleteAudioKeepingNotes(_ recording: RecordingItem) throws -> RecordingItem {
        LibraryIO.begin(); defer { LibraryIO.end() }
        let (onDisk, _) = try onDiskRecording(for: recording)
        if !onDisk.hasAudio { return onDisk }
        let transcript = (try? String(contentsOf: onDisk.transcriptURL, encoding: .utf8)) ?? ""
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecordingLibraryError.transcriptRequiredToRemoveAudio
        }
        return try indexedWrite(changed: { [$0] }) {
            let item = try ensureImmutableStorage(onDisk)
            let removedAt = Date()
            let files = [item.audioURL, item.waveformURL]
                .flatMap { [$0.lastPathComponent, DurableFile.backupURL(for: $0).lastPathComponent] }
            let operation = DeleteJournal(
                recordingID: item.id,
                fileNames: files,
                audioRemovedAt: removedAt,
                metadataFileName: item.metadataURL.lastPathComponent
            )
            let journalURL = try deleteJournalURL(item.id)
            try write(operation, to: journalURL)
            try completeDelete(operation, journalURL: journalURL)
            OwnFileWrites.record([item.audioURL, item.waveformURL].flatMap { [$0, DurableFile.backupURL(for: $0)] })
            guard let stored = readRecording(item.metadataURL), stored.id == item.id else {
                throw RecordingLibraryError.recordingNotFound(item.id)
            }
            guard !stored.hasAudio else {
                throw RecordingLibraryError.invalidMetadata("The recording's metadata could not be updated; the audio was kept.")
            }
            return stored
        }
    }

    public func loadWaveformCache(for recording: RecordingItem, bucketCount: Int) -> [Float]? {
        guard recording.folderURL.standardizedFileURL == folderURL else { return nil }
        LibraryIO.begin(); defer { LibraryIO.end() }
        return WaveformCacheFile.read(for: recording, bucketCount: bucketCount)
    }

    public func storeWaveformCache(_ samples: [Float], for recording: RecordingItem) throws {
        guard recording.folderURL.standardizedFileURL == folderURL else {
            throw StorageIntegrityError.pathEscapesLibrary(recording.waveformURL.path)
        }
        LibraryIO.begin(); defer { LibraryIO.end() }
        try indexedWrite(changed: { _ in [] }) {
            try WaveformCacheFile.write(samples, for: recording)
        }
    }

    @discardableResult
    public func storeWaveformCache(_ samples: [Float], for recording: RecordingItem, scannedAudio: WaveformCacheFile.AudioStamp) throws -> Bool {
        guard recording.folderURL.standardizedFileURL == folderURL else {
            throw StorageIntegrityError.pathEscapesLibrary(recording.waveformURL.path)
        }
        LibraryIO.begin(); defer { LibraryIO.end() }
        return try indexedWrite(changed: { _ in [] }) {
            try WaveformCacheFile.write(samples, for: recording, scannedAudio: scannedAudio)
        }
    }

    /// The current on-disk state of `recording` plus the whole library listing
    /// (reused for name de-duplication). The listing comes from the metadata
    /// index when it is current (`validIndex()`, no folder listing, no
    /// decoding); `recording`'s own metadata is still read from its file.
    private func onDiskRecording(for recording: RecordingItem) throws -> (RecordingItem, [RecordingItem]) {
        guard recording.folderURL.standardizedFileURL == folderURL else {
            throw StorageIntegrityError.pathEscapesLibrary(recording.audioURL.path)
        }
        if let index = validIndex(),
           let position = index.recordings.firstIndex(where: { $0.id == recording.id }),
           let current = readRecording(index.recordings[position].metadataURL),
           current.id == recording.id {
            var recordings = index.recordings
            recordings[position] = current
            return (current, recordings)
        }
        let recordings = try loadRecordings()
        guard let current = recordings.first(where: { $0.id == recording.id }) else {
            throw RecordingLibraryError.recordingNotFound(recording.id)
        }
        return (current, recordings)
    }

    private func applyRename(
        _ current: RecordingItem,
        to requestedName: String,
        source: RecordingTitleSource,
        among recordings: [RecordingItem]
    ) throws -> RecordingItem {
        let requested = FileNameSanitizer.sanitizedBaseName(requestedName)
        // Same name: nothing to rename, and confirming a title does not change
        // who chose it (a default title stays replaceable by auto-title).
        guard requested != current.displayName else { return current }
        var metadata = current.metadata
        metadata.displayName = uniqueDisplayName(requested, excluding: current.id, among: recordings)
        metadata.titleSource = source
        metadata.updatedAt = Date()
        let renamed = RecordingItem(metadata: metadata, folderURL: folderURL)
        try write(metadata: metadata, to: renamed.metadataURL)
        return renamed
    }

    public static func storageKey(for id: UUID) -> String {
        "recording-" + id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func readRecording(_ metadataURL: URL) -> RecordingItem? {
        let decoder = Self.makeDecoder()
        let isSupported: (RecordingMetadata) -> Bool = { metadata in
            metadata.schema == RecordingMetadata.currentSchema &&
            metadata.schemaVersion >= RecordingMetadata.minimumSupportedSchemaVersion &&
            metadata.schemaVersion <= RecordingMetadata.currentSchemaVersion &&
            !metadata.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let primary = (try? Data(contentsOf: metadataURL))
            .flatMap { try? decoder.decode(RecordingMetadata.self, from: $0) }
        if let primary,
           primary.schema == RecordingMetadata.currentSchema,
           primary.schemaVersion > RecordingMetadata.currentSchemaVersion {
            // Future schemas belong to a newer MSR. Preserve them byte-for-byte and
            // do not fall back to an older backup that could silently downgrade data.
            return nil
        }
        let validPrimary = primary.flatMap { isSupported($0) ? $0 : nil }
        guard let metadata = validPrimary ?? DurableFile.readRecoveringBackup(
            RecordingMetadata.self,
            from: metadataURL,
            decoder: decoder,
            validate: isSupported,
            fileManager: fileManager
        ) else { return nil }
        let item = RecordingItem(metadata: metadata, folderURL: folderURL)
        guard item.metadataURL.standardizedFileURL == metadataURL.standardizedFileURL,
              StoragePath.isContained(item.audioURL, in: folderURL) else { return nil }
        // A missing audio file drops the item, unless its audio was removed
        // on purpose ("Delete Audio, Keep Notes"): only then is it optional.
        if !item.hasAudio || fileManager.fileExists(atPath: item.audioURL.path) { return item }
        guard validPrimary == nil else { return nil }
        return recoverAudioRemovalLostWithMetadata(item)
    }

    /// The flagged metadata was unreadable and `.bak` (written before the
    /// audio removal) was restored in its place: the audio is gone but the
    /// restored metadata says it exists. With a transcript on disk (an audio
    /// removal requires one) the recording is kept as audio-less, notes
    /// intact, by writing `audioRemovedAt` again; without one it stays hidden
    /// as before (files untouched).
    private func recoverAudioRemovalLostWithMetadata(_ item: RecordingItem) -> RecordingItem? {
        let transcript = (try? String(contentsOf: item.transcriptURL, encoding: .utf8)) ?? ""
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var metadata = item.metadata
        metadata.audioRemovedAt = metadata.updatedAt
        do {
            try write(metadata: metadata, to: item.metadataURL)
        } catch {
            LibraryLog.log("could not re-flag audio removal for \(item.metadataURL.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
        LibraryLog.log("restored metadata backup lacked audioRemovedAt; listed \(item.metadataURL.lastPathComponent) without audio")
        return RecordingItem(metadata: metadata, folderURL: folderURL)
    }

    private func ensureImmutableStorage(_ snapshot: RecordingItem) throws -> RecordingItem {
        guard snapshot.folderURL.standardizedFileURL == folderURL else {
            throw StorageIntegrityError.pathEscapesLibrary(snapshot.audioURL.path)
        }
        if snapshot.usesImmutableStorage { return snapshot }

        let storageKey = Self.storageKey(for: snapshot.id)
        // A stale legacy snapshot of a recording that was already migrated:
        // return the migrated on-disk state. Re-running the migration would
        // overwrite newer metadata with the snapshot.
        if let migratedURL = try? StoragePath.containedURL(in: folderURL, fileName: "\(storageKey).json"),
           let onDisk = readRecording(migratedURL),
           onDisk.id == snapshot.id {
            return onDisk
        }
        // Migrate from the legacy metadata as it is on disk now, not from the snapshot.
        let recording = readRecording(snapshot.metadataURL)
            .flatMap { $0.id == snapshot.id && !$0.usesImmutableStorage ? $0 : nil } ?? snapshot

        var metadata = recording.metadata
        metadata.storageKey = storageKey
        metadata.schema = RecordingMetadata.currentSchema
        metadata.schemaVersion = RecordingMetadata.currentSchemaVersion
        metadata.audioFileName = "\(storageKey).\(recording.audioURL.pathExtension.lowercased())"
        metadata.updatedAt = Date()
        let migrated = RecordingItem(metadata: metadata, folderURL: folderURL)
        let moves = zip(ownedURLs(for: recording), ownedURLs(for: migrated)).compactMap { source, destination -> MigrationMove? in
            guard source.standardizedFileURL != destination.standardizedFileURL else { return nil }
            return MigrationMove(sourceFileName: source.lastPathComponent, destinationFileName: destination.lastPathComponent)
        }
        let operation = MigrationJournal(
            recordingID: recording.id,
            legacyMetadataFileName: recording.metadataURL.lastPathComponent,
            metadata: metadata,
            moves: moves
        )
        let journalURL = try migrationJournalURL(recording.id)
        let audioBeforeMove = WaveformCacheFile.AudioStamp(audioURL: recording.audioURL)
        try write(operation, to: journalURL)
        try completeMigration(operation, journalURL: journalURL)
        if let audioBeforeMove {
            WaveformCacheFile.restamp(migrated.waveformURL, from: audioBeforeMove, audioURL: migrated.audioURL)
        }
        return migrated
    }

    /// Replays interrupted journals. Each journal is replayed on its own: a
    /// failing one is logged and left for the next load, never thrown out of
    /// `loadRecordings()` (which would make the whole library look empty).
    private func resumePendingOperations() {
        let urls: [URL]
        do {
            urls = try fileManager.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        } catch {
            LibraryLog.log("journal replay: folder listing failed: \(error.localizedDescription)")
            return
        }
        for url in urls where url.lastPathComponent.hasPrefix(".delete-") && url.pathExtension == "json" {
            replayJournal(at: url) {
                if let operation = DurableFile.readRecoveringBackup(DeleteJournal.self, from: url, decoder: Self.makeDecoder(), fileManager: fileManager) {
                    try completeDelete(operation, journalURL: url, isReplay: true)
                }
            }
        }
        for url in urls where url.lastPathComponent.hasPrefix(".migrate-") && url.pathExtension == "json" {
            replayJournal(at: url) {
                if let operation = DurableFile.readRecoveringBackup(MigrationJournal.self, from: url, decoder: Self.makeDecoder(), fileManager: fileManager) {
                    try completeMigration(operation, journalURL: url)
                }
            }
        }
        for url in urls where url.lastPathComponent.hasPrefix(".publish-") && url.pathExtension == "json" {
            replayJournal(at: url) {
                try resumePublication(at: url)
            }
        }
    }

    private func replayJournal(at url: URL, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            LibraryLog.log("journal replay skipped for \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func resumePublication(at url: URL) throws {
        guard let operation = DurableFile.readRecoveringBackup(PublicationJournal.self, from: url, decoder: Self.makeDecoder(), fileManager: fileManager) else { return }
        let item = RecordingItem(metadata: operation.metadata, folderURL: folderURL)
        guard StoragePath.isContained(item.audioURL, in: folderURL) else { return }
        if !fileManager.fileExists(atPath: item.audioURL.path),
           let sourcePath = operation.sourcePath,
           fileManager.fileExists(atPath: sourcePath) {
            try fileManager.moveItem(at: URL(fileURLWithPath: sourcePath), to: item.audioURL)
        }
        if fileManager.fileExists(atPath: item.audioURL.path) {
            try write(metadata: operation.metadata, to: item.metadataURL)
            try? fileManager.removeItem(at: url)
        } else if operation.sourcePath == nil {
            // An interrupted import copies rather than moves its source. If no
            // destination exists there is nothing safe to resume; keep the
            // external source untouched and discard only the empty journal.
            try? fileManager.removeItem(at: url)
        }
    }

    private func completeMigration(_ operation: MigrationJournal, journalURL: URL) throws {
        for move in operation.moves {
            let source = try StoragePath.containedURL(in: folderURL, fileName: move.sourceFileName)
            let destination = try StoragePath.containedURL(in: folderURL, fileName: move.destinationFileName)
            if fileManager.fileExists(atPath: destination.path) { continue }
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.moveItem(at: source, to: destination)
            }
        }
        let item = RecordingItem(metadata: operation.metadata, folderURL: folderURL)
        guard !item.hasAudio || fileManager.fileExists(atPath: item.audioURL.path) else {
            throw RecordingLibraryError.audioMissing(item.audioURL.lastPathComponent)
        }
        try write(metadata: operation.metadata, to: item.metadataURL)
        let legacy = try StoragePath.containedURL(in: folderURL, fileName: operation.legacyMetadataFileName)
        if legacy != item.metadataURL, fileManager.fileExists(atPath: legacy.path) {
            try fileManager.removeItem(at: legacy)
        }
        try? fileManager.removeItem(at: journalURL)
    }

    /// Completes a delete journal. For an audio removal (`audioRemovedAt`),
    /// the live call first flags the metadata; when that write fails, the
    /// journal is removed (the audio stays, as the user is told) and the
    /// error rethrown. A replay never writes the flag: it removes audio only
    /// when the metadata on disk already carries `audioRemovedAt`, and
    /// otherwise discards the journal and keeps the audio.
    private func completeDelete(_ operation: DeleteJournal, journalURL: URL, isReplay: Bool = false) throws {
        if let removedAt = operation.audioRemovedAt {
            let flagged: Bool
            if isReplay {
                flagged = metadataCarriesAudioRemoval(operation)
            } else {
                do {
                    flagged = try markAudioRemoved(operation, at: removedAt)
                } catch {
                    if !metadataCarriesAudioRemoval(operation) {
                        try? fileManager.removeItem(at: journalURL)
                    }
                    throw error
                }
            }
            // Never remove audio the metadata does not say is removed: an
            // unreadable (or newer-schema) metadata file keeps its audio.
            guard flagged else {
                try? fileManager.removeItem(at: journalURL)
                return
            }
        }
        for name in operation.fileNames {
            let url = try StoragePath.containedURL(in: folderURL, fileName: name)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }
        try? fileManager.removeItem(at: journalURL)
    }

    /// Whether the recording named by an audio-removal journal is on disk
    /// with `audioRemovedAt` set.
    private func metadataCarriesAudioRemoval(_ operation: DeleteJournal) -> Bool {
        guard let name = operation.metadataFileName,
              let url = try? StoragePath.containedURL(in: folderURL, fileName: name),
              let current = readRecording(url),
              current.id == operation.recordingID else { return false }
        return !current.hasAudio
    }

    /// The first half of an audio removal: the metadata as on disk (read
    /// like a load, so a newer schema is never rewritten), with
    /// `audioRemovedAt` set, written durably. Already flagged: left alone.
    /// Returns `false` when there is no such recording to flag (unreadable
    /// metadata, another ID): then no file may be removed.
    private func markAudioRemoved(_ operation: DeleteJournal, at removedAt: Date) throws -> Bool {
        guard let name = operation.metadataFileName,
              let url = try? StoragePath.containedURL(in: folderURL, fileName: name),
              let current = readRecording(url),
              current.id == operation.recordingID else { return false }
        guard current.hasAudio else { return true }
        var metadata = current.metadata
        metadata.audioRemovedAt = removedAt
        metadata.updatedAt = removedAt
        try write(metadata: metadata, to: url)
        return true
    }

    private func ownedURLs(for recording: RecordingItem) -> [URL] {
        [recording.audioURL, recording.metadataURL, recording.transcriptURL, recording.transcriptSegmentsURL, recording.summaryURL, recording.waveformURL]
    }

    private func ensureRecordingIDAvailable(_ id: UUID, among recordings: [RecordingItem]) throws {
        if recordings.contains(where: { $0.id == id }) {
            throw RecordingLibraryError.duplicateRecordingID(id)
        }
    }

    /// `requested`, or `requested N` when another recording (by ID, not by
    /// name) already uses that name case-insensitively.
    private func uniqueDisplayName(_ requested: String, excluding id: UUID?, among recordings: [RecordingItem]) -> String {
        let used = Set(recordings.filter { $0.id != id }.map { $0.displayName.lowercased() })
        var candidate = requested
        var index = 2
        while used.contains(candidate.lowercased()) {
            candidate = "\(requested) \(index)"
            index += 1
        }
        return candidate
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try DurableFile.write(value, to: url, encoder: Self.makeEncoder(), fileManager: fileManager)
    }

    private func write(metadata: RecordingMetadata, to url: URL) throws {
        try write(metadata, to: url)
    }

    private func publicationJournalURL(_ id: UUID) throws -> URL {
        try StoragePath.containedURL(in: folderURL, fileName: ".publish-\(id.uuidString).json")
    }

    private func migrationJournalURL(_ id: UUID) throws -> URL {
        try StoragePath.containedURL(in: folderURL, fileName: ".migrate-\(id.uuidString).json")
    }

    private func deleteJournalURL(_ id: UUID) throws -> URL {
        try StoragePath.containedURL(in: folderURL, fileName: ".delete-\(id.uuidString).json")
    }

    private func restoreBackup(of url: URL) {
        let backup = DurableFile.backupURL(for: url)
        guard let data = try? Data(contentsOf: backup) else { return }
        try? DurableFile.write(data, to: url, fileManager: fileManager)
    }

    private func ensureFolderExists() throws {
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private struct PublicationJournal: Codable {
    var metadata: RecordingMetadata
    var sourcePath: String?
}

private struct MigrationMove: Codable {
    var sourceFileName: String
    var destinationFileName: String
}

private struct MigrationJournal: Codable {
    var recordingID: UUID
    var legacyMetadataFileName: String
    var metadata: RecordingMetadata
    var moves: [MigrationMove]
}

/// A pending delete. A whole-recording delete lists every owned file. An
/// audio removal ("Delete Audio, Keep Notes") lists only the audio and
/// waveform files and sets `audioRemovedAt` + `metadataFileName`: the
/// metadata is flagged before any file is removed (both optional, so
/// journals written before they existed still decode).
private struct DeleteJournal: Codable {
    var recordingID: UUID
    var fileNames: [String]
    var audioRemovedAt: Date?
    var metadataFileName: String?

    init(recordingID: UUID, fileNames: [String], audioRemovedAt: Date? = nil, metadataFileName: String? = nil) {
        self.recordingID = recordingID
        self.fileNames = fileNames
        self.audioRemovedAt = audioRemovedAt
        self.metadataFileName = metadataFileName
    }
}

/// `stat` identity of a file or folder: device, inode, size, modification and
/// status-change times (nanoseconds). Any write, replace or rename changes it.
public struct FileStamp: Equatable, Sendable {
    public var device: Int64
    public var inode: UInt64
    public var size: Int64
    public var modified: timespec
    public var changed: timespec

    /// `lstat` of `path` (a symlink itself, not its target); `nil` when missing.
    public init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    public init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    public static func == (lhs: FileStamp, rhs: FileStamp) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

/// What the last `loadRecordings()` of a folder returned, patched for the
/// library's own writes since (`RecordingLibrary.indexedWrite`). Shared by every
/// `RecordingLibrary` on the same folder in this process (the app makes a new
/// instance per call) and only touched under `LibraryIO`.
/// A metadata file's path and its stamp when it was read.
struct StampedFile: Sendable {
    var path: String
    var stamp: FileStamp
}

struct MetadataIndex {
    var folderStamp: FileStamp
    var recordings: [RecordingItem]
    var metadataFiles: [UUID: StampedFile]

    /// A few folders at most (the library, plus test folders).
    private static let capacity = 4
    nonisolated(unsafe) private static var indexes: [String: MetadataIndex] = [:]
    nonisolated(unsafe) private static var order: [String] = []

    static func stored(for folderURL: URL) -> MetadataIndex? {
        LibraryIO.serialized { indexes[folderURL.path] }
    }

    static func store(_ index: MetadataIndex, for folderURL: URL) {
        LibraryIO.serialized {
            let key = folderURL.path
            indexes[key] = index
            order.removeAll { $0 == key }
            order.append(key)
            while order.count > capacity {
                indexes[order.removeFirst()] = nil
            }
        }
    }

    static func drop(for folderURL: URL) {
        LibraryIO.serialized {
            indexes[folderURL.path] = nil
            order.removeAll { $0 == folderURL.path }
        }
    }
}
