import Foundation
import OrangeBeamCore

/// Update check: reads the public GitHub release list on a URLSession task
/// and reports on main. It never downloads or installs anything; Homebrew
/// installs are pointed at `brew upgrade`, others at the release page.
final class UpdateChecker {
    enum Outcome: Equatable {
        case upToDate(current: Version)
        case available(version: Version, release: Release)

        var availableUpdate: AvailableUpdate? {
            guard case let .available(version, release) = self else { return nil }
            return AvailableUpdate(version: version.asString, url: UpdateChecker.safeReleaseURL(release.url))
        }
    }

    struct AvailableUpdate: Equatable {
        let version: String
        let url: String
    }

    private struct FetchFailure: Error {
        let message: String
        let retryable: Bool
    }

    static let releasesAPI = URL(
        string: "https://api.github.com/repos/woyin/OrangeBeam/releases?per_page=20"
    )!
    static let releasesPage = "https://github.com/woyin/OrangeBeam/releases"

    static func safeReleaseURL(_ value: String) -> String {
        // Match the canonical origin and path before any URL decoding or normalization.
        if value == releasesPage || value == releasesPage + "/latest" { return value }
        let prefix = releasesPage + "/tag/"
        guard value.hasPrefix(prefix) else { return releasesPage }
        let tag = value.dropFirst(prefix.count)
        guard !tag.isEmpty, tag != ".", tag != "..",
              tag.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                      || [43, 45, 46, 95].contains(byte)
              }) else { return releasesPage }
        return value
    }

    static let brewUpgradeCommand = "brew upgrade --cask orange-beam"
    /// How often a due check is re-evaluated after it ran, failed or did not
    /// start (for example while offline). Short enough that a network that
    /// comes up later is retried, long enough not to hammer GitHub.
    static let duePeriod: TimeInterval = 600.0

    /// The running version never changes, so parse it once.
    static let packageVersion: Version = {
        guard let parsed = Version.parse(orangeBeamVersion) else {
            fatalError("invalid package version \(orangeBeamVersion)")
        }
        return parsed
    }()

    let currentVersion: Version
    let session: URLSession
    /// Attempts per check (including the first) before reporting failure.
    var maxAttempts = 3
    /// Base delay between retries; multiplied by the attempt number.
    var retryDelay: TimeInterval = 1.0

    private(set) var isChecking = false
    private(set) var availableUpdate: AvailableUpdate?
    private(set) var lastFailure: String?
    /// Monotonic deadline (same clock as `maybeCheck(now:))) for scheduled checks.
    private(set) var updateDueAt: TimeInterval = 0
    /// Shared callback for every finished check, in addition to per-call ones.
    var onResult: ((Result<Outcome, Error>) -> Void)?
    /// Exact monotonic deadline (same clock as `maybeCheck(now:)`) for the next
    /// scheduled check. Nil when no wakeup is needed: auto checks are off, a
    /// demo session is active, or a check is already running.
    private(set) var nextCheckDeadline: TimeInterval?
    /// Called on the main thread whenever `nextCheckDeadline` changes.
    var onScheduleChange: (() -> Void)?

    private struct ScheduleInput {
        let mode: UpdateCheck
        let lastUpdateCheck: UInt64?
        let isDemo: Bool
        let now: TimeInterval
        let unixNow: UInt64
    }

    private var scheduleInput: ScheduleInput?

    init(
        currentVersion: Version = UpdateChecker.packageVersion,
        session: URLSession = .shared
    ) {
        self.currentVersion = currentVersion
        self.session = session
    }

    /// Published releases from the GitHub API response; drafts are skipped.
    static func parseReleases(_ data: Data) throws -> [Release] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw MessageError(error.localizedDescription)
        }
        guard let list = object as? [[String: Any]] else {
            throw MessageError("GitHub 返回的发布列表格式不对")
        }
        var releases: [Release] = []
        for entry in list {
            if boolValue(entry["draft"]) { continue }
            guard
                let tag = entry["tag_name"] as? String,
                let url = entry["html_url"] as? String
            else { continue }
            releases.append(
                Release(tag: tag, prerelease: boolValue(entry["prerelease"]), url: safeReleaseURL(url))
            )
        }
        return releases
    }

    private static func boolValue(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    static func outcome(current: Version, releases: [Release]) -> Outcome {
        if let found = newerRelease(current: current, releases: releases) {
            return .available(version: found.version, release: found.release)
        }
        return .upToDate(current: current)
    }

    static func installedWithHomebrew() -> Bool {
        [
            "/opt/homebrew/Caskroom/orange-beam",
            "/usr/local/Caskroom/orange-beam",
        ].contains { FileManager.default.fileExists(atPath: $0) }
    }

    /// Start a check. Returns false when a check is already running.
    @discardableResult
    func check(
        manual: Bool = false,
        completion: ((Result<Outcome, Error>) -> Void)? = nil
    ) -> Bool {
        if isChecking {
            return false
        }
        isChecking = true
        recomputeDeadline()
        attempt(1, manual: manual, completion: completion)
        return true
    }

    private func attempt(
        _ attemptNumber: Int,
        manual: Bool,
        completion: ((Result<Outcome, Error>) -> Void)?
    ) {
        var request = URLRequest(
            url: Self.releasesAPI,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(
            "OrangeBeam/\(currentVersion.asString)",
            forHTTPHeaderField: "User-Agent"
        )
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let result: Result<[Release], FetchFailure>
            if let error {
                result = .failure(
                    FetchFailure(
                        message: "无法访问 GitHub：\(error.localizedDescription)",
                        retryable: true
                    )
                )
            } else if let http = response as? HTTPURLResponse {
                if !(200...299).contains(http.statusCode) {
                    let retryable = http.statusCode == 429 || (500...599).contains(http.statusCode)
                    result = .failure(
                        FetchFailure(
                            message: "无法访问 GitHub：HTTP \(http.statusCode)",
                            retryable: retryable
                        )
                    )
                } else if let data {
                    result = Self.decode(data)
                } else {
                    result = .failure(
                        FetchFailure(message: "无法访问 GitHub：没有返回数据", retryable: true)
                    )
                }
            } else if let data {
                result = Self.decode(data)
            } else {
                result = .failure(
                    FetchFailure(message: "无法访问 GitHub：没有返回数据", retryable: true)
                )
            }
            DispatchQueue.main.async {
                self.handle(
                    result,
                    attempt: attemptNumber,
                    manual: manual,
                    completion: completion
                )
            }
        }
        task.resume()
    }

    private static func decode(_ data: Data) -> Result<[Release], FetchFailure> {
        do {
            return .success(try parseReleases(data))
        } catch {
            return .failure(FetchFailure(message: errorMessage(error), retryable: false))
        }
    }

    private func handle(
        _ result: Result<[Release], FetchFailure>,
        attempt attemptNumber: Int,
        manual: Bool,
        completion: ((Result<Outcome, Error>) -> Void)?
    ) {
        switch result {
        case let .failure(failure):
            if failure.retryable && attemptNumber < maxAttempts {
                let delay = retryDelay * Double(attemptNumber)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.isChecking else { return }
                    self.attempt(attemptNumber + 1, manual: manual, completion: completion)
                }
                return
            }
            isChecking = false
            lastFailure = failure.message
            let error = MessageError(failure.message)
            let outcome: Result<Outcome, Error> = .failure(error)
            completion?(outcome)
            onResult?(outcome)
            recomputeDeadline()
        case let .success(releases):
            isChecking = false
            lastFailure = nil
            let outcome = Self.outcome(current: currentVersion, releases: releases)
            availableUpdate = outcome.availableUpdate
            let report: Result<Outcome, Error> = .success(outcome)
            completion?(report)
            onResult?(report)
            recomputeDeadline()
        }
    }

    /// Delay the next scheduled evaluation. Used for the startup grace period
    /// and after any finished check, including manual failures.
    func deferNextCheck(now: TimeInterval, delay: TimeInterval = UpdateChecker.duePeriod) {
        updateDueAt = now + delay
        recomputeDeadline()
    }

    /// Re-evaluate the configured interval on the next frame.
    func rescheduleNow() {
        updateDueAt = 0
        recomputeDeadline()
    }

    /// Recompute `nextCheckDeadline` from the latest settings and clocks
    /// without starting a check. Used after a finished check, a wall-clock
    /// change or a wake so the scheduler can arm the exact next deadline.
    func refreshSchedule(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64,
        isDemo: Bool = false
    ) {
        updateScheduleInput(now: now, settings: settings, unixNow: unixNow, isDemo: isDemo)
        recomputeDeadline()
    }

    /// Scheduled check, evaluated at most once per due period. Without a demo
    /// session, returns true when a request was started.
    @discardableResult
    func maybeCheck(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64 = UInt64(Date().timeIntervalSince1970),
        isDemo: Bool = false,
        completion: ((Result<Outcome, Error>) -> Void)? = nil
    ) -> Bool {
        updateScheduleInput(now: now, settings: settings, unixNow: unixNow, isDemo: isDemo)
        if now < updateDueAt || isDemo {
            recomputeDeadline()
            return false
        }
        // A manual check that is still running becomes the successful check when
        // it ends; do not schedule another one behind it.
        if isChecking {
            recomputeDeadline()
            return false
        }
        let due = settings.updateCheck.isDue(
            lastCheck: settings.lastUpdateCheck,
            now: unixNow
        )
        // Never retry faster than this, whether the check never started or failed.
        updateDueAt = now + Self.duePeriod
        if due {
            let started = check(manual: false, completion: completion)
            recomputeDeadline()
            return started
        }
        recomputeDeadline()
        return false
    }

    private func updateScheduleInput(
        now: TimeInterval,
        settings: Settings,
        unixNow: UInt64,
        isDemo: Bool
    ) {
        scheduleInput = ScheduleInput(
            mode: settings.updateCheck,
            lastUpdateCheck: settings.lastUpdateCheck,
            isDemo: isDemo,
            now: now,
            unixNow: unixNow
        )
    }

    /// Interval for a mode; mirrors `UpdateCheck.intervalSeconds` in OrangeBeamCore.
    private static func intervalSeconds(for mode: UpdateCheck) -> UInt64? {
        let day: UInt64 = 24 * 60 * 60
        switch mode {
        case .off: return nil
        case .daily: return day
        case .weekly: return 7 * day
        case .monthly: return 30 * day
        }
    }

    private func recomputeDeadline() {
        let deadline = computeNextCheckDeadline()
        guard deadline != nextCheckDeadline else { return }
        nextCheckDeadline = deadline
        onScheduleChange?()
    }

    private func computeNextCheckDeadline() -> TimeInterval? {
        guard let input = scheduleInput else {
            // Before the first settings snapshot only the gate is known.
            return updateDueAt > 0 ? updateDueAt : 0
        }
        if input.isDemo || isChecking { return nil }
        guard let interval = Self.intervalSeconds(for: input.mode) else { return nil }
        // A cleared or overdue gate means an evaluation should run immediately.
        if updateDueAt <= input.now { return input.now }
        // A failure retries after the due-period backoff, never earlier.
        if lastFailure != nil { return updateDueAt }
        guard let last = input.lastUpdateCheck else { return updateDueAt }
        // A clock that moved backwards past the last check counts as due.
        if input.unixNow < last { return updateDueAt }
        let elapsed = input.unixNow - last
        if elapsed >= interval { return updateDueAt }
        let remaining = TimeInterval(interval - elapsed)
        return max(updateDueAt, input.now + remaining)
    }
}
