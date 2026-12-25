import AppKit
import Foundation
import OrangeBeamCore

/// Connection state shown in the menu and panel status line.
enum RemoteStatus: Equatable {
    case connecting
    case connected(String)
    case reconnecting
    case waiting
}

/// Pure status text/color mapping for the remote connection and pointer-speed
/// readback. Device state and worker lifecycle stay in AppController/RemoteWorker.
enum RemoteStatusPresenter {
    static func line(
        status: RemoteStatus,
        battery: (level: UInt8, status: UInt8)?,
        stoppingRemote: Bool,
        autoReconnect: Bool,
        enabled: Bool = true
    ) -> (NSColor, String) {
        if !enabled {
            return (.secondaryLabelColor, "Spotlight 功能已停用")
        }
        switch status {
        case let .connected(transport):
            let suffix: String
            if let battery {
                suffix = (1...3).contains(battery.status)
                    ? " · 电量 \(battery.level)%（充电中）"
                    : " · 电量 \(battery.level)%"
            } else {
                suffix = ""
            }
            return (.systemGreen, "\(transport)已连接\(suffix)")
        case .connecting:
            return (.systemOrange, "正在连接 Spotlight…")
        case .reconnecting:
            return (.systemOrange, "Spotlight 连接中断，正在自动重连…")
        case .waiting:
            if stoppingRemote { return (.systemOrange, "正在断开 Spotlight…") }
            return autoReconnect
                ? (.systemOrange, "未找到 Spotlight，自动重试中")
                : (.secondaryLabelColor, "已断开 Spotlight")
        }
    }

    /// Compact device-card label; the full status line remains the tooltip.
    static func shortLine(
        status: RemoteStatus,
        battery: (level: UInt8, status: UInt8)?,
        stoppingRemote: Bool,
        autoReconnect: Bool,
        enabled: Bool = true
    ) -> String {
        if !enabled {
            return "已停用"
        }
        switch status {
        case let .connected(transport):
            let prefix = transport.isEmpty ? "已连接" : transport + "已连接"
            if let battery { return "\(prefix) · \(battery.level)%" }
            return prefix
        case .connecting:
            return "连接中…"
        case .reconnecting:
            return "重连中…"
        case .waiting:
            if stoppingRemote { return "断开中…" }
            return autoReconnect ? "未找到" : "已断开"
        }
    }

    static func pointerReadback(
        status: RemoteStatus,
        available: Bool?,
        note: String?,
        original: UInt16?,
        actual: UInt16?,
        enabled: Bool = true
    ) -> String {
        if !enabled {
            return "Spotlight 功能已停用"
        }
        guard case .connected = status else {
            return "连接 Spotlight 后生效"
        }
        if available == false {
            return "不可用：\(note ?? "设备未提供指针速度调节")"
        }
        guard let original, let actual else {
            return "正在读取硬件速度…"
        }
        let originalText = speedText(original)
        if actual == original {
            return "硬件原值：\(originalText)"
        }
        return "硬件读回：\(speedText(actual)) · 退出恢复 \(originalText)"
    }

    private static func speedText(_ raw: UInt16) -> String {
        String(format: "%.2fx (%@)", rawToScale(raw), hex4(raw))
    }
}
