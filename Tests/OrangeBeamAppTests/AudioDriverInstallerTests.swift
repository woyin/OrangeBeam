import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runAudioDriverInstallerTests() {
    runTest("driver defaults ignore environment and shell paths round-trip") {
        let keys = ["ORANGE_BEAM_AUDIO_DRIVER_SOURCE", "ORANGE_BEAM_AUDIO_INSTALL_SCRIPT", "ORANGE_BEAM_AUDIO_UNINSTALL_SCRIPT"]
        let old = keys.map { getenv($0).map { String(cString: $0) } }
        defer {
            for (key, value) in zip(keys, old) {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        for key in keys { setenv(key, "/tmp/untrusted", 1) }
        let defaults = AudioDriverInstaller()
        for url in [defaults.sourceURL, defaults.installScriptURL, defaults.uninstallScriptURL] {
            check(url?.path != "/tmp/untrusted", "environment replaced production resource")
        }
        let path = "O'Brien's 橙现 $HOME \"dir\""
        let result = try AudioDriverInstaller.runProcess(executable: "/bin/sh", arguments: ["-c", "printf %s " + AudioDriverInstaller.shellQuote(path)], environment: [:])
        checkEqual(result, path)
    }

    runTest("driver process drains both streams before exit") {
        // The child alarm bounds this regression even with a blocked parent.
        let output = try AudioDriverInstaller.runProcess(executable: "/usr/bin/perl", arguments: ["-e", "alarm 3; print STDERR 'e' x 262144; print STDOUT 'o' x 262144"], environment: [:])
        checkEqual(output.utf8.count, 524289)
    }
    runTest("driver process terminates on timeout") {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try AudioDriverInstaller.runProcess(executable: "/bin/sleep", arguments: ["10"], environment: [:], timeout: 0.2)
            check(false, "sleep did not time out")
        } catch {
            check(String(describing: error).contains("超时"), "wrong timeout error: \(error)")
        }
        check(ProcessInfo.processInfo.systemUptime - start < 3, "timeout did not bound wait")
    }

    runTest("audio driver bundle install and uninstall scripts") {
        guard geteuid() != 0 else { throw MessageError("refusing to test driver scripts as root") }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-audio-driver-qa-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        } catch {
            check(false, "cannot create temp dir: \(error)")
            return
        }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildScript = repo.appendingPathComponent("scripts/build-audio-driver.sh")
        let buildOutput = temp.appendingPathComponent("driver-build", isDirectory: true)
        let buildResult = try? AudioDriverInstaller.runProcess(
            executable: "/bin/sh",
            arguments: [buildScript.path, buildOutput.path],
            environment: ["CODESIGN_IDENTITY": "-"]
        )
        check(buildResult != nil, "audio driver build failed: \(String(describing: buildResult))")
        let source = buildOutput.appendingPathComponent("OrangeBeamAudio.driver", isDirectory: true)
        let hal = temp.appendingPathComponent("hal", isDirectory: true)
        let installed = hal.appendingPathComponent("OrangeBeamAudio.driver", isDirectory: true)
        let installer = AudioDriverInstaller(
            sourceURL: source,
            installedURL: installed,
            installScriptURL: repo.appendingPathComponent("scripts/install-audio-driver.sh"),
            uninstallScriptURL: repo.appendingPathComponent("scripts/uninstall-audio-driver.sh"),
            useAdministrator: false,
            environment: [
                "ORANGE_BEAM_HAL_DIR": hal.path,
                "ORANGE_BEAM_SKIP_AUDIO_RESTART": "1",
            ]
        )
        check(installer.hasBundledDriver, "built driver should be complete")
        for install in [true, false] {
            let url = install ? installer.installScriptURL! : installer.uninstallScriptURL!
            _ = try AudioDriverInstaller.verifiedScript(url, installing: install)
            check((try? AudioDriverInstaller.verifiedScript(url, installing: !install)) == nil, "scripts interchangeable")
        }
        let digest = try AudioDriverInstaller.verifyDriver(source.resolvingSymlinksInPath())
        checkEqual(digest.count, 64)
        let app = temp.resolvingSymlinksInPath().appendingPathComponent("O'Brien.app")
        let executable = app.appendingPathComponent("Contents/MacOS/orange-beam")
        let resources = app.appendingPathComponent("Contents/Resources/AudioDriver")
        let fm = FileManager.default
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: Bundle.main.executableURL!, to: executable)
        try fm.copyItem(at: repo.appendingPathComponent("assets/Info.plist"), to: app.appendingPathComponent("Contents/Info.plist"))
        try fm.createDirectory(at: resources.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: buildOutput, to: resources)
        func sign(_ bundle: URL) throws {
            _ = try AudioDriverInstaller.runProcess(executable: "/usr/bin/codesign", arguments: ["--force", "--sign", "-", bundle.path], environment: [:])
        }
        let installScriptURL = resources.appendingPathComponent("install-audio-driver.sh")
        let uninstallScriptURL = resources.appendingPathComponent("uninstall-audio-driver.sh")
        try fm.copyItem(at: installer.installScriptURL!, to: installScriptURL)
        try fm.copyItem(at: installer.uninstallScriptURL!, to: uninstallScriptURL)
        try sign(app)
        let hash = try AudioDriverInstaller.codeHash(of: app)
        try AudioDriverInstaller.verifyApplication(app, runningHash: hash)
        let replacement = resources.appendingPathComponent(AudioDriverInstaller.driverName)
        var calls: [(String, [String])] = []
        let capture: AudioDriverInstaller.CommandRunner = { executable, arguments, environment in
            check(environment.isEmpty, "administrator received environment overrides")
            calls.append((executable, arguments))
            return "ok"
        }
        func request(_ script: URL, source: URL?) throws {
            _ = try AudioDriverInstaller.runAdministrator(app: app, runningHash: hash, script: script, source: source, runner: capture)
        }
        check((try? request(installer.installScriptURL!, source: replacement)) == nil, "external script accepted")
        check((try? request(installScriptURL, source: source)) == nil, "external driver accepted")
        try request(installScriptURL, source: replacement)
        try request(uninstallScriptURL, source: nil)
        checkEqual(calls.count, 2)
        if calls.count == 2 {
            checkEqual(calls[0].0, "/usr/bin/osascript")
            checkEqual(calls[0].1.first, "-e")
            let installScript = calls[0].1.last ?? ""
            check(installScript.contains("with administrator privileges"), "install prompt missing")
            check(installScript.contains("install-audio-driver.sh"), "install script path missing")
            check(installScript.contains(AudioDriverInstaller.appleScriptLiteral(AudioDriverInstaller.shellQuote(replacement.path)).dropFirst().dropLast()), "source path missing")
            let uninstallScript = calls[1].1.last ?? ""
            check(uninstallScript.contains("with administrator privileges"), "uninstall prompt missing")
            check(uninstallScript.contains("uninstall-audio-driver.sh"), "uninstall script path missing")
            check(!uninstallScript.contains(AudioDriverInstaller.appleScriptLiteral(AudioDriverInstaller.shellQuote(replacement.path)).dropFirst().dropLast()), "uninstall should not pass source")
        }
        try Data("changed".utf8).write(to: replacement.appendingPathComponent("Contents/Resources/NOTICE"))
        try sign(replacement)
        _ = try AudioDriverInstaller.verifyDriver(replacement.resolvingSymlinksInPath())
        check((try? AudioDriverInstaller.verifyApplication(app, runningHash: hash)) == nil, "replacement driver accepted")
        try sign(app)
        check((try? AudioDriverInstaller.verifyApplication(app, runningHash: hash)) == nil, "replacement app accepted")
        let linked = temp.appendingPathComponent("linked.driver")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: source)
        check((try? AudioDriverInstaller.verifyDriver(linked)) == nil, "driver symlink accepted")
        func isolatedCopy(_ hash: String) throws -> String {
            try AudioDriverInstaller.runProcess(executable: "/bin/sh", arguments: [installScriptURL.path, source.path, hash], environment: installer.environment)
        }
        check((try? isolatedCopy("wrong")) == nil, "driver digest mismatch ignored")
        check(!installer.isInstalled, "driver should not be installed before install")
        _ = try isolatedCopy(digest)
        check(installer.isInstalled, "validated copy failed")
        let notice = installed.appendingPathComponent("Contents/Resources/NOTICE")
        let original = try Data(contentsOf: notice)
        try Data("tampered".utf8).write(to: notice)
        check((try? installer.uninstall()) == nil, "uninstaller accepted an invalid signature")
        check(installer.isInstalled, "uninstaller removed unverified content")
        try original.write(to: notice)
        _ = try installer.uninstall()
        do {
            let output = try installer.install()
            check(output.contains("已安装 OrangeBeam 2ch"), "install output: \(output)")
        } catch {
            check(false, "install failed: \(error)")
        }
        check(installer.isInstalled, "driver should be installed")
        check(FileManager.default.isExecutableFile(atPath: installed.appendingPathComponent("Contents/MacOS/OrangeBeamAudio").path),
              "installed driver binary should be executable")
        do {
            let output = try installer.install()
            check(output.contains("已安装 OrangeBeam 2ch"), "reinstall output: \(output)")
        } catch {
            check(false, "reinstall failed: \(error)")
        }
        do {
            let output = try installer.uninstall()
            check(output.contains("已卸载 OrangeBeam 2ch"), "uninstall output: \(output)")
        } catch {
            check(false, "uninstall failed: \(error)")
        }
        check(!installer.isInstalled, "driver should be removed")
        do {
            let output = try installer.uninstall()
            check(output.contains("未安装橙现音频驱动"), "second uninstall output: \(output)")
        } catch {
            check(false, "idempotent uninstall failed: \(error)")
        }
    }

    runTest("audio driver installer rejects external administrator resources") {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-O'Brien-admin-qa-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let source = temp.appendingPathComponent("Fake.driver", isDirectory: true)
        let binary = source.appendingPathComponent("Contents/MacOS/OrangeBeamAudio")
        do {
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            try Data("plist".utf8).write(to: source.appendingPathComponent("Contents/Info.plist"))
            let scriptDir = temp.appendingPathComponent("scripts", isDirectory: true)
            try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: scriptDir.appendingPathComponent("install.sh"))
            try Data("#!/bin/sh\n".utf8).write(to: scriptDir.appendingPathComponent("uninstall.sh"))
        } catch {
            check(false, "cannot create fake driver: \(error)")
            return
        }
        var attempted = false
        let external = AudioDriverInstaller(sourceURL: source, installScriptURL: temp.appendingPathComponent("scripts/install.sh"), uninstallScriptURL: temp.appendingPathComponent("scripts/uninstall.sh"), runner: { _, _, _ in attempted = true; return "" })
        check((try? external.install()) == nil, "external installer accepted")
        check((try? external.uninstall()) == nil, "external uninstaller accepted")
        check(!attempted, "untrusted input reached administrator runner")
    }
}
