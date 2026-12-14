import Foundation
import Testing
@testable import MSRCore

/// Issue #11: "Delete Audio, Keep Notes", sizes, retention candidates and the
/// new settings fields. Temporary folders only.
@Suite("Storage management")
struct StorageManagementTests {
    // MARK: Delete Audio, Keep Notes

    @Test func refusesWithoutANonEmptyTranscript() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "No Notes")
        #expect(throws: RecordingLibraryError.transcriptRequiredToRemoveAudio) {
            try library.deleteAudioKeepingNotes(item)
        }
        try library.writeTranscript("  \n\t ", for: item)
        #expect(throws: RecordingLibraryError.transcriptRequiredToRemoveAudio) {
            try library.deleteAudioKeepingNotes(item)
        }
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
        #expect(try library.loadRecordings().first?.hasAudio == true)
    }

    @Test func removesOnlyTheAudioAndKeepsTheNotes() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let original = try folder.addRecording(library, name: "Weekly Sync")
        let segments = [TranscriptSegment(speaker: "Speaker 1", startTime: 0, endTime: 1, text: "Hello there")]
        try library.writeTranscriptBundle("Speaker 1:\nHello there", segments: segments, for: original)
        try library.writeSummary("## Summary\nShort.", for: original)
        try library.storeWaveformCache([0.1, 0.5, 0.2], for: original)
        #expect(FileManager.default.fileExists(atPath: original.waveformURL.path))

        let updated = try library.deleteAudioKeepingNotes(original)

        #expect(!updated.hasAudio)
        #expect(updated.metadata.audioRemovedAt != nil)
        #expect(updated.id == original.id)
        #expect(updated.metadata.audioFileName == original.metadata.audioFileName)
        #expect(updated.displayName == "Weekly Sync")
        #expect(!FileManager.default.fileExists(atPath: original.audioURL.path))
        #expect(!FileManager.default.fileExists(atPath: original.waveformURL.path))
        for kept in [original.metadataURL, original.transcriptURL, original.transcriptSegmentsURL, original.summaryURL] {
            #expect(FileManager.default.fileExists(atPath: kept.path), "\(kept.lastPathComponent) must be kept")
        }
        #expect(!folder.names().contains { $0.hasPrefix(".delete-") }, "journal must be removed")
        // Idempotent: a second call changes nothing.
        let again = try library.deleteAudioKeepingNotes(updated)
        #expect(again.metadata.audioRemovedAt == updated.metadata.audioRemovedAt)

        // Through the patched index (rename reads it), then a full scan.
        let renamed = try library.rename(updated, to: "Weekly Sync Notes")
        #expect(!renamed.hasAudio)
        MetadataIndex.drop(for: folder.url)
        let scanned = try #require(try RecordingLibrary(folderURL: folder.url).loadRecordings().first)
        #expect(scanned.id == original.id)
        #expect(!scanned.hasAudio)
        #expect(scanned.displayName == "Weekly Sync Notes")
        #expect(library.loadTranscriptSegments(for: scanned) == segments)
    }

    @Test func aMissingAudioFileDropsTheItemUnlessItWasRemovedOnPurpose() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Lost Audio")
        try FileManager.default.removeItem(at: item.audioURL)
        MetadataIndex.drop(for: folder.url)
        #expect(try library.loadRecordings().isEmpty)
    }

    @Test func journalReplayBeforeTheFlagKeepsTheAudio() throws {
        // Crash point 1: the journal was written, nothing else happened. The
        // replay never writes the flag itself (a failed live write would
        // otherwise delete audio the user was told was kept): the journal is
        // discarded and the recording keeps its audio.
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Interrupted")
        try library.writeTranscript("Kept text", for: item)
        try library.storeWaveformCache([0.3], for: item)
        try folder.writeAudioRemovalJournal(for: item, removedAt: Date(timeIntervalSince1970: 1_000))
        MetadataIndex.drop(for: folder.url)

        let loaded = try #require(try RecordingLibrary(folderURL: folder.url).loadRecordings().first)
        #expect(loaded.id == item.id)
        #expect(loaded.hasAudio)
        #expect(loaded.metadata.audioRemovedAt == nil)
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
        #expect(FileManager.default.fileExists(atPath: item.waveformURL.path))
        #expect(FileManager.default.fileExists(atPath: item.transcriptURL.path))
        #expect(!folder.names().contains { $0.hasPrefix(".delete-") })
    }

    @Test func journalReplayAfterTheMetadataWasFlaggedFinishesTheRemoval() throws {
        // Crash point 2: the metadata is flagged, the audio is still there.
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Half Done")
        try library.writeTranscript("Kept text", for: item)
        var metadata = item.metadata
        metadata.audioRemovedAt = Date(timeIntervalSince1970: 2_000)
        try folder.writeMetadata(metadata, to: item.metadataURL)
        // Flagged without a journal: loads without audio; the stray file stays.
        MetadataIndex.drop(for: folder.url)
        let flagged = try #require(try library.loadRecordings().first)
        #expect(!flagged.hasAudio)
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))

        try folder.writeAudioRemovalJournal(for: item, removedAt: Date(timeIntervalSince1970: 3_000))
        MetadataIndex.drop(for: folder.url)
        let loaded = try #require(try library.loadRecordings().first)
        #expect(!loaded.hasAudio)
        // The first removal date wins.
        #expect(loaded.metadata.audioRemovedAt == Date(timeIntervalSince1970: 2_000))
        #expect(!FileManager.default.fileExists(atPath: item.audioURL.path))
    }

    @Test func journalReplayNeverRemovesAudioItCannotFlag() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Unreadable")
        try library.writeTranscript("Kept text", for: item)
        try folder.writeAudioRemovalJournal(for: item, removedAt: Date(timeIntervalSince1970: 1_000))
        // The metadata (and its backup) became unreadable before the replay.
        try Data("not json".utf8).write(to: item.metadataURL)
        try? FileManager.default.removeItem(at: DurableFile.backupURL(for: item.metadataURL))
        MetadataIndex.drop(for: folder.url)
        _ = try library.loadRecordings()
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path), "audio removed without a flag")
        #expect(!folder.names().contains { $0.hasPrefix(".delete-") })

        // A metadata file from a newer schema is not rewritten either.
        let future = try folder.addRecording(library, name: "Future")
        var metadata = future.metadata
        metadata.schemaVersion = RecordingMetadata.currentSchemaVersion + 1
        try folder.writeMetadata(metadata, to: future.metadataURL)
        let before = try Data(contentsOf: future.metadataURL)
        try folder.writeAudioRemovalJournal(for: future, removedAt: Date())
        MetadataIndex.drop(for: folder.url)
        _ = try library.loadRecordings()
        #expect(FileManager.default.fileExists(atPath: future.audioURL.path))
        #expect(try Data(contentsOf: future.metadataURL) == before)
    }

    @Test func duplicateIDsAndNameUniquenessAreUnaffected() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Board Meeting")
        try library.writeTranscript("Minutes", for: item)
        let removed = try library.deleteAudioKeepingNotes(item)

        // A new recording with the same name still gets a unique one.
        let second = try folder.addRecording(library, name: "Board Meeting")
        #expect(second.displayName == "Board Meeting 2")
        // Reusing the removed recording's ID is still refused.
        let capture = folder.url.appendingPathComponent("dup.m4a")
        try Data("audio".utf8).write(to: capture)
        #expect(throws: RecordingLibraryError.duplicateRecordingID(removed.id)) {
            try library.finishRecording(
                temporaryAudioURL: capture, requestedName: "Copy", source: .microphone,
                startedAt: Date(), endedAt: Date(), recordingID: removed.id
            )
        }
        // A second (legacy-named) metadata file with the same ID, also without
        // audio: both are dropped, as before.
        var copy = removed.metadata
        copy.storageKey = nil
        copy.displayName = "copy"
        try folder.writeMetadata(copy, to: folder.url.appendingPathComponent("copy.json"))
        MetadataIndex.drop(for: folder.url)
        let ids = try library.loadRecordings().map(\.id)
        #expect(!ids.contains(removed.id))
        #expect(ids == [second.id])
    }

    @Test func deletingTheRecordingAfterwardsRemovesEverything() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Gone")
        try library.writeTranscriptBundle("Text", segments: [], for: item)
        try library.writeSummary("Summary", for: item)
        let removed = try library.deleteAudioKeepingNotes(item)
        try library.delete(removed)
        let key = item.storageBaseName
        #expect(!folder.names().contains { $0.hasPrefix(key) }, "left: \(folder.names())")
        #expect(try library.loadRecordings().isEmpty)
    }

    // MARK: Sizes

    @Test func storageFactsMatchTheFiles() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Sized", bytes: 4_096)
        try library.writeTranscript("Hello world", for: item)
        try library.writeTranscript("Hello world, edited", for: item) // leaves a .bak
        try library.writeSummary("Short summary", for: item)
        func size(_ name: String) -> Int64? {
            (try? FileManager.default.attributesOfItem(atPath: folder.url.appendingPathComponent(name).path))?[.size] as? Int64
        }
        let facts = RecordingStorageFacts.make(for: item, sizeOf: size)
        let expected = folder.names()
            .filter { $0.hasPrefix(item.storageBaseName) }
            .compactMap(size)
            .reduce(0, +)
        #expect(facts.audioBytes == 4_096)
        #expect(facts.totalBytes == expected)
        #expect(facts.transcriptBytes == Int64("Hello world, edited".utf8.count))

        let removed = try library.deleteAudioKeepingNotes(item)
        let after = RecordingStorageFacts.make(for: removed, sizeOf: size)
        let remaining = folder.names()
            .filter { $0.hasPrefix(item.storageBaseName) }
            .compactMap(size)
            .reduce(0, +)
        #expect(after.audioBytes == 0)
        #expect(after.totalBytes == remaining)
        #expect(after.totalBytes < facts.totalBytes)
    }

    // MARK: Retention

    @Test func retentionCandidatesTable() throws {
        let now = Date(timeIntervalSince1970: 400 * 86_400)
        let day: TimeInterval = 86_400
        func recording(_ name: String, endedDaysAgo: Double, importedDaysAgo: Double? = nil, removed: Bool = false) -> RecordingItem {
            let ended = now.addingTimeInterval(-endedDaysAgo * day)
            let metadata = RecordingMetadata(
                id: UUID(), displayName: name, source: .microphone, audioFileName: "\(name).m4a",
                startedAt: ended.addingTimeInterval(-60), endedAt: ended, durationSeconds: 60,
                createdAt: ended, updatedAt: ended,
                importedAt: importedDaysAgo.map { now.addingTimeInterval(-$0 * day) },
                audioRemovedAt: removed ? now : nil
            )
            return RecordingItem(metadata: metadata, folderURL: URL(fileURLWithPath: "/tmp"))
        }
        let old = recording("old", endedDaysAgo: 40)
        let older = recording("older", endedDaysAgo: 100)
        let young = recording("young", endedDaysAgo: 29)
        let exactly = recording("exactly", endedDaysAgo: 30)
        let noTranscript = recording("noTranscript", endedDaysAgo: 50)
        let removed = recording("removed", endedDaysAgo: 50, removed: true)
        let importedRecently = recording("importedRecently", endedDaysAgo: 700, importedDaysAgo: 2)
        let playing = recording("playing", endedDaysAgo: 60)
        let queued = recording("queued", endedDaysAgo: 60)
        let running = recording("running", endedDaysAgo: 60)
        let failedJob = recording("failedJob", endedDaysAgo: 60)
        let noFacts = recording("noFacts", endedDaysAgo: 60)
        let all = [old, older, young, exactly, noTranscript, removed, importedRecently, playing, queued, running, failedJob, noFacts]
        var facts: [UUID: RecordingStorageFacts] = [:]
        for item in all where item.id != noFacts.id {
            facts[item.id] = RecordingStorageFacts(audioBytes: 1_000, totalBytes: 1_200, transcriptBytes: item.id == noTranscript.id ? 0 : 50)
        }
        func job(_ item: RecordingItem, _ status: TranscriptionJobStatus) -> TranscriptionJob {
            var job = TranscriptionJob.queue(recordingID: item.id, recordingName: item.displayName, audioFileName: "a.m4a", provider: .elevenLabs, replacingExistingTranscript: false)
            job.status = status
            return job
        }
        let jobs = [job(queued, .queued), job(running, .running), job(failedJob, .failed)]

        let names = AudioRetention.candidates(
            recordings: all, facts: facts, jobs: jobs, excluded: [playing.id], now: now, days: 30
        ).map(\.displayName)
        #expect(names == ["older", "failedJob", "old", "exactly"])

        #expect(AudioRetention.candidates(recordings: all, facts: facts, jobs: jobs, now: now, days: 0).isEmpty)
        #expect(AudioRetention.candidates(recordings: all, facts: facts, jobs: jobs, now: now, days: 365).isEmpty)
        let ninety = AudioRetention.candidates(recordings: all, facts: facts, jobs: [], now: now, days: 90)
        #expect(ninety.map(\.displayName) == ["older"])
        #expect(ninety.first?.audioBytes == 1_000)
    }

    @Test func retentionPassIsDueOncePerDay() {
        let now = Date(timeIntervalSince1970: 10 * 86_400)
        #expect(AudioRetention.isPassDue(lastPass: nil, now: now))
        #expect(!AudioRetention.isPassDue(lastPass: now.addingTimeInterval(-3_600), now: now))
        #expect(AudioRetention.isPassDue(lastPass: now.addingTimeInterval(-86_400), now: now))
        // A clock set back never blocks the pass forever.
        #expect(AudioRetention.isPassDue(lastPass: now.addingTimeInterval(3_600), now: now))
    }

    // MARK: Settings and metadata decoding

    @Test func legacySettingsDecodeWithStorageDefaults() throws {
        let legacy = Data(#"{"provider":"elevenlabs","sortOrder":"durationLongest"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
        #expect(settings.audioRetentionDays == nil)
        #expect(settings.sortOrder == .durationLongest)

        let future = Data(#"{"provider":"elevenlabs","sortOrder":"byColor","audioRetentionDays":-5,"autoTitle":false}"#.utf8)
        let fallback = try JSONDecoder().decode(AppSettings.self, from: future)
        #expect(fallback.sortOrder == .newest)
        #expect(fallback.audioRetentionDays == nil)
        #expect(!fallback.autoTitle)

        var current = AppSettings.default
        current.sortOrder = .sizeLargest
        current.audioRetentionDays = 90
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(current))
        #expect(roundTrip == current)
    }

    @Test func legacyMetadataHasAudio() throws {
        let json = """
        {"id":"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA","displayName":"Old","source":"microphone",
         "audioFileName":"Old.m4a","startedAt":"1970-01-01T00:00:10Z","endedAt":"1970-01-01T00:00:20Z",
         "durationSeconds":10,"createdAt":"1970-01-01T00:00:20Z","updatedAt":"1970-01-01T00:00:20Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(RecordingMetadata.self, from: Data(json.utf8))
        #expect(metadata.audioRemovedAt == nil)
        #expect(RecordingItem(metadata: metadata, folderURL: URL(fileURLWithPath: "/tmp")).hasAudio)
    }

    /// 1.5 recording qualities (#12) against the 1.4B upload compression
    /// decision: Voice (64 kbps mono) is sent as recorded, Standard is
    /// transcoded; an audio-removed + quality metadata round-trip keeps both fields.
    @Test func recordingQualitiesMeetTheUploadCompressionDecision() throws {
        let policy = UploadCompressionPolicy.default
        let duration: TimeInterval = 600
        func bytes(_ quality: RecordingQuality) -> Int64 {
            Int64(Double(quality.nominalBitRate) * duration / 8)
        }
        #expect(policy.shouldCompress(pathExtension: "m4a", fileBytes: bytes(.standard), durationSeconds: duration, compressionEnabled: true))
        #expect(!policy.shouldCompress(pathExtension: "m4a", fileBytes: bytes(.voice), durationSeconds: duration, compressionEnabled: true))

        var metadata = RecordingMetadata(
            id: UUID(), storageKey: "recording-x", displayName: "Q", source: .micAndSystem, audioFileName: "recording-x.m4a",
            startedAt: Date(timeIntervalSince1970: 0), endedAt: Date(timeIntervalSince1970: 10), durationSeconds: 10,
            createdAt: Date(timeIntervalSince1970: 10), updatedAt: Date(timeIntervalSince1970: 10),
            excludedApplications: ["Music"]
        )
        metadata.audioRemovedAt = Date(timeIntervalSince1970: 100)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(RecordingMetadata.self, from: try encoder.encode(metadata))
        #expect(decoded.audioRemovedAt == Date(timeIntervalSince1970: 100))
        #expect(decoded.excludedApplications == ["Music"])
    }
}

private final class StorageTempFolder: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        MetadataIndex.drop(for: url.standardizedFileURL)
        try? FileManager.default.removeItem(at: url)
    }

    func addRecording(_ library: RecordingLibrary, name: String, bytes: Int = 64) throws -> RecordingItem {
        let capture = url.appendingPathComponent("capture-\(UUID().uuidString).m4a")
        try Data(repeating: 7, count: bytes).write(to: capture)
        return try library.finishRecording(
            temporaryAudioURL: capture, requestedName: name, source: .microphone,
            startedAt: Date(timeIntervalSince1970: 1_000), endedAt: Date(timeIntervalSince1970: 1_060)
        )
    }

    func names() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    func writeMetadata(_ metadata: RecordingMetadata, to fileURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: fileURL)
    }

    /// The `.delete-<id>.json` journal an audio removal writes first.
    func writeAudioRemovalJournal(for item: RecordingItem, removedAt: Date) throws {
        let files = [item.audioURL, item.waveformURL].flatMap { [$0.lastPathComponent, $0.lastPathComponent + ".bak"] }
        let object: [String: Any] = [
            "recordingID": item.id.uuidString,
            "fileNames": files,
            "audioRemovedAt": ISO8601DateFormatter().string(from: removedAt),
            "metadataFileName": item.metadataURL.lastPathComponent
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: url.appendingPathComponent(".delete-\(item.id.uuidString).json"))
    }
}

/// 1.5 review, findings 2 and 11: a failed flag write never leaves a journal
/// that deletes the audio later, replay never throws out of a load, and a
/// lost flag (corrupt metadata, unflagged backup) keeps the notes listed.
@Suite("1.5 review: audio-removal journal")
struct AudioRemovalJournalReviewTests {
    @Test func failedFlagWriteRemovesTheJournalAndKeepsTheAudio() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Flag Fails")
        try library.writeTranscript("Kept text", for: item)
        // A non-empty directory where the metadata backup goes makes the
        // metadata write fail (the backup link cannot be replaced).
        let blocker = DurableFile.backupURL(for: item.metadataURL)
        try? FileManager.default.removeItem(at: blocker)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blocker.appendingPathComponent("keep"))

        #expect(throws: (any Error).self) { try library.deleteAudioKeepingNotes(item) }
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
        #expect(!folder.names().contains { $0.hasPrefix(".delete-") }, "journal left behind")

        // The next load (blocker gone) must not remove the audio either.
        try FileManager.default.removeItem(at: blocker)
        MetadataIndex.drop(for: folder.url)
        let loaded = try #require(try RecordingLibrary(folderURL: folder.url).loadRecordings().first)
        #expect(loaded.hasAudio)
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
    }

    @Test func aFailingJournalNeverEmptiesTheLibrary() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let kept = try folder.addRecording(library, name: "Still Listed")
        // A delete journal naming a file outside the folder throws on every replay.
        let bad: [String: Any] = ["recordingID": UUID().uuidString, "fileNames": ["../outside.m4a"]]
        try JSONSerialization.data(withJSONObject: bad)
            .write(to: folder.url.appendingPathComponent(".delete-\(UUID().uuidString).json"))
        MetadataIndex.drop(for: folder.url)
        let loaded = try RecordingLibrary(folderURL: folder.url).loadRecordings()
        #expect(loaded.map(\.id) == [kept.id])
        MetadataIndex.drop(for: folder.url)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().map(\.id) == [kept.id])
    }

    @Test func corruptFlaggedMetadataWithUnflaggedBackupKeepsTheNotesListed() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "Lost Flag")
        try library.writeTranscript("Kept text", for: item)
        let removed = try library.deleteAudioKeepingNotes(item)
        #expect(!removed.hasAudio)
        // The flagged metadata becomes unreadable; its `.bak` predates the flag.
        try Data("not json".utf8).write(to: item.metadataURL)
        MetadataIndex.drop(for: folder.url)

        let loaded = try #require(try RecordingLibrary(folderURL: folder.url).loadRecordings().first)
        #expect(loaded.id == item.id)
        #expect(!loaded.hasAudio)
        #expect(FileManager.default.fileExists(atPath: item.transcriptURL.path))
        MetadataIndex.drop(for: folder.url)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().first?.hasAudio == false)
    }

    @Test func missingAudioWithoutNotesStaysHidden() throws {
        let folder = try StorageTempFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let item = try folder.addRecording(library, name: "No Notes")
        try library.rename(item, to: "No Notes Renamed")   // creates a `.bak`
        try FileManager.default.removeItem(at: item.audioURL)
        try Data("not json".utf8).write(to: item.metadataURL)
        MetadataIndex.drop(for: folder.url)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().isEmpty)
    }
}
