import CryptoKit
import Darwin
import Foundation
import OrangeBeamCore

enum AppSelfUpdateError: Error, LocalizedError, CustomStringConvertible {
    case invalidURL(String)
    case disallowedHost(String)
    case insecureScheme(String)
    case httpStatus(Int)
    case downloadTooLarge(limit: Int64, received: Int64)
    case downloadCancelled
    case downloadFailed(String)
    case invalidExpectedHash(String)
    case archiveMissing(String)
    case archiveTooLarge(Int64)
    case hashMismatch(expected: String, actual: String)
    case archiveListingFailed(String)
    case unsafeArchiveEntry(String)
    case extractionFailed(String)
    case stagingLayoutInvalid(String)
    case symlinkDetected(String)
    case pathEscapeDetected(String)
    case missingInfoPlist(String)
    case invalidBundleIdentifier(String)
    case invalidVersion(String)
    case versionNotNewer(current: String, candidate: String)
    case signatureInvalid(String)
    case missingIconResource(String)
    case destinationMissing(String)
    case destinationInvalid(String)
    case destinationNotWritable(String)
    case lockUnavailable(String)
    case updateAlreadyInProgress
    case helperLaunchFailed(String)
    case helperFailed(exitCode: Int32, log: String)
    case commandFailed(String)

    var description: String {
        switch self {
        case .invalidURL(let value): return "更新地址无效：\(value)"
        case .disallowedHost(let host): return "更新重定向域名不在白名单内：\(host)"
        case .insecureScheme(let scheme): return "更新地址必须使用 HTTPS：\(scheme)"
        case .httpStatus(let code): return "下载更新失败：HTTP \(code)"
        case .downloadTooLarge(let limit, let received):
            return "更新包超过大小上限：\(received) > \(limit)"
        case .downloadCancelled: return "更新下载已取消"
        case .downloadFailed(let message): return "下载更新失败：\(message)"
        case .invalidExpectedHash(let value): return "更新校验值格式无效：\(value)"
        case .archiveMissing(let path): return "更新压缩包不存在或不是普通文件：\(path)"
        case .archiveTooLarge(let size): return "更新压缩包过大：\(size)"
        case .hashMismatch(let expected, let actual):
            return "更新包 SHA-256 不匹配：期望 \(expected)，实际 \(actual)"
        case .archiveListingFailed(let output): return "无法读取更新压缩包目录：\(output)"
        case .unsafeArchiveEntry(let entry): return "更新压缩包包含不安全路径：\(entry)"
        case .extractionFailed(let output): return "解压更新包失败：\(output)"
        case .stagingLayoutInvalid(let reason): return "更新包 staging 结构无效：\(reason)"
        case .symlinkDetected(let path): return "更新包包含符号链接：\(path)"
        case .pathEscapeDetected(let path): return "更新包路径越界：\(path)"
        case .missingInfoPlist(let path): return "更新包缺少 Info.plist：\(path)"
        case .invalidBundleIdentifier(let value): return "更新包 Bundle ID 不符：\(value)"
        case .invalidVersion(let value): return "更新包版本号无效：\(value)"
        case .versionNotNewer(let current, let candidate):
            return "更新包版本 \(candidate) 未严格高于当前版本 \(current)"
        case .signatureInvalid(let output): return "更新包代码签名校验失败：\(output)"
        case .missingIconResource(let path): return "更新包缺少应用图标资源：\(path)"
        case .destinationMissing(let path): return "目标应用不存在：\(path)"
        case .destinationInvalid(let reason): return "目标应用路径无效：\(reason)"
        case .destinationNotWritable(let path): return "目标应用目录不可写：\(path)"
        case .lockUnavailable(let reason): return "无法获取更新单实例锁：\(reason)"
        case .updateAlreadyInProgress: return "已有另一个更新任务正在进行"
        case .helperLaunchFailed(let message): return "无法启动替换 helper：\(message)"
        case .helperFailed(let exitCode, let log):
            return "替换 helper 失败（退出码 \(exitCode)）：\(log)"
        case .commandFailed(let message): return message
        }
    }

    var errorDescription: String? { description }
}

struct AppDownloadProgress: Equatable {
    let bytesReceived: Int64
    let expectedBytes: Int64?
}

struct DownloadedUpdate: Equatable {
    let fileURL: URL
    let workingDirectory: URL
    let byteCount: Int64
}

struct VerifiedAppUpdate {
    let appURL: URL
    let version: Version
    let archiveSHA256: String
    let workingDirectory: URL
}

struct AppReplacementPlan {
    let destinationAppURL: URL
    let newAppURL: URL
    let backupURL: URL
    let workingDirectory: URL
    let logURL: URL
    let scriptURL: URL
    let oldProcessIdentifier: pid_t?
    let waitTimeout: TimeInterval
    let launchNewApp: Bool
}

struct AppUpdateResult: Equatable {
    let version: String
    let destinationAppURL: URL
    let backupURL: URL
    let logURL: URL
    let workingDirectory: URL
    let helperPID: pid_t?
    let helperExitStatus: Int32?
    let replacementCompleted: Bool
}

enum AppHelperLaunchMode: Equatable {
    case detached
    case synchronous
}

struct AppSelfUpdaterConfiguration {
    var currentVersion: Version
    var destinationAppURL: URL
    var expectedBundleIdentifier: String = AppSelfUpdater.expectedBundleIdentifier
    var allowedDownloadHosts: Set<String> = AppSelfUpdater.allowedDownloadHosts
    var maxDownloadBytes: Int64 = AppSelfUpdater.maxDownloadBytes
    var requireHTTPS: Bool = true
    var downloadTimeout: TimeInterval = 30
    var workingRoot: URL = URL(fileURLWithPath: "/tmp", isDirectory: true)
    var lockURL: URL? = AppSelfUpdater.defaultUpdateLockURL()
    /// Production should pass getpid(). Tests pass nil to skip waiting.
    var oldProcessIdentifier: pid_t? = getpid()
    var waitTimeout: TimeInterval = 30
    /// Tests disable the real GUI open.
    var launchNewApp: Bool = true
    var helperLaunchMode: AppHelperLaunchMode = .detached
}

/// Downloads a signed update archive into its own temporary directory through
/// URLSession. Enforces the same GitHub host whitelist as the core update
/// checker, a 50 MB cap, redirect validation, progress and cancellation.
final class AppUpdateDownloader: NSObject, URLSessionDataDelegate {
    let allowedHosts: Set<String>
    let maxBytes: Int64
    let temporaryDirectory: URL
    let requireHTTPS: Bool
    let timeout: TimeInterval
    var progressHandler: ((AppDownloadProgress) -> Void)?

    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var outputDirectory: URL?
    private var outputFile: URL?
    private var receivedBytes: Int64 = 0
    private var expectedBytes: Int64?
    private var completion: ((Result<DownloadedUpdate, Error>) -> Void)?
    private var isCancelled = false
    private var didFinish = false
    private var didStart = false

    init(
        allowedHosts: Set<String> = AppSelfUpdater.allowedDownloadHosts,
        maxBytes: Int64 = AppSelfUpdater.maxDownloadBytes,
        temporaryDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        requireHTTPS: Bool = true,
        timeout: TimeInterval = 30,
        progress: ((AppDownloadProgress) -> Void)? = nil
    ) {
        self.allowedHosts = allowedHosts
        self.maxBytes = maxBytes
        self.temporaryDirectory = temporaryDirectory
        self.requireHTTPS = requireHTTPS
        self.timeout = timeout
        self.progressHandler = progress
        super.init()
    }

    /// Production downloads must satisfy the core trust policy verbatim
    /// (`isTrustedDownloadURL`). Tests may relax the policy only by passing a
    /// custom host set or disabling HTTPS; the same strict invariants still
    /// apply: no userinfo, exact host match with no trailing dot or
    /// percent-encoding, and only the default port for HTTPS.
    static func validate(
        url: URL,
        allowedHosts: Set<String> = AppSelfUpdater.allowedDownloadHosts,
        requireHTTPS: Bool = true
    ) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw AppSelfUpdateError.invalidURL(url.absoluteString)
        }
        if requireHTTPS && scheme != "https" {
            throw AppSelfUpdateError.insecureScheme(scheme)
        }
        if components.user != nil || components.password != nil {
            throw AppSelfUpdateError.invalidURL(url.absoluteString)
        }
        guard
            let host = components.host?.lowercased(),
            !host.isEmpty,
            !host.hasSuffix("."),
            let encodedHost = components.percentEncodedHost?.lowercased(),
            encodedHost == host,
            allowedHosts.contains(host)
        else {
            throw AppSelfUpdateError.disallowedHost(url.absoluteString)
        }
        if requireHTTPS, let port = components.port, port != 443 {
            throw AppSelfUpdateError.disallowedHost(url.absoluteString)
        }
        if requireHTTPS, allowedHosts == AppSelfUpdater.allowedDownloadHosts,
           !isTrustedDownloadURL(url.absoluteString) {
            throw AppSelfUpdateError.disallowedHost(url.absoluteString)
        }
    }

    static func isAllowed(
        url: URL,
        allowedHosts: Set<String> = AppSelfUpdater.allowedDownloadHosts,
        requireHTTPS: Bool = true
    ) -> Bool {
        (try? validate(url: url, allowedHosts: allowedHosts, requireHTTPS: requireHTTPS)) != nil
    }

    func download(
        from url: URL,
        completion: @escaping (Result<DownloadedUpdate, Error>) -> Void
    ) {
        do {
            try Self.validate(url: url, allowedHosts: allowedHosts, requireHTTPS: requireHTTPS)
        } catch {
            completion(.failure(error))
            return
        }
        lock.lock()
        if didStart || didFinish {
            lock.unlock()
            completion(.failure(AppSelfUpdateError.downloadFailed("下载器只能使用一次")))
            return
        }
        didStart = true
        self.completion = completion
        let directory = temporaryDirectory
            .appendingPathComponent("orangebeam-update-download-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            outputDirectory = directory
            outputFile = directory.appendingPathComponent("update.zip")
        } catch {
            lock.unlock()
            completion(.failure(AppSelfUpdateError.downloadFailed(error.localizedDescription)))
            return
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = max(timeout, 120)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        session = created
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.setValue("OrangeBeam/\(orangeBeamVersion)", forHTTPHeaderField: "User-Agent")
        let dataTask = created.dataTask(with: request)
        task = dataTask
        lock.unlock()
        dataTask.resume()
    }

    func downloadSynchronously(from url: URL) throws -> DownloadedUpdate {
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: Result<DownloadedUpdate, Error>?
        download(from: url) { outcome in
            lock.lock()
            result = outcome
            lock.unlock()
            semaphore.signal()
        }
        semaphore.wait()
        lock.lock()
        let final = result
        lock.unlock()
        guard let final else {
            throw AppSelfUpdateError.downloadFailed("下载未返回结果")
        }
        return try final.get()
    }

    func cancel() {
        lock.lock()
        if didFinish || isCancelled {
            lock.unlock()
            return
        }
        isCancelled = true
        lock.unlock()
        finish(.failure(AppSelfUpdateError.downloadCancelled))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url else {
            finish(.failure(AppSelfUpdateError.invalidURL("redirect")))
            completionHandler(nil)
            return
        }
        do {
            try Self.validate(url: url, allowedHosts: allowedHosts, requireHTTPS: requireHTTPS)
            completionHandler(request)
        } catch {
            finish(.failure(error))
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let finalURL = response.url else {
            finish(.failure(AppSelfUpdateError.invalidURL("response")))
            completionHandler(.cancel)
            return
        }
        do {
            try Self.validate(url: finalURL, allowedHosts: allowedHosts, requireHTTPS: requireHTTPS)
        } catch {
            finish(.failure(error))
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(AppSelfUpdateError.httpStatus(http.statusCode)))
            completionHandler(.cancel)
            return
        }
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > maxBytes {
            finish(.failure(AppSelfUpdateError.downloadTooLarge(limit: maxBytes, received: expected)))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        if didFinish {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        expectedBytes = expected
        guard let outputFile else {
            lock.unlock()
            finish(.failure(AppSelfUpdateError.downloadFailed("缺少下载临时文件路径")))
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        do {
            if FileManager.default.fileExists(atPath: outputFile.path) {
                try FileManager.default.removeItem(at: outputFile)
            }
            FileManager.default.createFile(atPath: outputFile.path, contents: nil)
            let newHandle = try FileHandle(forWritingTo: outputFile)
            lock.lock()
            handle = newHandle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            finish(.failure(AppSelfUpdateError.downloadFailed(error.localizedDescription)))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if didFinish {
            lock.unlock()
            return
        }
        receivedBytes += Int64(data.count)
        let total = receivedBytes
        let limit = maxBytes
        if total > limit {
            lock.unlock()
            finish(.failure(AppSelfUpdateError.downloadTooLarge(limit: limit, received: total)))
            return
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            lock.unlock()
            finish(.failure(AppSelfUpdateError.downloadFailed(error.localizedDescription)))
            return
        }
        let expected = expectedBytes
        let progressHandler = self.progressHandler
        lock.unlock()
        progressHandler?(AppDownloadProgress(bytesReceived: total, expectedBytes: expected))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cancelled = isCancelled
        lock.unlock()
        if let error {
            if cancelled || (error as NSError).code == NSURLErrorCancelled {
                finish(.failure(AppSelfUpdateError.downloadCancelled))
            } else {
                finish(.failure(AppSelfUpdateError.downloadFailed(error.localizedDescription)))
            }
            return
        }
        lock.lock()
        let fileURL = outputFile
        let directory = outputDirectory
        let bytes = receivedBytes
        lock.unlock()
        guard let fileURL, let directory, bytes > 0 else {
            finish(.failure(AppSelfUpdateError.downloadFailed("下载结果为空")))
            return
        }
        finish(.success(DownloadedUpdate(fileURL: fileURL, workingDirectory: directory, byteCount: bytes)))
    }

    private func finish(_ result: Result<DownloadedUpdate, Error>) {
        lock.lock()
        if didFinish {
            lock.unlock()
            return
        }
        didFinish = true
        let completion = self.completion
        self.completion = nil
        let handle = self.handle
        self.handle = nil
        let session = self.session
        self.session = nil
        let task = self.task
        self.task = nil
        let directory = outputDirectory
        lock.unlock()

        try? handle?.close()
        if case .failure = result {
            task?.cancel()
            if let directory {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        session?.invalidateAndCancel()
        completion?(result)
    }

    deinit {
        session?.invalidateAndCancel()
        try? handle?.close()
    }
}

/// Native self-update engine: SHA-256 verification, isolated extraction,
/// bundle/version/signature checks, and a detached /bin/sh replacement helper
/// with atomic backup/rollback, writability checks and an update lock.
final class AppSelfUpdater {
    static let expectedBundleIdentifier = "io.github.woyin.orangebeam"
    static let appIconRelativePath = "Contents/Resources/AppIcon.icns"
    static let maxDownloadBytes: Int64 = 50 * 1024 * 1024

    /// Same canonical GitHub origins as the core update checker
    /// (`isTrustedDownloadURL`). The downloader delegates to that single
    /// source of truth, so `api.github.com` is not accepted here either.
    static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    static let currentPackageVersion: Version = {
        Version.parse(orangeBeamVersion) ?? Version.parse("0")!
    }()

    let configuration: AppSelfUpdaterConfiguration

    init(configuration: AppSelfUpdaterConfiguration) {
        self.configuration = configuration
    }

    static func defaultUpdateLockURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_SUPPORT_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("update.lock")
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Orange Beam", isDirectory: true)
            .appendingPathComponent("update.lock")
    }

    // MARK: Hashing

    static func sha256Hex(of url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: chunkSize) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func normalizeExpectedHash(_ value: String) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isHex = normalized.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
        guard normalized.count == 64, isHex else {
            throw AppSelfUpdateError.invalidExpectedHash(value)
        }
        return normalized
    }

    // MARK: Verification

    static func verifyArchive(
        at zipURL: URL,
        expectedSHA256: String,
        currentVersion: Version,
        workingDirectory: URL,
        expectedBundleIdentifier: String = AppSelfUpdater.expectedBundleIdentifier
    ) throws -> VerifiedAppUpdate {
        let fm = FileManager.default
        let normalizedExpected = try normalizeExpectedHash(expectedSHA256)

        guard let zipAttributes = try? fm.attributesOfItem(atPath: zipURL.path),
              (zipAttributes[.type] as? FileAttributeType) == .typeRegular else {
            throw AppSelfUpdateError.archiveMissing(zipURL.path)
        }
        if let size = (zipAttributes[.size] as? NSNumber)?.int64Value,
           size > maxDownloadBytes {
            throw AppSelfUpdateError.archiveTooLarge(size)
        }

        let actualHash = try sha256Hex(of: zipURL)
        guard actualHash == normalizedExpected else {
            throw AppSelfUpdateError.hashMismatch(expected: normalizedExpected, actual: actualHash)
        }

        try validateArchiveEntries(zipURL)

        try fm.createDirectory(
            at: workingDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let staging = workingDirectory
            .appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: staging,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            let extraction = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", zipURL.path, staging.path],
                timeout: 120
            )
            guard extraction.status == 0 else {
                throw AppSelfUpdateError.extractionFailed(extraction.output)
            }

            let topLevel = try fm.contentsOfDirectory(
                at: staging,
                includingPropertiesForKeys: nil,
                options: []
            )
            guard topLevel.count == 1, let appURL = topLevel.first else {
                throw AppSelfUpdateError.stagingLayoutInvalid("staging 应仅包含一个 .app，实际 \(topLevel.count) 项")
            }
            guard appURL.pathExtension.lowercased() == "app" else {
                throw AppSelfUpdateError.stagingLayoutInvalid("staging 顶层项目不是 .app：\(appURL.lastPathComponent)")
            }
            try rejectSymlinksAndEscapes(in: appURL, root: staging)

            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: appURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw AppSelfUpdateError.stagingLayoutInvalid("更新包应用不是目录")
            }

            let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
            let infoData: Data
            do {
                infoData = try Data(contentsOf: infoURL)
            } catch {
                throw AppSelfUpdateError.missingInfoPlist(infoURL.path)
            }
            guard let info = try PropertyListSerialization.propertyList(
                from: infoData,
                options: [],
                format: nil
            ) as? [String: Any] else {
                throw AppSelfUpdateError.missingInfoPlist(infoURL.path)
            }

            let bundleID = (info["CFBundleIdentifier"] as? String) ?? ""
            guard bundleID == expectedBundleIdentifier else {
                throw AppSelfUpdateError.invalidBundleIdentifier(bundleID)
            }

            let versionText = (info["CFBundleShortVersionString"] as? String) ?? ""
            guard let candidateVersion = Version.parse(versionText) else {
                throw AppSelfUpdateError.invalidVersion(versionText)
            }
            guard candidateVersion.compare(to: currentVersion) == .greater else {
                throw AppSelfUpdateError.versionNotNewer(
                    current: currentVersion.asString,
                    candidate: candidateVersion.asString
                )
            }

            let signature = try runProcess(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", appURL.path],
                timeout: 60
            )
            guard signature.status == 0 else {
                throw AppSelfUpdateError.signatureInvalid(signature.output)
            }

            let iconURL = appURL.appendingPathComponent(appIconRelativePath)
            guard let iconAttributes = try? fm.attributesOfItem(atPath: iconURL.path),
                  (iconAttributes[.type] as? FileAttributeType) == .typeRegular,
                  let iconSize = (iconAttributes[.size] as? NSNumber)?.int64Value,
                  iconSize > 0 else {
                throw AppSelfUpdateError.missingIconResource(iconURL.path)
            }

            return VerifiedAppUpdate(
                appURL: appURL,
                version: candidateVersion,
                archiveSHA256: actualHash,
                workingDirectory: workingDirectory
            )
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private static func validateArchiveEntries(_ zipURL: URL) throws {
        let listing = try runProcess(
            executable: "/usr/bin/unzip",
            arguments: ["-Z1", zipURL.path],
            timeout: 30
        )
        guard listing.status == 0 else {
            throw AppSelfUpdateError.archiveListingFailed(listing.output)
        }
        let entries = listing.output.split(separator: "\n", omittingEmptySubsequences: true)
        guard !entries.isEmpty else {
            throw AppSelfUpdateError.archiveListingFailed("空压缩包")
        }
        for rawEntry in entries {
            let entry = String(rawEntry)
            if entry.hasPrefix("/") || entry.hasPrefix("\\") || entry.contains("\\") {
                throw AppSelfUpdateError.unsafeArchiveEntry(entry)
            }
            let components = entry.split(separator: "/", omittingEmptySubsequences: false)
            if components.contains("..") {
                throw AppSelfUpdateError.unsafeArchiveEntry(entry)
            }
            if entry.contains("\0") {
                throw AppSelfUpdateError.unsafeArchiveEntry(entry)
            }
        }
    }

    private static func rejectSymlinksAndEscapes(in appURL: URL, root: URL) throws {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.path
        let appPath = appURL.standardizedFileURL.path
        guard appPath.hasPrefix(rootPath + "/") else {
            throw AppSelfUpdateError.pathEscapeDetected(appPath)
        }
        var stack = [appURL]
        while let current = stack.popLast() {
            let standardized = current.standardizedFileURL.path
            guard standardized == appPath || standardized.hasPrefix(appPath + "/") else {
                throw AppSelfUpdateError.pathEscapeDetected(standardized)
            }
            guard let attributes = try? fm.attributesOfItem(atPath: current.path),
                  let type = attributes[.type] as? FileAttributeType else {
                throw AppSelfUpdateError.stagingLayoutInvalid("无法检查 \(current.path)")
            }
            switch type {
            case .typeSymbolicLink:
                throw AppSelfUpdateError.symlinkDetected(current.path)
            case .typeDirectory:
                let children = try fm.contentsOfDirectory(
                    at: current,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                stack.append(contentsOf: children)
            case .typeRegular:
                break
            default:
                throw AppSelfUpdateError.stagingLayoutInvalid("不支持的条目类型：\(current.path)")
            }
        }
    }

    // MARK: High-level install

    func install(zipURL: URL, expectedSHA256: String) throws -> AppUpdateResult {
        let lock = try acquireUpdateLock()
        defer { lock.release() }

        let workingDirectory = configuration.workingRoot
            .appendingPathComponent("orangebeam-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: workingDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let verified = try Self.verifyArchive(
                at: zipURL,
                expectedSHA256: expectedSHA256,
                currentVersion: configuration.currentVersion,
                workingDirectory: workingDirectory,
                expectedBundleIdentifier: configuration.expectedBundleIdentifier
            )
            return try installVerified(verified)
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    func update(
        from url: URL,
        expectedSHA256: String,
        progress: ((AppDownloadProgress) -> Void)? = nil
    ) throws -> AppUpdateResult {
        let lock = try acquireUpdateLock()
        defer { lock.release() }

        let downloader = AppUpdateDownloader(
            allowedHosts: configuration.allowedDownloadHosts,
            maxBytes: configuration.maxDownloadBytes,
            temporaryDirectory: configuration.workingRoot,
            requireHTTPS: configuration.requireHTTPS,
            timeout: configuration.downloadTimeout,
            progress: progress
        )
        let downloaded = try downloader.downloadSynchronously(from: url)
        do {
            let verified = try Self.verifyArchive(
                at: downloaded.fileURL,
                expectedSHA256: expectedSHA256,
                currentVersion: configuration.currentVersion,
                workingDirectory: downloaded.workingDirectory,
                expectedBundleIdentifier: configuration.expectedBundleIdentifier
            )
            return try installVerified(verified)
        } catch {
            try? FileManager.default.removeItem(at: downloaded.workingDirectory)
            throw error
        }
    }

    private func installVerified(_ verified: VerifiedAppUpdate) throws -> AppUpdateResult {
        let fm = FileManager.default
        let destination = configuration.destinationAppURL.standardizedFileURL
        let destinationParent = destination.deletingLastPathComponent()
        try validateDestination(destination)

        let readyDirectory = destinationParent
            .appendingPathComponent(".orangebeam-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(
                at: readyDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let newAppURL = readyDirectory.appendingPathComponent(destination.lastPathComponent)
            try fm.moveItem(at: verified.appURL, to: newAppURL)
            let backupURL = destinationParent.appendingPathComponent(
                ".\(destination.lastPathComponent).backup-\(UUID().uuidString)"
            )
            let logURL = verified.workingDirectory.appendingPathComponent("install.log")
            let scriptURL = verified.workingDirectory.appendingPathComponent("replacement-helper.sh")
            let plan = AppReplacementPlan(
                destinationAppURL: destination,
                newAppURL: newAppURL,
                backupURL: backupURL,
                workingDirectory: verified.workingDirectory,
                logURL: logURL,
                scriptURL: scriptURL,
                oldProcessIdentifier: configuration.oldProcessIdentifier,
                waitTimeout: configuration.waitTimeout,
                launchNewApp: configuration.launchNewApp
            )
            try Self.writeReplacementHelper(plan: plan)
            switch configuration.helperLaunchMode {
            case .detached:
                let pid = try Self.launchReplacementHelper(plan: plan)
                return AppUpdateResult(
                    version: verified.version.asString,
                    destinationAppURL: destination,
                    backupURL: backupURL,
                    logURL: logURL,
                    workingDirectory: verified.workingDirectory,
                    helperPID: pid,
                    helperExitStatus: nil,
                    replacementCompleted: false
                )
            case .synchronous:
                let status = try Self.runReplacementHelperSynchronously(plan: plan)
                if status != 0 {
                    let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                    if fm.fileExists(atPath: readyDirectory.path) {
                        try? fm.removeItem(at: readyDirectory)
                    }
                    throw AppSelfUpdateError.helperFailed(exitCode: status, log: log)
                }
                return AppUpdateResult(
                    version: verified.version.asString,
                    destinationAppURL: destination,
                    backupURL: backupURL,
                    logURL: logURL,
                    workingDirectory: verified.workingDirectory,
                    helperPID: nil,
                    helperExitStatus: status,
                    replacementCompleted: true
                )
            }
        } catch {
            if fm.fileExists(atPath: readyDirectory.path) {
                try? fm.removeItem(at: readyDirectory)
            }
            throw error
        }
    }

    // MARK: Destination and lock

    func validateDestination(_ destination: URL) throws {
        let fm = FileManager.default
        guard destination.isFileURL, destination.pathExtension.lowercased() == "app" else {
            throw AppSelfUpdateError.destinationInvalid(destination.path)
        }
        let parent = destination.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw AppSelfUpdateError.destinationMissing(parent.path)
        }
        guard let attributes = try? fm.attributesOfItem(atPath: destination.path),
              let type = attributes[.type] as? FileAttributeType else {
            throw AppSelfUpdateError.destinationMissing(destination.path)
        }
        if type == .typeSymbolicLink {
            throw AppSelfUpdateError.pathEscapeDetected(destination.path)
        }
        guard type == .typeDirectory else {
            throw AppSelfUpdateError.destinationInvalid("目标不是应用目录：\(destination.path)")
        }
        guard access(parent.path, W_OK | X_OK) == 0 else {
            throw AppSelfUpdateError.destinationNotWritable(parent.path)
        }
    }

    private func acquireUpdateLock() throws -> InstanceLock {
        guard let lockURL = configuration.lockURL ?? Self.defaultUpdateLockURL() else {
            throw AppSelfUpdateError.lockUnavailable("找不到应用支持目录")
        }
        do {
            guard let lock = try InstanceLock.acquire(lockURL) else {
                throw AppSelfUpdateError.updateAlreadyInProgress
            }
            return lock
        } catch let error as AppSelfUpdateError {
            throw error
        } catch {
            throw AppSelfUpdateError.lockUnavailable(error.localizedDescription)
        }
    }

    // MARK: Replacement helper

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func replacementHelperScript(plan: AppReplacementPlan) -> String {
        let oldPID = plan.oldProcessIdentifier.map(String.init) ?? "0"
        let timeoutTenths = max(0, Int((plan.waitTimeout * 10.0).rounded()))
        let launch = plan.launchNewApp ? "1" : "0"
        let newParent = plan.newAppURL.deletingLastPathComponent().path
        return """
        #!/bin/sh
        set -u
        umask 077
        DEST=\(shellQuote(plan.destinationAppURL.path))
        NEW=\(shellQuote(plan.newAppURL.path))
        NEW_PARENT=\(shellQuote(newParent))
        BACKUP=\(shellQuote(plan.backupURL.path))
        WORK=\(shellQuote(plan.workingDirectory.path))
        LOG=\(shellQuote(plan.logURL.path))
        OLD_PID=\(shellQuote(oldPID))
        TIMEOUT_TENTHS=\(shellQuote(String(timeoutTenths)))
        LAUNCH=\(shellQuote(launch))

        log() {
            printf '%s helper[%s] %s\\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$$" "$*" >> "$LOG" 2>/dev/null || true
        }

        cleanup_new_parent() {
            if [ -d "$NEW_PARENT" ]; then
                rm -rf "$NEW_PARENT" 2>/dev/null || true
            fi
        }

        log "start old_pid=$OLD_PID launch=$LAUNCH dest=$DEST"
        if [ "$OLD_PID" -gt 0 ]; then
            remaining=$TIMEOUT_TENTHS
            while kill -0 "$OLD_PID" 2>/dev/null; do
                if [ "$remaining" -le 0 ]; then
                    log "timed out waiting for old pid $OLD_PID; aborting without force kill"
                    cleanup_new_parent
                    exit 3
                fi
                sleep 0.1
                remaining=$((remaining - 1))
            done
        fi
        log "old process exited (or not running)"

        if [ ! -d "$NEW" ]; then
            log "new app missing at $NEW; aborting before touching destination"
            cleanup_new_parent
            exit 4
        fi
        if [ ! -d "$DEST" ]; then
            log "destination missing at $DEST; aborting"
            cleanup_new_parent
            exit 5
        fi
        if [ -e "$BACKUP" ]; then
            log "backup path already exists: $BACKUP; aborting"
            cleanup_new_parent
            exit 6
        fi

        if ! mv "$DEST" "$BACKUP"; then
            log "failed to move original app to backup; destination unchanged"
            cleanup_new_parent
            exit 7
        fi
        log "original app moved to backup $BACKUP"

        if mv "$NEW" "$DEST"; then
            log "new app moved atomically into place"
            if [ "$LAUNCH" = "1" ]; then
                if /usr/bin/open -n "$DEST" >> "$LOG" 2>&1; then
                    log "launched new app"
                else
                    log "warning: failed to launch new app"
                fi
            else
                log "launch disabled by configuration"
            fi
            rm -rf "$BACKUP" 2>/dev/null || log "warning: failed to remove backup $BACKUP"
            cleanup_new_parent
            log "replacement succeeded; cleaning temporary directory"
            rm -rf "$WORK" 2>/dev/null || true
            exit 0
        fi

        log "failed to move new app into destination; rolling back"
        if [ -e "$DEST" ]; then
            rm -rf "$DEST" 2>/dev/null || true
        fi
        if mv "$BACKUP" "$DEST"; then
            log "rollback succeeded; original app restored at $DEST"
            cleanup_new_parent
            exit 1
        else
            log "rollback FAILED; backup retained at $BACKUP"
            cleanup_new_parent
            exit 2
        fi
        """
    }

    static func writeReplacementHelper(plan: AppReplacementPlan) throws {
        let script = replacementHelperScript(plan: plan)
        try FileManager.default.createDirectory(
            at: plan.workingDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard let data = script.data(using: .utf8) else {
            throw AppSelfUpdateError.helperLaunchFailed("无法编码 helper 脚本")
        }
        try data.write(to: plan.scriptURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: plan.scriptURL.path
        )
    }

    static func runReplacementHelperSynchronously(plan: AppReplacementPlan) throws -> Int32 {
        if !FileManager.default.fileExists(atPath: plan.scriptURL.path) {
            try writeReplacementHelper(plan: plan)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [plan.scriptURL.path]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AppSelfUpdateError.helperLaunchFailed(error.localizedDescription)
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    @discardableResult
    static func launchReplacementHelper(plan: AppReplacementPlan) throws -> pid_t {
        if !FileManager.default.fileExists(atPath: plan.scriptURL.path) {
            try writeReplacementHelper(plan: plan)
        }
        return try spawnDetachedShell(scriptPath: plan.scriptURL.path, logPath: plan.logURL.path)
    }

    static func spawnDetachedShell(scriptPath: String, logPath: String) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logPath, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, logPath, O_WRONLY | O_APPEND | O_CREAT, 0o600)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let argv: [UnsafeMutablePointer<CChar>?] = [
            strdup("/bin/sh"),
            strdup(scriptPath),
            nil,
        ]
        defer {
            for item in argv {
                if let item { free(item) }
            }
        }
        let envp: [UnsafeMutablePointer<CChar>?] = [
            strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"),
            strdup("HOME=\(NSHomeDirectory())"),
            nil,
        ]
        defer {
            for item in envp {
                if let item { free(item) }
            }
        }
        var pid: pid_t = 0
        let result = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envBuffer in
                posix_spawn(
                    &pid,
                    "/bin/sh",
                    &actions,
                    &attributes,
                    argvBuffer.baseAddress,
                    envBuffer.baseAddress
                )
            }
        }
        guard result == 0 else {
            throw AppSelfUpdateError.helperLaunchFailed(String(cString: strerror(result)))
        }
        return pid
    }

    // MARK: Process runner

    static func runProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipes = [Pipe(), Pipe()]
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw AppSelfUpdateError.commandFailed("无法运行 \(executable)：\(error.localizedDescription)")
        }
        let deadline = DispatchTime.now() + timeout
        var descriptors = pipes.map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16384)
        while descriptors.contains(where: { $0.fd >= 0 }) && DispatchTime.now() < deadline {
            let count = poll(&descriptors, 2, 50)
            if count < 0 && errno == EINTR { continue }
            if count < 0 { break }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let size = read(descriptors[index].fd, &buffer, buffer.count)
                if size > 0 {
                    let remaining = 1_048_576 - output[index].count
                    if remaining > 0 {
                        output[index].append(contentsOf: buffer.prefix(min(size, remaining)))
                    }
                } else if size == 0 || errno != EINTR {
                    descriptors[index].fd = -1
                }
            }
        }
        if !descriptors.allSatisfy({ $0.fd < 0 }) || finished.wait(timeout: deadline) != .success {
            if process.isRunning { process.terminate() }
            throw AppSelfUpdateError.commandFailed("命令执行超时：\(executable)")
        }
        let combined = output
            .filter { !$0.isEmpty }
            .map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, combined)
    }
}
