# Orange Beam（橙现）

原名 Spotlight RS。

用 Swift、AppKit 和 IOKit 实现的 macOS 菜单栏工具，面向第一代 Logitech Spotlight 翻页器，并支持小米蓝牙遥控器（2 / 2 Pro）按键映射与语音输入。支持 Apple Silicon，部署目标为 macOS 13 及以上。

**v1.0.4 正式版**：修复 v1.0.3 在打包安装后启动即退出的问题。此前应用通过 SwiftPM 生成的 `Bundle.module` 访问器加载设备图标和资源，GitHub Release 与 Homebrew 打包后的资源包位于 `Contents/Resources`（旧工具链还会生成扁平布局），访问器找不到资源包会直接 `fatalError` 触发 SIGTRAP，用户观感为点击应用无反应。本版改用不依赖 `Bundle.module` 的 `AppResources` 直接从应用包内 `Contents/Resources` 解析图标与资源，兼容标准与旧扁平布局，缺图时安全降级到系统符号而不崩溃；打包脚本规范化资源包布局，CI 增加源码 `Bundle.module` 防回退检查，并对打包产物和实际解压后的发布 zip 校验图标均来自包内、不回退构建目录。其余功能与 v1.0.3 一致（详见下条）。

**v1.0.3 正式版**：内置全开源虚拟音频驱动 `OrangeBeam 2ch`（`OrangeBeamAudio.driver`），小米遥控器语音输入默认由自带驱动直接完成音频转发，**无需安装 BlackHole 等第三方虚拟声卡**（仍保留 BlackHole / MiRemoteV 作为可选兼容项）。本版降低空闲功耗并修复小米遥控器 HID 生命周期：移除空闲时的每秒面板/屏幕巡检与每 10 秒权限刷新，改为事件触发；维护、更新检查与重连按最近截止时间低频唤醒；虚拟音频引擎空闲时停止、按需启动并监听设备变化；修复遥控器重连时新旧设备回调交错导致旧 HID 句柄残留的问题，并补充对应离线测试。旧版蓝牙实测记录保留在 [验证记录](docs/VALIDATION.md)。

**v1.0.5 正式版**：修复菜单栏与主窗口交互：菜单打开期间延迟状态刷新与计时标题更新，关闭后只应用最后一次数据；处理重新打开（reopen）事件，控制面板隐藏时复用显示逻辑，启动、演示和退出时不重复弹出；应用重新激活且控制面板隐藏时不再查询隐私权限。小米遥控器语音链路：上次连接的蓝牙标识持久化到独立支持文件（不写入 `settings.conf`，仅当前用户可读写），启动与重连优先按该标识找回，其次查找系统已连接设备，再以 5 秒起、上限 120 秒的指数退避最多扫描 8 次（预算耗尽后停止，显式恢复、唤醒与蓝牙重启会重置）；虚拟音频输出仅在已验证的运行路由上开始会话，恢复预算耗尽后不再报告已配置或已启动，重新配置后可恢复。补充对应离线测试；蓝牙找回、扫描退避与音频自愈目前仅通过离线测试，尚未在真机上验证。

**v1.0.6 正式版**：更换为 F1 扁平新图标：橙色圆角主体加白色圆环与三条圆角声波竖条（中间更高），无渐变、阴影或高光；同步更新 `assets/icon/OrangeBeam.svg`、完整 iconset 与 `assets/AppIcon.icns`，新增 `scripts/render-app-icon.swift` 以同一几何批量渲染。菜单栏状态图标改为 18×18 模板图（圆环 + 三条声波竖条），在浅色、深色与高亮菜单栏下由系统着色；新增离线测试校验 1x/2x 对称性、居中与三条竖条可辨识度。

**v1.1.0 正式版** 新增鼠标横向和纵向滚动反转、平滑滚动与按应用设置的例外列表。默认预置 Shottr，可选择应用或手动输入 Bundle ID。设置面板默认打开「系统」页。

**v1.0.7 正式版**：新增应用内自动更新。更新检查解析 GitHub Release 的 macOS 资产地址与 `sha256:` 摘要；可用时应用直接下载、校验 SHA-256、隔离解压并核对 Bundle ID、版本严格递增、代码签名与图标资源，再通过独立 helper 原子替换并支持失败回滚（失败时保留当前应用）。下载器复用核心 `isTrustedDownloadURL` 白名单（仅 HTTPS 精确匹配 GitHub 下载主机、严格端口与主机校验、拒绝 userinfo、50 MB 上限，并对重定向与最终响应 URL 复验）。Homebrew 安装仍提示 `brew upgrade --cask orange-beam`，同时可选直接覆盖更新；缺资产、缺摘要、只读目录或非 .app 运行等情形回退到发布页。

## 快速使用

设置面板顶部常驻 Spotlight 与小米遥控器状态。分页包括 Spotlight（演示效果、计时与课堂倒计时）、小米遥控器（按键映射与语音输入）、系统（设备功能、权限、更新与关于）以及鼠标（滚轮方向与平滑）。

- 在「Spotlight」选择 25%、50%、75%、原速 100% 或自定义 10%–150%。建议从 50% 开始试。百分比以设备原始读数为基准，实际手感受固件与系统加速度影响。正常断开时尝试恢复并读回核对。强退或物理断连可能阻止恢复。
- 在「Spotlight」页的「课堂倒计时」中打开倒计时窗口，输入 `15` 或 `02:30` 后按回车。可编辑 1–6 个快捷时长，勾选结束提示音或超时正计时，并在设置窗口的「演示屏幕」中选择投影/观众屏（默认自动选非主屏）。多屏时演示屏显示全屏半透明倒计时，主讲屏开始后自动收成可拖动的小浮窗，悬停显示暂停/继续、±1 分钟、重开和结束；单屏时保留双击数字放大到全屏。
- 可把 Spotlight 长按翻页键设为课堂倒计时。设定期间短按前后键调整整分钟，停止操作 3 秒自动开始，计时中再次长按结束。手动输入的分秒单独保存。

## 已实现

- 原生菜单栏和控制面板，关闭控制面板后可从菜单栏的圆环声波图标再次打开。Spotlight 已连接时才显示 Spotlight 子菜单（演示效果与演讲计时）；「课堂倒计时…」作为顶层工具始终可用。
- 「系统 → 设备功能」可分别停用 Spotlight 和小米遥控器：停用后会停止后台连接/重试、HID 监听与蓝牙语音连接，释放或恢复设备控制（指针速度、按键接管与原生映射）。只有启用的设备才显示对应分页，两个都停用时保留「系统」和「鼠标」页。
- 聚光：中心透明，周围压暗，可调大小与暗度。
- 数字激光：红色光点，跟随鼠标。
- 放大镜：支持 1.5×、2×、3×、4× 放大，已接入 ScreenCaptureKit 采集；排除本程序窗口，避免递归。
- 方框高亮：第一次按住顶键瞄准并松开定下起点角，第二次按住拖动拉出矩形；翻页、切换特效或按 `Esc` / `⌃⌥⌘H` 清除。
- 双击顶键循环切换已勾选特效（切换时短暂闪现确认）；长按上一页/下一页可配置为从当前页播放（Keynote / PowerPoint）、屏幕变黑/恢复、结束放映或课堂倒计时。
- 演讲计时器（最多 3 个分钟定时点，到点 Spotlight 振动，可选屏幕提醒）与电池电量/充电状态显示。
- 10 秒预览、全局快捷键 `⌃⌥⌘H` 立即隐藏，以及停留效果（黑屏、方框、手动显示、预览）下的 `Esc` 清除。
- 点击穿透、不成为关键窗口的覆盖层；按显示器逻辑坐标定位，检测显示器及缩放变化。
- 第一代设备枚举、HID++ 功能/电量/映射查询、限时输入采集和临时按键通知诊断。
- 应用启动时优先自动连接蓝牙 Spotlight，未找到设备或断连后自动重试。顶键按住/松开独立于鼠标移动，保留系统原生光标和前后翻页。

## 鼠标滚动

在「鼠标」页可分别反转纵向、横向机械滚轮，或启用平滑并调整步长、速度与时长。默认步长 33.6、速度 2.70、时长 4.35。时长控制剩余滚动距离的衰减速度，单位不是毫秒。反转和平滑默认关闭。启用后需要 macOS 的「输入监控」与「辅助功能」权限。触控板的连续滚动及橙现遥控器产生的滚动保持系统原有处理。

在「鼠标」页点击「应用例外…」打开模态列表。可通过应用选择器选取应用，也可手填 Bundle ID。每条规则可分别勾选「禁用平滑」「禁用反转」，后者同时覆盖纵向和横向反转。默认列表包含 Shottr（`cc.ffitch.shottr`），两项均勾选。滚动事件的来源或目标应用匹配时应用例外。独立 Helper 若使用不同的 Bundle ID，需要按其 ID 单独添加。Shottr 手动滚动截图期间，事件可能无法归属到 Shottr 或已列出的 Helper，整段截图流程仍需实机验证。

如需手写配置，从菜单栏完全退出橙现，再编辑 `~/Library/Application Support/Orange Beam/settings.conf`，保存后重新启动。设置 `mouse_scroll_exceptions_explicit=true`，每个应用用一行 `mouse_scroll_exception.<Bundle ID>=smooth,reverse`，也可只填 `smooth` 或 `reverse`。Bundle ID 去除首尾空白并转为小写。保留显式标记并删除所有例外行即可使用空列表。新规则或显式空列表优先于旧 `mouse_scroll_shottr_compatibility` 开关。只有旧开关时，`true` 迁移为 Shottr 的两项例外，`false` 迁移为空列表。测试步骤见 [鼠标滚动验收](docs/qa/mouse-scroll.md)。

## 直接试用

解压 `Orange-Beam-macos-arm64.zip`，打开 `Orange Beam.app`（系统显示名为“橙现”）。本次产物用于本地测试，采用 ad-hoc 签名，尚未做 Developer ID 签名和公证。

1. 蓝牙或 USB 连接第一代 Spotlight，打开应用；应用会自动连接并在控制面板和菜单栏显示连接状态与电量。未找到设备或断连后会自动重试；退出应用即释放 Spotlight。
2. Spotlight 已连接时，在菜单栏的 Spotlight 子菜单中选择特效（聚光、数字激光、实时放大、方框高亮），或双击顶键切换已勾选特效；按住顶键并移动 Spotlight，保持静止不会隐藏，松开后结束。前后键继续由 macOS 处理。
3. `⌃⌥⌘H` 随时立即隐藏（含黑屏并取消课堂倒计时）；黑屏、画好的方框、手动显示或预览停留时也可按 `Esc` 清除，其余时间 `Esc` 留给演示软件。注册失败会在控制面板提示，仍可使用菜单。
4. “实时放大”需要“屏幕录制”权限，长按翻页键发送播放/结束快捷键需要“辅助功能”权限。按控制面板提示授权后重新启动；聚光、激光与方框无需屏幕录制权限。
5. 无 Spotlight 或 Spotlight 未连接时，先在控制面板选择演示效果，再点击“预览当前特效”并移动鼠标；10 秒后结束。课堂倒计时可从菜单栏顶层「课堂倒计时…」或控制面板打开。

“立即隐藏”也会取消当前顶键触发，直到松开再重新按住；Spotlight 松开不会取消用户单独开启的手动显示。应用正常退出或收到终止信号时恢复已接管的按键配置；意外中断遗留的接管记录会在下次启动时自动接回并恢复。设备读取失败时清除 Spotlight 触发状态，并自动重连。

不要同时启动多个开发/发布副本，避免抢占快捷键或混淆系统权限对应的应用。

屏幕内容只用于本机放大，不保存、不上传。唯一的网络请求是检查更新：读取 GitHub 上公开的发布列表，不发送任何个人信息，不自动下载或安装；频率可在控制面板设为不自动检查、每天、每周或每月（默认每周），也可随时手动检查。没有 WebView、账号或开机启动项。效果关闭后停止屏幕采集，空闲时不持续高频绘制。

最低部署版本设置为 macOS 13；当前仅在 macOS 27 Apple Silicon 编译和验证，尚未建立旧版本兼容矩阵。屏幕共享时，“整个显示器”和“单个窗口”需要分别测试；单窗口共享不能保证包含独立覆盖层。

## 小米遥控器与语音输入

- 支持小米蓝牙遥控器 2（RC001）与 2 Pro（RC003）。12 个普通按键（电源、上、左、OK、右、下、返回、音量+、主页、音量-、菜单、TV）可分别配置单击、双击、长按动作与按住模式（不重复、按住连发、长按后连发、按住、长按后按住）。
- 默认动作：电源 Esc、方向键方向、OK 回车、返回删除、音量键音量、主页显示桌面、菜单右键菜单、TV 切换器。在「小米遥控器」分页的「编辑按键映射…」中，可通过真实遥控器图和左右按键卡片配置单击、双击、长按与按住行为。
- 语音输入：按住语音键说话，松开结束。语音触发键可设为 Fn/地球键、左/右 Command、左/右 Option，也可录制任意单键或组合键作为自定义触发键（例如输入法使用的 F5、右 Control、⌥Space 等）；支持 Typeless 自动 Fn 点按，可选自动切换输入法。「语音工具」和「识别模式」仅对 Typeless 有特殊触发流程；微信输入法、豆包输入法等选择「其他」，只需配置语音触发键，识别模式在输入法自身设置中选择。语音会写入虚拟音频设备，在「小米遥控器」页的「语音输入 → 音频驱动」中选择方案：
  - **橙现自带驱动（全开源，默认）**：语音输入默认直接通过随应用打包的 `OrangeBeamAudio.driver`（虚拟音频设备名 `OrangeBeam 2ch`，MIT 许可，完整源码在 `driver/`）完成蓝牙解码到系统输入法的音频转发，**无需额外安装 BlackHole**。首次在设置中点击「安装驱动…」并输入管理员密码即可安装到 `/Library/Audio/Plug-Ins/HAL`，后续可随时在同一处卸载。
  - **现有驱动（BlackHole / MiRemoteV）**：可选兼容项，使用自行安装的 BlackHole 2ch 或 MiRemoteV 2ch；已配置过外部设备的旧配置升级时会自动保留。
- 权限：在橙现的「系统」分页查看状态并跳转到「系统设置 → 隐私与安全性」授权输入监控、辅助功能与蓝牙。
- 启用按键映射时会独占小米遥控器并中和原生按键，退出或关闭映射时恢复；恢复记录保存在应用支持目录。
- Clean-room 说明：小米遥控器与语音功能依据公开 HID/ATVV 协议与行为规格独立实现，不包含 remote-mic-app 代码；橙现音频驱动为独立的 MIT 实现，不包含 BlackHole / MiRemoteV 代码。

## 从源码构建

需要 Apple Silicon Mac 与 Xcode Command Line Tools（Swift 5.9 以上），无需安装完整 Xcode。SwiftPM 没有外部包依赖。

```sh
swift run OrangeBeamCoreTests
swift run OrangeBeamAppTests
sh scripts/test-audio-driver.sh
swift run orange-beam render-fixtures "$(mktemp -d)"
sh scripts/bundle.sh /Applications
sh scripts/check-cli.sh '/Applications/Orange Beam.app/Contents/MacOS/orange-beam'
open '/Applications/Orange Beam.app'
```

测试使用独立可执行目标 `OrangeBeamCoreTests`。打包时可指定输出目录，默认生成 `dist/Orange Beam.app`，通过本地签名检查后才替换同标识的应用。运行新版本前请先退出旧实例。

本地打包会优先使用登录钥匙串里的自签名代码签名身份 `Orange Beam Local Signing`（`scripts/bundle.sh` 自动检测），没有时退回 ad-hoc；签名固定 designated requirement 为 bundle identifier，因此重新编译后 TCC 权限不会全部重置。首次切换到该签名时需重新授权一次。若已有 Apple Development / Developer ID 证书，可用 `CODESIGN_IDENTITY="Apple Development: ..." sh scripts/bundle.sh` 签名，分发时建议使用正式证书。

## 安装

从 [Releases](https://github.com/woyin/OrangeBeam/releases) 下载 `Orange-Beam-macos-arm64.zip`，解压后把 `Orange Beam.app` 放进「应用程序」。

也可以用 Homebrew 安装，tap 仓库为 [woyin/homebrew-orangebeam](https://github.com/woyin/homebrew-orangebeam)，每次发布后会自动更新到新版本：

```sh
brew install --cask woyin/orangebeam/orange-beam
```

应用未经公证，首次打开可能被 Gatekeeper 拦下：在「系统设置 → 隐私与安全性」中点「仍要打开」，或执行 `xattr -dr com.apple.quarantine "/Applications/Orange Beam.app"`。随后按需授权输入监控（读取 Spotlight 与小米遥控器按键）、系统与 App 保护（macOS 27.3 之前显示为「辅助功能」，用于发送快捷键与语音按键）和屏幕录制（实时放大），控制面板会显示这些状态。macOS 27.3 起，控制面板会显示「系统与 App 保护」，需要在「隐私与安全性 → 系统与 App 保护覆盖」中点击 + 添加 橙现 并允许覆盖。

## 自动构建

[GitHub Actions](.github/workflows/build.yml) 执行核心测试、AppKit 渲染、音频驱动契约/CFPlugIn 测试、打包签名检查和命令行参数检查，生成 `Orange-Beam-macos-arm64.zip`。推送 `v*` 标签会创建 GitHub Release。

## 无设备检查

```sh
swift run orange-beam demo spotlight 10
swift run orange-beam demo laser 10
```

`render-fixtures` 通过合成画面与真实 AppKit 控件检查特效、设置页与倒计时。它不会采集桌面，实时采集和屏幕共享需另外验收。

## 设备验证

```sh
swift run orange-beam list
# 0 是示例：使用 list 给出的实际接口序号。
swift run orange-beam probe 0
swift run orange-beam inspect 0
swift run orange-beam capture 0 20 > spotlight-input.log
```

退出图形应用后再执行设备配置诊断。`test-speed DEVICE PERCENT [SECONDS] [INDEX]` 临时修改硬件速度，允许 10–150，结束时尝试恢复。遇到恢复失败请保留日志并检查设备状态。

只匹配第一代设备 `046d:c53e`（USB 接收器）和 `046d:b503`（蓝牙）。设备识别规则来自 Projecteur，不等于本项目已通过这两种连接的实机测试。

`probe` 选择厂商自定义接口（usage page 通常为 `ff00`），动态查询功能索引，默认槽位 1；可用 `probe DEVICE INDEX` 指定 1–6。查询超时即退出，不把超时解释为功能不支持，也不做设备配置、按键接管、震动或固件操作。

`inspect` 使用相同接口/槽位参数，只读查询电量与当前按键映射，输出能力和转发标志的十六进制值；不修改映射。已在第一代蓝牙设备读取到电量和 7 个控制项。电量读数来自设备报告，不能代表实测续航。

`capture` 只读取选定的 Spotlight 接口，可能需要为启动终端/程序授予“输入监控”。分别录制顶键短按、按住移动、按住静止、松开、双击和前后键短按/长按。鼠标、键盘和 HID++ 接口可能需要分别录制。重新连接后重新执行 `list`，接口序号可能变化。

`watch-top DEVICE [SECONDS] [INDEX]` 用于顶键状态诊断，默认等待 30 秒、槽位 1，最多 300 秒。它验证顶键能力后，只临时开启 `00d8` 的按住/松开通知，不启用 raw XY、不改持久设置或映射。检测到一次完整按住/松开后自动结束；超时或收到 SIGINT / SIGTERM / SIGHUP 也会结束。退出时恢复原值并读回校验。实机固件的空配置回复已兼容，成功与否以独立状态查询为准。蓝牙查询使用槽位 `01`，通知地址使用实测的 `ff`；USB 按接收器槽位区分。诊断命令只输出数据，正常 `app` 模式负责屏幕效果。

`watch-page-keys DEVICE [SECONDS] [INDEX]` 为课堂倒计时的接管做阶段 0 验证：只临时接管两个短按键 `00d9`、`00db`，默认 60 秒，同时输出解码后的按下/松开事件和期间收到的键盘报文（report ID `01`）。接管成功时不出现键盘报文、幻灯片也不翻页；出现 `KEYBOARD` 行说明设备仍在发送方向键。结束时恢复并读回校验。

若顶键已被其他软件接管，命令会退出并保持原状。配置和恢复依赖设备仍连接且接口可用；SIGKILL、断电、断连或安全输入导致访问受限时无法保证恢复。临时标志不会因为进程消失就必然复位，遇到 `RESTORE FAILED` 应保留日志并重新查询状态，不能当作成功退出。

`recover-controls-default DEVICE [INDEX]` 覆盖 `00d8`、`00df`、`00da`、`00dc`、`00d9`、`00db`，每项只在原值为 `0000` 且映射到自身时才接受。

`recover-top-default DEVICE [INDEX]` 仅供已中断会话的显式恢复：必须已有日志证明会话前顶键是 `flags=0000 mapped_to=00d8`，且其他设备控制软件已停止。它只接受当前顶键仍为自身映射、无其他转发标志的状态，清除临时 divert 并读回校验。应用不会自动调用此命令，也不会借此覆盖其他软件的配置。

采集前必须在连接设备的 Mac 上解锁进入桌面，并离开密码输入框。macOS 安全输入开启时，`probe` / `capture` 会立即说明原因并退出；采集中出现这一状态也会停止。输入监控授权不能解除锁屏期间的限制。

## 接下来

1. 完成课堂倒计时阶段 0 短按键接管验证（`watch-page-keys`）与实机放映验收。
2. 继续验证激光、方框高亮、立即隐藏快捷键、全屏和鼠标点击穿透；蓝牙聚光的核心三项已通过。
3. USB 实机重复验证，并完成物理断连、睡眠恢复和全屏演示测试。
4. 验证真实屏幕放大、外接屏和会议共享。

[实施计划](docs/PLAN.zh-CN.md) · [协议与 API 依据](docs/PROTOCOL.md) · [验证记录](docs/VALIDATION.md)

MIT。与 Logitech 无隶属关系，不包含官方应用代码、固件或素材。
