import Foundation

/// Version of this build, as published in the release tag.
public let orangeBeamVersion = "1.0.0-beta.2"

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

/// A published (non-draft) release from the GitHub API.
public struct Release: Equatable {
    public var tag: String
    public var prerelease: Bool
    public var url: String

    public init(tag: String, prerelease: Bool, url: String) {
        self.tag = tag
        self.prerelease = prerelease
        self.url = url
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
