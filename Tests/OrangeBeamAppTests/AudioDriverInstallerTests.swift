import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

func runAudioDriverInstallerTests() {
    runTest("audio driver bundle install and uninstall scripts") {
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
            environment: [:]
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
        check(!installer.isInstalled, "driver should not be installed before install")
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

    runTest("audio driver installer uses administrator osascript") {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("orangebeam-audio-admin-qa-\(UUID().uuidString)", isDirectory: true)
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
        var calls: [(String, [String])] = []
        let installer = AudioDriverInstaller(
            sourceURL: source,
            installedURL: temp.appendingPathComponent("HAL/OrangeBeamAudio.driver"),
            installScriptURL: temp.appendingPathComponent("scripts/install.sh"),
            uninstallScriptURL: temp.appendingPathComponent("scripts/uninstall.sh"),
            useAdministrator: true,
            runner: { executable, arguments, _ in
                calls.append((executable, arguments))
                return "ok"
            }
        )
        do {
            _ = try installer.install()
            _ = try installer.uninstall()
        } catch {
            check(false, "fake admin install failed: \(error)")
        }
        checkEqual(calls.count, 2)
        if calls.count == 2 {
            checkEqual(calls[0].0, "/usr/bin/osascript")
            checkEqual(calls[0].1.first, "-e")
            let installScript = calls[0].1.last ?? ""
            check(installScript.contains("with administrator privileges"), "install prompt missing")
            check(installScript.contains("install.sh"), "install script path missing")
            check(installScript.contains("Fake.driver"), "source path missing")
            let uninstallScript = calls[1].1.last ?? ""
            check(uninstallScript.contains("with administrator privileges"), "uninstall prompt missing")
            check(uninstallScript.contains("uninstall.sh"), "uninstall script path missing")
            check(!uninstallScript.contains("Fake.driver"), "uninstall should not pass source")
        }
    }
}
