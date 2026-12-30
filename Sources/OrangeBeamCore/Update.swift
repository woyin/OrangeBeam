import Foundation

/// Version of this build, as published in the release tag.
public let orangeBeamVersion = "1.1.0"

/// How often the app looks for a new release. Checks only read the public
/// GitHub release list; nothing is downloaded or installed automatically.
public enum UpdateCheck: Equatable {
    case off
    case daily
    case weekly
    case monthly

    public static let all: [UpdateCheck] = [.off, .daily, .weekly, .monthly]

    public var label: String {
        switch self {
        case .off: return "不自动检查"
        case .daily: return "每天"
        case .weekly: return "每周"
        case .monthly: return "每月"
        }
    }

    public var key: String {
        switch self {
        case .off: return "off"
        case .daily: return "daily"
        case .weekly: return "weekly"
        case .monthly: return "monthly"
        }
    }

    public static func fromKey(_ key: String) -> UpdateCheck? {
        all.first { $0.key == key }
    }

    var intervalSeconds: UInt64? {
        let day: UInt64 = 24 * 60 * 60
        switch self {
        case .off: return nil
        case .daily: return day
        case .weekly: return 7 * day
        case .monthly: return 30 * day
        }
    }

    /// Due when never checked, or when the interval has passed. A clock that
    /// moved backwards past the last check also counts as due.
    public func isDue(lastCheck: UInt64?, now: UInt64) -> Bool {
        guard let interval = intervalSeconds else { return false }
        guard let last = lastCheck else { return true }
        return now < last || now - last >= interval
    }
}

public enum VersionOrder: Equatable {
    case less
    case equal
    case greater
}

/// A release version such as 1.0, 1.0.1, 1.0-beta or 1.0.0-beta.2 (a leading
/// "v" is ignored). Missing numeric parts count as zero, so 1.0 equals 1.0.0;
/// any pre-release sorts before its release.
public struct Version: Equatable {
    private enum Ident: Equatable {
        case number(UInt64)
        case text(String)
    }

    private let numbers: [UInt64]
    private let pre: [Ident]
    private let text: String

    private init(numbers: [UInt64], pre: [Ident], text: String) {
        self.numbers = numbers
        self.pre = pre
        self.text = text
    }

    public static func parse(_ text: String) -> Version? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var bare = trimmed
        if bare.hasPrefix("v") { bare.removeFirst() }
        if let plus = bare.firstIndex(of: "+") {
            bare = String(bare[bare.startIndex..<plus])
        }
        var core = bare
        var preText: String?
        if let dash = bare.firstIndex(of: "-") {
            core = String(bare[bare.startIndex..<dash])
            preText = String(bare[bare.index(after: dash)...])
        }
        guard !core.isEmpty else { return nil }
        var numbers: [UInt64] = []
        for part in core.split(separator: ".", omittingEmptySubsequences: false) {
            guard let number = UInt64(String(part)) else { return nil }
            numbers.append(number)
        }
        var pre: [Ident] = []
        if let preText = preText {
            if preText.isEmpty { return nil }
            for part in preText.split(separator: ".", omittingEmptySubsequences: false) {
                let identifier = String(part)
                if identifier.isEmpty { return nil }
                if let number = UInt64(identifier) {
                    pre.append(.number(number))
                } else {
                    pre.append(.text(identifier.lowercased()))
                }
            }
        }
        return Version(numbers: numbers, pre: pre, text: bare)
    }

    public var isPrerelease: Bool { !pre.isEmpty }

    /// As written, without a leading "v" and without build metadata.
    public var asString: String { text }
    public var description: String { text }

    public func compare(to other: Version) -> VersionOrder {
        let width = max(numbers.count, other.numbers.count)
        for index in 0..<width {
            let lhs = index < numbers.count ? numbers[index] : 0
            let rhs = index < other.numbers.count ? other.numbers[index] : 0
            if lhs != rhs { return lhs < rhs ? .less : .greater }
        }
        if pre.isEmpty && other.pre.isEmpty { return .equal }
        if pre.isEmpty { return .greater }
        if other.pre.isEmpty { return .less }
        for (lhs, rhs) in zip(pre, other.pre) {
            let order = Version.compareIdent(lhs, rhs)
            if order != .equal { return order }
        }
        if pre.count == other.pre.count { return .equal }
        return pre.count < other.pre.count ? .less : .greater
    }

    private static func compareIdent(_ lhs: Ident, _ rhs: Ident) -> VersionOrder {
        switch (lhs, rhs) {
        case let (.number(a), .number(b)):
            if a == b { return .equal }
            return a < b ? .less : .greater
        case (.number, .text): return .less
        case (.text, .number): return .greater
        case let (.text(a), .text(b)):
            if a == b { return .equal }
            return a < b ? .less : .greater
        }
    }
}

extension Version: Comparable {
    public static func < (lhs: Version, rhs: Version) -> Bool {
        lhs.compare(to: rhs) == .less
    }
}

/// Hosts that serve trusted release downloads. Exact matches only; HTTPS with
/// the standard port is required, and userinfo is never accepted.
private let trustedDownloadHosts: Set<String> = [
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
]

/// True only for HTTPS URLs on an exact allowlisted GitHub download host,
/// with no userinfo and either the default port or explicit 443.
public func isTrustedDownloadURL(_ value: String) -> Bool {
    guard let components = URLComponents(string: value) else { return false }
    guard components.scheme?.lowercased() == "https" else { return false }
    guard components.user == nil, components.password == nil else { return false }
    guard
        let host = components.host?.lowercased(),
        let encodedHost = components.percentEncodedHost?.lowercased(),
        encodedHost == host,
        trustedDownloadHosts.contains(host)
    else {
        return false
    }
    if let port = components.port, port != 443 { return false }
    return true
}

/// Parse a 64-character SHA-256 hex digest, either bare or with the
/// `sha256:` prefix used by GitHub release assets. Returns lowercase hex.
public func parseSHA256Digest(_ value: String) -> String? {
    var hex = value
    if value.lowercased().hasPrefix("sha256:") {
        hex = String(value.dropFirst("sha256:".count))
    }
    guard hex.count == 64 else { return nil }
    guard hex.unicodeScalars.allSatisfy({ scalar in
        switch scalar.value {
        case 48...57, 65...70, 97...102: return true
        default: return false
        }
    }) else { return nil }
    return hex.lowercased()
}

/// A published (non-draft) release from the GitHub API. `downloadURL` and
/// `sha256` are populated only when a matching release asset is present;
/// releases without assets keep working with the legacy initializer.
public struct Release: Equatable {
    public static let macosAssetName = "Orange-Beam-macos-arm64.zip"

    public var tag: String
    public var prerelease: Bool
    public var url: String
    public var downloadURL: String?
    public var sha256: String?

    public init(
        tag: String,
        prerelease: Bool,
        url: String,
        downloadURL: String? = nil,
        sha256: String? = nil
    ) {
        self.tag = tag
        self.prerelease = prerelease
        self.url = url
        self.downloadURL = downloadURL
        self.sha256 = sha256
    }

    /// Parse one entry of the GitHub releases JSON list. Drafts and entries
    /// without a tag or HTML URL are skipped. Asset fields are optional: a
    /// release without the expected asset or digest still parses, with those
    /// fields nil, so callers can fall back to opening the release page.
    public static func parseGitHubRelease(_ entry: [String: Any]) -> Release? {
        guard !boolValue(entry["draft"]) else { return nil }
        guard
            let tag = entry["tag_name"] as? String,
            let url = entry["html_url"] as? String
        else { return nil }

        var downloadURL: String?
        var sha256: String?
        if let assets = entry["assets"] as? [[String: Any]],
           let asset = assets.first(where: { ($0["name"] as? String) == macosAssetName }) {
            if let rawURL = asset["browser_download_url"] as? String, !rawURL.isEmpty {
                downloadURL = rawURL
            }
            if let digest = asset["digest"] as? String {
                sha256 = parseSHA256Digest(digest)
            }
        }
        return Release(
            tag: tag,
            prerelease: boolValue(entry["prerelease"]),
            url: url,
            downloadURL: downloadURL,
            sha256: sha256
        )
    }

    /// Parse a GitHub releases JSON response. Returns nil when the payload is
    /// not a JSON array.
    public static func parseGitHubReleases(_ data: Data) -> [Release]? {
        guard
            let object = try? JSONSerialization.jsonObject(with: data, options: []),
            let entries = object as? [[String: Any]]
        else { return nil }
        return entries.compactMap(parseGitHubRelease)
    }

    private static func boolValue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }
}

/// Why an in-app self-update is unavailable and the release page must be opened.
public enum SelfUpdateFallbackReason: String, Equatable {
    case notAppBundle
    case missingAsset
    case untrustedDownloadURL
    case missingSHA256
    case readOnlyInstallLocation
}

/// Pure evaluation of whether the running bundle can install an update itself.
/// Homebrew installs offer both direct download and `brew upgrade`; every
/// unsafe or unsupported state falls back to opening the release page.
public enum SelfUpdateAvailability: Equatable {
    public static let brewUpgradeCommand = "brew upgrade --cask orange-beam"

    case direct(downloadURL: String, sha256: String)
    case homebrew(downloadURL: String, sha256: String, brewCommand: String)
    case openWeb(url: String, reason: SelfUpdateFallbackReason)

    public static func evaluate(
        release: Release,
        installedViaHomebrew: Bool,
        installDirectoryWritable: Bool,
        isAppBundle: Bool
    ) -> SelfUpdateAvailability {
        guard isAppBundle else {
            return .openWeb(url: release.url, reason: .notAppBundle)
        }
        guard let downloadURL = release.downloadURL, !downloadURL.isEmpty else {
            return .openWeb(url: release.url, reason: .missingAsset)
        }
        guard isTrustedDownloadURL(downloadURL) else {
            return .openWeb(url: release.url, reason: .untrustedDownloadURL)
        }
        guard let rawSHA = release.sha256, let sha256 = parseSHA256Digest(rawSHA) else {
            return .openWeb(url: release.url, reason: .missingSHA256)
        }
        guard installDirectoryWritable else {
            return .openWeb(url: release.url, reason: .readOnlyInstallLocation)
        }
        if installedViaHomebrew {
            return .homebrew(
                downloadURL: downloadURL,
                sha256: sha256,
                brewCommand: brewUpgradeCommand
            )
        }
        return .direct(downloadURL: downloadURL, sha256: sha256)
    }
}

/// The newest release above current, if any. Stable installs are offered
/// stable releases only; a pre-release install is also offered newer betas.
public func newerRelease(
    current: Version,
    releases: [Release]
) -> (version: Version, release: Release)? {
    var best: (version: Version, release: Release)?
    for release in releases {
        if !current.isPrerelease && release.prerelease { continue }
        guard let version = Version.parse(release.tag) else { continue }
        guard version.compare(to: current) == .greater else { continue }
        if let currentBest = best {
            if version.compare(to: currentBest.version) == .greater {
                best = (version: version, release: release)
            }
        } else {
            best = (version: version, release: release)
        }
    }
    return best
}
