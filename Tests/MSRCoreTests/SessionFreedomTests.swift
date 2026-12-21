import AppKit
import Foundation
import Testing
import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder

/// 1.4B: the library and AI actions stay usable during a recording session,
/// and none of them can knock the session out of `.recording`. Uses the
/// replay recorder, a private library, keys that exist only in memory and
/// provider clients on a stub `URLProtocol`: nothing reaches a provider, the
/// Keychain or the user's library.
@Suite("Use the app while recording", .serialized)
@MainActor
struct SessionFreedomTests {
    @Test(.timeLimit(.minutes(2)))
    func libraryAndAIActionsNeverChangeTheSessionState() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha planning", transcript: "Speaker 1:\nAlpha budget talk.", summary: "Old summary")
        let bravo = try fixture.addRecording(name: "Bravo review")
        let charlie = try fixture.addRecording(name: "Charlie retro")
        await model.refreshLibrary()
        model.select(alpha)

        await model.startRecording()
        let recordingState = model.workflowState
        #expect(recordingState == .recording(source: .microphone))
        let before = Set(model.recordings.map(\.id))
        func expectRecording(_ step: String) {
            #expect(model.workflowState == recordingState, "\(step) changed the session to \(model.workflowState)")
            #expect(model.isRecording, "\(step) stopped the session")
        }

        // Select and search.
        model.select(bravo)
        #expect(model.selectedRecording?.id == bravo.id)
        expectRecording("select")
        model.recordingSearchQuery = "Charlie"
        model.scheduleRecordingSearch()
        #expect(await waitUntil { model.filteredRecordings.map(\.id) == [charlie.id] })
        expectRecording("search")
        model.clearRecordingSearch()

        // Rename the selection, delete another recording, import a file.
        model.renameDraft = "Bravo renamed"
        model.applyRename()
        #expect(model.selectedRecording?.displayName == "Bravo renamed")
        expectRecording("rename")
        model.delete(charlie)
        #expect(!model.recordings.contains { $0.id == charlie.id })
        expectRecording("delete")
        let importURL = fixture.folder.deletingLastPathComponent().appendingPathComponent("import-\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: SessionFixture.clip, to: importURL)
        defer { try? FileManager.default.removeItem(at: importURL) }
        await model.importRecordings(from: [importURL])
        expectRecording("import")
        let imported = try #require(model.recordings.first { $0.displayName == importURL.deletingPathExtension().lastPathComponent })

        // Summaries: a failing one reports through the activity notice only.
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        fixture.stub.set(.status(500, Data("down".utf8)), path: fixture.responsesPath)
        await model.summarizeSelected()
        expectRecording("summarize (failing)")
        #expect(model.activityNotice?.severity == .error)
        #expect(model.workflowErrorMessage == nil)
        fixture.stub.set(.status(200, Data(#"{"output":[{"content":[{"type":"output_text","text":"New summary"}]}]}"#.utf8)), path: fixture.responsesPath)
        await model.summarizeSelected()
        expectRecording("summarize (succeeding)")
        #expect(model.summaryText == "New summary")
        #expect(model.activityNotice == nil)

        // Unsaved edits are flushed while recording.
        model.transcriptText += "\nSpeaker 2:\nEdited while recording."
        model.scheduleTranscriptAutosave()
        model.flushTranscriptEdits()
        model.summaryText = "Edited summary"
        model.scheduleSummaryAutosave()
        model.flushSummaryEdits()
        expectRecording("flush edits")
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8).contains("Edited while recording."))
        #expect(try String(contentsOf: alpha.summaryURL, encoding: .utf8) == "Edited summary")

        // Export preview and copy.
        model.selectedExportFormat = .markdown
        model.updateExportPreview()
        #expect(!model.exportPreview.isEmpty)
        expectRecording("export preview")

        // Transcription: enqueue (rejected with 401, never retried), retry, cancel.
        fixture.stub.set(.status(401, Data("bad key".utf8)), path: fixture.transcriptionPath)
        model.select(imported)
        await model.transcribeSelected()
        expectRecording("enqueue transcription")
        #expect(await waitUntil { model.job(for: imported.id)?.status == .failed })
        #expect(model.job(for: imported.id)?.automaticRetryCount == 0)
        #expect(model.job(for: imported.id)?.nextAttemptAt == nil)
        expectRecording("transcription failed")
        fixture.stub.set(.delayed(5, 401, Data("slow".utf8)), path: fixture.transcriptionPath)
        model.retryTranscription(recordingID: imported.id)
        expectRecording("retry transcription")
        #expect(await waitUntil { model.job(for: imported.id)?.status == .running })
        model.cancelTranscription(recordingID: imported.id)
        expectRecording("cancel transcription")
        #expect(await waitUntil { model.activeTranscriptionJob == nil })
        #expect(model.job(for: imported.id)?.status == .cancelled)

        // Library reloads, including one that fails, leave the session alone.
        await model.refreshLibrary()
        expectRecording("refreshLibrary")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fixture.folder.path)
        await model.refreshLibrary()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.folder.path)
        expectRecording("refreshLibrary (failing)")
        #expect(model.activityNotice?.severity == .error)
        #expect(!model.recoveryMessage.contains("recovered"))
        await model.refreshLibrary()

        // The session still finalizes to exactly one new recording, and the
        // selection the user made during it is kept, with an "Open" notice.
        let selectedBeforeStop = model.selectedRecording?.id
        await model.stopRecording()
        #expect(model.workflowState == .saved)
        let added = model.recordings.filter { !before.contains($0.id) && $0.id != imported.id }
        #expect(added.count == 1)
        let saved = try #require(added.first)
        #expect(model.selectedRecording?.id == selectedBeforeStop)
        #expect(model.activityNotice?.openRecordingID == saved.id)
        #expect(try fixture.library.loadRecordings().filter { !before.contains($0.id) && $0.id != imported.id }.count == 1)
        model.openActivityNoticeRecording()
        #expect(model.selectedRecording?.id == saved.id)
    }

    /// The row menu's Rename on a recording other than the selection must not
    /// flush the selection's editor text into it.
    @Test func contextMenuRenameOfAnotherRecordingKeepsItsSidecars() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nAlpha text.", summary: "Alpha summary")
        let bravo = try fixture.addRecording(name: "Bravo", transcript: "Speaker 1:\nBravo text.", summary: "Bravo summary")
        await model.refreshLibrary()
        model.select(alpha)
        await model.startRecording()
        model.startRename(bravo)
        model.renameDraft = "Bravo renamed"
        model.applyRename()
        #expect(model.selectedRecording?.displayName == "Bravo renamed")
        #expect(try String(contentsOf: bravo.transcriptURL, encoding: .utf8) == "Speaker 1:\nBravo text.")
        #expect(try String(contentsOf: bravo.summaryURL, encoding: .utf8) == "Bravo summary")
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nAlpha text.")
        #expect(model.isRecording)
        await model.stopRecording()
    }

    @Test func finalizeSelectsTheNewRecordingWhenTheUserStayed() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha")
        await model.refreshLibrary()
        model.select(alpha)
        await model.startRecording()
        await model.stopRecording()
        let saved = try #require(model.recordings.first { $0.id != alpha.id })
        #expect(model.selectedRecording?.id == saved.id)
        #expect(model.activityNotice == nil)
    }

    @Test func unsavedEditsSurviveTheSaveAndKeepTheirRecordingSelected() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOriginal.")
        await model.refreshLibrary()
        model.select(alpha)
        await model.startRecording()
        model.transcriptText = "Speaker 1:\nTyped during the meeting."
        model.scheduleTranscriptAutosave()
        await model.stopRecording()
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nTyped during the meeting.")
        #expect(model.selectedRecording?.id == alpha.id)
        #expect(model.transcriptText == "Speaker 1:\nTyped during the meeting.")
        #expect(model.activityNotice?.openRecordingID != nil)
    }

    @Test func playbackDuringASessionShowsTheHeadphonesNoteOnce() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        model.playbackMuted = true
        let alpha = try fixture.addRecording(name: "Alpha")
        await model.refreshLibrary()
        await model.startRecording()
        model.select(alpha)
        #expect(model.canPlaySelectedRecording)
        model.togglePlayback()
        #expect(model.isPlaying)
        #expect(model.activityNotice?.message == "Playback may be picked up by the microphone; use headphones.")
        model.togglePlayback()
        model.clearActivityNotice()
        model.togglePlayback()
        #expect(model.activityNotice == nil)
        model.stopPlayback()
        #expect(model.isRecording)
        #expect(!model.canChangeCaptureConfiguration)
        #expect(!RecordingInteractionPolicy.canRecoverInterruptedRecordings(during: model.workflowState))
        await model.stopRecording()
        #expect(model.canChangeCaptureConfiguration)
    }

    @Test func folderSnapshotIgnoresTheSessionsOwnFiles() throws {
        let fixture = try SessionFixture()
        let names = [
            ".in-progress-microphone-1.m4a", ".in-progress-microphone-1.m4a.mic.caf", ".final-2.m4a",
            ".session-3.json", ".session-3.json.bak", ".publish-4.json", ".transcription-5.json", "recording-6.json"
        ]
        for name in names {
            try Data("x".utf8).write(to: fixture.folder.appendingPathComponent(name))
        }
        let snapshot = try #require(LibraryFolderSnapshot.capture(folderURL: fixture.folder))
        #expect(Set(snapshot.entries.keys) == [".publish-4.json", ".transcription-5.json", "recording-6.json"])
        // A growing capture file does not change the snapshot.
        try Data("grown audio".utf8).write(to: fixture.folder.appendingPathComponent(".in-progress-microphone-1.m4a"))
        #expect(LibraryFolderSnapshot.capture(folderURL: fixture.folder) == snapshot)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}

/// A private library, a replay recorder, keys only in memory, and provider
/// clients whose requests are answered by `SessionStubProtocol`.
@MainActor
final class SessionFixture {
    nonisolated static let clip = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/meeting-en.m4a")
    let folder: URL
    let model: AppViewModel
    let stub = SessionStub.shared
    /// The fixture's key store (keys only in memory).
    let keys: APIKeyStore
    let transcriptionPath: String
    let responsesPath: String
    var library: RecordingLibrary { RecordingLibrary(folderURL: folder) }

    /// - Parameter elevenLabsKey: `false` leaves the transcription provider
    ///   without a key (one can be added later through `keys`).
    init(elevenLabsKey: Bool = true) throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        transcriptionPath = "/\(id)/v1/speech-to-text"
        responsesPath = "/\(id)/v1/responses"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionStubProtocol.self]
        let session = URLSession(configuration: configuration)
        var environment: [String: String] = ["OPENAI_API_KEY": "test-openai"]
        if elevenLabsKey { environment["ELEVENLABS_API_KEY"] = "test-elevenlabs" }
        let keys = APIKeyStore(environment: environment, keychain: SessionTestKeychain())
        self.keys = keys
        let service = ProviderAIService(
            keyStore: keys,
            elevenLabs: ElevenLabsTranscriptionClient(
                endpoint: URL(string: "https://stub.invalid\(transcriptionPath)")!,
                urlSession: session,
                retryPolicy: .none
            ),
            openAI: OpenAIClient(
                transcriptionEndpoint: URL(string: "https://stub.invalid/\(id)/v1/audio/transcriptions")!,
                responsesEndpoint: URL(string: "https://stub.invalid\(responsesPath)")!,
                urlSession: session
            ),
            textModelProvider: .openAI
        )
        model = AppViewModel(
            recorder: FileReplayRecorder(clipURL: Self.clip),
            recordingsFolderOverride: folder,
            keyStore: keys,
            aiService: service
        )
        model.settingsPersistenceSuspended = true
        model.settings.provider = .elevenLabs
        model.settings.summaryProvider = .openAI
        model.settings.autoTranscribe = false
        model.settings.autoSummarize = false
        model.settings.compressUploads = false
        model.selectedSource = .microphone
    }

    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    func addRecording(name: String, transcript: String? = nil, summary: String? = nil) throws -> RecordingItem {
        let capture = folder.appendingPathComponent("capture-\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: Self.clip, to: capture)
        var recording = try library.finishRecording(
            temporaryAudioURL: capture, requestedName: name, source: .microphone,
            startedAt: Date().addingTimeInterval(-600), endedAt: Date().addingTimeInterval(-570)
        )
        if let transcript { recording = try library.writeTranscript(transcript, for: recording) }
        if let summary { recording = try library.writeSummary(summary, for: recording) }
        return recording
    }
}

final class SessionTestKeychain: KeychainStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    func read(service: String, account: String) -> String? { lock.withLock { items[account] } }
    func write(_ value: String, service: String, account: String) throws { lock.withLock { items[account] = value } }
    func delete(service: String, account: String) throws { lock.withLock { _ = items.removeValue(forKey: account) } }
}

/// Replies per URL path (each fixture has its own path prefix).
final class SessionStub: @unchecked Sendable {
    enum Reply {
        case status(Int, Data)
        case delayed(TimeInterval, Int, Data)
        case failure(URLError.Code)
    }

    static let shared = SessionStub()
    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    private var counts: [String: Int] = [:]

    func set(_ reply: Reply, path: String) { lock.withLock { replies[path] = reply } }

    func requestCount(path: String) -> Int { lock.withLock { counts[path] ?? 0 } }

    func take(path: String) -> Reply? {
        lock.withLock {
            counts[path, default: 0] += 1
            return replies[path]
        }
    }
}

final class SessionStubProtocol: URLProtocol, @unchecked Sendable {
    private let stopLock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = SessionStub.shared.take(path: request.url?.path ?? "") ?? .status(404, Data())
        switch reply {
        case let .status(status, body):
            deliver(status: status, body: body, after: 0)
        case let .delayed(delay, status, body):
            deliver(status: status, body: body, after: delay)
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {
        stopLock.withLock { stopped = true }
    }

    private func deliver(status: Int, body: Data, after delay: TimeInterval) {
        let url = request.url ?? URL(string: "https://stub.invalid")!
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard !stopLock.withLock({ stopped }) else { return }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
