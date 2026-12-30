import Foundation

/// One Ardia release Kite can install its engine from (docs/chromium-engine.md, "Install and updates").
///
/// Only **stable** releases count: GitHub's `releases/latest` (never a draft or a prerelease, so never a
/// nightly `v0.2.53-nightly.N` or an `engine-*` build), with the Mac zip for this process's architecture:
/// `Ardia-<version>.zip` (Apple Silicon) or `Ardia-<version>-x86_64.zip` (Intel).
struct EngineRelease: Equatable, Sendable {
    /// "0.2.52" (the tag without its "v").
    var version: String
    var zipURL: URL
    /// The asset's size in bytes, as GitHub reports it (0: unknown).
    var size: Int64
    /// The asset's SHA-256 (hex) when GitHub reports one (`digest: "sha256:…"`); the download must match it.
    var sha256: String?

    static let repository = "ardia-browser/ardia"
    static let latestURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!

    /// The zip's name for `version` on this Mac's architecture.
    static func assetName(for version: String) -> String {
        #if arch(x86_64)
        return "Ardia-\(version)-x86_64.zip"
        #else
        return "Ardia-\(version).zip"
        #endif
    }

    enum LookupError: LocalizedError {
        case network(String), badResponse(Int), notStable(String), noMacZip(String), badVersion(String)
        var errorDescription: String? {
            switch self {
            case .network(let text): return "Kite couldn’t reach GitHub to look for the engine (\(text))."
            case .badResponse(let status): return "GitHub answered with an error (\(status)). Try again later."
            case .notStable(let tag): return "The newest Ardia release (\(tag)) isn’t a stable release."
            case .noMacZip(let tag): return "Ardia \(tag) has no Mac download for this Mac yet."
            case .badVersion(let tag): return "Ardia’s release has a version Kite doesn’t understand (\(tag))."
            }
        }
    }

    /// Parses a GitHub release object (`GET /repos/…/releases/latest`). `allowFileURLs`: test feeds only.
    static func parse(_ data: Data, allowFileURLs: Bool = false) throws -> EngineRelease {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw LookupError.badResponse(200) }
        let draft = json["draft"] as? Bool ?? false, prerelease = json["prerelease"] as? Bool ?? true
        let lowered = tag.lowercased()
        guard !draft, !prerelease, !lowered.contains("nightly"), !lowered.hasPrefix("engine") else {
            throw LookupError.notStable(tag)
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard EngineStore.isValidVersion(version) else { throw LookupError.badVersion(tag) }
        let name = assetName(for: version)
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { $0["name"] as? String == name }),
              let link = asset["browser_download_url"] as? String, let url = URL(string: link),
              isAllowedDownload(url, allowFileURLs: allowFileURLs) else { throw LookupError.noMacZip(tag) }
        var sha: String?
        if let digest = asset["digest"] as? String, digest.lowercased().hasPrefix("sha256:") {
            let hex = String(digest.dropFirst("sha256:".count)).lowercased()
            if hex.count == 64, hex.allSatisfy(\.isHexDigit) { sha = hex }
        }
        let size = (asset["size"] as? NSNumber)?.int64Value ?? 0
        return EngineRelease(version: version, zipURL: url, size: size, sha256: sha)
    }

    /// Downloads come from Ardia's own GitHub releases only (GitHub then redirects to its storage).
    /// `allowFileURLs` (test feeds): also a file on disk or a self-test's server on 127.0.0.1.
    static func isAllowedDownload(_ url: URL, allowFileURLs: Bool) -> Bool {
        if allowFileURLs, url.isFileURL || (url.scheme == "http" && url.host == "127.0.0.1") { return true }
        return url.scheme == "https" && url.host?.lowercased() == "github.com"
            && url.path.hasPrefix("/\(repository)/releases/download/")
    }

    #if DEBUG
    /// Self-tests: a release object on disk in place of GitHub's (set at run time).
    nonisolated(unsafe) static var testFeed: URL?
    #endif

    /// The newest stable release. In debug builds `-KiteEngineReleaseFeed <file>` reads a release object
    /// from a file instead (self-tests: no network), whose zip may be a file: URL.
    static func latest() async throws -> EngineRelease {
        #if DEBUG
        if let feed = testFeed?.path ?? LaunchArguments.string("KiteEngineReleaseFeed") {
            let data = try Data(contentsOf: URL(fileURLWithPath: feed))
            return try parse(data, allowFileURLs: true)
        }
        #endif
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Kite", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) } catch {
            throw LookupError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw LookupError.badResponse(status) }
        return try parse(data)
    }
}
