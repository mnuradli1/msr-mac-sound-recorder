import Foundation
import Testing
import MSRCore
@testable import MSRMeetingRecorder

/// 1.5 UI languages (issue #17): `AppLanguage`, the `L()` table lookup and
/// parity of every `Localizable.strings` with English (the same rules as
/// `scripts/check_localization.sh`, so CI catches drift without the script).
@Suite("1.5 UI languages")
struct LocalizationTests {
    static let resourcesURL: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/MSRMeetingRecorder/Resources", isDirectory: true)

    static let expectedCodes: [String] = ["de", "en", "es", "id", "ms"]

    // MARK: AppLanguage

    @Test func languagesHaveLocaleIdentifiersAndOwnNames() {
        let codes: [String?] = AppLanguage.allCases.map(\.localeIdentifier)
        #expect(codes == [nil, "en", "id", "ms", "es", "de"])
        #expect(AppLanguage.malay.displayName == "Bahasa Melayu")
        #expect(AppLanguage.spanish.displayName == "Español")
        #expect(AppLanguage.german.displayName == "Deutsch")
        #expect(AppLanguage.german.locale.identifier == "de")
        #expect(AppLanguage.system.locale.identifier == Locale.current.identifier)
    }

    @Test func languageDecodesLegacyNewAndUnknownValues() throws {
        let decoder = JSONDecoder()
        for language in AppLanguage.allCases {
            let data = try JSONEncoder().encode(language)
            #expect(try decoder.decode(AppLanguage.self, from: data) == language)
        }
        // Values saved by 1.4 and earlier keep working.
        #expect(try decoder.decode(AppLanguage.self, from: Data(#""indonesian""#.utf8)) == .indonesian)
        #expect(try decoder.decode(AppLanguage.self, from: Data(#""english""#.utf8)) == .english)
        // A value from a newer build falls back to the system language.
        #expect(try decoder.decode(AppLanguage.self, from: Data(#""klingon""#.utf8)) == .system)

        let settings = try decoder.decode(AppSettings.self, from: Data(#"{"language":"german","theme":"dark"}"#.utf8))
        #expect(settings.language == .german)
        #expect(settings.theme == .dark)
        let unknown = try decoder.decode(AppSettings.self, from: Data(#"{"language":"klingon","theme":"dark"}"#.utf8))
        #expect(unknown.language == .system)
        #expect(unknown.theme == .dark)
        let malformed = try decoder.decode(AppSettings.self, from: Data(#"{"language":42,"theme":"dark"}"#.utf8))
        #expect(malformed.language == .system)
        #expect(malformed.theme == .dark)
    }

    // MARK: L() lookup

    @Test func lookupUsesEachLanguagesTable() throws {
        let main = try #require(Bundle(url: Self.resourcesURL))
        let expected: [(AppLanguage, String)] = [
            (.english, "Settings"), (.indonesian, "Pengaturan"), (.malay, "Tetapan"),
            (.spanish, "Ajustes"), (.german, "Einstellungen")
        ]
        for (language, settings) in expected {
            let bundle = AppViewModel.localizationBundle(for: language, main: main)
            #expect(bundle.localizedString(forKey: "Settings", value: nil, table: nil) == settings, "\(language)")
            #expect(bundle.localizedString(forKey: "no such key", value: "no such key", table: nil) == "no such key")
        }
    }

    /// A `swift build` executable has no tables next to it: the SwiftPM
    /// resource bundle beside it is used instead (never `Bundle.module`).
    @Test func devBuildFallsBackToTheResourceBundle() throws {
        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory.appendingPathComponent("msr-l10n-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: folder) }
        let resourceBundle = folder.appendingPathComponent("MSRMacSoundRecorder_MSRMeetingRecorder.bundle", isDirectory: true)
        try fileManager.createDirectory(at: resourceBundle, withIntermediateDirectories: true)
        for code in ["en", "de"] {
            try fileManager.copyItem(
                at: Self.resourcesURL.appendingPathComponent("\(code).lproj"),
                to: resourceBundle.appendingPathComponent("\(code).lproj"))
        }
        let main = try #require(Bundle(url: folder))
        #expect(AppViewModel.localizedResourcesBundle(main: main).bundleURL.lastPathComponent == resourceBundle.lastPathComponent)
        let german = AppViewModel.localizationBundle(for: .german, main: main)
        #expect(german.localizedString(forKey: "Settings", value: nil, table: nil) == "Einstellungen")
        // A language without a table falls back to the resources bundle, not a crash.
        let malay = AppViewModel.localizationBundle(for: .malay, main: main)
        #expect(malay.bundleURL.lastPathComponent == resourceBundle.lastPathComponent)
    }

    // MARK: .strings parity

    @Test func everyLanguageHasTheEnglishKeysAndSpecifiers() throws {
        let folders = try FileManager.default.contentsOfDirectory(atPath: Self.resourcesURL.path)
        let codes: [String] = folders.filter { $0.hasSuffix(".lproj") }.map { String($0.dropLast(6)) }.sorted()
        #expect(codes == Self.expectedCodes)

        let english = try Self.table("en")
        #expect(english.duplicates.isEmpty)
        #expect(english.entries.count > 500)
        for code in codes where code != "en" {
            let table = try Self.table(code)
            #expect(table.duplicates.isEmpty, "duplicate keys in \(code): \(table.duplicates)")
            let missing: [String] = english.entries.keys.filter { table.entries[$0] == nil }.sorted()
            let extra: [String] = table.entries.keys.filter { english.entries[$0] == nil }.sorted()
            #expect(missing.isEmpty, "\(code) is missing \(missing)")
            #expect(extra.isEmpty, "\(code) has extra keys \(extra)")
            for (key, value) in table.entries {
                guard let source = english.entries[key] else { continue }
                let expected: [String] = Self.specifiers(source)
                let actual: [String] = Self.specifiers(value)
                #expect(actual == expected, "\(code): \"\(key)\" has \(actual), en has \(expected)")
            }
        }
    }

    @Test func specifierParserHandlesPositionalArguments() {
        #expect(Self.specifiers("%@ of %lld") == ["@", "lld"])
        #expect(Self.specifiers("%2$lld von %1$@") == ["@", "lld"])
        #expect(Self.specifiers("100%% %g×") == ["g"])
    }

    // MARK: Helpers

    struct Table {
        var entries: [String: String] = [:]
        var duplicates: [String] = []
    }

    /// Parses `<code>.lproj/Localizable.strings` with the property-list parser
    /// (so it must be valid) and scans its lines for duplicate keys.
    static func table(_ code: String) throws -> Table {
        let url = resourcesURL.appendingPathComponent("\(code).lproj/Localizable.strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        var table = Table()
        table.entries = try #require(plist as? [String: String], "\(code) is not a strings table")
        let text = String(decoding: data, as: UTF8.self)
        let keyPattern = try NSRegularExpression(pattern: #"^\s*"((?:\\.|[^"\\])*)"\s*="#)
        var seen: Set<String> = []
        for line in text.components(separatedBy: "\n") {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = keyPattern.firstMatch(in: line, range: range),
                  let keyRange = Range(match.range(at: 1), in: line) else { continue }
            let key = String(line[keyRange])
            if !seen.insert(key).inserted { table.duplicates.append(key) }
        }
        return table
    }

    /// Argument types by position (`%2$lld %1$@` → `["@", "lld"]`); `%%` is ignored.
    static func specifiers(_ value: String) -> [String] {
        let pattern = #"%(?:(\d+)\$)?[-+ #0]*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfeEgGcCsSpaA%])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var arguments: [Int: String] = [:]
        var next = 1
        let range = NSRange(value.startIndex..., in: value)
        for match in regex.matches(in: value, range: range) {
            guard let typeRange = Range(match.range(at: 3), in: value) else { continue }
            let type = String(value[typeRange])
            if type == "%" { continue }
            var index = next
            if let positionRange = Range(match.range(at: 1), in: value), let position = Int(value[positionRange]) {
                index = position
            }
            next = index + 1
            var length = ""
            if let lengthRange = Range(match.range(at: 2), in: value) { length = String(value[lengthRange]) }
            arguments[index] = length + type
        }
        return arguments.keys.sorted().compactMap { arguments[$0] }
    }
}
