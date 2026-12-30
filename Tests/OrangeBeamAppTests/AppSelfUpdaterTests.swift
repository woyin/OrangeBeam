import CryptoKit
import Darwin
import Foundation
#if canImport(OrangeBeamAppKit)
@testable import OrangeBeamAppKit
#endif
#if canImport(OrangeBeamCore)
import OrangeBeamCore
#endif

private struct ToolResult {
    let status: Int32
    let output: String
}

private func runTool(_ executable: String, _ arguments: [String]) throws -> ToolResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return ToolResult(status: process.terminationStatus, output: output)
}

private func makeSelfUpdateTestRoot() throws -> URL {
    let root = URL(
        fileURLWithPath: "/tmp/ob-updater-tests-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    return root
}

private func writeText(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func makeTestApp(
    at appURL: URL,
    bundleID: String = "io.github.woyin.orangebeam",
    version: String = "1.0.7",
    marker: String = "app",
    includeIcon: Bool = true,
    sign: Bool = true
) throws {
    let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
    let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
    let resources = contents.appendingPathComponent("Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>\(bundleID)</string>
    <key>CFBundleShortVersionString</key><string>\(version)</string>
    <key>CFBundleExecutable</key><string>orange-beam</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleName</key><string>Orange Beam</string>
    </dict></plist>
    """
    try plist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)
    let executable = macos.appendingPathComponent("orange-beam")
    try "#!/bin/sh\necho \(marker)\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    try marker.write(
        to: resources.appendingPathComponent("marker.txt"),
        atomically: true,
        encoding: .utf8
    )
    if includeIcon {
        try "icns-\(marker)".write(
            to: resources.appendingPathComponent("AppIcon.icns"),
            atomically: true,
            encoding: .utf8
        )
    }
    if sign {
        let result = try runTool(
            "/usr/bin/codesign",
            ["--force", "--sign", "-", "--identifier", "io.github.woyin.orangebeam", appURL.path]
        )
        guard result.status == 0 else {
            throw NSError(
                domain: "ob-updater-test",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "codesign failed: \(result.output)"]
            )
        }
    }
}

private func makeUpdateZip(appURL: URL, archiveURL: URL) throws {
    let result = try runTool(
        "/usr/bin/ditto",
        ["-c", "-k", "--keepParent", appURL.path, archiveURL.path]
    )
    guard result.status == 0 else {
        throw NSError(
            domain: "ob-updater-test",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "ditto zip failed: \(result.output)"]
        )
    }
}

private func sha256File(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let data = try handle.read(upToCount: 65536) ?? Data()
        if data.isEmpty { break }
        hasher.update(data: data)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func marker(at appURL: URL) -> String? {
    let url = appURL.appendingPathComponent("Contents/Resources/marker.txt")
    return try? String(contentsOf: url, encoding: .utf8)
}

private func plistValue(at appURL: URL, key: String) -> String? {
    let url = appURL.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: url),
          let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dictionary = plist as? [String: Any] else { return nil }
    return dictionary[key] as? String
}

private func expectSelfUpdateError(
    _ label: String,
    _ body: () throws -> Void,
    matches: (AppSelfUpdateError) -> Bool = { _ in true },
    file: String = #file,
    line: Int = #line
) {
    do {
        try body()
        check(false, "expected \(label), got success", file: file, line: line)
    } catch let error as AppSelfUpdateError {
        check(matches(error), "expected \(label), got \(error)", file: file, line: line)
    } catch {
        check(false, "expected \(label), got non-updater error \(error)", file: file, line: line)
    }
}

private func testSynchronousConfiguration(
    root: URL,
    destination: URL,
    currentVersion: String = "1.0.6"
) -> AppSelfUpdaterConfiguration {
    AppSelfUpdaterConfiguration(
        currentVersion: Version.parse(currentVersion)!,
        destinationAppURL: destination,
        workingRoot: root.appendingPathComponent("work", isDirectory: true),
        lockURL: root.appendingPathComponent("support/update.lock"),
        oldProcessIdentifier: nil,
        waitTimeout: 2,
        launchNewApp: false,
        helperLaunchMode: .synchronous
    )
}

private func withPreparedUpdateCase(
    currentVersion: String = "1.0.6",
    bundleID: String = "io.github.woyin.orangebeam",
    newVersion: String = "1.0.7",
    includeIcon: Bool = true,
    mutateZip: ((URL) throws -> Void)? = nil,
    body: (_ root: URL, _ destination: URL, _ zipURL: URL, _ expectedHash: String, _ configuration: AppSelfUpdaterConfiguration) throws -> Void
) throws {
    let fm = FileManager.default
    let root = try makeSelfUpdateTestRoot()
    defer { try? fm.removeItem(at: root) }
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    try fm.createDirectory(at: applications, withIntermediateDirectories: true)
    let destination = applications.appendingPathComponent("Orange Beam.app", isDirectory: true)
    try makeTestApp(at: destination, version: currentVersion, marker: "old")
    let newApp = root.appendingPathComponent("fixtures/New.app", isDirectory: true)
    try makeTestApp(
        at: newApp,
        bundleID: bundleID,
        version: newVersion,
        marker: "new",
        includeIcon: includeIcon
    )
    let zipURL = root.appendingPathComponent("fixtures/update.zip")
    try makeUpdateZip(appURL: newApp, archiveURL: zipURL)
    let expectedHash = try sha256File(zipURL)
    if let mutateZip { try mutateZip(zipURL) }
    let configuration = testSynchronousConfiguration(root: root, destination: destination)

    do {
        try body(root, destination, zipURL, expectedHash, configuration)
    } catch {
        check(false, "unexpected thrown error: \(error)")
    }
}

// MARK: - Local HTTP server for downloader tests

private final class TestHTTPServer {
    typealias Handler = (String, Int32) -> Void

    let port: UInt16
    private let listenFD: Int32
    private let handler: Handler
    private let lock = NSLock()
    private var stopped = false
    private let finished = DispatchSemaphore(value: 0)

    init(handler: @escaping Handler) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "ob-updater-test", code: 10, userInfo: nil)
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw NSError(domain: "ob-updater-test", code: 11, userInfo: nil)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &length)
            }
        }
        self.port = UInt16(bigEndian: actual.sin_port)
        self.listenFD = fd
        self.handler = handler
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.start()
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    private func acceptLoop() {
        defer { finished.signal() }
        while true {
            var clientAddress = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddress) { pointer -> Int32 in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    accept(listenFD, sockaddrPointer, &length)
                }
            }
            if clientFD < 0 {
                lock.lock()
                let stop = stopped
                lock.unlock()
                if stop { break }
                if errno == EINTR { continue }
                break
            }
            var one: Int32 = 1
            setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var request = ""
            var buffer = [UInt8](repeating: 0, count: 1024)
            while !request.contains("\r\n\r\n") {
                let count = recv(clientFD, &buffer, buffer.count, 0)
                if count <= 0 { break }
                request += String(decoding: buffer[0..<count], as: UTF8.self)
                if request.utf8.count > 16384 { break }
            }
            let line = request.split(separator: "\r\n").first.map(String.init) ?? ""
            handler(line, clientFD)
            close(clientFD)
        }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        finished.wait()
    }

    deinit { stop() }
}

private func testSend(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw -> Void in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let sent = send(fd, base + offset, raw.count - offset, 0)
            if sent <= 0 { break }
            offset += sent
        }
    }
}

private func testHTTPResponse(
    status: String,
    headers: [String: String] = [:],
    body: Data = Data()
) -> Data {
    var text = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
    for (key, value) in headers {
        text += "\(key): \(value)\r\n"
    }
    text += "\r\n"
    return Data(text.utf8) + body
}

func runAppSelfUpdaterTests() {
    runTest("self updater legal update replaces app atomically and cleans temp") {
        try withPreparedUpdateCase { root, destination, zipURL, expectedHash, configuration in
            let updater = AppSelfUpdater(configuration: configuration)
            let result = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            checkEqual(result.version, "1.0.7")
            checkEqual(result.helperExitStatus, 0)
            check(result.replacementCompleted, "replacement must complete in synchronous mode")
            checkEqual(plistValue(at: destination, key: "CFBundleIdentifier"), "io.github.woyin.orangebeam")
            checkEqual(plistValue(at: destination, key: "CFBundleShortVersionString"), "1.0.7")
            checkEqual(marker(at: destination), "new")
            check(!FileManager.default.fileExists(atPath: result.backupURL.path), "backup must be removed on success")
            check(!FileManager.default.fileExists(atPath: result.workingDirectory.path), "working directory must be cleaned on success")
            let siblings = try FileManager.default.contentsOfDirectory(
                atPath: destination.deletingLastPathComponent().path
            )
            checkEqual(siblings, ["Orange Beam.app"])
            let lockPath = configuration.lockURL!
            check(FileManager.default.fileExists(atPath: lockPath.path), "update lock file should exist")
            let reacquired = try InstanceLock.acquire(lockPath)
            check(reacquired != nil, "update lock must be released after install")
            reacquired?.release()
            _ = root
        }
    }

    runTest("self updater detached helper installs asynchronously and cleans up") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        let destination = applications.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: destination, version: "1.0.6", marker: "old")
        let newApp = root.appendingPathComponent("fixtures/New.app", isDirectory: true)
        try makeTestApp(at: newApp, version: "1.0.7", marker: "new")
        let zipURL = root.appendingPathComponent("fixtures/update.zip")
        try makeUpdateZip(appURL: newApp, archiveURL: zipURL)
        let expectedHash = try sha256File(zipURL)
        var configuration = testSynchronousConfiguration(root: root, destination: destination)
        configuration.helperLaunchMode = .detached
        configuration.waitTimeout = 2
        let updater = AppSelfUpdater(configuration: configuration)
        let result = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
        check(result.helperPID != nil, "detached helper must return a pid")
        check(!result.replacementCompleted, "detached helper returns before replacement finishes")
        var replaced = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if marker(at: destination) == "new" {
                replaced = true
                break
            }
            usleep(50_000)
        }
        check(replaced, "detached helper should replace destination")
        checkEqual(plistValue(at: destination, key: "CFBundleShortVersionString"), "1.0.7")
        var cleaned = false
        let cleanupDeadline = Date().addingTimeInterval(2)
        while Date() < cleanupDeadline {
            if !fm.fileExists(atPath: result.workingDirectory.path) {
                cleaned = true
                break
            }
            usleep(50_000)
        }
        check(cleaned, "detached helper should clean temporary directory on success")
        check(!fm.fileExists(atPath: result.backupURL.path), "detached helper should remove backup on success")
    }

    runTest("self updater rejects SHA-256 tampering") {
        try withPreparedUpdateCase(mutateZip: { zipURL in
            let handle = try FileHandle(forWritingTo: zipURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0x00]))
            try handle.close()
        }) { _, destination, zipURL, expectedHash, configuration in
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("hashMismatch") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .hashMismatch = error { return true }
                return false
            }
            checkEqual(marker(at: destination), "old")
            checkEqual(plistValue(at: destination, key: "CFBundleShortVersionString"), "1.0.6")
        }
    }

    runTest("self updater rejects forged bundle identifier") {
        try withPreparedUpdateCase(bundleID: "com.example.forged") { _, destination, zipURL, expectedHash, configuration in
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("invalidBundleIdentifier") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .invalidBundleIdentifier(let value) = error {
                    return value == "com.example.forged"
                }
                return false
            }
            checkEqual(marker(at: destination), "old")
        }
    }

    runTest("self updater rejects downgrade versions") {
        try withPreparedUpdateCase(newVersion: "1.0.5") { _, destination, zipURL, expectedHash, configuration in
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("versionNotNewer") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .versionNotNewer(let current, let candidate) = error {
                    return current == "1.0.6" && candidate == "1.0.5"
                }
                return false
            }
            checkEqual(marker(at: destination), "old")
            checkEqual(plistValue(at: destination, key: "CFBundleShortVersionString"), "1.0.6")
        }
    }

    runTest("self updater rejects missing icon resource") {
        try withPreparedUpdateCase(includeIcon: false) { _, destination, zipURL, expectedHash, configuration in
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("missingIconResource") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .missingIconResource = error { return true }
                return false
            }
            checkEqual(marker(at: destination), "old")
        }
    }

    runTest("self updater rejects symlinks inside extracted app") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        let destination = applications.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: destination, version: "1.0.6", marker: "old")
        let newApp = root.appendingPathComponent("fixtures/Evil.app", isDirectory: true)
        try makeTestApp(at: newApp, version: "1.0.7", marker: "new", sign: false)
        let link = newApp.appendingPathComponent("Contents/Resources/escape")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/etc/hosts")
        let zipURL = root.appendingPathComponent("fixtures/evil.zip")
        try makeUpdateZip(appURL: newApp, archiveURL: zipURL)
        let expectedHash = try sha256File(zipURL)
        let configuration = testSynchronousConfiguration(root: root, destination: destination)
        let updater = AppSelfUpdater(configuration: configuration)
        expectSelfUpdateError("symlinkDetected") {
            _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
        } matches: { error in
            if case .symlinkDetected = error { return true }
            return false
        }
        checkEqual(marker(at: destination), "old")
    }

    runTest("self updater rejects read-only destination directory") {
        try withPreparedUpdateCase { root, destination, zipURL, expectedHash, configuration in
            let applications = destination.deletingLastPathComponent()
            chmod(applications.path, 0o555)
            defer { chmod(applications.path, 0o755) }
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("destinationNotWritable") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .destinationNotWritable = error { return true }
                return false
            }
            checkEqual(marker(at: destination), "old")
            let siblings = try FileManager.default.contentsOfDirectory(atPath: applications.path)
            checkEqual(siblings, ["Orange Beam.app"])
            _ = root
        }
    }

    runTest("self updater rejects concurrent update through single-instance lock") {
        try withPreparedUpdateCase { root, destination, zipURL, expectedHash, configuration in
            let lockPath = configuration.lockURL!
            let held = try InstanceLock.acquire(lockPath)
            check(held != nil, "test must acquire update lock")
            defer { held?.release() }
            let updater = AppSelfUpdater(configuration: configuration)
            expectSelfUpdateError("updateAlreadyInProgress") {
                _ = try updater.install(zipURL: zipURL, expectedSHA256: expectedHash)
            } matches: { error in
                if case .updateAlreadyInProgress = error { return true }
                return false
            }
            checkEqual(marker(at: destination), "old")
            _ = root
        }
    }

    runTest("replacement helper rolls back when new app move fails") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        let destination = applications.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: destination, version: "1.0.6", marker: "old")
        let readyDirectory = applications.appendingPathComponent(".ready-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: readyDirectory, withIntermediateDirectories: true)
        let newApp = readyDirectory.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: newApp, version: "1.0.7", marker: "new")
        chmod(readyDirectory.path, 0o555)
        defer { chmod(readyDirectory.path, 0o755) }
        let workDirectory = root.appendingPathComponent("work/install", isDirectory: true)
        try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let logURL = workDirectory.appendingPathComponent("install.log")
        let scriptURL = workDirectory.appendingPathComponent("replacement-helper.sh")
        let backupURL = applications.appendingPathComponent(".backup-\(UUID().uuidString)")
        let plan = AppReplacementPlan(
            destinationAppURL: destination,
            newAppURL: newApp,
            backupURL: backupURL,
            workingDirectory: workDirectory,
            logURL: logURL,
            scriptURL: scriptURL,
            oldProcessIdentifier: nil,
            waitTimeout: 1,
            launchNewApp: false
        )
        try AppSelfUpdater.writeReplacementHelper(plan: plan)
        let status = try AppSelfUpdater.runReplacementHelperSynchronously(plan: plan)
        checkEqual(status, 1)
        checkEqual(marker(at: destination), "old")
        checkEqual(plistValue(at: destination, key: "CFBundleShortVersionString"), "1.0.6")
        check(!fm.fileExists(atPath: backupURL.path), "backup must be moved back to destination")
        check(fm.fileExists(atPath: logURL.path), "rollback log must be retained")
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        check(log.contains("failed to move new app"), "log should record replacement failure: \(log)")
        check(log.contains("rollback succeeded"), "log should record rollback: \(log)")
    }

    runTest("replacement helper wait is bounded and never force kills old process") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: applications, withIntermediateDirectories: true)
        let destination = applications.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: destination, version: "1.0.6", marker: "old")
        let readyDirectory = applications.appendingPathComponent(".ready-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: readyDirectory, withIntermediateDirectories: true)
        let newApp = readyDirectory.appendingPathComponent("Orange Beam.app", isDirectory: true)
        try makeTestApp(at: newApp, version: "1.0.7", marker: "new")
        let workDirectory = root.appendingPathComponent("work/install", isDirectory: true)
        try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let logURL = workDirectory.appendingPathComponent("install.log")
        let scriptURL = workDirectory.appendingPathComponent("replacement-helper.sh")
        let backupURL = applications.appendingPathComponent(".backup-\(UUID().uuidString)")
        let plan = AppReplacementPlan(
            destinationAppURL: destination,
            newAppURL: newApp,
            backupURL: backupURL,
            workingDirectory: workDirectory,
            logURL: logURL,
            scriptURL: scriptURL,
            oldProcessIdentifier: getpid(),
            waitTimeout: 0.3,
            launchNewApp: false
        )
        try AppSelfUpdater.writeReplacementHelper(plan: plan)
        let status = try AppSelfUpdater.runReplacementHelperSynchronously(plan: plan)
        checkEqual(status, 3)
        checkEqual(marker(at: destination), "old")
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        check(log.contains("without force kill"), "timeout log must mention no force kill: \(log)")
    }

    runTest("downloader enforces core host whitelist and redirect rules") {
        checkEqual(AppSelfUpdater.maxDownloadBytes, 50 * 1024 * 1024)
        check(AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com/woyin/OrangeBeam/releases/download/v1/OrangeBeam.zip")!))
        // The downloader reuses core isTrustedDownloadURL, so api.github.com is rejected.
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://api.github.com/repos/woyin/OrangeBeam/releases")!))
        check(AppUpdateDownloader.isAllowed(url: URL(string: "https://objects.githubusercontent.com/asset")!))
        check(AppUpdateDownloader.isAllowed(url: URL(string: "https://release-assets.githubusercontent.com/asset")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com.evil.example/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://evil.example/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "http://github.com/woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(fileURLWithPath: "/tmp/OrangeBeam.zip")))
        // Strict port, trailing-dot host and percent-encoded host checks mirror core.
        check(AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com:443/woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com:8443/woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com./woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://github.com.:443/woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://github%2Ecom/woyin/OrangeBeam.zip")!))
        check(!AppUpdateDownloader.isAllowed(url: URL(string: "https://user@github.com/woyin/OrangeBeam.zip")!))
        // Every accepted production URL must also pass the core predicate verbatim.
        for value in [
            "https://github.com/woyin/OrangeBeam.zip",
            "https://github.com:443/woyin/OrangeBeam.zip",
            "https://objects.githubusercontent.com/asset",
            "https://release-assets.githubusercontent.com/asset",
        ] {
            checkEqual(AppUpdateDownloader.isAllowed(url: URL(string: value)!), isTrustedDownloadURL(value))
        }
        check(AppUpdateDownloader.isAllowed(
            url: URL(string: "http://127.0.0.1:8080/archive.zip")!,
            allowedHosts: ["127.0.0.1"],
            requireHTTPS: false
        ))
        // Final response URL is re-validated against the same trust policy.
        let responseSession = URLSession(configuration: .ephemeral)
        defer { responseSession.invalidateAndCancel() }
        let responseDownloader = AppUpdateDownloader(maxBytes: 1024)
        let task = responseSession.dataTask(with: URL(string: "https://github.com/woyin/OrangeBeam.zip")!)
        let rejectedResponse = URLResponse(
            url: URL(string: "https://evil.example/OrangeBeam.zip")!,
            mimeType: nil,
            expectedContentLength: 0,
            textEncodingName: nil
        )
        let responseLock = NSLock()
        var responseDisposition: URLSession.ResponseDisposition?
        let responseSemaphore = DispatchSemaphore(value: 0)
        responseDownloader.urlSession(responseSession, dataTask: task, didReceive: rejectedResponse) { disposition in
            responseLock.lock()
            responseDisposition = disposition
            responseLock.unlock()
            responseSemaphore.signal()
        }
        check(responseSemaphore.wait(timeout: .now() + 2) == .success, "response validation must finish")
        responseLock.lock()
        let disposition = responseDisposition
        responseLock.unlock()
        check(disposition == .cancel, "untrusted final response URL must cancel the download")
    }

    runTest("downloader streams to isolated temp directory with progress") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("download-temp", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let body = Data((0..<65536).map { UInt8($0 % 251) })
        let server = try TestHTTPServer { _, fd in
            let header = Data(
                "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
            )
            testSend(fd, header)
            let half = body.count / 2
            testSend(fd, body.subdata(in: 0..<half))
            usleep(30_000)
            testSend(fd, body.subdata(in: half..<body.count))
        }
        defer { server.stop() }
        let progressLock = NSLock()
        var progressValues: [AppDownloadProgress] = []
        let downloader = AppUpdateDownloader(
            allowedHosts: ["127.0.0.1"],
            maxBytes: 1024 * 1024,
            temporaryDirectory: tempRoot,
            requireHTTPS: false,
            timeout: 10,
            progress: { value in
                progressLock.lock()
                progressValues.append(value)
                progressLock.unlock()
            }
        )
        let downloaded = try downloader.downloadSynchronously(
            from: URL(string: "\(server.baseURL)/archive.zip")!
        )
        defer { try? fm.removeItem(at: downloaded.workingDirectory) }
        checkEqual(downloaded.byteCount, Int64(body.count))
        check(downloaded.workingDirectory.path.hasPrefix(tempRoot.path + "/"),
              "download must live in isolated temp directory")
        check(fm.fileExists(atPath: downloaded.fileURL.path), "downloaded archive must exist")
        checkEqual(try sha256File(downloaded.fileURL), SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
        progressLock.lock()
        let observed = progressValues
        progressLock.unlock()
        check(!observed.isEmpty, "progress callback must fire")
        checkEqual(observed.last?.bytesReceived, Int64(body.count))
    }

    runTest("downloader rejects archives over configured size limit") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("download-temp", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let body = Data(repeating: 0x41, count: 2048)
        let server = try TestHTTPServer { _, fd in
            testSend(fd, testHTTPResponse(status: "200 OK", body: body))
        }
        defer { server.stop() }
        let downloader = AppUpdateDownloader(
            allowedHosts: ["127.0.0.1"],
            maxBytes: 1024,
            temporaryDirectory: tempRoot,
            requireHTTPS: false,
            timeout: 10
        )
        expectSelfUpdateError("downloadTooLarge") {
            _ = try downloader.downloadSynchronously(
                from: URL(string: "\(server.baseURL)/too-big.zip")!
            )
        } matches: { error in
            if case .downloadTooLarge(let limit, let received) = error {
                return limit == 1024 && received >= 2048
            }
            return false
        }
        let leftovers = (try? fm.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        check(leftovers.isEmpty, "failed download must clean its temporary directory")
    }

    runTest("downloader rejects redirect to disallowed host") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("download-temp", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let server = try TestHTTPServer { _, fd in
            testSend(
                fd,
                testHTTPResponse(
                    status: "302 Found",
                    headers: ["Location": "https://evil.example/payload.zip"]
                )
            )
        }
        defer { server.stop() }
        let downloader = AppUpdateDownloader(
            allowedHosts: ["127.0.0.1"],
            maxBytes: 1024 * 1024,
            temporaryDirectory: tempRoot,
            requireHTTPS: false,
            timeout: 10
        )
        expectSelfUpdateError("disallowedHost") {
            _ = try downloader.downloadSynchronously(
                from: URL(string: "\(server.baseURL)/redirect.zip")!
            )
        } matches: { error in
            if case .disallowedHost = error { return true }
            return false
        }
        let leftovers = (try? fm.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        check(leftovers.isEmpty, "rejected redirect must clean its temporary directory")
    }

    runTest("downloader supports cancellation and cleans partial download") {
        let fm = FileManager.default
        let root = try makeSelfUpdateTestRoot()
        defer { try? fm.removeItem(at: root) }
        let tempRoot = root.appendingPathComponent("download-temp", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let server = try TestHTTPServer { _, fd in
            let header = Data(
                "HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n".utf8
            )
            testSend(fd, header)
            testSend(fd, Data(repeating: 0x42, count: 1024))
            usleep(300_000)
            testSend(fd, Data(repeating: 0x42, count: 1024))
        }
        defer { server.stop() }
        let resultLock = NSLock()
        var outcome: Result<DownloadedUpdate, Error>?
        let semaphore = DispatchSemaphore(value: 0)
        let cancelLock = NSLock()
        var alreadyCancelled = false
        let downloader = AppUpdateDownloader(
            allowedHosts: ["127.0.0.1"],
            maxBytes: 1024 * 1024,
            temporaryDirectory: tempRoot,
            requireHTTPS: false,
            timeout: 10
        )
        downloader.progressHandler = { value in
            guard value.bytesReceived > 0 else { return }
            cancelLock.lock()
            let shouldCancel = !alreadyCancelled
            alreadyCancelled = true
            cancelLock.unlock()
            if shouldCancel { downloader.cancel() }
        }
        downloader.download(from: URL(string: "\(server.baseURL)/slow.zip")!) { result in
            resultLock.lock()
            outcome = result
            resultLock.unlock()
            semaphore.signal()
        }
        check(semaphore.wait(timeout: .now() + 5) == .success, "cancel should finish promptly")
        resultLock.lock()
        let final = outcome
        resultLock.unlock()
        guard let final else {
            check(false, "cancellation should produce a result")
            return
        }
        switch final {
        case .success:
            check(false, "cancelled download must not succeed")
        case .failure(let error):
            if case AppSelfUpdateError.downloadCancelled = error {
                check(true)
            } else {
                check(false, "expected downloadCancelled, got \(error)")
            }
        }
        let leftovers = (try? fm.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        check(leftovers.isEmpty, "cancelled download must clean its temporary directory")
    }
}
