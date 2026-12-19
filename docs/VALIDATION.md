# 验证记录

> 本文记录早期版本。Swift 版的使用方式和验证命令见 [README](../README.md)，历史实机结果只适用于当时的版本。

日期：2026-09-21。版本：1.0-beta.2（早期记录始于 0.2.0）。目标：macOS Apple Silicon，第一代 Spotlight，蓝牙优先并支持 USB。

**当前状态（更新于 2026-11-15）：** 第一代蓝牙 Spotlight 的聚光跟随、按住静止保持、松开隐藏，用户确认三项正常。蓝牙查询、电量、前进键和顶键通知采集成功；GUI 连接、断开、同进程重连和配置恢复已有实机证据。USB、连续放大和完整演示场景仍待验证。当前 69 项测试、Clippy 与格式检查通过；课堂倒计时的代码与自动测试已完成，实机与界面验收尚未执行（见文末 2026-11-15 一节）。以下按阶段保留排查记录，早期失败不是当前状态。

## 2026-09-22 蓝牙实机进展

- 实机枚举到 `046d:b503`，Bluetooth，五个集合：`0001:0001`、`0001:0002`、`0001:0006`、`000c:0001`、`ff43:0202`。
- 输入监控授权后仍出现 `IOHIDDeviceOpen 0xE00002C1`。检查 hidapi 2.6.7 源码确认，默认 feature 不包含 `macos-shared-device`，先前认为默认共享打开的注释有误。已显式调用 `set_open_exclusive(false)`。
- 修复后，设备输入接口成功打开，2 秒空闲采集正常退出，零报文；这是打开接口的证据，不等于按键采集通过。
- 只读功能查询需要发送 HID++ 请求；目前 `IOHIDDeviceSetReport` 返回 `0xE00002E2 not permitted`，尚未读到功能表，不能据此认为设备不支持相应功能。
- 本次修复后重新运行 12 项测试、Clippy（所有 target，警告视为错误）和格式检查，全部通过，并重新构建、签名应用。
- 按键采集、蓝牙效果联动和 USB 验收尚待完成。下方软件渲染与桌面检查为 2026-09-21 的继承证据。

首轮 300 秒采集最终收到零报文，不能作为有效按键样本。随后只读诊断得到 `CGSSessionScreenIsLocked=true`、`IsSecureEventInputEnabled=true`，安全输入所属进程为 loginwindow。设备各 HID 客户端的 `ClientSeized=false`，没有证据将失败归因于正在运行的 Options+、BetterMouse 或 Karabiner。先解锁后复测，才能进一步判断功能查询写入失败是否也由此引起。

已添加安全输入检查：在诊断设备打开前检查，并在采集循环中持续检查；检测到时退出并提示解锁或离开密码输入框，不修改系统安全输入设置。

重新构建的应用在当前锁屏环境执行 `capture 4 1` 与 `probe 4`，分别在约 42 / 23 毫秒内以退出码 1 返回明确的安全输入提示，未进入采集、未输出报文。12 项测试、Clippy 与格式检查再次通过。解锁后的正向采集及采集中途锁屏行为尚待实测。

后续用户解锁后，系统的锁屏标志已消失，但 Carbon 安全输入检查仍为 true；`kCGSSessionSecureInputPID` 标记 loginwindow（PID 604），这一标记不能单独证明实际占用者。系统日志在 08:16:58.465–.467 记录 loginwindow 多次 `CGSSetSecureEventInput: 1` 和一次 `: 0`。再次执行 `probe 4` 被本程序的安全输入检查提前终止，未执行新的 HID++ 请求。疑似安全输入状态未释放；尚未证明具体系统缺陷或找到可单独关闭的授权弹窗。未结束 loginwindow、认证服务或其他应用；后续需正常注销/重新登录后验证状态及设备访问。

## 环境与本次检查

### 重启后的蓝牙查询（2026-09-22）

用户重启后，`IsSecureEventInputEnabled=false`，系统未报告锁屏。最终应用枚举到同一第一代蓝牙设备，执行 `probe 4`（默认设备槽位 1）成功退出，七个 ROOT 查询均得到匹配回复：

```text
0001 FEATURE_SET            index=01
1000 BATTERY_STATUS         index=06
1004 UNIFIED_BATTERY        unavailable
1a00 PRESENTER_CONTROL      index=09
1a01 SENSOR_3D              index=0c
1b04 REPROG_CONTROLS_V4     index=07
2205 POINTER_SPEED          index=0a
```

这验证了该蓝牙设备的 HID++ 长报文发送、接收、回复匹配及动态索引发现；`unavailable` 来自设备回复而非超时。尚未读取电量数值、配置按键、启用传感器或验证遥控器效果联动。先前功能查询受阻的状态已经解除。以下软件测试表为前一阶段记录。

### 前进键采集与只读配置查询

用户随后短按前进键一次、再按三次。hidapi 与独立 IOHIDManager 对照（同时注册原始报文和输入值回调）均未收到对应按键事件；期间查询回复均可被两路读取。系统安全输入保持关闭，不能把这一轮失败归因于锁屏。用户当时没有可观察的翻页页面，OS 是否响应按键仍未知。

新增只读 `inspect 4` 成功读取电量 `current=100 next=75 status=0x00` 与 7 个控制项。当前配置：`0050` 转发标志 `0000`；顶键长按 `00d8` 为 `0011`；切换高亮 `00df`、前进短按 `00d9`、前进长按 `00da`、后退短按 `00db`、后退长按 `00dc` 均为 `0001`。所有映射目标仍为自身。标志 bit 0 表示转交软件，bit 4 表示原始 XY 转发；这是查询到的原有状态，本程序未设置这些标志。它尚不能解释为什么按键通知未到达。

[25 条原始只读回复](qa/bluetooth-readonly-replies.hex) 来自该第一代设备、Bluetooth、`ff43:0202` 集合、macOS 27.0。顺序为 7 条功能查询，以及电量功能发现/读取、控制功能发现、控制数查询与每个控制项的两次查询。它们不是按键录制样本，不含序列号。未取得设备触发效果的验收证据。

### 第三方软件隔离

按用户要求，停止 Options+ 输入代理与 BetterMouse；未找到 OpenLogi 进程。Options+ 的当前登录会话任务 `gui/501/com.logi.cp-dev-mgr` 已通过 `launchctl bootout` 临时卸载，避免停止后自动重启。没有修改 LaunchAgent 文件或永久启动设置。此前的诊断采集进程也已停止，随后重新开始隔离采集。

隔离后 IORegistry 不再显示 Options+ / BetterMouse 打开的 Spotlight 客户端。Karabiner 客户端的 `ClientOpened=false`，未结束它；仍运行的 root 权限 Logi 更新服务没有打开该设备。再次只读查询发现 7 个控制项的 reporting 标志全部为 `0000`，映射目标仍为自身。此变化发生在退出其他软件之后，本程序没有发送配置修改请求。它证明了共存软件影响设备配置，是否解决按键缺失仍需隔离后的实机输入验证。

### 隔离后的首个真实按键样本

用户随后短按前进键一次，hidapi 收到下列两条原始报文，间隔 60 毫秒：

```text
47600ms 01 00 4f 00 00 00 00 00
47660ms 01 00 00 00 00 00 00 00
```

设备蓝牙 HID 描述符规定 report ID 1 为修饰键字节加 6 个键码，没有额外 reserved 字节。第一条包含 Keyboard RightArrow 使用码 `4f`，第二条全部键码清零，符合按下与松开。样本保存于 [bluetooth-next-shortpress.hex](qa/bluetooth-next-shortpress.hex)。这是成功的实机按键采集证据；尚未验证顶键状态或遥控器效果联动。因同时停止两个软件，不能据此单独归因于 Options+ 或 BetterMouse。

### 默认顶键移动与临时状态通知

用户执行“按住顶部小圆键移动约 3 秒，继续按住静止约 3 秒，再松开”。[完整样本](qa/bluetooth-top-default-movement.log) 共 520 条，全部是 report ID 2；16 位鼠标按钮掩码始终为零，没有独立顶键按下/松开通知。报文时间范围 18189–32320 毫秒，最后两条间隔约 7.2 秒。因此停止运动不能用来判断松开，也不能保证按住静止时效果保持。

新增 `watch-top` 诊断命令与可复用 Rust 顶键通知解码/配置生命周期代码。它验证能力与原状态，只修改 `00d8` 的临时 divert 位。首次实机写入的回复载荷为零，不符合公开 v2 文档的回显描述；程序报错并尝试恢复，独立查询确认 7 个控制项全部仍为 `0000`。已据实兼容空回复，开启与恢复都强制独立读回，不能仅凭空回复判断成功。该设备 ROOT 查询显示 0x1b04 版本为 3。[首次配置原始回复](qa/bluetooth-top-empty-config-ack.hex) 共 7 条，包含功能发现、控制信息、原状态以及开启/恢复的空回复。

最终 bundle 在同一蓝牙设备上通过四种恢复检查：正常 2 秒超时，以及收到 SIGTERM、SIGINT、SIGHUP。三种信号检查期间，独立 `inspect` 确认只有 `00d8` 的 reporting 变为 `0001`；退出后 7 项标志全部恢复 `0000`，映射目标均与测试前相同。每次退出码为 0，并有 `RESTORED and verified`。这些是配置与清理证据，不是用户按键样本；信号检查期间的 18 条采集均为 `inspect` 查询回复。[完整检查记录](qa/bluetooth-top-restoration.json)。

当前 20 项自动测试通过：原有 12 项，加 8 项顶键状态和配置生命周期检查。新增覆盖丢失写入确认、空固件回复、错误读回、Rust unwind、恢复错误传播、已有接管不覆盖、其他标志/映射保留，以及只接受对应设备的明确按键通知。Clippy 所有 target 无警告，格式检查通过，ARM64 release 已重新构建与签名。真实按住/静止/松开事件和原生鼠标运动是否保留，仍待下一轮用户操作。

### 顶键真实通知与蓝牙聚光验收

开启临时通知后，用户执行按住移动、继续按住静止、松开。[本轮动作样本](qa/bluetooth-top-diverted-hold.log) 共 860 条：858 条 report 2 鼠标移动，加两条 HID++ 通知：

```text
49183ms 11 ff 07 00 00 d8 00 00 00 00 00 00 00 00 00 00 00 00 00 00
73737ms 11 ff 07 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
```

按住到松开相隔 24.554 秒，运动报文最大间隔 10.904 秒。蓝牙通知地址为 `ff`，不同于查询回复的 `01`；原解码器因此未识别状态，未自动结束采集。随后通过 SIGTERM 正常停止，`RESTORED and verified` 加独立查询确认恢复原值。原日志后续另含 18 条只读查询回复，动作样本已排除它们。[状态日志](qa/bluetooth-top-diverted-hold.status) 因此记录总数 878。新解码器按连接方式选择通知地址，回归测试直接使用[真实两帧](qa/bluetooth-top-diverted-hold.hex)，不再以停止运动推断释放。

GUI 接入顶键后，首次启动和 SIGTERM 恢复通过[检查](qa/bluetooth-gui-cleanup.json)，但同进程断开后重连触发崩溃。系统报告 `EXC_BREAKPOINT / SIGTRAP`，故障线程 `spotlight-hid` 位于 `CFRunLoopAddSource → IOHIDDeviceScheduleWithRunLoop → IOHIDManagerSetDeviceMatchingMultiple`。hidapi 全局管理器绑定在已经退出的初始读取线程运行循环上。已将初始化与枚举移到 AppKit 主线程，设备读写保留在后台。崩溃遗留的临时标志根据已记录的默认原值显式恢复，[恢复前后记录](qa/bluetooth-gui-crash-recovery.json) 验证其他设置未改；应用不会自动强制重置。

修复后通过 CUA 点击“断开遥控器”和“连接遥控器”，PID 12167 保持不变；界面分别显示断开及蓝牙连接状态，独立查询显示顶键 `0000 → 0001`，其余六项仍为 `0000`。[复测记录](qa/bluetooth-gui-reconnect.json)。控制面板截图已检查，无控件重叠或连接文案截断。点击“立即隐藏”有对应 UI 更新；CUA 模拟 `⌃⌥⌘H` 未观察到状态变化，因此该快捷键仍未通过实际验收。

用户曾在放大模式下操作顶键，应用处理到按住/松开，但采集未提供帧，覆盖窗口可见数均为 0；这不是放大成功证据。切换至聚光并结束预览后，用户完成相同动作，并确认“**三项都正常**”：聚光跟随移动、按住静止保持、松开消失。应用日志对应 `REMOTE TOP pressed overlay_windows_visible=1` 与 `released overlay_windows_visible=0`。[验收记录](qa/bluetooth-spotlight-acceptance.json)。这是蓝牙聚光的真实端到端验收，不代表 USB、多屏、全屏、会议共享或实时放大也已通过。

最终 23 项自动测试、Clippy 所有 target 和格式检查通过；ARM64 应用已重建。最终包的三种原生离屏绘制检查再次通过（聚光中心 alpha 0、激光/放大中心 alpha 1），证明此次状态/UI 修改未破坏这些绘制入口。未以离屏结果替代真实放大验证。

### 2026-09-21 软件预览检查（继承证据）

macOS 27.0（26A428），Apple Silicon，Rust 1.98.1。hidapi 2.6.7，objc2 0.6.4，Apple framework bindings 0.3.2。部署目标设置为 macOS 13；未在 macOS 13–26 上运行。

| 检查 | 结果 |
|---|---|
| `cargo test --locked` | 12 项通过：4 项呈现状态/坐标、7 项协议、1 项 CLI 参数 |
| `cargo clippy --all-targets --locked -- -D warnings` | 最终源码通过，无警告 |
| `cargo fmt --check` | 通过 |
| ARM64 release 构建与 `.app` 打包 | 通过 |
| `codesign --verify --deep --strict` | 通过；本地 ad-hoc 签名，未公证 |
| `plutil -lint Contents/Info.plist` | 通过 |
| 最终包内命令 `list` | 正常退出；没有第一代 Spotlight 接口 |
| 最终包内 `render-fixtures` | 聚光、激光、放大三种原生绘制检查通过 |

上一阶段的 8 项协议/CLI 测试在本次源码上重新运行通过，不以旧状态代替本次结果。新增测试覆盖左侧/上方显示器坐标、屏幕共享边界只属于一块屏幕、预览到期、立即隐藏和半径限幅。

## 原生渲染证据

测试在内存位图上调用应用实际使用的 `OverlayView` 绘制逻辑，输入为明确的合成色块与线条，不读取用户桌面。生成图已检查：

- 聚光：角落 alpha 0.600，中心 alpha 0.000。
- 激光：角落 alpha 0.000，中心 alpha 1.000。
- 放大：中心 alpha 1.000，合成画面呈现 2 倍放大。

[聚光图](qa/spotlight.png) · [激光图](qa/laser.png) · [放大图](qa/magnify.png) · [合成原图](qa/synthetic-source.png)

最终 release 可执行文件也重新完成以上三项检查。离屏图验证绘制和透明度，不等同于 WindowServer、多屏、全屏或真实屏幕采集验收。

## 桌面界面检查

开发构建通过桌面工具打开控制面板，看到三种预览按钮、立即隐藏与退出。点击聚光入口后，界面切换到“预览会在 10 秒后自动结束”的状态。点击放大入口时，本机未授予该应用屏幕录制权限，程序显示授权说明，聚光入口仍可使用。点击退出后，进程从应用列表消失。

这些是开发构建的界面证据。工具获取的单窗口截图不包含独立覆盖层，不能据此声明覆盖层的桌面合成、点击穿透或焦点行为已经通过完整人工验收。最终包打开验收时 Mac 已锁定，桌面工具无法继续。

## 构建产物

- 2026-09-21 软件预览的 ARM64 可执行文件为 491,696 字节、应用 ZIP 为 246,750 字节；不是后续加入诊断功能后的包体积。
- 构建工具链、缓存和临时文件保留在会话 `work/`；未修改 shell 配置。
- 没有测量最终 GUI 的 CPU、内存、启动速度或采集帧率；不能用二进制体积推断资源占用。

## 下一轮验收

1. 解锁 Mac，启动最终包，实测 `⌥⌘P` 和 `⌃⌥⌘H`，确认关闭控制窗口后菜单仍可操作。
2. 为最终 `.app` 授予屏幕录制权限并重启，验证静态文字/视频连续放大、没有递归画面、模式切换和隐藏后采集停止。
3. 在其他应用上实测点击穿透、不抢焦点，全屏演示与屏幕插拔；外接屏含不同缩放和负坐标布局。
4. 连接 USB 接收器，重复查询、按住/移动/静止/松开及效果验收；蓝牙聚光核心动作已通过。
5. 实测断连、重连和睡眠恢复，分别检查整个显示器共享和单窗口共享。

当前蓝牙聚光已完成真实按住/静止/松开联动验收。USB、全屏/多屏、物理断连/睡眠恢复未验收。ScreenCaptureKit 路径虽已实现，但本轮放大没有拿到画面，原因仍需进一步排查。请将本版本视为设备集成的开发预览。

## 2026-11-15 课堂倒计时（自动测试证据）

设计与验收计划见 [COUNTDOWN.zh-CN.md](COUNTDOWN.zh-CN.md)。代码已按计划步骤 0–4 中可离线完成的部分实现；三类证据的状态不同，不能互相替代：

| 证据类别 | 状态 | 依据 |
|---|---|---|
| 自动测试 | 通过 | 69 项：lib 22、bin 9、controls 22、countdown 9、protocol 7 |
| 格式与静态检查 | 通过 | `cargo fmt --check`、`cargo clippy --all-targets --locked -- -D warnings` |
| 离屏与窗口属性自动检查 | 通过 | `render-fixtures` 13 项 `PASS`：含放大镜局部瓦片逐字节一致性（4K 下瓦片仅占全屏 7.9%），以及 `CountdownWindow` 高于黑屏层级、鼠标穿透、禁成为关键窗口、居中/右上角布局、10 秒变红、离屏文字绘制与空闲隐藏检查 |
| 启动冒烟与打包 | 通过 | `sh scripts/bundle.sh`、`codesign --verify --deep --strict`、`plutil -lint` 通过；release 构建 `demo spotlight 3` 正常退出，帧间隔 p50 16.7 ms，每帧工作 `work_ms` p50 0.01–0.02 ms、p95 0.02–0.08 ms |
| 阶段 0 实机验证（7.1，V1–V8） | **未执行** | 需要第一代蓝牙设备与放映软件；`docs/qa/bluetooth-page-keys.hex` 尚未采集 |
| 无设备人工桌面验收（7.3，N1–N6） | **待人工目视确认** | 窗口属性、布局、变色与离屏位图已由 `render-fixtures` 验证；真实桌面点击穿透与多屏目视待人工确认 |
| 实机验收（7.4，D1–D10） | **未执行** | 需要设备、应用运行和放映软件 |

实现内容与对应测试：

| 位置 | 内容 | 测试 |
|---|---|---|
| `src/countdown.rs` | 状态机；时间全部由调用方传入 | T1–T9，`tests/countdown.rs` |
| `src/settings.rs` | `HoldAction::Countdown`、`countdown_minutes`（旧文件取 5，越界取 1 或 99） | T10–T12，文件内单元测试 |
| `src/controls.rs` | `NEXT_SHORT`/`BACK_SHORT`；`lease_controls` 同时接管两个短按键，任一个被拒绝时恢复已接管的那个 | T13–T15，`tests/controls.rs` |
| `src/macos/remote.rs` | `Command::PageKeys`、`Event::PageKeys(PageKeysOutcome, …)`、`Gesture::NextShort`/`BackShort`、启动时恢复遗留短按键接管 | T16，文件内单元测试 |
| `src/macos/countdown.rs` | 每个显示器一个倒计时窗口、提示文案与状态机接线 | `setup_hint_follows_takeover_state_and_last_ten_seconds_turn_red`，文件内单元测试 |
| `src/macos/mod.rs` | 菜单项“课堂倒计时…”、`⌃⌥⌘H` 取消（`Esc` 不误取消倒计时） | 编译、离屏渲染与启动冒烟 |
| `src/main.rs`、`src/diagnostics.rs` | `watch-page-keys`；`recover-controls-default` 增加 `00d9`/`00db` | 命令行参数解析测试 |

关键假设 A3（`00d9`/`00db` 可被临时接管，且接管期间设备不再发送方向键）仍只有推断依据：先前的只读查询显示这两个键的转发标志随 Logi Options+ 的运行状态变化，但没有接管后的实机报文。计划第 6 节的决策点尚未通过：V1、V2、V6 任一失败时，应停止使用本实现，改用计划第 9 节的预设值循环，并撤销 `src/controls.rs` 的短按键接管、`src/macos/remote.rs` 的 `PageKeys` 命令和步骤 3 的改动。

阶段 0 的命令顺序：

```sh
cargo run -- inspect 4
cargo run -- watch-page-keys 4 60
cargo run -- recover-controls-default 4
```

把 `watch-page-keys` 的原始报文保存为 `docs/qa/bluetooth-page-keys.hex`，并把 V1–V8 的结论补入本节。实机验收完成后，再把 7.3、7.4 的结果逐项填入，并区分通过、失败与未执行。

### 2026-11-15 复审后修复（缺陷 1、2，问题 3、4）

复审提出两个会使 D9 失败的缺陷、两个中等问题以及 `Escape` 误取消倒计时的边界问题；本次逐项修复，并将倒计时窗口与主线程接线拆分为 `src/macos/countdown.rs`，补齐单元测试。自动测试 66 项通过，Clippy 与格式检查通过；实机与界面验收仍未执行。

| 编号 | 原因 | 修复 | 证据 |
|---|---|---|---|
| 缺陷 1：一次倒计时设定后崩溃恢复记录被覆盖 | `Event::Connected` 只把原值写入文件，内存列表仍为空；短按键接管时用"内存 + 两个短按键"重写文件，顶键和手势键记录丢失，重启后被判为他人接管 | 设备线程改为发送完整记录（`start_record`：未解决的遗留项 + 本次接管的全部按键），主线程把它同时存进内存；短按键事件只替换 `00d9`/`00db` 两项（`merge_record`），其他条目永不丢失 | `the_start_record_keeps_earlier_entries_and_this_sessions_leases`、`the_page_key_record_covers_only_page_keys_and_keeps_leftovers` |
| 缺陷 2：强制结束后重启，短按键不自动恢复 | 遗留短按键只在下一次进入设定时才被接回 | 连接时用 `restore_leftovers` 立即接回并恢复，成功的条目从记录中删除；未成功的仍留在记录里，`recover-controls-default` 仍是手动兜底 | `a_leftover_short_key_record_is_restored_at_start_and_leaves_the_record` |
| 问题 3：设定窗口先显示"无法用翻页键调整" | 接管等待期间被当成失败 | 新增 `AdjustHint::{Pending, Available, Unavailable}`：等待期间只显示"3 秒后开始" | `setup_hint_follows_takeover_state_and_last_ten_seconds_turn_red`，另需界面验收（N1）确认 |
| 问题 4：无法测量接管耗时 | 时间戳从接管完成后才开始 | `watch-page-keys` 在第一次事务前开始计时，输出 `TAKEOVER ms=` 和 `RELEASE ms=` | 需实机 V7 记录 |
| 问题 5：黑屏或方框停留时按 `Esc` 会顺带取消课堂倒计时 | `hotkey_action` 对 `EMERGENCY_HIDE` 和 `ESCAPE` 均调用了 `cancel_countdown()`，而 `Escape` 仅在画面特效停留时注册 | 仅在 `action == hotkey::EMERGENCY_HIDE`（`⌃⌥⌘H`）时调用 `cancel_countdown()`；`Esc` 只清除停留画面特效 | 代码审查与编译检查通过 |

风险 5（长按后仍按住的键是否被固件再报一次短按）仍未验证，需要在 V4 中专门观察：若会重复，进入设定时会立即加减 1 分钟。
