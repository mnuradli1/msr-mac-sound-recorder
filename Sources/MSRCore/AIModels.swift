import Foundation

public enum AIProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case elevenLabs = "elevenlabs"
    case openAI = "openai"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .elevenLabs:
            return "ElevenLabs"
        case .openAI:
            return "OpenAI"
        }
    }
}

/// Which API key a credential belongs to. Transcription providers
/// (`AIProvider`) and text-model providers (`TextModelProvider`) both map onto
/// it. `keychainAccount` values are the identifiers saved keys already use, so
/// they must never change.
public enum CredentialProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case elevenLabs, openAI, deepSeek

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .elevenLabs: "ElevenLabs"
        case .openAI: "OpenAI"
        case .deepSeek: "DeepSeek"
        }
    }

    /// The exported variable read before the Keychain.
    public var environmentVariableName: String {
        switch self {
        case .elevenLabs: "ELEVENLABS_API_KEY"
        case .openAI: "OPENAI_API_KEY"
        case .deepSeek: "DEEPSEEK_API_KEY"
        }
    }

    /// The Keychain account (service `MSRMeetingRecorder`).
    public var keychainAccount: String {
        switch self {
        case .elevenLabs: "elevenlabs"
        case .openAI: "openai"
        case .deepSeek: "deepseek"
        }
    }

    public init(_ provider: AIProvider) {
        switch provider {
        case .elevenLabs: self = .elevenLabs
        case .openAI: self = .openAI
        }
    }

    /// The transcription provider using this credential, or `nil` for DeepSeek.
    public var transcriptionProvider: AIProvider? {
        switch self {
        case .elevenLabs: .elevenLabs
        case .openAI: .openAI
        case .deepSeek: nil
        }
    }
}

extension AIProvider {
    public var credentialProvider: CredentialProvider { CredentialProvider(self) }
}

/// The chat model used for summaries and remote titles (independent of the
/// transcription provider).
public enum TextModelProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI = "openai"
    case deepSeek = "deepseek"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAI: "OpenAI"
        case .deepSeek: "DeepSeek"
        }
    }

    public var credentialProvider: CredentialProvider {
        switch self {
        case .openAI: .openAI
        case .deepSeek: .deepSeek
        }
    }

    /// The other provider, tried when this one has no key.
    public var alternative: TextModelProvider {
        switch self {
        case .openAI: .deepSeek
        case .deepSeek: .openAI
        }
    }
}

/// The spoken language hint sent with transcription requests.
public enum TranscriptionLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic = "auto"
    case english = "en"
    case indonesian = "id"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic"
        case .english: "English"
        case .indonesian: "Bahasa Indonesia"
        }
    }

    /// ISO-639-1 code for the provider, or `nil` to let it auto-detect.
    public var languageCode: String? {
        switch self {
        case .automatic: nil
        case .english: "en"
        case .indonesian: "id"
        }
    }
}

public enum RecordingSortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    case newest, oldest, nameAscending, nameDescending, durationLongest, durationShortest
    /// By size on disk (audio plus sidecars, `RecordingStorageFacts.totalBytes`).
    case sizeLargest, sizeSmallest
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .newest: "Newest"
        case .oldest: "Oldest"
        case .nameAscending: "Name A–Z"
        case .nameDescending: "Name Z–A"
        case .durationLongest: "Longest"
        case .durationShortest: "Shortest"
        case .sizeLargest: "Largest first"
        case .sizeSmallest: "Smallest first"
        }
    }
}

public enum AppTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, english, indonesian, malay, spanish, german
    public var id: String { rawValue }
    /// Each language's name in that language ("System" is localized by the picker).
    public var displayName: String {
        switch self {
        case .system: "System"
        case .english: "English"
        case .indonesian: "Bahasa Indonesia"
        case .malay: "Bahasa Melayu"
        case .spanish: "Español"
        case .german: "Deutsch"
        }
    }

    /// The `.lproj` / locale code; `nil` for `.system` (follow macOS).
    public var localeIdentifier: String? {
        switch self {
        case .system: nil
        case .english: "en"
        case .indonesian: "id"
        case .malay: "ms"
        case .spanish: "es"
        case .german: "de"
        }
    }

    /// Locale for SwiftUI's `\.locale` environment.
    public var locale: Locale {
        localeIdentifier.map { Locale(identifier: $0) } ?? .current
    }

    /// A value written by a newer build (or garbage) decodes as `.system`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AppLanguage(rawValue: raw) ?? .system
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var provider: AIProvider
    public var recordingsFolderPath: String?
    public var recordingsFolderBookmark: Data?
    public var preferredSource: AudioSource
    public var microphoneDeviceID: String?
    public var sortOrder: RecordingSortOrder
    public var silenceThreshold: Double
    public var playbackSpeed: Double
    public var theme: AppTheme
    public var language: AppLanguage
    public var compressUploads: Bool
    /// When `true`, every recording is renamed from its transcript once a
    /// transcription finishes, for ANY transcription provider (ElevenLabs or
    /// OpenAI). Only recordings whose title is still machine-generated
    /// (`RecordingTitleSource.default`) are renamed; a user-chosen title is
    /// never overwritten. The title comes from the OpenAI title endpoint when an
    /// OpenAI credential is available, otherwise from
    /// `MeetingTitleGenerator.localTitle(from:segments:)`.
    public var autoTitle: Bool
    /// When `true`, a transcription job is queued automatically as soon as a
    /// recording finishes (see `RecordingInteractionPolicy.shouldAutoTranscribe`).
    /// Defaults to `false`; settings saved before this key existed decode as `false`.
    public var autoTranscribe: Bool
    /// When `true`, a summary is generated automatically after an
    /// auto-transcribed (or any queued, per the view model) transcript is
    /// published. Defaults to `false`.
    public var autoSummarize: Bool
    /// Preferred text model for summaries and remote titles. When its key is
    /// missing the other provider is used if it has one
    /// (`ProviderAIService.resolvedTextModelProvider`).
    public var summaryProvider: TextModelProvider
    /// Language hint for transcription; `.automatic` lets the provider detect it.
    public var transcriptionLanguage: TranscriptionLanguage
    public var rememberCredentials: Bool
    public var showMenuBarControl: Bool
    /// Shows the elapsed time next to the menu-bar icon while a recording is
    /// running or paused (only when `showMenuBarControl` is on). Defaults to `true`.
    public var showMenuBarTimer: Bool
    public var globalShortcutEnabled: Bool
    public var localAPIEnabled: Bool
    public var windowWidth: Double
    public var windowHeight: Double
    /// Set once the first-run onboarding sheet was finished or skipped; it is
    /// presented at launch while this is `false`. Fresh installs start from
    /// `.default` (`false`); settings saved before this key existed decode as
    /// `true` (an existing user upgrading never sees the first-run sheet).
    public var hasCompletedOnboarding: Bool
    /// Checks GitHub for a newer release at most once a day at launch. Off by
    /// default (local-first); "Check for Updates…" works either way.
    public var automaticUpdateCheck: Bool

    /// Audio retention rule: recordings older than this many days are
    /// proposed for "remove audio, keep notes" (reviewed and confirmed by the
    /// user; nothing is ever removed automatically). `nil` (default) keeps
    /// audio forever. See `AudioRetention`.
    public var audioRetentionDays: Int?
    /// Bundle identifiers excluded from system-audio capture (1.5, #10). Resolved
    /// against the running apps at each segment start. Defaults to empty.
    public var excludedSystemAudioBundleIDs: [String]
    /// Encoding of finished recordings (1.5, #12). Defaults to `.standard` (unchanged behavior).
    public var recordingQuality: RecordingQuality
    /// Writes each recording's meeting notes (Markdown + YAML front matter) to
    /// the notes folder chosen in Settings (an Obsidian vault works). The
    /// folder itself is a bookmark kept outside `AppSettings`. Defaults to `false`.
    public var notesSyncEnabled: Bool
    /// When a recording's note is written. Defaults to `.summaryReady`.
    public var notesSyncWhen: NotesSyncTrigger
    /// File name of each note (`{date}`, `{time}`, `{title}`), without `.md`.
    public var notesFileNameTemplate: String

    public static let `default` = AppSettings(
        provider: .elevenLabs,
        recordingsFolderPath: nil,
        recordingsFolderBookmark: nil,
        preferredSource: .micAndSystem,
        microphoneDeviceID: nil,
        sortOrder: .newest,
        silenceThreshold: 0.01,
        playbackSpeed: 1,
        theme: .system,
        language: .system,
        compressUploads: true,
        autoTitle: true,
        autoTranscribe: false,
        autoSummarize: false,
        summaryProvider: .openAI,
        transcriptionLanguage: .automatic,
        rememberCredentials: false,
        showMenuBarControl: true,
        showMenuBarTimer: true,
        globalShortcutEnabled: true,
        localAPIEnabled: false,
        windowWidth: 1_180,
        windowHeight: 760,
        hasCompletedOnboarding: false,
        automaticUpdateCheck: false,
        audioRetentionDays: nil,
        excludedSystemAudioBundleIDs: [],
        recordingQuality: .standard,
        notesSyncEnabled: false,
        notesSyncWhen: .summaryReady,
        notesFileNameTemplate: NotesFileNameTemplate.defaultTemplate
    )

    public init(
        provider: AIProvider,
        recordingsFolderPath: String?,
        recordingsFolderBookmark: Data? = nil,
        preferredSource: AudioSource = .micAndSystem,
        microphoneDeviceID: String? = nil,
        sortOrder: RecordingSortOrder = .newest,
        silenceThreshold: Double = 0.01,
        playbackSpeed: Double = 1,
        theme: AppTheme = .system,
        language: AppLanguage = .system,
        compressUploads: Bool = true,
        autoTitle: Bool = true,
        autoTranscribe: Bool = false,
        autoSummarize: Bool = false,
        summaryProvider: TextModelProvider = .openAI,
        transcriptionLanguage: TranscriptionLanguage = .automatic,
        rememberCredentials: Bool = false,
        showMenuBarControl: Bool = true,
        showMenuBarTimer: Bool = true,
        globalShortcutEnabled: Bool = true,
        localAPIEnabled: Bool = false,
        windowWidth: Double = 1_180,
        windowHeight: Double = 760,
        hasCompletedOnboarding: Bool = false,
        automaticUpdateCheck: Bool = false,
        audioRetentionDays: Int? = nil,
        excludedSystemAudioBundleIDs: [String] = [],
        recordingQuality: RecordingQuality = .standard,
        notesSyncEnabled: Bool = false,
        notesSyncWhen: NotesSyncTrigger = .summaryReady,
        notesFileNameTemplate: String = NotesFileNameTemplate.defaultTemplate
    ) {
        self.provider = provider
        self.recordingsFolderPath = recordingsFolderPath
        self.recordingsFolderBookmark = recordingsFolderBookmark
        self.preferredSource = preferredSource
        self.microphoneDeviceID = microphoneDeviceID
        self.sortOrder = sortOrder
        self.silenceThreshold = silenceThreshold
        self.playbackSpeed = playbackSpeed
        self.theme = theme
        self.language = language
        self.compressUploads = compressUploads
        self.autoTitle = autoTitle
        self.autoTranscribe = autoTranscribe
        self.autoSummarize = autoSummarize
        self.summaryProvider = summaryProvider
        self.transcriptionLanguage = transcriptionLanguage
        self.rememberCredentials = rememberCredentials
        self.showMenuBarControl = showMenuBarControl
        self.showMenuBarTimer = showMenuBarTimer
        self.globalShortcutEnabled = globalShortcutEnabled
        self.localAPIEnabled = localAPIEnabled
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.automaticUpdateCheck = automaticUpdateCheck
        self.audioRetentionDays = audioRetentionDays
        self.excludedSystemAudioBundleIDs = excludedSystemAudioBundleIDs
        self.recordingQuality = recordingQuality
        self.notesSyncEnabled = notesSyncEnabled
        self.notesSyncWhen = notesSyncWhen
        self.notesFileNameTemplate = notesFileNameTemplate
    }

    private enum CodingKeys: String, CodingKey {
        case provider, recordingsFolderPath, recordingsFolderBookmark, preferredSource, microphoneDeviceID
        case sortOrder, silenceThreshold, playbackSpeed, theme, language, compressUploads, autoTitle
        case autoTranscribe, autoSummarize, summaryProvider, transcriptionLanguage
        case rememberCredentials, showMenuBarControl, globalShortcutEnabled, localAPIEnabled, windowWidth, windowHeight
        case showMenuBarTimer
        case hasCompletedOnboarding
        case automaticUpdateCheck
        case audioRetentionDays
        case excludedSystemAudioBundleIDs
        case recordingQuality
        case notesSyncEnabled
        case notesSyncWhen
        case notesFileNameTemplate
        /// 1.5 values older builds cannot decode (see `encode(to:)`).
        case sortOrderExtended
        case languageExtended
    }

    /// 1.4 decodes `sortOrder` and `language` strictly and resets every
    /// setting when either holds an unknown value. Values added in 1.5 are
    /// therefore written under `sortOrderExtended` / `languageExtended`, with
    /// a value 1.4 understands in the legacy key; decoding prefers the extended key.
    public static let legacySortOrders: Set<RecordingSortOrder> = [
        .newest, .oldest, .nameAscending, .nameDescending, .durationLongest, .durationShortest
    ]
    public static let legacyLanguages: Set<AppLanguage> = [.system, .english, .indonesian]

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(provider, forKey: .provider)
        try c.encodeIfPresent(recordingsFolderPath, forKey: .recordingsFolderPath)
        try c.encodeIfPresent(recordingsFolderBookmark, forKey: .recordingsFolderBookmark)
        try c.encode(preferredSource, forKey: .preferredSource)
        try c.encodeIfPresent(microphoneDeviceID, forKey: .microphoneDeviceID)
        let legacySort: RecordingSortOrder = Self.legacySortOrders.contains(sortOrder) ? sortOrder : .newest
        try c.encode(legacySort, forKey: .sortOrder)
        if legacySort != sortOrder { try c.encode(sortOrder, forKey: .sortOrderExtended) }
        try c.encode(silenceThreshold, forKey: .silenceThreshold)
        try c.encode(playbackSpeed, forKey: .playbackSpeed)
        try c.encode(theme, forKey: .theme)
        let legacyLanguage: AppLanguage = Self.legacyLanguages.contains(language) ? language : .system
        try c.encode(legacyLanguage, forKey: .language)
        if legacyLanguage != language { try c.encode(language, forKey: .languageExtended) }
        try c.encode(compressUploads, forKey: .compressUploads)
        try c.encode(autoTitle, forKey: .autoTitle)
        try c.encode(autoTranscribe, forKey: .autoTranscribe)
        try c.encode(autoSummarize, forKey: .autoSummarize)
        try c.encode(summaryProvider, forKey: .summaryProvider)
        try c.encode(transcriptionLanguage, forKey: .transcriptionLanguage)
        try c.encode(rememberCredentials, forKey: .rememberCredentials)
        try c.encode(showMenuBarControl, forKey: .showMenuBarControl)
        try c.encode(showMenuBarTimer, forKey: .showMenuBarTimer)
        try c.encode(globalShortcutEnabled, forKey: .globalShortcutEnabled)
        try c.encode(localAPIEnabled, forKey: .localAPIEnabled)
        try c.encode(windowWidth, forKey: .windowWidth)
        try c.encode(windowHeight, forKey: .windowHeight)
        try c.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
        try c.encode(automaticUpdateCheck, forKey: .automaticUpdateCheck)
        try c.encodeIfPresent(audioRetentionDays, forKey: .audioRetentionDays)
        try c.encode(excludedSystemAudioBundleIDs, forKey: .excludedSystemAudioBundleIDs)
        try c.encode(recordingQuality, forKey: .recordingQuality)
        try c.encode(notesSyncEnabled, forKey: .notesSyncEnabled)
        try c.encode(notesSyncWhen, forKey: .notesSyncWhen)
        try c.encode(notesFileNameTemplate, forKey: .notesFileNameTemplate)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.default
        provider = try c.decodeIfPresent(AIProvider.self, forKey: .provider) ?? defaults.provider
        recordingsFolderPath = try c.decodeIfPresent(String.self, forKey: .recordingsFolderPath)
        recordingsFolderBookmark = try c.decodeIfPresent(Data.self, forKey: .recordingsFolderBookmark)
        preferredSource = try c.decodeIfPresent(AudioSource.self, forKey: .preferredSource) ?? defaults.preferredSource
        microphoneDeviceID = try c.decodeIfPresent(String.self, forKey: .microphoneDeviceID)
        // `try?`: a sort order written by a newer build falls back instead of failing all settings.
        let extendedSort: RecordingSortOrder? = (try? c.decodeIfPresent(RecordingSortOrder.self, forKey: .sortOrderExtended)) ?? nil
        let legacySort: RecordingSortOrder? = (try? c.decodeIfPresent(RecordingSortOrder.self, forKey: .sortOrder)) ?? nil
        sortOrder = extendedSort ?? legacySort ?? defaults.sortOrder
        silenceThreshold = try c.decodeIfPresent(Double.self, forKey: .silenceThreshold) ?? defaults.silenceThreshold
        playbackSpeed = try c.decodeIfPresent(Double.self, forKey: .playbackSpeed) ?? defaults.playbackSpeed
        theme = try c.decodeIfPresent(AppTheme.self, forKey: .theme) ?? defaults.theme
        // `try?`: an unknown or malformed language falls back instead of failing all settings.
        let extendedLanguage: AppLanguage? = (try? c.decodeIfPresent(AppLanguage.self, forKey: .languageExtended)) ?? nil
        let legacyLanguage: AppLanguage? = (try? c.decodeIfPresent(AppLanguage.self, forKey: .language)) ?? nil
        language = extendedLanguage ?? legacyLanguage ?? defaults.language
        compressUploads = try c.decodeIfPresent(Bool.self, forKey: .compressUploads) ?? defaults.compressUploads
        autoTitle = try c.decodeIfPresent(Bool.self, forKey: .autoTitle) ?? defaults.autoTitle
        autoTranscribe = try c.decodeIfPresent(Bool.self, forKey: .autoTranscribe) ?? defaults.autoTranscribe
        autoSummarize = try c.decodeIfPresent(Bool.self, forKey: .autoSummarize) ?? defaults.autoSummarize
        // `try?`: a provider/language written by a newer build falls back instead of failing all settings.
        summaryProvider = (try? c.decodeIfPresent(TextModelProvider.self, forKey: .summaryProvider)) ?? defaults.summaryProvider
        transcriptionLanguage = (try? c.decodeIfPresent(TranscriptionLanguage.self, forKey: .transcriptionLanguage)) ?? defaults.transcriptionLanguage
        rememberCredentials = try c.decodeIfPresent(Bool.self, forKey: .rememberCredentials) ?? defaults.rememberCredentials
        showMenuBarControl = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarControl) ?? defaults.showMenuBarControl
        showMenuBarTimer = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarTimer) ?? defaults.showMenuBarTimer
        globalShortcutEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalShortcutEnabled) ?? defaults.globalShortcutEnabled
        localAPIEnabled = try c.decodeIfPresent(Bool.self, forKey: .localAPIEnabled) ?? defaults.localAPIEnabled
        windowWidth = try c.decodeIfPresent(Double.self, forKey: .windowWidth) ?? defaults.windowWidth
        windowHeight = try c.decodeIfPresent(Double.self, forKey: .windowHeight) ?? defaults.windowHeight
        // Settings saved by a version without onboarding belong to an existing
        // user: don't show the first-run sheet after an upgrade. Fresh installs
        // have no saved settings at all and use `.default` (false).
        hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? true
        automaticUpdateCheck = try c.decodeIfPresent(Bool.self, forKey: .automaticUpdateCheck) ?? defaults.automaticUpdateCheck
        // Off unless a positive number of days was saved.
        audioRetentionDays = ((try? c.decodeIfPresent(Int.self, forKey: .audioRetentionDays)) ?? nil).flatMap { $0 > 0 ? $0 : nil }
        excludedSystemAudioBundleIDs = (try? c.decodeIfPresent([String].self, forKey: .excludedSystemAudioBundleIDs)) ?? defaults.excludedSystemAudioBundleIDs
        // `try?`: a quality written by a newer build falls back to `.standard`.
        recordingQuality = (try? c.decodeIfPresent(RecordingQuality.self, forKey: .recordingQuality)) ?? defaults.recordingQuality
        notesSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .notesSyncEnabled) ?? defaults.notesSyncEnabled
        notesSyncWhen = (try? c.decodeIfPresent(NotesSyncTrigger.self, forKey: .notesSyncWhen)) ?? defaults.notesSyncWhen
        notesFileNameTemplate = try c.decodeIfPresent(String.self, forKey: .notesFileNameTemplate) ?? defaults.notesFileNameTemplate
    }
}

public struct TranscribeRequest: Codable, Equatable, Sendable {
    public var audioPath: String
    public var provider: AIProvider
    /// Optional ISO-639-1 language hint (`TranscriptionLanguage.languageCode`);
    /// absent or `nil` lets the provider auto-detect (requests without it still decode).
    public var languageCode: String?

    public init(audioPath: String, provider: AIProvider, languageCode: String? = nil) {
        self.audioPath = audioPath
        self.provider = provider
        self.languageCode = languageCode
    }
}

public struct TranscribeResponse: Codable, Equatable, Sendable {
    public var text: String
    public var provider: AIProvider
    public var languageCode: String?
    public var segments: [TranscriptSegment]

    public init(
        text: String,
        provider: AIProvider,
        languageCode: String?,
        segments: [TranscriptSegment] = []
    ) {
        self.text = text
        self.provider = provider
        self.languageCode = languageCode
        self.segments = segments
    }
}

public struct SummarizeRequest: Codable, Equatable, Sendable {
    public var transcript: String

    public init(transcript: String) {
        self.transcript = transcript
    }
}

public struct SummarizeResponse: Codable, Equatable, Sendable {
    public var markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }
}
