# OrangeBeam 小米遥控器与语音输入规格（Clean-room）

本文件是 OrangeBeam 新增“小米遥控器按键映射 + 语音输入”的唯一实现规格。
实现者**不得读取或复制** `../remote-mic-app` 的任何源码；只依据本文件与 OrangeBeam 现有代码实现。
协议数值（HID usage、UUID、ATVV 命令字节、ADPCM 表）属于公开事实；类型名、文件结构、注释与实现均须独立编写。

## 0. 目标与非目标

目标：
1. 小米遥控器 RC001/RC003 的 12 个普通按键映射：单击、双击、长按；5 种按住模式；可配置动作；默认动作与原使用习惯一致。
2. 语音输入：BLE ATVV 语音流 → IMA ADPCM 解码 → 写入虚拟音频设备（用户可选择现有 BlackHole 2ch / MiRemoteV 2ch，或应用自带的 MIT 开源 OrangeBeamAudio.driver / `OrangeBeam 2ch`）；语音键 F5→Fn 映射；Fn/左Cmd/右Cmd/左Opt/右Opt 五种触发键；Typeless 的 Fn 点按；可选自动切换输入法；测试音；测试输入框。
3. 保持 Spotlight 现有行为、恢复逻辑、菜单栏与四页设置不变；新增两个设置分页。
4. 保持 OrangeBeam 为 MIT：不引入 GPL 源码；现有驱动方案只检测用户已安装的 BlackHole 2ch / MiRemoteV 2ch；自带驱动方案使用 `driver/OrangeBeamAudio` 的独立 MIT 实现，并作为可选组件随应用打包、由用户主动安装/卸载。

非目标：
- Apple Siri Remote、Chromecast 遥控器、AppleRemote* 目标、SayAllMCP、私有平台包。
- 宏/组合动作、常用语、按 App 覆盖、录音历史、会员/统计、手机/网页遥控、Mac 麦克风备用收音。
- 不复制 remote-mic-app 的任何代码、注释、日志文案或测试。

## 1. 硬件与协议事实

### 1.1 小米遥控器 HID
- 蓝牙 HID：Vendor `0x2717`，Product `0x32B8`。
- 输入报告 ID = 1。报告数据是若干 2 字节小端 UInt16 usage；非 0 项表示当前按下的按键集合。
- 若数据长度为 7 且首字节等于 1，先去掉首字节；其余必须为非空偶数长度；每对字节 `lo | hi<<8`。
- 普通按键 usage（usage page 7）：

| 按键 | rawValue | usage | 默认动作 |
|---|---|---:|---|
| 电源 | power | 0x66 | escape |
| 上 | up | 0x52 | arrowUp |
| 左 | left | 0x50 | arrowLeft |
| OK | ok | 0x28 | returnKey |
| 右 | right | 0x4F | arrowRight |
| 下 | down | 0x51 | arrowDown |
| 返回 | back | 0xF1 | deleteBackward |
| 音量+ | volume_up | 0x80 | volumeUp |
| 主页 | home | 0x4A | showDesktop |
| 音量- | volume_down | 0x81 | volumeDown |
| 菜单 | menu | 0x65 | contextMenu |
| TV | tv | 0x35 | appSwitcher |

- 语音键：F5 usage `0x3E`；部分固件也发 letter i usage `0x0C`。两者都视为语音键，不进入普通按键映射。
- 系统级 HID 映射（`IOHIDServiceClient` 属性 `UserKeyMapping`）：
  - source 编码：usage page 在高 32 位，usage 在低 32 位。即 `UInt64(page) << 32 | UInt64(usage)`。
  - F5：`0x0000_0007_0000_003E` → Fn：`0x0000_00FF_0000_0003`；或中和为 `0`。
  - 电源：`0x0000_0007_0000_0066` → F20：`0x0000_0007_0000_006F`（避免睡眠）。
  - 普通按键中和为 0 的 sources：TV 0x35、音量+ 0x80、音量- 0x81、OK 0x28、主页 0x4A、右 0x4F、左 0x50、下 0x51、上 0x52、菜单 0x65。
  - 属性条目字典键：`HIDKeyboardModifierMappingSrc` / `HIDKeyboardModifierMappingDst`，值为 NSNumber。

### 1.2 语音 BLE ATVV
- Service：`AB5E0001-5A21-4F05-BC7D-AF01F617B664`
- Transmit（写命令）：`AB5E0002-5A21-4F05-BC7D-AF01F617B664`
- Audio（notify 音频）：`AB5E0003-5A21-4F05-BC7D-AF01F617B664`
- Control（notify 控制）：`AB5E0004-5A21-4F05-BC7D-AF01F617B664`
- 设备信息服务：`180A` / Model Number `2A24`；电池服务 `180F` / Battery Level `2A19`（可选）。
- 能力请求（写 Transmit）：`[0x0A, 0x01, 0x00, 0x00, 0x03, 0x03]`。
- 麦克风命令（写 Transmit，version >= 0x0100）：
  - open：`[0x0C, 0x00]`
  - close：`[0x0D, sessionID]`
  - extend：`[0x0E, sessionID]`
- Control notify 解析：
  - `0x0B`：能力响应，按 ATVVCapabilities 解析（见下）。
  - `0x04`：流开始；`bytes[2]` = codec（0x02=16k, 0x01=8k），`bytes[3]` = sessionID（可能缺省 0）。
  - `0x00`：流停止；`bytes[1] == 0x08` 表示 remoteTimeout，否则 remoteRelease。
  - `0x0A`：同步包；`bytes[4]<<8 | bytes[5]` 为 big-endian Int16 predictor，`bytes[6]` 为 step index；重置帧累积器并记录待应用的 predictor/step。
  - `0x08`：遥控器请求开麦（可忽略或写 open）。
- Audio notify：把字节追加到帧累积器，按 capabilities.frameSize 切帧（默认 120）。每帧用 IMA/DVI ADPCM 解码，默认高半字节优先；型号号包含 `ARN9` 时改为低半字节优先。解码后经三点平滑与 0 dB 增益（PCMPostprocessor），输出 16 kHz 单声道 Int16。
- ATVVCapabilities.parse：bytes[0] == 0x0B；version = bytes[1]<<8|bytes[2]；version >= 0x0100 时 codecs=bytes[3], interaction=bytes[4]；若 codecs==0 且 count>=9 且 bytes[4]&0x03 != 0，则 codecs=bytes[4], interaction=0x03；version < 0x0100 要求 count>=9，codecs=bytes[4], interaction=0。frameSize = bytes[5]<<8|bytes[6]，为 0 时默认 120。selectedCodec = (codecs & 0x02 != 0) ? 0x02 : 0x01；sampleRate = selectedCodec == 0x02 ? 16000 : 8000。
- 仅支持 16 kHz 音频；8 kHz 视为不支持。
- 语音设备名：广播/系统名可能是 `MI RC`、`Xiaomi Bluetooth Remote 2`、`Xiaomi Bluetooth Remote 2 Pro`、`小米蓝牙语音遥控器`、`小米蓝牙遥控器2`、`小米蓝牙遥控器2 pro`、`arn9`。连接后 DIS 型号 `RC001`/`RC003` 视为支持；其他型号断开。
- 虚拟音频设备：16 kHz 单声道 Float32，写入所选 CoreAudio 输出设备。现有驱动优先 UID `MiRemoteV2ch_UID` / 名称 `MiRemoteV 2ch`，其次 UID `BlackHole2ch_UID` / 名称 `BlackHole 2ch`；自带驱动 UID `OrangeBeam2ch_UID` / 名称 `OrangeBeam 2ch`（48 kHz 双声道 float32 loopback，由 AVAudioEngine 完成格式转换）。

## 2. 文件与所有权

只允许创建/修改以下任务指定的文件；不要改其他文件。所有新增 Swift 文件不要添加 `@main`。
Core 文件只 import Foundation；App 文件按需 import AppKit / CoreGraphics / ApplicationServices / IOKit / CoreBluetooth / AVFoundation / AudioToolbox / CoreAudio / Carbon。

## 3. OrangeBeamCore 契约

### 3.1 XiaomiRemoteModel.swift
必须公开以下类型/函数（名称与签名精确）：

```swift
import Foundation

public enum XiaomiButton: String, CaseIterable, Codable, Identifiable {
    case power, up, left, ok, right, down, back, volumeUp = "volume_up", home, volumeDown = "volume_down", menu, tv
    public var id: String { rawValue }
    public var hidUsage: UInt16 { get }
    public static let usageMap: [UInt16: XiaomiButton] { get } // computed or stored; must include all 12
    public var displayName: String { get } // 中文：电源/上/左/OK/右/下/返回/音量+/主页/音量-/菜单/TV
    public var defaultAction: RemoteAction { get }
}

public enum RemoteButtonTrigger: String, CaseIterable, Codable, Identifiable {
    case singleClick, doubleClick, longPress
    public var id: String { rawValue }
    public var displayName: String { get } // 单击/双击/长按
}

public enum ButtonHoldMode: String, CaseIterable, Codable, Identifiable {
    case once, repeatSingle, repeatLong, singleHold, longHold
    public var id: String { rawValue }
    public var displayName: String { get } // 不重复/按住连发(单击)/长按后连发/按住(单击)/长按后按住
    public var isHoldDown: Bool { get }
}

public enum RemoteModifier {
    public static let shift: UInt = 0x20000
    public static let control: UInt = 0x40000
    public static let option: UInt = 0x80000
    public static let command: UInt = 0x100000
    public static let function: UInt = 0x800000
}

public struct RemoteKeyShortcut: Codable, Equatable {
    public var keyCode: UInt16
    public var modifierFlagsRawValue: UInt
    public var keyLabel: String
    public init(keyCode: UInt16, modifierFlagsRawValue: UInt, keyLabel: String)
    public var displayName: String { get } // 按 control/option/shift/command/function 顺序拼符号 + keyLabel
    public var isModifierChord: Bool { get } // keyCode 为修饰键码（63/55/54/58/61/59/62/56/60）且对应修饰位存在；displayName 此时省略 keyLabel
}

public enum RemoteActionCategory: String, CaseIterable, Identifiable {
    case basic, clipboard, window, media, system, custom, mouse
    public var id: String { rawValue }
    public var displayName: String { get }
}

public enum RemoteActionKind: String, CaseIterable, Codable, Identifiable {
    case disabled
    case escape, returnKey, commandReturn, shiftReturn, deleteBackward
    case arrowUp, arrowDown, arrowLeft, arrowRight
    case pageUp, pageDown, scrollUp, scrollDown, scrollToTop, scrollToBottom
    case commandCopy, commandPaste, commandCut, commandSelectAll, commandUndo, commandRedo, commandFind, commandSave, commandClose, commandQuit, commandNew, commandMinimize, toggleFullScreen, commandNewTab, commandPreviousTab, commandNextTab, commandNextWindow, commandHide
    case volumeUp, volumeDown, volumeMute, playPause, previousTrack, nextTrack
    case showDesktop, contextMenu, appSwitcher, missionControl, applicationWindows, spaceLeft, spaceRight, lockScreen, screenshot, toggleDarkMode
    case customShortcut, openApplication, focusInput
    case mouseMoveUp, mouseMoveDown, mouseMoveLeft, mouseMoveRight
    public var id: String { rawValue }
    public var displayName: String { get } // 合理中文短名
    public var category: RemoteActionCategory { get }
    public var isRepeatable: Bool { get } // arrowUp/Down/Left/Right, deleteBackward, scrollUp/Down, mouseMove* 为 true
    public var isHoldableDirection: Bool { get } // 仅 arrowUp/Down/Left/Right
}

public struct RemoteAction: Codable, Equatable {
    public var kind: RemoteActionKind
    public var shortcut: RemoteKeyShortcut?
    public var applicationBundleID: String?
    public var applicationName: String?
    public var mouseMoveDistance: Int?
    public init(kind: RemoteActionKind = .disabled, shortcut: RemoteKeyShortcut? = nil, applicationBundleID: String? = nil, applicationName: String? = nil, mouseMoveDistance: Int? = nil)
    public static let disabled: RemoteAction
    public var isDisabled: Bool { get }
    public var resolvedMouseMoveDistance: Int { get } // clamp 1...100，默认 20
    public var holdableKey: RemoteHoldableKey? { get }
}

public struct RemoteHoldableKey: Equatable {
    public let keyCode: UInt16
    public let modifierFlagsRawValue: UInt
    public init(keyCode: UInt16, modifierFlagsRawValue: UInt)
}

public struct ButtonBinding: Codable, Equatable {
    public var single: RemoteAction
    public var double: RemoteAction
    public var long: RemoteAction
    public var holdMode: ButtonHoldMode
    public init(single: RemoteAction = .disabled, double: RemoteAction = .disabled, long: RemoteAction = .disabled, holdMode: ButtonHoldMode = .once)
    public func action(for trigger: RemoteButtonTrigger) -> RemoteAction
    public mutating func setAction(_ action: RemoteAction, for trigger: RemoteButtonTrigger)
    public var recognizesDouble: Bool { get } // !double.isDisabled
    public var recognizesLong: Bool { get } // !long.isDisabled
    public func holdDownAction() -> RemoteAction? { get } // singleHold -> single; longHold -> long; 其他 nil
}

public struct XiaomiRemoteProfile: Codable, Equatable {
    public var doubleClickMilliseconds: Int
    public var longPressMilliseconds: Int
    public var repeatIntervalMilliseconds: Int
    public var bindings: [String: ButtonBinding]
    public init(doubleClickMilliseconds: Int = 300, longPressMilliseconds: Int = 550, repeatIntervalMilliseconds: Int = 100, bindings: [String: ButtonBinding] = [:])
    public static let defaultProfile: XiaomiRemoteProfile
    public func binding(for button: XiaomiButton) -> ButtonBinding
    public mutating func setBinding(_ binding: ButtonBinding, for button: XiaomiButton)
    public func normalized() -> XiaomiRemoteProfile // 补齐缺失按键默认值；double 50...500，long 300...1000，repeat 20...500
    public func jsonData() -> Data
    public static func parse(_ data: Data) -> XiaomiRemoteProfile
}

public struct XiaomiRemoteSettings: Codable, Equatable {
    public var enabled: Bool
    public var profile: XiaomiRemoteProfile
    public init(enabled: Bool = true, profile: XiaomiRemoteProfile = .defaultProfile)
    public static let defaultSettings: XiaomiRemoteSettings
    public func jsonData() -> Data
    public static func parse(_ data: Data) -> XiaomiRemoteSettings // 解码失败返回 .defaultSettings，并 normalized
}

public enum RemoteHIDReportParser {
    public static func usages(reportID: UInt32, data: Data) -> Set<UInt16>? // 规则见 1.1
}

public enum XiaomiVoiceUsage {
    public static let f5: UInt16 = 0x3E
    public static let letterI: UInt16 = 0x0C
    public static func isVoiceUsage(_ usage: UInt16) -> Bool
}

public enum MediaKey: Int { case volumeUp = 0, volumeDown = 1, mute = 7, playPause = 16, next = 17, previous = 18 }

public enum RemoteActionPlan: Equatable {
    case none
    case keyShortcut(RemoteKeyShortcut)
    case mediaKey(MediaKey)
    case openApplication(bundleID: String)
    case focusInput
    case toggleDarkMode
    case mouseMove(dx: Int, dy: Int)
    case scroll(lines: Int)
    case contextMenu
    case unsupported(String)
}

public func remoteActionPlan(for action: RemoteAction) -> RemoteActionPlan
```

`remoteActionPlan` 固定表：
- disabled → .none
- escape 53/0；returnKey 36/0；commandReturn 36/command；shiftReturn 36/shift；deleteBackward 51/0
- arrowUp 126/0；arrowDown 125/0；arrowLeft 123/0；arrowRight 124/0
- pageUp 116/0；pageDown 121/0
- scrollUp → .scroll(lines: 5)；scrollDown → .scroll(lines: -5)
- scrollToTop 126/command；scrollToBottom 125/command
- commandCopy 8/command；commandPaste 9/command；commandCut 7/command；commandSelectAll 0/command；commandUndo 6/command；commandRedo 6/command+shift；commandFind 3/command；commandSave 1/command；commandClose 13/command；commandQuit 12/command；commandNew 45/command；commandMinimize 46/command；toggleFullScreen 3/command+control；commandNewTab 17/command；commandPreviousTab 33/command+shift；commandNextTab 30/command+shift；commandNextWindow 50/command；commandHide 4/command
- volumeUp/down/mute、playPause、previousTrack、nextTrack → 对应 .mediaKey
- showDesktop 103/function；contextMenu → .contextMenu；appSwitcher 48/command；missionControl 126/control；applicationWindows 125/control；spaceLeft 123/control；spaceRight 124/control；lockScreen 12/control+command；screenshot 20/command+shift；toggleDarkMode → .toggleDarkMode
- customShortcut：有 shortcut → .keyShortcut(shortcut)，否则 .none
- openApplication：applicationBundleID 非空 → .openApplication(bundleID:)，否则 .none
- focusInput → .focusInput
- mouseMoveUp → .mouseMove(dx: 0, dy: -distance)；mouseMoveDown → (0, +distance)；mouseMoveLeft → (-distance, 0)；mouseMoveRight → (+distance, 0)
- 其他 → .unsupported(kind.rawValue)

`RemoteAction.holdableKey`：kind 为四个方向键 → 对应 126/125/123/124 + 0；kind 为 customShortcut 且 shortcut.keyCode 在 123...126 → shortcut 的 keyCode 与 modifierFlagsRawValue；其他 nil。
`defaultProfile`：12 个按键全部按 1.1 默认动作生成 single；double/long 为 .disabled；holdMode = .once。

### 3.2 ButtonGestureEngine.swift
```swift
import Foundation

public enum GestureEvent: Equatable {
    case fire(XiaomiButton, RemoteButtonTrigger)
    case holdStart(XiaomiButton, RemoteButtonTrigger)
    case holdEnd(XiaomiButton)
}

public struct GestureTiming: Equatable {
    public var doubleClick: Double
    public var longPress: Double
    public var repeatInterval: Double
    public init(doubleClick: Double = 0.3, longPress: Double = 0.55, repeatInterval: Double = 0.1)
}

public struct ButtonGestureEngine {
    public init()
    public var nextDeadline: Double? { get }
    public var isIdle: Bool { get }
    public mutating func press(_ button: XiaomiButton, at time: Double, binding: ButtonBinding, timing: GestureTiming) -> [GestureEvent]
    public mutating func release(_ button: XiaomiButton, at time: Double, binding: ButtonBinding, timing: GestureTiming) -> [GestureEvent]
    public mutating func tick(at time: Double) -> [GestureEvent]
    public mutating func reset() -> [GestureEvent]
}
```
语义（时间单位秒）：
- 每个按键独立状态。重复按下（已 pressed 且非等待双击）忽略。
- 按下：
  - 若处于等待双击（waitingForDouble）：取消双击超时；secondPress=true；pressed=true；若 recognizesLong 安排 longPress 截止；返回 []。
  - 新状态：pressed=true；secondPress=false；longFired=false；holdActive=false；repeating=false。
  - singleHold：若 recognizesDouble 则安排 singleStart 截止（doubleClick）；否则立即返回 [.holdStart(button, .singleClick)] 并 holdActive=true。
  - repeatSingle：若 recognizesDouble 则安排 singleStart 截止（doubleClick）；否则立即 fire(.singleClick)，设置 repeating=true，nextRepeatAt=time+repeatInterval。
  - repeatLong：若 recognizesLong 则安排 longPress 截止；否则按 once 规则处理。
  - longHold：若 recognizesLong 则安排 longPress 截止；否则按 once 规则处理。
  - once：若 recognizesLong 安排 longPress 截止；若 !recognizesDouble && !recognizesLong 立即 fire(.singleClick)。
- 释放：
  - 未 pressed 返回 []。
  - pressed=false；取消 longPress/singleStart 截止。
  - holdActive：holdActive=false；清状态；返回 [.holdEnd(button)]。
  - longFired：清状态；返回 []。
  - secondPress：清状态；返回 [.fire(button, .doubleClick)]。
  - repeating：停止重复；清状态；返回 []。
  - firedSingle（press 已立即触发单击）：清状态；返回 []。
  - 若 recognizesDouble：进入 waitingForDouble；安排 doubleClick 截止（time+doubleClick）；返回 []。
  - 否则：清状态；返回 [.fire(button, .singleClick)]。
- tick(time) 按 XiaomiButton.allCases 顺序遍历状态；每个按键内按 longPress→singleStart→repeat→doubleTimeout 处理；同一按键同一 tick 可产生多个 repeat，但不要无限循环：仅当 nextRepeatAt <= time 时产生一次并把 nextRepeatAt 推进 interval，若仍 <= time 继续，但上限 100 次：
  - longPress 截止：holdMode == .longHold → holdActive=true，返回 holdStart(button,.longPress)；repeatLong → longFired=true，fire(button,.longPress)，repeating=true，nextRepeatAt=time+repeatInterval；once → longFired=true，fire(button,.longPress)。
  - singleStart 截止（repeatSingle+recognizesDouble 或 singleHold+recognizesDouble）：repeatSingle → fire(.singleClick)，若仍 pressed，repeating=true，nextRepeatAt=time+repeatInterval，否则清状态；singleHold → 若仍 pressed，holdActive=true 并产生 holdStart(.singleClick)，否则清状态。
  - doubleTimeout 截止（waitingForDouble 且 !pressed）：清状态；fire(.singleClick)。
  - repeat 截止（repeating && pressed）：触发 trigger（repeatSingle→.singleClick，repeatLong→.longPress），nextRepeatAt += repeatInterval。
- reset()：对所有 holdActive 产生 holdEnd，清空状态，返回事件。
- nextDeadline：所有未完成状态中最早的截止时间；isIdle：无状态。

### 3.3 ATVVProtocol.swift
```swift
import Foundation

public enum BluetoothVoiceStopReason: String {
    case remoteRelease = "remote_release"
    case remoteTimeout = "remote_timeout"
}

public enum ATVVProtocol {
    public static let serviceUUID = "AB5E0001-5A21-4F05-BC7D-AF01F617B664"
    public static let transmitUUID = "AB5E0002-5A21-4F05-BC7D-AF01F617B664"
    public static let audioUUID = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"
    public static let controlUUID = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"
    public static let getCapabilitiesV10 = Data([0x0A, 0x01, 0x00, 0x00, 0x03, 0x03])
    public static func microphoneOpen(version: UInt16, codec: UInt8) -> Data
    public static func microphoneClose(version: UInt16, sessionID: UInt8) -> Data
    public static func microphoneExtend(version: UInt16, sessionID: UInt8) -> Data?
    public static func supportsAudio(sampleRate: Double) -> Bool
    public static func voiceStopReason(for bytes: [UInt8]) -> BluetoothVoiceStopReason
}

public struct ATVVCapabilities: Equatable {
    public let version: UInt16
    public let codecs: UInt8
    public let interaction: UInt8
    public let frameSize: Int
    public let selectedCodec: UInt8
    public let sampleRate: Double
    public init(version: UInt16, codecs: UInt8, interaction: UInt8, frameSize: Int, selectedCodec: UInt8, sampleRate: Double)
    public static func parse(_ data: Data) -> ATVVCapabilities?
}

public final class IMAADPCMDecoder {
    public private(set) var predictor: Int
    public private(set) var stepIndex: Int
    public var lowNibbleFirst: Bool
    public init()
    public func reset(predictor: Int = 0, stepIndex: Int = 0)
    public func decode(_ data: Data) -> [Int16]
}

public enum PCMPostprocessor {
    public static func process(_ input: [Int16], gainDB: Double) -> [Int16]
}

public struct FrameAccumulator {
    public private(set) var pending: Data
    public init()
    public mutating func append(_ data: Data, frameSize: Int) -> [Data]
    public mutating func reset()
}
```
- ADPCM 步长表/索引表使用标准 IMA/DVI ADPCM：步长表 89 项 [7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767]；索引表 [-1,-1,-1,-1,2,4,6,8]；predictor clamp -32768...32767；stepIndex clamp 0...88。
- decode：默认先高半字节后低半字节；lowNibbleFirst=true 时先低后高。返回每个半字节一个 Int16。
- PCMPostprocessor：3 点平滑（首尾不变，中间 (prev + 2*cur + next)>>2）；gainDB clamp -24...24；非有限值按 0；缩放后 round 并 clamp Int16。
- microphoneOpen：version >= 0x0100 → [0x0C, 0x00]；否则 [0x0C, 0x00, codec]。
- microphoneClose：version >= 0x0100 → [0x0D, sessionID]；否则 [0x0D]。
- microphoneExtend：version >= 0x0100 → [0x0E, sessionID]；否则 nil。
- voiceStopReason：bytes.count>=2 且 bytes[1]==0x08 → .remoteTimeout，否则 .remoteRelease。

### 3.4 VoiceInputModel.swift
```swift
import Foundation

public enum VoiceKeyMode: String, CaseIterable, Codable, Identifiable {
    case function = "fn", leftCommand = "left_command", rightCommand = "right_command", leftOption = "left_option", rightOption = "right_option"
    public var id: String { rawValue }
    public var keyCode: UInt16 { get } // 63,55,54,58,61
    public var eventFlagsRawValue: UInt64 { get } // 见下
    public var displayName: String { get } // Fn/地球键、左 Command、右 Command、左 Option、右 Option
    public var requiresAccessibility: Bool { get } // != .function
    public var usesHardwareMapping: Bool { get } // == .function
}

public enum VoiceInputTool: String, CaseIterable, Codable, Identifiable {
    case vokie, typeless, other
    public var id: String { rawValue }
    public var displayName: String { get } // Vokie / Typeless / 其他
    public var requiresFunctionTap: Bool { get } // typeless
}

public enum VoiceInputMode: String, CaseIterable, Codable, Identifiable {
    case dictation, translate, ask, custom
    public var id: String { rawValue }
    public var displayName: String { get } // 听写/翻译/提问/自定义
}

public struct VoiceTriggerPlan: Equatable {
    public let startShortcut: RemoteKeyShortcut?
    public let stopsWithFunctionKey: Bool
    public let requiresFunctionTap: Bool
    public static let hold: VoiceTriggerPlan
}

public enum VoiceDriverMode: String, CaseIterable, Codable, Identifiable {
    case existing // BlackHole / MiRemoteV
    case bundled  // OrangeBeamAudio.driver
    public var id: String { rawValue }
    public var displayName: String { get }
    public var shortName: String { get }
}

public struct VoiceInputSettings: Codable, Equatable {
    public var enabled: Bool
    public var tool: VoiceInputTool
    public var mode: VoiceInputMode
    public var customStartShortcut: RemoteKeyShortcut?
    public var voiceKeyMode: VoiceKeyMode
    public var driverMode: VoiceDriverMode
    public var deviceUID: String
    public var outputLevelPercent: Int
    public var autoSwitchInputSource: Bool
    public var targetInputSourceID: String
    public init(enabled: Bool = true, tool: VoiceInputTool = .other, mode: VoiceInputMode = .dictation, customStartShortcut: RemoteKeyShortcut? = nil, voiceKeyMode: VoiceKeyMode = .function, deviceUID: String = "", outputLevelPercent: Int = 100, autoSwitchInputSource: Bool = false, targetInputSourceID: String = "", driverMode: VoiceDriverMode = .existing)
    public static let defaultSettings: VoiceInputSettings
    public func jsonData() -> Data
    public static func parse(_ data: Data) -> VoiceInputSettings // 失败返回 defaultSettings
    public var requiresFunctionTap: Bool { get } // tool == .typeless && voiceKeyMode == .function
    public var triggerPlan: VoiceTriggerPlan { get }
    public var needsNeutralVoiceKey: Bool { get } // requiresFunctionTap || voiceKeyMode != .function
}

public enum VoiceShortcuts {
    public static let fnTap = RemoteKeyShortcut(keyCode: 63, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "fn")
    public static let typelessTranslateStart = RemoteKeyShortcut(keyCode: 56, modifierFlagsRawValue: RemoteModifier.function | RemoteModifier.shift, keyLabel: "Shift")
    public static let typelessAskStart = RemoteKeyShortcut(keyCode: 49, modifierFlagsRawValue: RemoteModifier.function, keyLabel: "Space")
}
```
- eventFlagsRawValue：function = 0x800000；leftCommand = 0x100000 | 0x8；rightCommand = 0x100000 | 0x10；leftOption = 0x80000 | 0x20；rightOption = 0x80000 | 0x40。
- outputLevelPercent 默认 100，clamp 0...1000。
- driverMode 默认 .existing；旧版 `voice-input.json` 缺少 driverMode 时按 .existing 解码，不能因此重置其他字段。
- triggerPlan：
  - 若 tool == .typeless 且 voiceKeyMode == .function：
    - dictation：startShortcut = nil, stopsWithFunctionKey = true, requiresFunctionTap = true
    - translate：startShortcut = .typelessTranslateStart, stopsWithFunctionKey = true, requiresFunctionTap = true
    - ask：startShortcut = .typelessAskStart, stopsWithFunctionKey = true, requiresFunctionTap = true
    - custom：startShortcut = customStartShortcut, stopsWithFunctionKey = (customStartShortcut?.modifierFlagsRawValue 含 function) ?? true, requiresFunctionTap = true
  - 其他：.hold（startShortcut=nil, stopsWithFunctionKey=false, requiresFunctionTap=false）。
- parse 对未知字段宽容；JSON 解码失败返回 defaultSettings。

### 3.5 HIDMappingModel.swift
```swift
import Foundation

public struct HIDUsageMapping: Equatable, Codable {
    public static let sourceKey = "HIDKeyboardModifierMappingSrc"
    public static let destinationKey = "HIDKeyboardModifierMappingDst"
    public let source: UInt64
    public let destination: UInt64
    public init(source: UInt64, destination: UInt64)
    public init?(property: [String: NSNumber])
    public var property: [String: NSNumber] { get }
}

public enum XiaomiHIDMappingPolicy {
    public static let vendorID = 0x2717
    public static let productID = 0x32B8
    public static let voiceSource: UInt64 = 0x0000_0007_0000_003E
    public static let fnDestination: UInt64 = 0x0000_00FF_0000_0003
    public static let powerSource: UInt64 = 0x0000_0007_0000_0066
    public static let f20Destination: UInt64 = 0x0000_0007_0000_006F
    public static let neutralizedSources: [UInt64] // 0x35,0x80,0x81,0x28,0x4A,0x4F,0x50,0x51,0x52,0x65
    public static func ownedSources(customMappingEnabled: Bool, voiceMappingEnabled: Bool) -> Set<UInt64>
    public static func desiredMappings(existing: [HIDUsageMapping], customMappingEnabled: Bool, voiceMappingEnabled: Bool, voiceKeyMode: VoiceKeyMode, functionTapEnabled: Bool) -> [HIDUsageMapping]
    public static func restoring(current: [HIDUsageMapping], originals: [HIDUsageMapping], ownedSources: Set<UInt64>) -> [HIDUsageMapping]
}

public struct XiaomiHIDRecoveryRecord: Codable, Equatable {
    public var bootSession: String
    public var originalsByRegistryID: [String: [HIDUsageMapping]]
    public var ownedSources: [UInt64]? // 当前由本程序接管的 sources；nil 时从 originalsByRegistryID 推导
    public init(bootSession: String, originalsByRegistryID: [String: [HIDUsageMapping]] = [:], ownedSources: [UInt64]? = nil)
}
```
- ownedSources：voiceMappingEnabled 时含 voiceSource；customMappingEnabled 时含 neutralizedSources + powerSource；否则空。
- desiredMappings：保留 existing 中 source 不属于 owned 的项（保持顺序）；然后按固定顺序追加：
  - voiceMappingEnabled：voiceSource → (functionTapEnabled || voiceKeyMode != .function) ? 0 : fnDestination
  - customMappingEnabled：neutralizedSources 每个 → 0；powerSource → f20Destination
- restoring：current 中 source 不属于 owned 的项 + originals 中 source 属于 owned 的项（保持 originals 顺序）。若 originals 没有某 owned source 的条目，则该 source 不写回（即删除我们的映射）。

## 4. OrangeBeamApp 契约

### 4.1 KeyboardInjector.swift
```swift
import AppKit
import ApplicationServices
import CoreGraphics
import OrangeBeamCore

final class KeyboardInjector {
    static func hasAccessibilityPermission() -> Bool // CGPreflightPostEventAccess()
    static func requestAccessibilityPermission() -> Bool // CGRequestPostEventAccess()
    func perform(_ action: RemoteAction)
    func beginHold(_ action: RemoteAction) -> RemoteHoldableKey?
    func endHold(_ key: RemoteHoldableKey)
    func performKeyShortcut(_ shortcut: RemoteKeyShortcut)
    func postKey(keyCode: UInt16, flags: UInt64, down: Bool)
    func postMediaKey(_ key: MediaKey)
    func postMouseMove(dx: Int, dy: Int)
    func postScroll(lines: Int)
    func postContextMenu()
    func focusFrontmostInput()
    func openApplication(bundleID: String)
    func toggleDarkMode()
}
```
- perform 使用 remoteActionPlan(for:)；.keyShortcut → down/up；.mediaKey → postMediaKey；.openApplication → openApplication；.focusInput → focusFrontmostInput；.toggleDarkMode → toggleDarkMode；.mouseMove → postMouseMove；.scroll → postScroll；.contextMenu → postContextMenu；.none 无操作；.unsupported 记录日志。
- postKey：CGEventSource(stateID: .hidSystemState)，CGEvent(keyboardEventSource:virtualKey:keyDown:)，event.flags = CGEventFlags(rawValue: flags)，post(tap: .cghidEventTap)。
- postMediaKey：NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: (key.rawValue << 16) | (0x0A << 8), data2: -1) 转 CGEvent 发送 keyDown，再以 0x0B 发送 keyUp。
- postMouseMove：取 CGEvent(source: nil)?.location 当前坐标，加上 dx/dy，post 一个 mouseMoved 事件（CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: newLocation, mouseButton: .left)）。
- postScroll：CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(lines), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)。
- postContextMenu：当前位置 rightMouseDown + rightMouseUp。
- beginHold：action.holdableKey 存在则 postKey down 并返回 key；否则 nil。endHold：postKey up。
- focusFrontmostInput：NSWorkspace.shared.frontmostApplication → pid；AXUIElementCreateApplication(pid)；读取 kAXFocusedWindowAttribute；广度优先搜索子元素（深度<=8），role 为 AXTextArea/AXTextField/AXComboBox 且 AXEnabled 为 true；对第一个匹配项 AXUIElementSetAttributeValue(kAXFocusedAttribute, kCFBooleanTrue)；找不到则尝试 focused UI element 设置。无辅助功能权限时直接返回。
- openApplication：NSWorkspace.shared.urlForApplication(withBundleIdentifier:)；找到后 openApplication(at:configuration:)（macOS 10.15+）。
- toggleDarkMode：NSAppleScript(source: "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")?.executeAndReturnError(nil)。
- 所有失败只 logStandardError，不抛错。

### 4.2 VirtualAudioOutput.swift
```swift
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

struct AudioOutputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum VirtualAudioOutputError: Error, CustomStringConvertible {
    case noDevice
    case configureFailed(String)
    case engineStartFailed(String)
    var description: String { get }
}

final class VirtualAudioOutput {
    static func outputDevices() -> [AudioOutputDevice]
    static func preferredDevice(from devices: [AudioOutputDevice]) -> AudioOutputDevice?
    var levelPercent: Int // clamp 0...1000，默认 100
    var isReady: Bool { get }
    func configure(deviceID: AudioDeviceID) throws
    func enqueue(samples: [Int16])
    func playTestTone(duration: Double = 1.0)
    func endSession(completion: @escaping () -> Void)
    func stop()
}
```
- outputDevices：枚举 kAudioObjectSystemObject 所有设备；保留有输出流的设备（kAudioDevicePropertyStreams scope output 大小 > 0）；读取 kAudioDevicePropertyDeviceUID 与 kAudioObjectPropertyName；按 name 排序。
- preferredDevice：先匹配 uid == "MiRemoteV2ch_UID" 或 name == "MiRemoteV 2ch"；再匹配 uid == "BlackHole2ch_UID" 或 name == "BlackHole 2ch"；否则 nil。
- configure：停止旧 engine；新建 AVAudioEngine + AVAudioPlayerNode；format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!；attach/connect(player, to: mainMixerNode, format: format)；设置 outputNode.audioUnit 的 kAudioOutputUnitProperty_CurrentDevice（scope global）为 deviceID；prepare/start/play；失败抛错。
- enqueue：未 ready 直接 return；Int16 → Float32（/32768.0 * scale，scale = levelPercent/100.0，clamp -1...1）；创建 AVAudioPCMBuffer，frameLength；scheduleBuffer；用完成回调跟踪未完成 buffer 数量（主队列更新）。
- endSession：未 ready 时主队列直接 completion；否则 schedule 一个 1 帧静音 buffer，completionCallbackType: .dataPlayedBack，回调后主队列调用 completion；同时启动 1.5 秒超时兜底；确保 completion 只调用一次。
- playTestTone：生成 duration 秒、16 kHz、440 Hz、振幅 0.25 的正弦 Int16 样本并 enqueue。
- stop：停止 player/engine，isReady=false，完成所有挂起的 endSession 回调。

### 4.3 XiaomiHIDMappingManager.swift
```swift
import Foundation
import IOKit.hid
import IOKit.hidsystem

final class XiaomiHIDMappingManager {
    init(recoveryURL: URL?, logger: @escaping (String) -> Void = { logStandardError($0) })
    var isApplied: Bool { get }
    func apply(customMappingEnabled: Bool, voiceMappingEnabled: Bool, voiceKeyMode: VoiceKeyMode, functionTapEnabled: Bool) -> Bool
    func restore()
    func recoverLeftovers()
    func serviceCount() -> Int
}
```
- 通过 IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault) 枚举 services；过滤 vendorID/productID（IOHIDServiceClientCopyProperty(kIOHIDVendorIDKey/kIOHIDProductIDKey)）；读取 registryID（IOHIDServiceClientGetRegistryID）与 locationID（可选）。
- 读取/写入 UserKeyMapping 属性（key = "UserKeyMapping" as CFString）：读为 [[String: NSNumber]]，映射为 [HIDUsageMapping]；写为 mappings.map(\.property) as CFArray，写入后读回校验。
- bootSession：sysctl kern.bootsessionuuid；不可用时返回 nil。
- recoverLeftovers：读 recoveryURL JSON；若 bootSession 不匹配当前则清除文件；否则对 registryID 匹配的服务恢复 originals 中 owned sources（用当前 ownedSources 推导？记录里 originalsByRegistryID 只存 owned sources；恢复时把当前中这些 source 的映射替换回 originals 中的条目）；成功后移除该 registryID 并写回文件。
- apply：先 recoverLeftovers（或合并已有记录）；枚举目标服务；若 0 个返回 false。对每个服务：
  - 读取 current；owned = XiaomiHIDMappingPolicy.ownedSources(...)
  - 若记录中无该 registryID 的 originals，则保存 current 中 source ∈ owned 的条目（保持顺序）；若已有记录，保留已有 originals 中仍 owned 的条目（不要把我们的映射当原始值）。
  - 先持久化记录再写。
  - desired = XiaomiHIDMappingPolicy.desiredMappings(...)
  - 写入并读回校验；全部成功 isApplied=true；任一失败则回滚已写服务并返回 false。
- restore：对当前服务读 current，用记录中 originals 与 owned 计算 restoring，写入并读回；成功后清空记录文件与 isApplied。
- 所有写入前必须检查 Input Monitoring（IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == granted）？不必须，但失败时返回 false 并记录日志。
- 日志不要输出设备名称/序列号；只输出计数与错误。

### 4.4 XiaomiHIDMonitor.swift
```swift
import Foundation
import IOKit.hid
import OrangeBeamCore

enum XiaomiHIDConnectionState: Equatable {
    case stopped
    case waiting
    case connected(name: String)
    case failed(String)
}

protocol XiaomiHIDMonitorDelegate: AnyObject {
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didChange state: XiaomiHIDConnectionState)
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didPress button: XiaomiButton)
    func xiaomiMonitor(_ monitor: XiaomiHIDMonitor, didRelease button: XiaomiButton)
    func xiaomiMonitorVoiceKey(_ monitor: XiaomiHIDMonitor, pressed: Bool)
}

final class XiaomiHIDMonitor {
    weak var delegate: XiaomiHIDMonitorDelegate?
    var seizeEnabled: Bool
    init()
    func start()
    func stop()
    func setSeizeEnabled(_ enabled: Bool)
    var isConnected: Bool { get }
    var deviceName: String? { get }
}
```
- IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone)；matching = [kIOHIDVendorIDKey: 0x2717, kIOHIDProductIDKey: 0x32B8]；注册 device matching/removal/input report 回调；Schedule 到 CFRunLoopGetMain()，commonModes；IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone)。
- 设备匹配：保存 IOHIDDevice；若 seizeEnabled 先尝试 IOHIDDeviceOpen(device, kIOHIDOptionsTypeSeizeDevice)，失败回退 kIOHIDOptionsTypeNone；成功则 state = .connected(name: 产品名 ?? "小米遥控器")；失败 state = .failed(错误描述)。
- 输入报告回调：读取 reportID 与 report bytes（注意长度），调用 RemoteHIDReportParser.usages；与 activeUsages 比较得到 pressed/released。
  - 对 pressed：若 XiaomiVoiceUsage.isVoiceUsage(usage) → delegate.xiaomiMonitorVoiceKey(true)；否则若 let button = XiaomiButton.usageMap[usage] → delegate.didPress(button)。
  - 对 released：同理 voiceKey(false) / didRelease(button)。
  - 更新 activeUsages。
  - 回调可能不在主线程？Schedule 在主 run loop，所以就在主线程；若不确定，用 DispatchQueue.main.async 派发 delegate。
- 设备移除：关闭 device（IOHIDDeviceClose），清 activeUsages，state = .waiting。
- setSeizeEnabled：值变化且正在运行 → stop(); start() 重新打开（保持 delegate）。
- stop：取消 schedule，关闭 device，IOHIDManagerClose，state = .stopped。
- 启动前检查输入监控权限：IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != granted → state = .failed("输入监控未授权")，不打开 manager。

### 4.5 XiaomiRemoteCoordinator.swift
```swift
import Foundation
import OrangeBeamCore

protocol XiaomiRemoteCoordinatorDelegate: AnyObject {
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeStatus status: String)
    func xiaomiCoordinator(_ coordinator: XiaomiRemoteCoordinator, didChangeConnection connected: Bool)
}

final class XiaomiRemoteCoordinator: NSObject, XiaomiHIDMonitorDelegate {
    weak var delegate: XiaomiRemoteCoordinatorDelegate?
    var onVoiceKey: ((Bool) -> Void)?
    private(set) var settings: XiaomiRemoteSettings
    init(settings: XiaomiRemoteSettings, recoveryURL: URL?)
    func start()
    func stop()
    func update(settings: XiaomiRemoteSettings)
    func updateVoiceMapping(voiceKeyMode: VoiceKeyMode, voiceEnabled: Bool, functionTapEnabled: Bool)
    var isConnected: Bool { get }
    var statusText: String { get }
}
```
- 组合：XiaomiHIDMonitor、KeyboardInjector、XiaomiHIDMappingManager、ButtonGestureEngine。
- start：delegate 设置；mappingManager.recoverLeftovers()；applyMapping()；monitor.seizeEnabled = settings.enabled；monitor.start()。
- applyMapping：mappingManager.apply(customMappingEnabled: settings.enabled, voiceMappingEnabled: voiceEnabled, voiceKeyMode: voiceKeyMode, functionTapEnabled: functionTapEnabled)。
- update(settings)：normalized；monitor.setSeizeEnabled(settings.enabled)；applyMapping()；若禁用：releaseAllHolds()；engine.reset() 事件处理；status 更新。
- updateVoiceMapping：更新字段并 applyMapping()。
- monitor 回调：
  - didChange：state → 更新 statusText；connected 时 delegate connection true；断开时 releaseAllHolds、engine.reset()、delegate false。
  - didPress：guard settings.enabled；events = engine.press(button, at: now, binding: settings.profile.binding(for: button), timing: timing)；process(events)；scheduleTick()。
  - didRelease：guard settings.enabled；events = engine.release(...)；process；scheduleTick()。
  - voiceKey：onVoiceKey?(pressed)（无论 settings.enabled）。
- timing：double = profile.doubleClickMilliseconds/1000，long = ...，repeat = ...。
- process(events)：.fire → injector.perform(binding.action(for: trigger))；.holdStart → if let key = injector.beginHold(action) { heldKeys[button] = key }；.holdEnd → if let key = heldKeys.removeValue(forKey: button) { injector.endHold(key) }。
- scheduleTick：取消旧 token；guard let deadline = engine.nextDeadline else return；delay = max(0, deadline - now)；DispatchQueue.main.asyncAfter；token 校验后 tick()。
- tick：events = engine.tick(at: now)；process；scheduleTick()。
- stop：monitor.stop()；engine.reset() 并 process；releaseAllHolds；mappingManager.restore()；delegate status。
- statusText：连接状态 + 映射状态（如 "已连接 · 按键映射已启用" / "等待小米遥控器" / "输入监控未授权" / "按键映射写入失败"）。

### 4.6 XiaomiBluetoothBridge.swift
```swift
import CoreBluetooth
import Foundation
import OrangeBeamCore

enum XiaomiBLEState: Equatable {
    case stopped
    case unavailable(String)
    case scanning
    case connecting
    case discovering
    case ready(name: String)
    case reconnecting
    case failed(String)
    var displayName: String { get } // 中文短状态
}

protocol XiaomiBluetoothBridgeDelegate: AnyObject {
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didChange state: XiaomiBLEState)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStartVoice sessionID: UInt8)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didStopVoice reason: BluetoothVoiceStopReason)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16])
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didUpdateBattery level: Int?)
    func xiaomiBLE(_ bridge: XiaomiBluetoothBridge, didIdentifyModel model: String?)
}

final class XiaomiBluetoothBridge: NSObject {
    weak var delegate: XiaomiBluetoothBridgeDelegate?
    private(set) var state: XiaomiBLEState
    var isReady: Bool { get }
    init(delegate: XiaomiBluetoothBridgeDelegate?)
    func start()
    func stop()
    func openMicrophone()
    func closeMicrophone()
}
```
- CBCentralManager(delegate: self, queue: .main)；state poweredOn → scanForPeripherals(withServices: [ATVV service UUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])；同时 retrieveConnectedPeripherals(withServices:) 尝试采用已连接设备。
- 发现设备：若名称匹配白名单（大小写不敏感：mi rc、xiaomi bluetooth remote 2、xiaomi bluetooth remote 2 pro、小米蓝牙语音遥控器、小米蓝牙遥控器2、小米蓝牙遥控器2 pro、arn9）或已连接候选 → 停止扫描并连接；否则忽略。若名称缺失，也允许连接一次，连接后读 DIS 型号验证。
- didConnect → discoverServices([ATVV, 180A, 180F])；discoverCharacteristics。
- ATVV service：找 transmit/audio/control；对 audio/control setNotifyValue(true)；两者 isNotifying 且 transmit 存在后写 capabilities request（ATVVProtocol.getCapabilitiesV10）。
- DIS 2A24：读取 UTF-8 字符串，delegate didIdentifyModel；若大写包含 RC001/RC003 接受；若为其他非空型号 → 断开并标记失败；若含 ARN9 → decoder.lowNibbleFirst = true。
- 电池 180F/2A19：读取并 delegate didUpdateBattery；可选 notify。
- Control notify：按 1.2 处理；0x0B 解析 capabilities，不支持 16k → 断开；0x04 设置 sessionID、startStreaming；0x00 stopStreaming(reason)；0x0A 设置 pendingSync（predictor/step）并 reset accumulator；0x08 可忽略。
- Audio notify：若未 streaming 且距上次 stop >= 0.3s 可隐式 startStreaming；append 到 accumulator；每帧：若 pendingSync 则 decoder.reset(predictor, stepIndex) 并清除；decoder.decode → PCMPostprocessor.process(decoded, gainDB: 0) → delegate didDecode。
- startStreaming：reset accumulator、pendingSync=nil、decoder.reset()、streaming=true、delegate didStartVoice(sessionID)。
- stopStreaming(reason)：guard streaming；streaming=false；microphoneOpened=false；reset accumulator/pendingSync；delegate didStopVoice(reason)。
- openMicrophone：guard state ready && !microphoneOpened；写 ATVVProtocol.microphoneOpen(version:codec:)；成功则 microphoneOpened=true。
- closeMicrophone：guard microphoneOpened || streaming；写 microphoneClose(version:sessionID:)；microphoneOpened=false。
- 写 Transmit：若 characteristic.properties 含 .writeWithoutResponse 且 peripheral.canSendWriteWithoutResponse → .withoutResponse，否则 .withResponse；直接 peripheral.writeValue。
- 断开：reset session；state = .reconnecting；2 秒后重连（scan 或直接 connect 已知 peripheral）；stop 后不再重连。
- 监听 NSWorkspace.didWakeNotification：若未 ready 且正在运行 → 重新开始扫描/连接。
- 状态变化必须 delegate didChange。
- 注意：CBCentralManagerDelegate 的 centralManagerDidUpdateState；.unauthorized → .unavailable("蓝牙权限未授权")；.poweredOff → .unavailable("蓝牙已关闭")；.unsupported → .unavailable("不支持蓝牙")；.resetting → 重新开始。
- 名称过滤：广播名可能不在白名单但型号正确；若名称非空且不在白名单，先连接读 DIS 验证，验证失败断开。为了减少误连，扫描时若名称非空且明显不匹配（不含 xiaomi/mi rc/arn9/小米）可忽略；空名允许连接。
- 不要在日志/状态里输出蓝牙地址或 UUID。

### 4.7 InputSourceSwitcher.swift
```swift
import Carbon
import Foundation

struct VoiceInputSource: Identifiable, Equatable {
    let id: String
    let name: String
}

enum InputSourceSwitcher {
    static func enabledInputSources() -> [VoiceInputSource]
    static func currentInputSourceID() -> String?
    static func selectInputSource(id: String) -> Bool
    static func restoreInputSource(id: String) -> Bool
}
```
- enabledInputSources：TISCreateInputSourceList 使用属性 [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource, kTISPropertyInputSourceIsSelectCapable: true]，includeAllInstalled=false；读取 kTISPropertyInputSourceID 与 kTISPropertyLocalizedName；过滤空 ID；按 name 排序去重。
- currentInputSourceID：TISCopyCurrentKeyboardInputSource + kTISPropertyInputSourceID。
- select/restore：在 enabledInputSources 对应 source 中按 id 查找（或重新枚举），TISSelectInputSource == noErr。

### 4.8 VoiceInputCoordinator.swift
```swift
import AppKit
import Foundation
import OrangeBeamCore

protocol VoiceInputCoordinatorDelegate: AnyObject {
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeStatus status: String)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeDevices devices: [AudioOutputDevice], selectedUID: String?)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeInputSources sources: [VoiceInputSource], selectedID: String?)
    func voiceCoordinator(_ coordinator: VoiceInputCoordinator, didChangeBLE state: XiaomiBLEState)
}

final class VoiceInputCoordinator: NSObject, XiaomiBluetoothBridgeDelegate {
    weak var delegate: VoiceInputCoordinatorDelegate?
    var onMappingNeedsUpdate: (() -> Void)?
    var onSettingsChanged: ((VoiceInputSettings) -> Void)?
    private(set) var settings: VoiceInputSettings
    private(set) var audioDevices: [AudioOutputDevice]
    private(set) var inputSources: [VoiceInputSource]
    init(settings: VoiceInputSettings)
    func start()
    func stop()
    func update(settings: VoiceInputSettings)
    func handleVoiceKey(pressed: Bool)
    func refreshAudioDevices()
    func selectAudioDevice(uid: String)
    func playTestTone()
    func refreshInputSources()
    var statusText: String { get }
    var bleState: XiaomiBLEState { get }
}
```
行为：
- 持有 XiaomiBluetoothBridge、VirtualAudioOutput、KeyboardInjector。
- start：若 settings.enabled 启动 bridge；refreshAudioDevices()（自动选 preferred 并 configure）；refreshInputSources()。
- update(settings)：保存；audio.levelPercent = settings.outputLevelPercent；若 enabled 变化则启动/停止 bridge；若 deviceUID 变化则 configure；refreshAudioDevices 保持列表；onMappingNeedsUpdate?()；若 !enabled 则结束活动会话。
- refreshAudioDevices：devices = VirtualAudioOutput.outputDevices()；若 driverMode == .existing 且 deviceUID 为空/不在现有虚拟设备列表 → preferredDevice，更新 settings.deviceUID 并 onSettingsChanged?；按 driverMode 选择目标设备（existing: 所选 BlackHole/MiRemoteV；bundled: OrangeBeam 2ch）并 configure（失败则 status 记录错误）；delegate didChangeDevices。
- selectAudioDevice(uid)：仅在 driverMode == .existing 时生效；settings.deviceUID = uid；configure；delegate didChangeDevices；onSettingsChanged?(settings)。
- handleVoiceKey(pressed)：
  - guard settings.enabled else return。
  - pressed：
    - guard !sessionActive；guard bridge.isReady else { updateStatus("蓝牙未就绪"); return }
    - guard audio.isReady || configure 成功 else { updateStatus("虚拟音频设备未就绪"); return }
    - 若 settings.voiceKeyMode.requiresAccessibility && !KeyboardInjector.hasAccessibilityPermission() → updateStatus("需要辅助功能权限"); return
    - sessionActive=true；sessionGeneration += 1；currentGeneration=sessionGeneration
    - 输入源：若 settings.autoSwitchInputSource，previousInputSourceID = currentInputSourceID()；若 target 非空且 != current → selectInputSource(target)
    - plan = settings.triggerPlan
    - 若 plan.requiresFunctionTap：
        - 若 let start = plan.startShortcut { injector.performKeyShortcut(start) } else { injector.performKeyShortcut(VoiceShortcuts.fnTap) }
      else if settings.voiceKeyMode != .function：
        - injector.postKey(keyCode: settings.voiceKeyMode.keyCode, flags: settings.voiceKeyMode.eventFlagsRawValue, down: true)
      // function 模式由硬件 F5→Fn 映射处理
    - bridge.openMicrophone()
    - updateStatus("正在收音")
  - released：
    - guard sessionActive else return
    - bridge.closeMicrophone()
    - 启动 0.8 秒超时：若未收到 didStopVoice 则 finishSession()
- bridge didStopVoice：若 sessionActive → finishSession()。
- 按下时保存本次会话快照（plan、voiceKeyMode、previousInputSourceID）。
- finishSession()：
  - guard sessionActive；sessionActive=false；取消超时；进入 draining（排空期间忽略新的按下）
  - audio.endSession { [weak self] in 主队列：completeSession(snapshot) }
- completeSession(snapshot)：
  - releaseVoiceKeys(snapshot)；restoreInputSource(previous: snapshot.previousInputSourceID)；draining=false；updateStatus("已停止")
- releaseVoiceKeys(snapshot)：
  - 若 snapshot.plan.requiresFunctionTap：injector.performKeyShortcut(VoiceShortcuts.fnTap)（结束 Fn 点按）
  - 否则若 snapshot.voiceKeyMode != .function：injector.postKey(keyCode:..., flags:..., down: false)
  - function 模式不注入
- bridge didChange：delegate didChangeBLE；若 state 非 ready 且 sessionActive → finishSession()（会 release keys）；更新状态。
- bridge didDecode：audio.enqueue(samples:)
- playTestTone：确保 audio configure；audio.playTestTone()。
- refreshInputSources：inputSources = InputSourceSwitcher.enabledInputSources()；delegate didChangeInputSources(sources, settings.targetInputSourceID)。
- statusText：如 "蓝牙：已连接 · 驱动：现有驱动 · 音频已就绪 · 语音键：Fn/地球键"；错误时包含错误信息（自带驱动缺失时提示“橙现音频驱动未安装或尚未加载”）。
- stop：取消超时；若 sessionActive 释放按键/恢复输入源；bridge.stop()；audio.stop()；delegate 状态。
- 注意：bridge delegate 回调在主队列（CBCentralManager queue .main）。

### 4.9 XiaomiPanelView.swift
```swift
import AppKit
import OrangeBeamCore

protocol XiaomiPanelDelegate: AnyObject {
    func xiaomiPanelEnabledChanged(_ enabled: Bool)
    func xiaomiPanelProfileChanged(_ profile: XiaomiRemoteProfile)
    func xiaomiPanelResetDefaults()
    func xiaomiPanelOpenVoiceSettings()
}

final class XiaomiPanelView: NSView {
    weak var delegate: XiaomiPanelDelegate?
    init(settings: XiaomiRemoteSettings, delegate: XiaomiPanelDelegate?)
    func apply(settings: XiaomiRemoteSettings)
    func setStatus(_ text: String)
}
```
- 布局：垂直 NSStackView，宽 440，spacing 10，edgeInsets 0。控件：
  - 标题 label "小米遥控器"
  - checkbox "启用小米遥控器按键映射"
  - 状态 label（toolTip 同文本，固定宽 440，lineBreakMode .byTruncatingTail，height 20）
  - 行：label "双击间隔"，NSStepper（50...500 step 50）+ 值 label "300 ms"
  - 行：label "长按阈值"，NSStepper（300...1000 step 50）+ 值 label "550 ms"
  - 行：button "编辑按键映射…"（打开 XiaomiMappingEditorWindowController）、button "恢复默认"
  - 说明 label："映射启用时会独占小米遥控器并中和原生按键；语音键在「语音输入」分页设置；退出或关闭映射时恢复。"
- 点击 checkbox → delegate.xiaomiPanelEnabledChanged。
- 点击 stepper → 更新本地 profile 的 double/long，delegate.xiaomiPanelProfileChanged(profile)。
- 点击恢复默认 → delegate.xiaomiPanelResetDefaults()。
- 编辑窗口（XiaomiMappingEditor.swift）：NSWindow 960x740，视觉化画布（XiaomiMappingCanvasView，940x640）：
  - 中间显示真实小米遥控器图片（RC001/RC003 真机图，按 BLE 识别型号选择，默认 RC001）；12 个按键按图片上的位置命中，点击按键选中对应卡片。
  - 左右两侧为 12 个按键卡片 + 右侧顶部「语音键」卡片；每张卡片显示按键名、按住胶囊、单击/双击/长按三个动作格子（动作摘要：无、快捷键、应用名、鼠标距离或动作名）；选中卡片高亮，连线指向对应按键。
  - 点击动作格子打开「编辑动作」sheet：左侧分类列表（RemoteActionCategory），右侧动作列表（按分类过滤，基础含「无操作」）；底部详情区按动作类型显示说明、录制快捷键、选择应用或鼠标距离；保存/取消。快捷键录制用本地 keyDown 监听，Esc 取消录制；未录制快捷键或未选应用时保存禁用。
  - 点击「按住」胶囊打开「按住行为」sheet：5 个单选项 + 说明，保存/取消。
  - 点击「语音键」卡片或小米遥控器右上角语音键 → delegate.xiaomiPanelOpenVoiceSettings()（AppController 切到语音输入分页）。
  - 顶部「恢复默认」（确认后恢复 .defaultProfile）、「完成」；底部显示操作提示与双击/长按阈值。
  - 每次保存更新 profile.bindings[button.rawValue] 并调用 delegate.xiaomiPanelProfileChanged(profile)。
- apply(settings)：更新 checkbox、steppers、值 label、编辑窗口 profile（若打开）。
- setStatus：更新状态 label。

### 4.10 VoicePanelView.swift
```swift
import AppKit
import OrangeBeamCore

protocol VoicePanelDelegate: AnyObject {
    func voicePanelSettingsChanged(_ settings: VoiceInputSettings)
    func voicePanelRefreshDevices()
    func voicePanelRefreshInputSources()
    func voicePanelTestTone()
}

final class VoicePanelView: NSView {
    weak var delegate: VoicePanelDelegate?
    init(settings: VoiceInputSettings, delegate: VoicePanelDelegate?)
    func apply(settings: VoiceInputSettings)
    func setStatus(_ text: String)
    func setDevices(_ devices: [AudioOutputDevice], selectedUID: String?)
    func setInputSources(_ sources: [VoiceInputSource], selectedID: String?)
}
```
- 布局：垂直 NSStackView，宽 440，spacing 12。控件：
  - 标题 "语音输入"
  - checkbox "启用语音输入"
  - 行：label "语音工具"，popup（VoiceInputTool.allCases displayName）
  - 行：label "识别模式"，popup（VoiceInputMode.allCases displayName）
  - 行：label "语音触发键"，popup（VoiceKeyMode.allCases displayName）
  - 行：label "虚拟音频设备"，popup（设备名称）+ button "刷新"
  - 行：button "发送 1 秒测试音"
  - checkbox "语音期间自动切换输入法"
  - 行：label "目标输入法"，popup（输入法名称）
  - 状态 label（固定宽 440，toolTip 同文本，height 20，truncatingTail）
  - 行：label "测试输入框"，NSTextField（宽 280，可编辑，placeholder "按住语音键说话，松开后检查文字"）
- 所有控件变化更新本地 settings 并 delegate.voicePanelSettingsChanged(settings)。
- 设备 popup 选择更新 settings.deviceUID；输入法 popup 更新 settings.targetInputSourceID。
- 工具/模式/触发键变化：更新 settings；若 tool == .typeless 且 voiceKeyMode != .function，仍允许；不弹窗。
- apply(settings)：更新所有控件选中项/文本；设备/输入法列表由 setDevices/setInputSources 更新。
- setDevices：重建设备 popup（标题用 name，选中 selectedUID 对应项；若 selectedUID 为空选第一项）；不触发 delegate。
- setInputSources：重建输入法 popup（第一项 "不切换" 代表空 target；其余 name；选中 selectedID）。
- setStatus：更新状态 label。

### 4.9 AudioDriverInstaller.swift 与 OrangeBeamAudio.driver
- 自带驱动是独立的 AudioServerPlugIn C 实现，位于 `driver/OrangeBeamAudio/OrangeBeamAudio.c`，MIT 许可；不复制 BlackHole / MiRemoteV / remote-mic-app 代码。
- 设备 UID `OrangeBeam2ch_UID`、名称 `OrangeBeam 2ch`；固定 48 kHz、双声道、32-bit float 交织 PCM；输出流写入环形缓冲，输入流读取同一缓冲。
- 只实现 `ReadInput` 与 `WriteMix`；设备时钟使用 `mach_absolute_time()` 锚点；`kAudioDevicePropertyZeroTimeStampPeriod = 16384`；环形缓冲 16384 帧，读取端把积压限制在 2048 帧或两个 IO 缓冲以内。
- `scripts/build-audio-driver.sh` 构建并 ad-hoc/指定证书签名 `.driver`；`scripts/bundle.sh` 将驱动、安装/卸载脚本和 README 复制到 `Contents/Resources/AudioDriver/`。
- `AudioDriverInstaller`：
  - `sourceURL` 默认 `Bundle.main.resourceURL/AudioDriver/OrangeBeamAudio.driver`；`installedURL` 默认 `/Library/Audio/Plug-Ins/HAL/OrangeBeamAudio.driver`。
  - `isInstalled` 检查已安装目录与 Info.plist；`hasBundledDriver` 检查源包与可执行文件。
  - `install()` / `uninstall()` 在正式路径通过 `/usr/bin/osascript` 的 `do shell script ... with administrator privileges` 调用随包脚本；测试路径可注入 `useAdministrator: false`、`environment`（`ORANGE_BEAM_HAL_DIR`、`ORANGE_BEAM_SKIP_AUDIO_RESTART`）和 runner。
- `scripts/install-audio-driver.sh`：在临时目录复制并校验签名/Info.plist，备份旧驱动后原子替换；安装到 HAL 目录后尝试 `killall coreaudiod`，服务不存在或重启失败只提示、不把已完成操作报告为失败。
- `scripts/uninstall-audio-driver.sh`：移除驱动并同样尝试重启音频服务；重复卸载幂等。
- 测试：`driver/tests/driver_test.c`（属性/格式/IO 回环/上下溢/零时间戳）、`driver/tests/plugin_load_test.c`（CFPlugIn 工厂与 QueryInterface）、`AudioDriverInstallerTests`（临时 HAL 目录安装/卸载/管理员参数）。

## 5. 集成契约

### 5.1 AppStorage.swift 新增
```swift
static var xiaomiSettingsURL: URL? // supportDir("Orange Beam")/xiaomi-remote.json
static var voiceSettingsURL: URL? // voice-input.json
static var xiaomiHIDRecoveryURL: URL? // xiaomi-hid-recovery.json
static func loadXiaomiSettings() -> XiaomiRemoteSettings
static func saveXiaomiSettings(_ settings: XiaomiRemoteSettings) throws
static func loadVoiceSettings() -> VoiceInputSettings
static func saveVoiceSettings(_ settings: VoiceInputSettings) throws
```
- load 文件不存在/损坏返回默认；save 先 createDirectory，再原子写。

### 5.2 InputAccess.swift 新增
```swift
import CoreBluetooth
func bluetoothGranted() -> Bool // CBManager.authorization == .allowedAlways
func requestBluetoothPermission() // _ = CBCentralManager(delegate: nil, queue: nil)
```

### 5.3 ControlPanel.swift
- `panelPermissions` 追加 `("蓝牙", "连接小米遥控器并接收语音", "Privacy_Bluetooth")`（第 4 项，slot 3）。
- `ControlPanel.init` 改为：
```swift
init(settings: Settings,
     xiaomi: XiaomiRemoteSettings = .defaultSettings,
     voice: VoiceInputSettings = .defaultSettings,
     xiaomiDelegate: XiaomiPanelDelegate? = nil,
     voiceDelegate: VoicePanelDelegate? = nil)
```
- 创建 `xiaomiPanel = XiaomiPanelView(settings: xiaomi, delegate: xiaomiDelegate)`、`voicePanel = VoicePanelView(settings: voice, delegate: voiceDelegate)`；tabSpecs 顺序为 `effects 演示特效`、`timers 计时`、`remote Spotlight`、`xiaomi 小米遥控器`、`voice 语音输入`、`system 系统与权限`；PANEL_TAB_HEIGHT 提高到 520。
- VoicePanelView 增加「音频驱动」popup（现有驱动/橙现自带驱动）、驱动状态 label 和操作按钮（安装驱动…/卸载驱动…/安装说明…）；`setVoiceDriverStatus(_:actionTitle:actionEnabled:)` 由 AppController 更新。
- 新增方法：
```swift
func applyXiaomi(_ settings: XiaomiRemoteSettings)
func applyVoice(_ settings: VoiceInputSettings)
func setXiaomiStatus(_ text: String)
func setVoiceStatus(_ text: String)
func setVoiceDevices(_ devices: [AudioOutputDevice], selectedUID: String?)
func setVoiceDriverStatus(_ text: String, actionTitle: String?, actionEnabled: Bool)
func setVoiceInputSources(_ sources: [VoiceInputSource], selectedID: String?)
func selectTab(identifier: String) // 选中指定 id 的分页并 show()
```
- `panelOpenPrivacy` 的 slot 3 由 AppController 处理；ControlPanel 只发 delegate 调用。
- XiaomiPanelDelegate.xiaomiPanelOpenVoiceSettings() 由 AppController 实现为 `panel?.selectTab(identifier: "voice")`。

### 5.4 AppController.swift
- 新增属性：
```swift
private var xiaomiSettings: XiaomiRemoteSettings
private var voiceSettings: VoiceInputSettings
private let xiaomi: XiaomiRemoteCoordinator
private let voice: VoiceInputCoordinator
```
- init：加载 AppStorage；创建 xiaomi（recoveryURL: AppStorage.xiaomiHIDRecoveryURL）与 voice；super.init 后设置 delegate 与回调：
  - xiaomi.delegate = self；voice.delegate = self
  - xiaomi.onVoiceKey = { [weak self] pressed in self?.voice.handleVoiceKey(pressed: pressed) }
  - voice.onMappingNeedsUpdate = { [weak self] in self?.applyVoiceMapping() }
  - voice.onSettingsChanged = { [weak self] settings in self?.voiceSettings = settings; try? AppStorage.saveVoiceSettings(settings); self?.applyVoiceMapping() }
- applicationDidFinishLaunching：xiaomi.start()；voice.start()；applyVoiceMapping()。
- applicationShouldTerminate：先 xiaomi.stop()；voice.stop()；再走原 remote 延迟逻辑。
- applicationWillTerminate：再调用 xiaomi.stop()、voice.stop()（幂等）。
- showControls：ControlPanel(settings: settings, xiaomi: xiaomiSettings, voice: voiceSettings, xiaomiDelegate: self, voiceDelegate: self)。
- refreshPanel：除原有外，调用 panel.setXiaomiStatus(xiaomi.statusText)、panel.setVoiceStatus(voice.statusText)、panel.setVoiceDevices(voice.audioDevices, selectedUID: voiceSettings.deviceUID)、panel.setVoiceInputSources(voice.inputSources, selectedID: voiceSettings.targetInputSourceID)。
- permissionGranted：slot 3 → bluetoothGranted()。
- panelOpenPrivacy：slot 3 → requestBluetoothPermission()；anchor 用 panelPermissions[slot].anchor。
- applyVoiceMapping()：xiaomi.updateVoiceMapping(voiceKeyMode: voiceSettings.voiceKeyMode, voiceEnabled: voiceSettings.enabled, functionTapEnabled: voiceSettings.requiresFunctionTap)。
- 实现 XiaomiPanelDelegate：
  - enabled changed → xiaomiSettings.enabled = enabled；save；xiaomi.update(settings:)；refreshPanel。
  - profile changed → xiaomiSettings.profile = profile.normalized()；save；xiaomi.update(settings:)。
  - reset → xiaomiSettings.profile = .defaultProfile；save；xiaomi.update(settings:)；panel?.applyXiaomi(xiaomiSettings)。
- 实现 VoicePanelDelegate：
  - settings changed → voiceSettings = settings；save；voice.update(settings:)；applyVoiceMapping()。
  - refresh devices → voice.refreshAudioDevices()
  - refresh input sources → voice.refreshInputSources()
  - test tone → voice.playTestTone()
  - driver action → existing 缺少驱动时打开 BlackHole 页面；bundled 未安装时异步调用 AudioDriverInstaller.install()，已安装时确认后调用 uninstall()；安装/卸载通过 osascript 管理员授权，完成后刷新设备并延迟重试检测。
- 实现 VoiceInputCoordinatorDelegate：
  - didChangeStatus → panel?.setVoiceStatus(status)
  - didChangeDevices → panel?.setVoiceDevices(devices, selectedUID: uid)；若 voiceSettings.deviceUID != uid 则更新并 save
  - didChangeInputSources → panel?.setVoiceInputSources(sources, selectedID: id)
  - didChangeBLE → 无额外（状态已包含）
- 实现 XiaomiRemoteCoordinatorDelegate：
  - didChangeStatus → panel?.setXiaomiStatus(status)
  - didChangeConnection → 可 refreshMenu()/refreshPanel
- 保存 helper：saveXiaomiSettings()/saveVoiceSettings() 复用现有 setMessage 错误提示风格。

### 5.5 Package.swift / Info.plist
- OrangeBeamAppKit linkerSettings 追加：CoreBluetooth、AVFoundation、AudioToolbox、CoreAudio、ApplicationServices。
- assets/Info.plist 追加：
  - NSBluetoothAlwaysUsageDescription = "连接小米遥控器并接收语音。"
  - NSAppleEventsUsageDescription = "切换系统浅色/深色外观。"
- README.md 追加“小米遥控器与语音输入”章节：说明需要已安装 BlackHole 2ch 或 MiRemoteV 2ch；权限输入监控/辅助功能/蓝牙；语音键 F5→Fn；默认按键表；clean-room 来源说明（不包含 remote-mic-app 代码）。

### 5.6 测试
- Core 测试函数名（在各自测试文件定义，main.swift 调用）：
  - runXiaomiRemoteModelTests()
  - runButtonGestureEngineTests()
  - runATVVProtocolTests()
  - runVoiceInputModelTests()
  - runHIDMappingModelTests()
- App 测试：更新 RenderQATests：expectedTabs 改为六项；requiredLabels 追加两项（小米遥控器页包含 "启用小米遥控器按键映射" 与 "编辑按键映射…"；语音输入页包含 "启用语音输入" 与 "语音触发键"）；permissions 数组改为四项；其余保持。
- 所有新增测试必须覆盖：12 键 usage、report 解析（含 7 字节去首字节、奇数长度 nil、reportID != 1 nil）、默认绑定、动作计划表（至少 15 项）、holdableKey、手势状态机（单击/双击/长按/repeatSingle/repeatLong/singleHold/longHold/reset/多键独立/时间边界）、ATVV caps 解析与命令字节、ADPCM 已知向量（可用简单全 0 帧检查预测值）、FrameAccumulator、PCM 平滑、VoiceKeyMode 标志、triggerPlan、HID desired/restoring/ownedSources。

## 6. 验证命令
- `swift build`
- `swift run OrangeBeamCoreTests`
- `swift run OrangeBeamAppTests`
- `sh scripts/bundle.sh`（仅集成后）
