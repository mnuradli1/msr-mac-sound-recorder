import CryptoKit
import Foundation

/// When a recording's meeting notes are written to the notes folder
/// (`AppSettings.notesSyncWhen`).
public enum NotesSyncTrigger: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Once the recording has a summary (auto or manual).
    case summaryReady
    /// As soon as the recording has a transcript.
    case transcriptReady

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .summaryReady: "When the summary is ready"
        case .transcriptReady: "When the transcript is ready"
        }
    }

    /// Whether a recording with this transcript/summary should get a note.
    public func isMet(hasTranscript: Bool, hasSummary: Bool) -> Bool {
        switch self {
        case .summaryReady: hasSummary
        case .transcriptReady: hasTranscript || hasSummary
        }
    }
}

// MARK: - File names

/// Resolves `AppSettings.notesFileNameTemplate` (`{date}`, `{time}`, `{title}`)
/// into a safe Markdown file base name.
public enum NotesFileNameTemplate {
    public static let defaultTemplate = "{date} {time} \u{2013} {title}"
    /// Longest base name, in characters (grapheme clusters).
    public static let maximumLength = 120
    /// Longest base name in UTF-8 bytes, leaving room for ` (MSR update) 99.md`
    /// under the 255-byte file-name limit of APFS/HFS+.
    public static let maximumUTF8Bytes = 200
    static let fallbackName = "Meeting Notes"

    /// The base name (no extension) for a note titled `title` recorded at `date`.
    /// `{date}` is `yyyy-MM-dd`, `{time}` is `HH.mm` in `timeZone`; unknown
    /// tokens stay as typed. An empty template uses `defaultTemplate`.
    public static func resolve(_ template: String, title: String, date: Date, timeZone: TimeZone = .current) -> String {
        let pattern = template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultTemplate : template
        let resolved = pattern
            .replacingOccurrences(of: "{date}", with: format(date, "yyyy-MM-dd", timeZone: timeZone))
            .replacingOccurrences(of: "{time}", with: format(date, "HH.mm", timeZone: timeZone))
            .replacingOccurrences(of: "{title}", with: title)
        return sanitize(resolved)
    }

    /// `value` made safe as a file base name: path separators, `:` and other
    /// reserved characters become spaces, whitespace is collapsed, leading dots
    /// are removed (no hidden files), and the result is cut on a character
    /// boundary to `maximumLength` characters and `maximumUTF8Bytes` bytes.
    public static func sanitize(_ value: String) -> String {
        var name = FileNameSanitizer.sanitizedBaseName(value, fallback: fallbackName)
        while let first = name.first, first == "." || first.isWhitespace {
            name.removeFirst()
        }
        var limited = ""
        var bytes = 0
        for character in name {
            let size = String(character).utf8.count
            if limited.count >= maximumLength || bytes + size > maximumUTF8Bytes { break }
            limited.append(character)
            bytes += size
        }
        let trimmed = limited.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackName : trimmed
    }

    /// `base.md`, or `base 2.md`, `base 3.md`… : the first name `isTaken` refuses.
    public static func uniqueFileName(base: String, isTaken: (String) -> Bool) -> String {
        let first = "\(base).md"
        if !isTaken(first) { return first }
        var index = 2
        while true {
            let candidate = "\(base) \(index).md"
            if !isTaken(candidate) { return candidate }
            index += 1
        }
    }

    /// The sibling written when the user changed `fileName` in the folder.
    public static func conflictFileName(for fileName: String) -> String {
        let base = fileName.hasSuffix(".md") ? String(fileName.dropLast(3)) : fileName
        return "\(base) (MSR update).md"
    }

    private static func format(_ date: Date, _ pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

// MARK: - Document

/// The Markdown file written to the notes folder: YAML front matter followed
/// by `TranscriptExporter.meetingNotesMarkdown`.
public enum MeetingNotesDocument {
    public static let tags = ["meeting", "msr"]

    public static func render(_ input: MeetingNotesExportInput, timeZone: TimeZone = .current) -> String {
        frontMatter(
            title: input.recording.displayName,
            date: input.recording.startedAt,
            durationSeconds: input.recording.durationSeconds,
            source: input.recording.source.displayName,
            speakers: speakers(in: input),
            recordingID: input.recording.id,
            timeZone: timeZone
        ) + "\n" + TranscriptExporter.meetingNotesMarkdown(input)
    }

    /// ```
    /// ---
    /// title: "…"
    /// date: 2026-12-14T09:38:00+07:00
    /// duration: "02:31:23"
    /// source: Mic + System
    /// speakers: [Sarah, "Speaker 2"]
    /// tags: [meeting, msr]
    /// msr_id: <UUID>
    /// ---
    /// ```
    public static func frontMatter(
        title: String,
        date: Date,
        durationSeconds: TimeInterval,
        source: String,
        speakers: [String],
        recordingID: UUID,
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        let lines: [String] = [
            "---",
            "title: \(yamlQuoted(title))",
            "date: \(formatter.string(from: date))",
            "duration: \(yamlQuoted(duration(durationSeconds)))",
            "source: \(yamlScalar(source))",
            "speakers: \(yamlFlowList(speakers))",
            "tags: \(yamlFlowList(tags))",
            "msr_id: \(recordingID.uuidString)",
            "---"
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Distinct speaker names in order of first appearance (saved segments
    /// while they match the transcript, else the transcript's speaker blocks).
    public static func speakers(in input: MeetingNotesExportInput) -> [String] {
        let readable = TranscriptParser.readableTranscript(saved: input.segments, transcript: input.transcript).segments
        let segments = readable.isEmpty ? TranscriptParser.segments(from: input.transcript) : readable
        var seen = Set<String>()
        var result: [String] = []
        for segment in segments {
            let name = segment.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            result.append(name)
        }
        return result
    }

    public static func sha256(_ text: String) -> String {
        sha256(Data(text.utf8))
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: YAML

    /// A double-quoted YAML string: `\`, `"` and control characters escaped;
    /// everything else (emoji, accents) kept as UTF-8.
    public static func yamlQuoted(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
                    || scalar.value == 0x2028 || scalar.value == 0x2029 || scalar.value == 0xFEFF {
                    result += String(format: "\\u%04X", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    /// A block value: plain when it is unambiguous (letters, digits, spaces
    /// and `+ . _ -`, starting with a letter, not a YAML keyword), else quoted.
    static func yamlScalar(_ value: String) -> String {
        isPlainSafe(value, allowSpaces: true) ? value : yamlQuoted(value)
    }

    /// `[a, "b c"]`: items are plain only when they are a single safe word.
    static func yamlFlowList(_ values: [String]) -> String {
        "[" + values.map { isPlainSafe($0, allowSpaces: false) ? $0 : yamlQuoted($0) }.joined(separator: ", ") + "]"
    }

    private static let reservedWords: Set<String> = [
        "true", "false", "yes", "no", "on", "off", "y", "n", "null", "nan", "inf"
    ]

    private static func isPlainSafe(_ value: String, allowSpaces: Bool) -> Bool {
        guard let first = value.unicodeScalars.first, CharacterSet.letters.contains(first),
              value == value.trimmingCharacters(in: .whitespaces),
              !reservedWords.contains(value.lowercased())
        else { return false }
        var allowed = CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "_.-"))
        if allowSpaces { allowed.formUnion(CharacterSet(charactersIn: " +")) }
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d:%02d", value / 3_600, value / 60 % 60, value % 60)
    }
}

// MARK: - Sync state and decision

/// What MSR knows about the note it wrote for one recording.
public struct NotesSyncRecord: Codable, Equatable, Sendable {
    /// File name of the note, relative to the notes folder.
    public var relativePath: String
    /// SHA-256 of the bytes MSR last wrote there.
    public var contentHash: String
    /// The user deleted the note: it is not recreated automatically.
    public var detached: Bool
    /// The `(MSR update)` sibling written while the note has the user's edits.
    public var conflictRelativePath: String?
    public var conflictHash: String?
    /// When a write first found the note missing (and no moved copy): the
    /// note is detached only if it is still missing at a write at least
    /// `NotesSyncPolicy.missingGraceInterval` later (a delete-and-recreate
    /// by another app never detaches it).
    public var missingSince: Date?
    /// The user moved or renamed the note (found again by its `msr_id`):
    /// MSR keeps that name and folder instead of renaming it to the template.
    public var userPlaced: Bool?

    public init(
        relativePath: String,
        contentHash: String,
        detached: Bool = false,
        conflictRelativePath: String? = nil,
        conflictHash: String? = nil,
        missingSince: Date? = nil,
        userPlaced: Bool? = nil
    ) {
        self.relativePath = relativePath
        self.contentHash = contentHash
        self.detached = detached
        self.conflictRelativePath = conflictRelativePath
        self.conflictHash = conflictHash
        self.missingSince = missingSince
        self.userPlaced = userPlaced
    }
}

/// The recording → note maps, one per notes folder (keyed by its standardized
/// path): switching folders and back keeps each folder's notes attached.
public struct NotesSyncState: Codable, Equatable, Sendable {
    public var folders: [String: [UUID: NotesSyncRecord]]

    public init(folders: [String: [UUID: NotesSyncRecord]] = [:]) {
        self.folders = folders
    }

    public static func key(for folder: URL) -> String {
        folder.standardizedFileURL.path
    }

    public func records(in folder: URL) -> [UUID: NotesSyncRecord] {
        folders[Self.key(for: folder)] ?? [:]
    }

    public subscript(folder: URL, recordingID: UUID) -> NotesSyncRecord? {
        get { folders[Self.key(for: folder)]?[recordingID] }
        set { folders[Self.key(for: folder), default: [:]][recordingID] = newValue }
    }
}

/// Why a write is requested.
public enum NotesSyncMode: Sendable, Equatable {
    /// A transcript/summary/title change while the setting is on.
    case automatic
    /// "Save all existing notes…": ignores the toggle, keeps detached notes detached.
    case bulk
    /// "Save Notes to Folder" for one recording: also re-attaches a deleted note.
    case manual
}

/// The note file at the recorded path, as found on disk.
public enum NotesFileState: Equatable, Sendable {
    case missing
    case present(hash: String)
}

public enum NotesSyncSkipReason: String, Equatable, Sendable {
    case disabled, notReady, detached, upToDate
}

public enum NotesSyncDecision: Equatable, Sendable {
    case skip(NotesSyncSkipReason)
    /// The folder is missing, unmounted or not a folder: retry later, change nothing.
    case folderUnavailable
    /// Write a new note (at a free variant of the desired name).
    case create
    /// Rewrite the recorded note, moving it to `renameTo` first when the title changed.
    case update(renameTo: String?)
    /// The user deleted the note: remember it, do not recreate it.
    case markDetached
    /// The note is missing for the first time (or only briefly): remember
    /// when, write nothing, decide at a later write.
    case awaitMissing
    /// The user changed the note: leave it, write the `(MSR update)` sibling.
    case conflict
}

public enum NotesSyncPolicy {
    /// How long a note must stay missing (across two writes) before it is detached.
    public static let missingGraceInterval: TimeInterval = 30

    /// Whether a note first seen missing at `missingSince` counts as deleted at `now`.
    public static func missingConfirmed(since missingSince: Date?, now: Date, grace: TimeInterval = missingGraceInterval) -> Bool {
        guard let missingSince else { return false }
        return now.timeIntervalSince(missingSince) >= grace
    }

    /// - Parameters:
    ///   - triggerMet: the recording has what the trigger needs (for `.manual`
    ///     and `.bulk`, a transcript or a summary).
    ///   - fileState: the file at `record.relativePath` (`.missing` without a record).
    ///   - newHash: SHA-256 of the note MSR would write now.
    ///   - desiredFileName: the file name the current title and template give.
    public static func decide(
        enabled: Bool,
        mode: NotesSyncMode,
        triggerMet: Bool,
        folderAvailable: Bool,
        record: NotesSyncRecord?,
        fileState: NotesFileState,
        newHash: String,
        desiredFileName: String,
        missingConfirmed: Bool = true
    ) -> NotesSyncDecision {
        if mode == .automatic && !enabled { return .skip(.disabled) }
        if !triggerMet { return .skip(.notReady) }
        if !folderAvailable { return .folderUnavailable }
        guard let record else { return .create }
        if record.detached {
            return mode == .manual ? .create : .skip(.detached)
        }
        switch fileState {
        case .missing:
            if mode == .manual { return .create }
            return missingConfirmed ? .markDetached : .awaitMissing
        case .present(let hash) where hash != record.contentHash:
            // The user's version stays; a copy only when MSR has something new.
            return newHash == record.contentHash ? .skip(.upToDate) : .conflict
        case .present:
            let rename = desiredFileName == record.relativePath ? nil : desiredFileName
            if rename == nil && newHash == record.contentHash { return .skip(.upToDate) }
            return .update(renameTo: rename)
        }
    }
}
