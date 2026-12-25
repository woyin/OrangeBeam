import AppKit
@testable import OrangeBeamAppKit
import Foundation
import OrangeBeamCore

/// Verifies connection status and speed readback text without opening a device.
func qaRemoteStatusPresenter() throws {
    func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw MessageError("RemoteStatusPresenter QA: " + message) }
    }

    let connected = RemoteStatus.connected("蓝牙")
    let plain = RemoteStatusPresenter.line(status: connected, battery: nil, stoppingRemote: false, autoReconnect: true)
    try require(plain.0.isEqual(NSColor.systemGreen) && plain.1 == "蓝牙已连接", "plain connected line mismatch")
    let charging = RemoteStatusPresenter.line(
        status: connected,
        battery: (level: 80, status: 2),
        stoppingRemote: false,
        autoReconnect: true
    )
    try require(charging.1 == "蓝牙已连接 · 电量 80%（充电中）", "charging line mismatch")
    let battery = RemoteStatusPresenter.line(
        status: connected,
        battery: (level: 55, status: 0),
        stoppingRemote: false,
        autoReconnect: true
    )
    try require(battery.1 == "蓝牙已连接 · 电量 55%", "battery line mismatch")

    let connecting = RemoteStatusPresenter.line(status: .connecting, battery: nil, stoppingRemote: false, autoReconnect: true)
    let reconnecting = RemoteStatusPresenter.line(status: .reconnecting, battery: nil, stoppingRemote: false, autoReconnect: true)
    let stopping = RemoteStatusPresenter.line(status: .waiting, battery: nil, stoppingRemote: true, autoReconnect: true)
    let retrying = RemoteStatusPresenter.line(status: .waiting, battery: nil, stoppingRemote: false, autoReconnect: true)
    let disconnected = RemoteStatusPresenter.line(status: .waiting, battery: nil, stoppingRemote: false, autoReconnect: false)
    try require(connecting.1 == "正在连接 Spotlight…" && connecting.0.isEqual(NSColor.systemOrange), "connecting line mismatch")
    try require(reconnecting.1 == "Spotlight 连接中断，正在自动重连…", "reconnecting line mismatch")
    try require(stopping.1 == "正在断开 Spotlight…", "stopping line mismatch")
    try require(retrying.1 == "未找到 Spotlight，自动重试中", "retrying line mismatch")
    try require(disconnected.1 == "已断开 Spotlight" && disconnected.0.isEqual(NSColor.secondaryLabelColor),
                "disconnected line mismatch")
    try require(RemoteStatusPresenter.shortLine(status: connected, battery: nil, stoppingRemote: false, autoReconnect: true) == "蓝牙已连接", "short connected mismatch")
    try require(RemoteStatusPresenter.shortLine(status: connected, battery: (level: 42, status: 0), stoppingRemote: false, autoReconnect: true) == "蓝牙已连接 · 42%", "short battery mismatch")
    try require(RemoteStatusPresenter.shortLine(status: .connecting, battery: nil, stoppingRemote: false, autoReconnect: true) == "连接中…", "short connecting mismatch")
    try require(RemoteStatusPresenter.shortLine(status: .reconnecting, battery: nil, stoppingRemote: false, autoReconnect: true) == "重连中…", "short reconnecting mismatch")
    try require(RemoteStatusPresenter.shortLine(status: .waiting, battery: nil, stoppingRemote: false, autoReconnect: true) == "未找到", "short waiting mismatch")
    try require(RemoteStatusPresenter.shortLine(status: .waiting, battery: nil, stoppingRemote: false, autoReconnect: false) == "已断开", "short disconnected mismatch")
    try require(RemoteStatusPresenter.line(status: connected, battery: (level: 42, status: 0), stoppingRemote: false, autoReconnect: true, enabled: false) == (.secondaryLabelColor, "Spotlight 功能已停用"), "disabled line mismatch")
    try require(RemoteStatusPresenter.shortLine(status: connected, battery: nil, stoppingRemote: false, autoReconnect: true, enabled: false) == "已停用", "disabled short mismatch")
    try require(RemoteStatusPresenter.pointerReadback(status: connected, available: true, note: nil, original: 0x1400, actual: 0x1400, enabled: false) == "Spotlight 功能已停用", "disabled readback mismatch")

    try require(RemoteStatusPresenter.pointerReadback(
        status: .waiting, available: true, note: nil, original: 0x1400, actual: 0x0a00
    ) == "连接 Spotlight 后生效", "disconnected readback mismatch")
    try require(RemoteStatusPresenter.pointerReadback(
        status: connected, available: false, note: nil, original: nil, actual: nil
    ) == "不可用：设备未提供指针速度调节", "unavailable readback mismatch")
    try require(RemoteStatusPresenter.pointerReadback(
        status: connected, available: false, note: "自定义原因", original: nil, actual: nil
    ) == "不可用：自定义原因", "custom unavailable readback mismatch")
    try require(RemoteStatusPresenter.pointerReadback(
        status: connected, available: true, note: nil, original: nil, actual: nil
    ) == "正在读取硬件速度…", "pending readback mismatch")
    try require(RemoteStatusPresenter.pointerReadback(
        status: connected, available: true, note: nil, original: 0x1400, actual: 0x1400
    ) == "硬件原值：20.00x (1400)", "original readback mismatch")
    try require(RemoteStatusPresenter.pointerReadback(
        status: connected, available: true, note: nil, original: 0x1400, actual: 0x0a00
    ) == "硬件读回：10.00x (0a00) · 退出恢复 20.00x (1400)", "changed readback mismatch")

    print("PASS remote status presenter: connection, battery, reconnecting and speed readback")
}
