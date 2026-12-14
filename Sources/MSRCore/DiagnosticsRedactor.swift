import Foundation

/// Privacy redaction for crash logs and the diagnostics bundle.
///
/// - `redactSecrets`: API keys (`sk-…`, `sk_…`), bearer tokens and
///   `api_key=`/`token:`/`xi-api-key:` assignments (the rules `CrashLogService`
///   has always applied).
/// - `redactPaths`: the home folder and any `/Users/<name>` prefix become `~`;
///   the account name anywhere else becomes `[user]`.
/// - `redactTerms`: literal, case-insensitive removal of known sensitive
///   strings (recording titles and file names), longest first.
/// - `redactFolders`: known folders (recordings, notes) reduced to
///   `<path>/<last component>`; `redactQuoted`: quoted strings in log lines.
public enum DiagnosticsRedactor {
    public static let secretPlaceholder = "[REDACTED]"
    public static let recordingPlaceholder = "[recording]"
    public static let userPlaceholder = "[user]"

    // Pattern strings (compiled per call): keeps the statics plainly
    // `Sendable` for the Swift 6.0 checker on every SDK.
    private static let secretPatterns: [String] = [
        // JSON-style `"api_key":"…"`, `"xi-api-key": "…"`, `"authorization":"…"`.
        #"(?i)"(api[_ -]?key|xi-api-key|access[_-]?token|token|secret|authorization)"\s*:\s*"[^"]*""#,
        #"(?i)bearer\s+[a-z0-9._~+/=-]+"#,
        // `Authorization: Basic …` and whatever is left after the bearer rule.
        #"(?i)authorization\s*[:=]\s*[^\n,;]+"#,
        #"(?i)(api[_ -]?key|token|xi-api-key)\s*[:=]\s*[^\s,;]+"#,
        #"\bsk[-_][A-Za-z0-9_-]{8,}\b"#,
        // 32 hex digits (ElevenLabs keys); `recording-<32 hex>` storage keys are not secrets.
        #"(?<![A-Za-z0-9-])[0-9a-fA-F]{32}(?![A-Za-z0-9])"#
    ]

    /// Text in double quotes (“…” or "…") on one line: status and crash-log
    /// lines quote titles and file names, including ones no longer known.
    private static let quotedPatterns: [String] = [
        #"“[^”\n]{1,300}”"#,
        #""[^"\n]{1,300}""#
    ]

    public static let pathPlaceholder = "<path>"

    private static let userPathPattern = #"/Users/[^/\s"',;:]+"#

    public static func redactSecrets(_ value: String) -> String {
        secretPatterns.reduce(value) { partial, pattern in
            replacing(pattern, in: partial, with: secretPlaceholder)
        }
    }

    private static func replacing(_ pattern: String, in value: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let range = NSRange(value.startIndex..., in: value)
        return regex.stringByReplacingMatches(in: value, range: range, withTemplate: template)
    }

    /// Replaces `homeDirectory` (and any other `/Users/<name>`) with `~`.
    public static func redactPaths(_ value: String, homeDirectory: String = NSHomeDirectory()) -> String {
        var result = value
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        if home.count > 1 {
            result = result.replacingOccurrences(of: home, with: "~")
        }
        result = replacing(userPathPattern, in: result, with: "~")
        // The account name also appears outside `/Users/<name>` (temporary
        // folders such as `/private/tmp/-Users-<name>-…`, other volumes).
        let user = (home as NSString).lastPathComponent
        if user.count >= 3, user != "~" {
            result = result.replacingOccurrences(of: user, with: userPlaceholder, options: [.caseInsensitive])
        }
        return result
    }

    /// Removes every term (case-insensitive), longest first. Terms shorter than
    /// three characters are ignored: scrubbing them would mangle ordinary words.
    public static func redactTerms(_ value: String, terms: [String]) -> String {
        let ordered = normalizedTerms(terms)
        return ordered.reduce(value) { partial, term in
            partial.replacingOccurrences(of: term, with: recordingPlaceholder, options: [.caseInsensitive])
        }
    }

    /// Secrets, then known folders, then the sensitive terms, then paths.
    public static func redact(
        _ value: String,
        terms: [String] = [],
        folders: [String] = [],
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let withoutSecrets = redactSecrets(value)
        let withoutFolders = redactFolders(withoutSecrets, folders: folders, terms: terms)
        // Terms before paths: a title can be part of a file path.
        let withoutTerms = redactTerms(withoutFolders, terms: terms)
        return redactPaths(withoutTerms, homeDirectory: homeDirectory)
    }

    /// Each known folder's absolute path (inside `~` or not) becomes
    /// `<path>/<last component>`, or `<path>/[recording]` when that last
    /// component is itself a sensitive term. Longest path first.
    public static func redactFolders(_ value: String, folders: [String], terms: [String] = []) -> String {
        let lowered = Set(normalizedTerms(terms).map { $0.lowercased() })
        let paths = folders
            .map { $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0 }
            .filter { $0.hasPrefix("/") && $0.count > 1 }
            .sorted { $0.count > $1.count }
        return paths.reduce(value) { partial, path in
            let last = (path as NSString).lastPathComponent
            let shown = lowered.contains(last.lowercased()) ? recordingPlaceholder : last
            return partial.replacingOccurrences(of: path, with: "\(pathPlaceholder)/\(shown)")
        }
    }

    /// Replaces the content of every double-quoted string with `[recording]`.
    public static func redactQuoted(_ value: String) -> String {
        let curly = replacing(quotedPatterns[0], in: value, with: "“\(recordingPlaceholder)”")
        return replacing(quotedPatterns[1], in: curly, with: "\"\(recordingPlaceholder)\"")
    }

    /// The term list plus the forms a note file name takes: the title cut
    /// like `NotesFileNameTemplate.sanitize` (120 characters).
    public static func expandedTerms(_ terms: [String]) -> [String] {
        var result = terms
        for term in terms where term.count >= 3 {
            let cut = NotesFileNameTemplate.sanitize(term)
            if cut != term, cut != NotesFileNameTemplate.fallbackName { result.append(cut) }
        }
        return result
    }

    /// Unique, trimmed terms of at least three characters, longest first.
    public static func normalizedTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result.sorted { $0.count > $1.count }
    }
}
