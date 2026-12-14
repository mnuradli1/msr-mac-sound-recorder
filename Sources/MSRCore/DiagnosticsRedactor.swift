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
public enum DiagnosticsRedactor {
    public static let secretPlaceholder = "[REDACTED]"
    public static let recordingPlaceholder = "[recording]"
    public static let userPlaceholder = "[user]"

    // Pattern strings (compiled per call): keeps the statics plainly
    // `Sendable` for the Swift 6.0 checker on every SDK.
    private static let secretPatterns: [String] = [
        #"(?i)bearer\s+[a-z0-9._~+/=-]+"#,
        #"(?i)(api[_ -]?key|token|xi-api-key)\s*[:=]\s*[^\s,;]+"#,
        #"\bsk[-_][A-Za-z0-9_-]{8,}\b"#
    ]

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

    /// Secrets, then paths, then the sensitive terms.
    public static func redact(_ value: String, terms: [String] = [], homeDirectory: String = NSHomeDirectory()) -> String {
        let withoutSecrets = redactSecrets(value)
        // Terms before paths: a title can be part of a file path.
        let withoutTerms = redactTerms(withoutSecrets, terms: terms)
        return redactPaths(withoutTerms, homeDirectory: homeDirectory)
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
