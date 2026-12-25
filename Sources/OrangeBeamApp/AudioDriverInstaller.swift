import Foundation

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

    static func defaultSourceURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_AUDIO_DRIVER_SOURCE"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        guard let resources = Bundle.main.resourceURL else { return nil }
        return resources.appendingPathComponent("AudioDriver/\(driverName)", isDirectory: true)
    }

    static func defaultInstallScriptURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_AUDIO_INSTALL_SCRIPT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        guard let resources = Bundle.main.resourceURL else { return nil }
        return resources.appendingPathComponent("AudioDriver/install-audio-driver.sh")
    }

    static func defaultUninstallScriptURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["ORANGE_BEAM_AUDIO_UNINSTALL_SCRIPT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        guard let resources = Bundle.main.resourceURL else { return nil }
        return resources.appendingPathComponent("AudioDriver/uninstall-audio-driver.sh")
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
            var command = "/bin/sh \(Self.shellQuote(script.path))"
            if let argument {
                command += " \(Self.shellQuote(argument))"
            }
            let appleScript = "do shell script \(Self.appleScriptLiteral(command)) with administrator privileges"
            return try runner("/usr/bin/osascript", ["-e", appleScript], environment)
        }
        var arguments = [script.path]
        if let argument { arguments.append(argument) }
        return try runner("/bin/sh", arguments, environment)
    }

    static func runProcess(executable: String, arguments: [String], environment: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in environment {
            merged[key] = value
        }
        process.environment = merged
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw AudioDriverInstallError.commandFailed(error.localizedDescription)
        }
        process.waitUntilExit()
        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let combined = [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if process.terminationStatus != 0 {
            throw AudioDriverInstallError.commandFailed(combined.isEmpty ? "退出码 \(process.terminationStatus)" : combined)
        }
        return combined
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\''") + "'"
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
