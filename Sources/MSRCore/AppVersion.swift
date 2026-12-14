import Foundation

/// A release version in this project's scheme: dot-separated numbers with an
/// optional trailing letter (`1.4A`, `1.4B`, `1.5A`), optionally `v`-prefixed
/// (`v1.4B`, the GitHub tag form). Plain semantic versions (`1.0.0`) parse too.
///
/// Ordering compares the numeric components first (missing components count
/// as `0`, so `1.4 == 1.4.0` and `1.10A > 1.9B`), then the letter, where no
/// letter sorts before `A` (`1.4 < 1.4A < 1.4B`). Letters compare
/// case-insensitively. Anything else (`1.4AB`, `1..2`, `1.5-beta`, empty) is
/// malformed and does not parse.
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let components: [Int]
    /// The trailing letter, uppercased; `nil` when there is none.
    public let letter: Character?

    public init?(_ string: String) {
        var text = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if let first = text.first, first == "v" || first == "V" {
            text = text.dropFirst()
        }
        var letter: Character?
        if let last = text.last, last.isASCII, last.isLetter {
            letter = Character(last.uppercased())
            text = text.dropLast()
        }
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        var components: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part) else { return nil }
            components.append(value)
        }
        self.components = components
        self.letter = letter
    }

    public var description: String {
        components.map(String.init).joined(separator: ".") + (letter.map { String($0) } ?? "")
    }

    public static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) == 0
    }

    public func hash(into hasher: inout Hasher) {
        var trimmed = components
        while trimmed.count > 1, trimmed.last == 0 { trimmed.removeLast() }
        hasher.combine(trimmed)
        hasher.combine(letter)
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) < 0
    }

    /// -1, 0 or 1.
    private static func compare(_ lhs: AppVersion, _ rhs: AppVersion) -> Int {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }
        switch (lhs.letter, rhs.letter) {
        case (nil, nil): return 0
        case (nil, _): return -1
        case (_, nil): return 1
        case let (left?, right?):
            if left == right { return 0 }
            return left < right ? -1 : 1
        }
    }
}
