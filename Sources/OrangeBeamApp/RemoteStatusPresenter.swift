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
        autoReconnect: Bool
    ) -> (NSColor, String) {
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
            return (.systemOrange, "正在连接遥控器…")
        case .reconnecting:
            return (.systemOrange, "遥控器连接中断，正在自动重连…")
        case .waiting:
            if stoppingRemote { return (.systemOrange, "正在断开遥控器…") }
            return autoReconnect
                ? (.systemOrange, "未找到遥控器，自动重试中")
                : (.secondaryLabelColor, "已断开遥控器")
        }
    }

    static func pointerReadback(
        status: RemoteStatus,
        available: Bool?,
        note: String?,
        original: UInt16?,
        actual: UInt16?
    ) -> String {
        guard case .connected = status else {
            return "连接遥控器后生效"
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
