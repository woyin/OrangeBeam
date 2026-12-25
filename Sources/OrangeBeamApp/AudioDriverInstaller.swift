import Foundation
import CryptoKit
import Security

enum AudioDriverInstallError: Error, CustomStringConvertible {
    case missingBundledDriver(String)
    case missingInstallScript(String)
    case commandFailed(String)

    var description: String {
        switch self {
        case .missingBundledDriver(let path):
            return "未找到橙现音频驱动：\(path)"
        case .missingInstallScript(let path):
            return "未找到驱动安装脚本：\(path)"
        case .commandFailed(let output):
            return output.isEmpty ? "驱动安装命令失败" : output
        }
    }
}

/// Installs or removes the open-source OrangeBeamAudio.driver bundled with the
/// app. Production uses osascript's administrator prompt because HAL plug-ins
/// live under /Library; tests can run the same scripts against a temporary
/// directory without elevation.
struct AudioDriverInstaller {
    static let driverName = "OrangeBeamAudio.driver"
    static let defaultInstalledURL = URL(
        fileURLWithPath: "/Library/Audio/Plug-Ins/HAL",
        isDirectory: true
    ).appendingPathComponent(driverName, isDirectory: true)

    typealias CommandRunner = (_ executable: String, _ arguments: [String], _ environment: [String: String]) throws -> String

    let sourceURL: URL?
    let installedURL: URL
    let installScriptURL: URL?
    let uninstallScriptURL: URL?
    let useAdministrator: Bool
    let environment: [String: String]
    let runner: CommandRunner

    init(
        sourceURL: URL? = AudioDriverInstaller.defaultSourceURL(),
        installedURL: URL = AudioDriverInstaller.defaultInstalledURL,
        installScriptURL: URL? = AudioDriverInstaller.defaultInstallScriptURL(),
        uninstallScriptURL: URL? = AudioDriverInstaller.defaultUninstallScriptURL(),
        useAdministrator: Bool = true,
        environment: [String: String] = [:],
        runner: @escaping CommandRunner = AudioDriverInstaller.runProcess
    ) {
        self.sourceURL = sourceURL
        self.installedURL = installedURL
        self.installScriptURL = installScriptURL
        self.uninstallScriptURL = uninstallScriptURL
        self.useAdministrator = useAdministrator
        self.environment = environment
        self.runner = runner
    }

    private static let resources = Bundle.main.resourceURL?.appendingPathComponent("AudioDriver", isDirectory: true)

    static func defaultSourceURL() -> URL? {
        resources?.appendingPathComponent(driverName, isDirectory: true)
    }

    static func defaultInstallScriptURL() -> URL? {
        resources?.appendingPathComponent("install-audio-driver.sh")
    }

    static func defaultUninstallScriptURL() -> URL? {
        resources?.appendingPathComponent("uninstall-audio-driver.sh")
    }

    var isInstalled: Bool {
        let plist = installedURL.appendingPathComponent("Contents/Info.plist")
        return FileManager.default.fileExists(atPath: installedURL.path)
            && FileManager.default.fileExists(atPath: plist.path)
    }

    var hasBundledDriver: Bool {
        guard let sourceURL else { return false }
        let binary = sourceURL.appendingPathComponent("Contents/MacOS/OrangeBeamAudio")
        return FileManager.default.fileExists(atPath: sourceURL.path)
            && FileManager.default.isExecutableFile(atPath: binary.path)
    }

    @discardableResult
    func install() throws -> String {
        guard let sourceURL, hasBundledDriver else {
            throw AudioDriverInstallError.missingBundledDriver(sourceURL?.path ?? "应用包内未找到")
        }
        guard let script = installScriptURL,
              FileManager.default.fileExists(atPath: script.path) else {
            throw AudioDriverInstallError.missingInstallScript(installScriptURL?.path ?? "应用包内未找到")
        }
        return try execute(script: script, argument: sourceURL.path)
    }

    @discardableResult
    func uninstall() throws -> String {
        guard let script = uninstallScriptURL,
              FileManager.default.fileExists(atPath: script.path) else {
            throw AudioDriverInstallError.missingInstallScript(uninstallScriptURL?.path ?? "应用包内未找到")
        }
        return try execute(script: script, argument: nil)
    }

    private func execute(script: URL, argument: String?) throws -> String {
        if useAdministrator {
            guard installedURL == Self.defaultInstalledURL else {
                throw AudioDriverInstallError.commandFailed("无效的驱动安装位置")
            }
            return try Self.runAdministrator(
                app: Bundle.main.bundleURL, runningHash: Self.codeHash(), script: script,
                source: argument == nil ? nil : sourceURL, runner: runner
            )
        }

        var arguments = [script.path]
        if let argument { arguments.append(argument) }
        return try runner("/bin/sh", arguments, environment)
    }

    // A local or ad hoc signature has no stable team. Bind the on-disk resource
    // seal to the code directory of this running build instead.
    static func codeHash(of fixture: URL? = nil) throws -> Data {
        let failure = AudioDriverInstallError.commandFailed("无法读取应用签名")
        var code: SecStaticCode?
        if let fixture {
            guard SecStaticCodeCreateWithPath(fixture as CFURL, [], &code) == errSecSuccess else { throw failure }
        } else {
            var current: SecCode?
            guard SecCodeCopySelf([], &current) == errSecSuccess, let current,
                  SecCodeCheckValidity(current, [], nil) == errSecSuccess,
                  SecCodeCopyStaticCode(current, [], &code) == errSecSuccess else { throw failure }
        }
        var info: CFDictionary?
        guard let code, SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { throw failure }
        return hash
    }

    static func verifyApplication(_ url: URL, runningHash: Data) throws {
        let hash = runningHash.map { String(format: "%02x", $0) }.joined()
        let requirement = "=identifier \"io.github.woyin.orangebeam\" and cdhash H\"\(hash)\""
        _ = try runProcess(executable: "/usr/bin/codesign", arguments: ["--verify", "--strict", "--deep", "-R", requirement, url.path], environment: [:])
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Pin the exact bytes passed to sh, including across the authorization prompt.
    static func verifiedScript(_ url: URL, installing: Bool) throws -> String {
        let expected = installing
            ? "39d23bd026243c36c9227199b7652b696e052b0439ec70d42de0223a71cdc75a"
            : "1f734a05e6c3bdf4a0c099ed93af6aa72efde5bacc002964047f41fd993a83e4"
        let data = try Data(contentsOf: url)
        guard sha256(data) == expected, let text = String(data: data, encoding: .utf8) else {
            throw AudioDriverInstallError.commandFailed("驱动脚本校验失败")
        }
        return text
    }

    static func verifyDriver(_ url: URL) throws -> String {
        let binary = url.appendingPathComponent("Contents/MacOS/OrangeBeamAudio")
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard binary.resolvingSymlinksInPath().path == binary.path,
              plist.resolvingSymlinksInPath().path == plist.path,
              let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "io.github.woyin.orangebeam.audio",
              info["CFBundleExecutable"] as? String == "OrangeBeamAudio" else {
            throw AudioDriverInstallError.commandFailed("驱动身份不符")
        }
        let digest = sha256(try Data(contentsOf: binary))
        _ = try runProcess(executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", "-R=identifier \"io.github.woyin.orangebeam.audio\"", url.path], environment: [:])
        return digest
    }

    static func runAdministrator(
        app: URL, runningHash: Data, script: URL, source: URL?, runner: CommandRunner
    ) throws -> String {
        let resources = app.appendingPathComponent("Contents/Resources/AudioDriver", isDirectory: true)
        let name = source == nil ? "uninstall-audio-driver.sh" : "install-audio-driver.sh"
        guard script.isFileURL, script.path == resources.appendingPathComponent(name).path,
              script.resolvingSymlinksInPath().path == script.path,
              source == nil || (source?.isFileURL == true && source?.path == resources.appendingPathComponent(driverName).path) else {
            throw AudioDriverInstallError.commandFailed("驱动资源必须来自应用包")
        }
        let contents = try verifiedScript(script, installing: source != nil)
        let digest = try source.map(verifyDriver)
        try verifyApplication(app, runningHash: runningHash)
        var words = ["/usr/bin/env", "-i", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "/bin/sh", "-c", contents, script.path]
        if let source, let digest { words += [source.path, digest] }
        let command = words.map(shellQuote).joined(separator: " ")
        let appleScript = "do shell script \(appleScriptLiteral(command)) with administrator privileges"
        return try runner("/usr/bin/osascript", ["-e", appleScript], [:])
    }

    static func runProcess(executable: String, arguments: [String], environment: [String: String]) throws -> String {
        try runProcess(executable: executable, arguments: arguments, environment: environment, timeout: 120)
    }

    static func runProcess(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = executable == "/usr/bin/osascript" || executable == "/usr/bin/codesign"
            ? ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            : ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
        let pipes = [Pipe(), Pipe()]
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw AudioDriverInstallError.commandFailed(error.localizedDescription)
        }
        let deadline = DispatchTime.now() + timeout
        var descriptors = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16384)
        // A descendant may keep either descriptor open after the direct child exits.
        while descriptors.contains(where: { $0.fd >= 0 }) && DispatchTime.now() < deadline {
            let count = poll(&descriptors, 2, 50)
            if count < 0 && errno == EINTR { continue }
            if count < 0 { break }
            for index in descriptors.indices where descriptors[index].revents != 0 {
                let size = read(descriptors[index].fd, &buffer, buffer.count)
                if size > 0 {
                    output[index].append(contentsOf: buffer.prefix(min(size, 1_048_576 - output[index].count)))
                } else if size == 0 || errno != EINTR {
                    descriptors[index].fd = -1
                }
            }
        }
        guard descriptors.allSatisfy({ $0.fd < 0 }), finished.wait(timeout: deadline) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw AudioDriverInstallError.commandFailed("驱动命令执行超时")
        }
        let combined = output.filter { !$0.isEmpty }.map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if process.terminationStatus != 0 {
            throw AudioDriverInstallError.commandFailed(combined.isEmpty ? "退出码 \(process.terminationStatus)" : combined)
        }
        return combined
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
