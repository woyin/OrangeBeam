import AppKit
import AVFoundation
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private final class SimulatedPlayback: VirtualAudioPlayback {
    var uid = "OrangeBeam2ch_UID"
    var running = false
    var playing = false
    var starts = 0
    var plays = 0
    var samples: [Float] = []
    var callbacks: [() -> Void] = []
    var failBind = false
    var failedBinds = 0
    func matches(_ device: AudioOutputDevice) -> Bool { running && device.uid == uid }
    func bind(_ device: AudioOutputDevice) throws {
        starts += 1
        if failBind {
            failedBinds += 1
            throw VirtualAudioOutputError.configureFailed("simulated bind failure")
        }
        running = true
    }
    func play() { plays += 1; playing = true }
    func flush() { playing = false }
    func stop() { flush(); running = false }
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping () -> Void) {
        check(playing && running && uid == VirtualAudioOutput.bundledUID)
        samples.append(buffer.floatChannelData![0][0])
        callbacks.append(completion)
    }
}

func runVirtualAudioOutputTests() {
    runTest("virtual audio output preferred device selection") {
        let miByUID = AudioOutputDevice(id: 1, uid: "MiRemoteV2ch_UID", name: "Other Name")
        let miByName = AudioOutputDevice(id: 2, uid: "some-uid", name: "MiRemoteV 2ch")
        let blackHoleByUID = AudioOutputDevice(id: 3, uid: "BlackHole2ch_UID", name: "Other")
        let blackHoleByName = AudioOutputDevice(id: 4, uid: "other-uid", name: "BlackHole 2ch")
        let other = AudioOutputDevice(id: 5, uid: "builtin", name: "MacBook Speakers")

        checkEqual(VirtualAudioOutput.preferredDevice(from: [miByUID]), miByUID)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [miByName]), miByName)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [blackHoleByUID]), blackHoleByUID)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [blackHoleByName]), blackHoleByName)
        checkEqual(
            VirtualAudioOutput.preferredDevice(from: [blackHoleByName, other, miByName]),
            miByName
        )
        checkEqual(VirtualAudioOutput.preferredDevice(from: [other]), nil)
        checkEqual(VirtualAudioOutput.preferredDevice(from: []), nil)

        let bundled = AudioOutputDevice(id: 6, uid: "OrangeBeam2ch_UID", name: "OrangeBeam 2ch")
        let bundledByName = AudioOutputDevice(id: 7, uid: "renamed", name: "OrangeBeam 2ch")
        checkEqual(VirtualAudioOutput.bundledDevice(from: [bundled, other]), bundled)
        checkEqual(VirtualAudioOutput.bundledDevice(from: [bundledByName]), nil)
        checkEqual(VirtualAudioOutput.bundledDevice(from: [bundledByName, bundled]), bundled)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [miByName, blackHoleByUID]), blackHoleByUID)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [miByName, miByUID]), miByUID)
        checkEqual(VirtualAudioOutput.targetDevice(from: [miByUID, blackHoleByUID], mode: .existing, deviceUID: blackHoleByUID.uid), blackHoleByUID)
        checkEqual(VirtualAudioOutput.targetDevice(from: [miByUID], mode: .existing, deviceUID: blackHoleByUID.uid), nil)
        checkEqual(VirtualAudioOutput.bundledDevice(from: [other]), nil)
        checkEqual(VirtualAudioOutput.existingDevices(from: [other, blackHoleByName, miByUID]).map(\.uid),
                   ["MiRemoteV2ch_UID", "other-uid"])
        checkEqual(VirtualAudioOutput.devices(for: .existing, from: [other, blackHoleByName, miByUID, bundled]).map(\.uid),
                   ["MiRemoteV2ch_UID", "other-uid"])
        checkEqual(VirtualAudioOutput.devices(for: .bundled, from: [other, blackHoleByName, bundled]).map(\.uid),
                   ["OrangeBeam2ch_UID"])
        checkEqual(VirtualAudioOutput.devices(for: .bundled, from: [other]), [])
        checkEqual(VirtualAudioOutput.preferredDevice(from: [other, blackHoleByName, bundled], mode: .existing), blackHoleByName)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [other, blackHoleByName, bundled], mode: .bundled), bundled)
        checkEqual(VirtualAudioOutput.preferredDevice(from: [other], mode: .bundled), nil)

        checkEqual(VirtualAudioOutput.targetDevice(from: [other, blackHoleByName, bundled], mode: .existing, deviceUID: "other-uid"), blackHoleByName)
        checkEqual(VirtualAudioOutput.targetDevice(from: [other, blackHoleByName, bundled], mode: .existing, deviceUID: ""), blackHoleByName)
        checkEqual(VirtualAudioOutput.targetDevice(from: [other, bundled], mode: .existing, deviceUID: ""), nil)
        checkEqual(VirtualAudioOutput.targetDevice(from: [other, bundled], mode: .existing, deviceUID: "OrangeBeam2ch_UID"), nil)
        checkEqual(VirtualAudioOutput.targetDevice(from: [other, blackHoleByName, bundled], mode: .bundled, deviceUID: "other-uid"), bundled)
        checkEqual(VirtualAudioOutput.targetDevice(from: [other, blackHoleByName], mode: .bundled, deviceUID: "other-uid"), nil)
    }

    runTest("verified route, bounded backlog and session isolation") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "Renamed")
        defer { output.stop() }
        check(!output.beginSession())
        route.uid = "speaker"
        do {
            try output.configure(device: device)
            check(false, "wrong route accepted after start")
        } catch { check(!output.isReady && route.plays == 0) }
        route.uid = device.uid
        do {
            try output.configure(device: device)
            try output.configure(device: device)
        } catch { check(false, "simulation failed \(error)"); return }
        checkEqual(route.starts, 2)
        check(output.isConfigured && !output.isReady, "idle output must keep the engine stopped")
        check(output.beginSession())
        route.running = false
        check(!output.isReady)
        route.running = true
        route.uid = "speaker"
        check(!output.isReady && !output.beginSession(), "unready route must refuse the session")
        for _ in 0..<1000 { output.enqueue(samples: [-1]) }
        check(route.samples.isEmpty && !route.playing)
        route.uid = device.uid
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        check(output.beginSession())
        for _ in 0..<1000 { output.enqueue(samples: [16384]) }
        check(output.isReady)
        checkEqual(route.samples, Array(repeating: 0.5, count: VirtualAudioOutput.queueLimit))
        output.enqueue(samples: [1])
        checkEqual(route.callbacks.count, VirtualAudioOutput.queueLimit)
        route.uid = "speaker"
        output.enqueue(samples: [1])
        check(!route.playing, "a full queue must not mask drift")
        route.uid = device.uid
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(output.isReady)
        let old = route.callbacks
        check(output.beginSession())
        output.enqueue(samples: [8192])
        old.forEach { $0() }
        var releases = 0
        output.endSession { releases += 1 }
        // Drain queued main-queue work without waiting on the clock: the release must
        // stay pending while the tail is scheduled; only the 100 ms bound may finish it.
        RunLoop.main.run(until: Date())
        checkEqual(releases, 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        checkEqual(releases, 1)
        route.callbacks.last?()
        output.enqueue(samples: [0])
        checkEqual(route.samples.last, 0.25)
        check(output.beginSession())
        output.enqueue(samples: [1])
        output.endSession { releases += 1 }
        route.callbacks.last?()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        checkEqual(releases, 2)
        route.uid = "speaker"
        check(!output.beginSession(), "route drift must refuse the session")
        output.enqueue(samples: [1])
        output.stop()
        let starts = route.starts
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        checkEqual(route.starts, starts)
        checkEqual(releases, 2)
        check(!output.isReady && !output.beginSession())
    }

    runTest("idle audio output stops engine without periodic watchdog") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        check(output.isConfigured && !output.isReady)
        let starts = route.starts
        route.running = false
        route.playing = false
        RunLoop.main.run(until: Date().addingTimeInterval(2.2))
        check(route.starts == starts, "idle audio must not poll or rebind")
        check(output.beginSession(), "session must start the engine on demand")
        check(output.isReady)
    }

    runTest("audio drain completes before the engine stops") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        check(output.beginSession())
        output.enqueue(samples: [16384, 16384])
        checkEqual(route.samples.count, 1)
        var released = 0
        output.endSession { released += 1 }
        check(output.isReady, "engine must stay running while the tail drains")
        checkEqual(released, 0)
        route.callbacks.last?()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        checkEqual(released, 1)
        check(!output.isReady, "engine stops after the tail drains")
    }

    runTest("audio stop after a failed tail leaves the engine stopped") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        check(output.beginSession())
        output.enqueue(samples: [16384])
        route.running = false
        var released = 0
        output.endSession { released += 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        checkEqual(released, 1)
        check(!output.isReady, "engine must not stay running after an idle recovery")
    }

    runTest("audio recovery retries are bounded") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        route.failBind = true
        check(!output.beginSession(), "failed engine start must not report a session")
        check(!output.isReady)
        output.enqueue(samples: [1, 2, 3])
        RunLoop.main.run(until: Date().addingTimeInterval(2.4))
        let attempts = route.failedBinds
        check(attempts >= 1 && attempts <= 6, "retries must be bounded, got \(attempts)")
        RunLoop.main.run(until: Date().addingTimeInterval(2.4))
        check(route.failedBinds == attempts, "no periodic retry after the bound is exhausted")
        check(!output.isConfigured, "exhausted recovery must not stay configured")
        route.failBind = false
        do { try output.configure(device: device) } catch { check(false, "reconfigure failed \(error)"); return }
        check(route.starts > attempts, "configure must rebind after exhausted recovery")
        check(output.isConfigured && !output.isReady, "idle reconfigure must keep the engine stopped")
        check(output.beginSession(), "reconfigured audio must start on demand")
        check(output.isReady)
    }

    runTest("beginSession only succeeds on a verified running route") {
        let route = SimulatedPlayback()
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in true }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        route.failBind = true
        check(!output.beginSession())
        check(!output.isReady)
        output.enqueue(samples: [16384])
        RunLoop.main.run(until: Date().addingTimeInterval(0.9))
        check(route.samples.isEmpty, "a refused session must never buffer and silently drop audio")
        route.failBind = false
        do { try output.configure(device: device) } catch { check(false, "reconfigure failed \(error)"); return }
        check(output.isConfigured && !output.isReady)
        check(output.beginSession())
        check(output.isReady)
    }

    runTest("audio device events reconfigure and listeners are removed") {
        let route = SimulatedPlayback()
        var present = true
        let output = VirtualAudioOutput(makePlayback: { route }, deviceExists: { _ in present }, installSystemListeners: false)
        let device = AudioOutputDevice(id: 1, uid: route.uid, name: "OrangeBeam 2ch")
        defer { output.stop() }
        var changes = 0
        output.startMonitoring { changes += 1 }
        do { try output.configure(device: device) } catch { check(false, "configure failed \(error)"); return }
        output.handleDeviceListChange()
        checkEqual(changes, 1)
        check(output.isConfigured)
        present = false
        output.handleDeviceListChange()
        checkEqual(changes, 2)
        check(!output.isConfigured && !output.isReady)
        present = true
        do { try output.configure(device: device) } catch { check(false, "reconfigure failed \(error)"); return }
        check(output.isConfigured)
        output.stop()
        let before = changes
        output.handleDeviceListChange()
        check(changes == before, "stopped output must not notify")
    }

    runTest("virtual audio output level percent clamping") {
        let output = VirtualAudioOutput()
        checkEqual(output.levelPercent, 100)
        output.levelPercent = 2000
        checkEqual(output.levelPercent, 1000)
        output.levelPercent = -10
        checkEqual(output.levelPercent, 0)
        output.levelPercent = 250
        checkEqual(output.levelPercent, 250)
        check(output.isReady == false, "新实例不应处于 ready 状态")
    }

    runTest("voice panel driver mode and status wiring") {
        func controls(in view: NSView) -> [NSControl] {
            if let control = view as? NSControl { return [control] }
            return view.subviews.flatMap { controls(in: $0) }
        }
        let existing = AudioOutputDevice(id: 1, uid: "MiRemoteV2ch_UID", name: "MiRemoteV 2ch")
        let bundled = AudioOutputDevice(id: 2, uid: "OrangeBeam2ch_UID", name: "OrangeBeam 2ch")
        let view = VoicePanelView(settings: VoiceInputSettings(driverMode: .bundled), delegate: nil)
        view.setDevices([existing, bundled], selectedUID: "OrangeBeam2ch_UID")
        view.setDriverStatus("橙现驱动已安装并加载：OrangeBeam 2ch", actionTitle: "卸载驱动…", actionEnabled: true)
        view.layoutSubtreeIfNeeded()
        let all = controls(in: view)
        let popups = all.compactMap { $0 as? NSPopUpButton }
        guard let driverPopup = popups.first(where: { $0.itemTitles.contains("橙现自带驱动（全开源）") }),
              let devicePopup = popups.first(where: { $0.itemTitles.contains("OrangeBeam 2ch") }) else {
            check(false, "missing driver/device popup")
            return
        }
        checkEqual(driverPopup.indexOfSelectedItem, 0)
        checkEqual(devicePopup.itemTitles, ["OrangeBeam 2ch"])
        check(!devicePopup.isEnabled, "bundled device popup should be fixed")
        let action = all.compactMap { $0 as? NSButton }.first(where: { $0.title == "卸载驱动…" })
        check(action?.isHidden == false && action?.isEnabled == true, "bundled uninstall action should be visible")

        view.apply(settings: VoiceInputSettings(driverMode: .existing))
        view.setDevices([existing, bundled], selectedUID: "MiRemoteV2ch_UID")
        view.setDriverStatus("现有驱动：MiRemoteV 2ch", actionTitle: nil, actionEnabled: false)
        view.layoutSubtreeIfNeeded()
        let allExisting = controls(in: view)
        let popupsExisting = allExisting.compactMap { $0 as? NSPopUpButton }
        guard let driverPopupExisting = popupsExisting.first(where: { $0.itemTitles.contains("橙现自带驱动（全开源）") }),
              let devicePopupExisting = popupsExisting.first(where: { $0.itemTitles.contains("MiRemoteV 2ch") }) else {
            check(false, "missing existing driver/device popup")
            return
        }
        checkEqual(driverPopupExisting.indexOfSelectedItem, 1)
        checkEqual(devicePopupExisting.itemTitles, ["MiRemoteV 2ch"])
        check(devicePopupExisting.isEnabled, "existing device popup should be selectable")
        let hiddenAction = allExisting.compactMap { $0 as? NSButton }.first(where: { $0.title == "卸载驱动…" })
        check(hiddenAction == nil || hiddenAction?.isHidden == true, "existing mode action should be hidden")
    }

    runTest("voice trigger custom key UI and recorder sheet") {
        func controls(in view: NSView) -> [NSControl] {
            if let control = view as? NSControl { return [control] }
            return view.subviews.flatMap { controls(in: $0) }
        }
        let f5 = RemoteKeyShortcut(keyCode: 96, modifierFlagsRawValue: 0, keyLabel: "F5")
        let view = VoicePanelView(settings: VoiceInputSettings(voiceKeyMode: .custom, voiceCustomShortcut: f5), delegate: nil)
        view.layoutSubtreeIfNeeded()
        let all = controls(in: view)
        guard let popup = all.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.itemTitles.contains("自定义快捷键") }) else {
            check(false, "missing voice key popup")
            return
        }
        checkEqual(popup.itemTitles.last, "自定义快捷键")
        checkEqual(popup.indexOfSelectedItem, VoiceKeyMode.allCases.count - 1)
        let recordButton = all.compactMap { $0 as? NSButton }.first(where: { $0.title == "F5" })
        check(recordButton?.isHidden == false, "custom shortcut button should be visible")

        var saved: RemoteKeyShortcut?
        let sheet = VoiceKeyRecorderSheetController(current: f5)
        sheet.onSave = { saved = $0 }
        guard let sheetContent = sheet.window.contentView else {
            check(false, "missing recorder sheet content")
            return
        }
        let saveButton = controls(in: sheetContent).compactMap { $0 as? NSButton }.first(where: { $0.title == "保存" })
        check(saveButton?.isEnabled == true)
        saveButton?.performClick(nil)
        checkEqual(saved, f5)

        var cancelled = false
        let emptySheet = VoiceKeyRecorderSheetController(current: nil)
        emptySheet.onCancel = { cancelled = true }
        guard let emptyContent = emptySheet.window.contentView else {
            check(false, "missing empty recorder sheet content")
            return
        }
        let emptySave = controls(in: emptyContent).compactMap { $0 as? NSButton }.first(where: { $0.title == "保存" })
        check(emptySave?.isEnabled == false)
        let cancelButton = controls(in: emptyContent).compactMap { $0 as? NSButton }.first(where: { $0.title == "取消" })
        cancelButton?.performClick(nil)
        check(cancelled)
    }

    runTest("voice mode control only appears for Typeless") {
        func controls(in view: NSView) -> [NSControl] {
            if let control = view as? NSControl { return [control] }
            return view.subviews.flatMap { controls(in: $0) }
        }
        let view = VoicePanelView(settings: VoiceInputSettings(tool: .other), delegate: nil)
        view.layoutSubtreeIfNeeded()
        let otherControls = controls(in: view)
        guard let modePopup = otherControls.compactMap({ $0 as? NSPopUpButton })
            .first(where: { $0.itemTitles == VoiceInputMode.allCases.map(\.displayName) }),
              let hint = otherControls.compactMap({ $0 as? NSTextField })
            .first(where: { $0.stringValue.contains("其他输入法") }) else {
            check(false, "missing mode popup or hint label")
            return
        }
        check(modePopup.isHiddenOrHasHiddenAncestor, "mode popup should be hidden for other tools")
        check(!hint.isHiddenOrHasHiddenAncestor, "other-tool hint should be visible")

        view.apply(settings: VoiceInputSettings(tool: .typeless))
        view.layoutSubtreeIfNeeded()
        check(!modePopup.isHiddenOrHasHiddenAncestor, "mode popup should appear for Typeless")
        check(hint.isHiddenOrHasHiddenAncestor, "other-tool hint should be hidden for Typeless")

        view.apply(settings: VoiceInputSettings(tool: .vokie))
        view.layoutSubtreeIfNeeded()
        check(modePopup.isHiddenOrHasHiddenAncestor, "mode popup should be hidden for Vokie")
        check(!hint.isHiddenOrHasHiddenAncestor, "other-tool hint should be visible for Vokie")
    }

    if ProcessInfo.processInfo.environment["ORANGE_BEAM_TEST_AUDIO_LATENCY"] == "1" {
        runTest("voice release stays bounded with queued audio and a rapid restart") {
            let output = VirtualAudioOutput()
            guard let device = VirtualAudioOutput.bundledDevice(from: VirtualAudioOutput.outputDevices()) else {
                check(false, "OrangeBeam 2ch unavailable")
                return
            }
            do { try output.configure(deviceID: device.id) } catch {
                check(false, "audio setup failed \(error)")
                return
            }
            defer { output.stop() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            var releases = [Int]()
            for i in 0..<3 {
                output.beginSession()
                output.enqueue(samples: Array(repeating: 0, count: 16000))
                output.endSession { releases.append(i) }
                RunLoop.main.run(until: Date().addingTimeInterval(i == 1 ? 0.005 : 0.2))
                if i == 0 { checkEqual(releases, [0]) }
            }
            checkEqual(releases.sorted(), [0, 1, 2])
        }
    }

    runTest("virtual audio output unconfigured operations do not crash") {
        let output = VirtualAudioOutput()
        output.enqueue(samples: [0, 100, -100])
        output.playTestTone(duration: 0.01)

        var callbackCount = 0
        output.endSession {
            callbackCount += 1
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        checkEqual(callbackCount, 1)
        output.stop()
    }
}
