import Foundation
import MSRCore

/// The latest GitHub release, as far as the update check needs it.
public struct ReleaseInfo: Equatable, Sendable {
    public var tagName: String
    /// `tagName` parsed (`nil` when the tag is not a version).
    public var version: AppVersion?
    /// The release page (release notes).
    public var htmlURL: URL
    public var notes: String
    /// The `.dmg` asset; `nil` when the release has none (use `htmlURL`).
    public var dmgURL: URL?

    public init(tagName: String, htmlURL: URL, notes: String = "", dmgURL: URL? = nil) {
        self.tagName = tagName
        self.version = AppVersion(tagName)
        self.htmlURL = htmlURL
        self.notes = notes
        self.dmgURL = dmgURL
    }

    /// The DMG when there is one, else the release page.
    public var downloadURL: URL { dmgURL ?? htmlURL }

    /// The version for display: the parsed tag without its `v`, else the raw tag.
    public var displayVersion: String { version?.description ?? tagName }
}

public enum UpdateCheckOutcome: Equatable, Sendable {
    /// The running version is the latest release (or newer than it).
    case upToDate(current: String, latest: ReleaseInfo)
    case updateAvailable(current: String, latest: ReleaseInfo)
    /// The running version cannot be compared (a development build).
    case currentVersionUnknown(current: String, latest: ReleaseInfo)

    public var latest: ReleaseInfo {
        switch self {
        case let .upToDate(_, latest), let .updateAvailable(_, latest), let .currentVersionUnknown(_, latest):
            return latest
        }
    }
}

public enum UpdateCheckError: Error, Equatable, LocalizedError, Sendable {
    /// HTTP 403/429: GitHub's anonymous rate limit (60 requests per hour).
    case rateLimited
    /// HTTP 404: the repository is private or has no published release.
    case releasesNotPublic
    case httpStatus(Int)
    case malformedResponse
    /// Offline, DNS, timeout and other transport failures.
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "GitHub's update-check limit was reached. Try again in an hour."
        case .releasesNotPublic:
            return "Releases are not public, so updates cannot be checked."
        case let .httpStatus(code):
            return "GitHub answered with HTTP \(code)."
        case .malformedResponse:
            return "GitHub's answer could not be read."
        case let .network(detail):
            return "Could not reach GitHub (\(detail))."
        }
    }
}

/// Anonymous check of the latest GitHub release (`/releases/latest`). One GET,
/// no cookies or credentials, 10 s timeout; cancelling the calling task
/// cancels the request.
public struct UpdateChecker: Sendable {
    public static let defaultEndpoint = URL(string: "https://api.github.com/repos/mnuradli1/msr-mac-sound-recorder/releases/latest")!
    public static let releasesPage = URL(string: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases")!

    public let endpoint: URL
    public let timeout: TimeInterval
    private let session: URLSession

    /// - Parameter session: `nil` uses an ephemeral session (no cookies, no cache).
    public init(endpoint: URL = UpdateChecker.defaultEndpoint, session: URLSession? = nil, timeout: TimeInterval = 10) {
        self.endpoint = endpoint
        self.timeout = timeout
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration)
        }
    }

    public func check(currentVersion: String) async throws -> UpdateCheckOutcome {
        Self.outcome(currentVersion: currentVersion, latest: try await latestRelease())
    }

    public func latestRelease() async throws -> ReleaseInfo {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("MSR-Meeting-Recorder-UpdateCheck", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw UpdateCheckError.network(Self.describe(error))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UpdateCheckError.network(String(describing: type(of: error)))
        }
        guard let http = response as? HTTPURLResponse else { throw UpdateCheckError.malformedResponse }
        switch http.statusCode {
        case 200: break
        case 403, 429: throw UpdateCheckError.rateLimited
        case 404: throw UpdateCheckError.releasesNotPublic
        default: throw UpdateCheckError.httpStatus(http.statusCode)
        }
        return try Self.parseRelease(data)
    }

    /// Parses a `/releases/latest` body.
    public static func parseRelease(_ data: Data) throws -> ReleaseInfo {
        struct Asset: Decodable {
            var name: String?
            var browser_download_url: String?
        }
        struct Payload: Decodable {
            var tag_name: String
            var html_url: String
            var body: String?
            var assets: [Asset]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.tag_name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw UpdateCheckError.malformedResponse
        }
        // Only this repository's pages on github.com; anything else opens the releases page.
        let htmlURL: URL = URL(string: payload.html_url).flatMap { isRepositoryPage($0) ? $0 : nil } ?? releasesPage
        let dmg = (payload.assets ?? []).compactMap { asset -> URL? in
            guard let link = asset.browser_download_url,
                  let url = URL(string: link), isReleaseDownload(url),
                  (asset.name ?? url.lastPathComponent).lowercased().hasSuffix(".dmg") else { return nil }
            return url
        }.first
        return ReleaseInfo(tagName: payload.tag_name, htmlURL: htmlURL, notes: payload.body ?? "", dmgURL: dmg)
    }

    static let repositoryPathPrefix = "/mnuradli1/msr-mac-sound-recorder/"

    /// `https://github.com/mnuradli1/msr-mac-sound-recorder/…` (exact host, no user, no port).
    public static func isRepositoryPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return false }
        return url.path.hasPrefix(repositoryPathPrefix) && !url.path.contains("/../")
    }

    /// `https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/…`.
    public static func isReleaseDownload(_ url: URL) -> Bool {
        isRepositoryPage(url) && url.path.hasPrefix(repositoryPathPrefix + "releases/download/")
    }

    /// Compares the running version with the latest release.
    public static func outcome(currentVersion: String, latest: ReleaseInfo) -> UpdateCheckOutcome {
        guard let current = AppVersion(currentVersion), let latestVersion = latest.version else {
            return .currentVersionUnknown(current: currentVersion, latest: latest)
        }
        return latestVersion > current
            ? .updateAvailable(current: currentVersion, latest: latest)
            : .upToDate(current: currentVersion, latest: latest)
    }

    private static func describe(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet: return "offline"
        case .timedOut: return "timed out"
        case .cannotFindHost, .dnsLookupFailed: return "host not found"
        case .networkConnectionLost: return "connection lost"
        default: return "error \(error.code.rawValue)"
        }
    }
}
