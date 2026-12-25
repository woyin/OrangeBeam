# OrangeBeamAudio.driver

橙现自带的虚拟音频驱动（HAL AudioServerPlugIn），用于语音输入时把解码后的语音送到语音工具可选的虚拟麦克风。

- 设备名：`OrangeBeam 2ch`
- UID：`OrangeBeam2ch_UID`
- 格式：48 kHz、双声道、32-bit float、交织 PCM
- 行为：输出流写入环形缓冲，输入流读取同一缓冲，形成 loopback
- 许可证：MIT（见仓库根目录 `LICENSE`）
- 最低系统：macOS 13

## 设计

实现位于 `driver/OrangeBeamAudio/OrangeBeamAudio.c`，是只依赖 Apple 公开 `AudioServerPlugIn` API 的独立 C 代码，不包含 BlackHole / MiRemoteV / remote-mic-app 的代码。

- 注册一个 box 和一个 device，各有一个输入流和一个输出流。
- 只实现 `ReadInput` 与 `WriteMix` 两个 IO 操作，格式转换、混音由 CoreAudio host 完成。
- 设备时钟以 `mach_absolute_time()` 为锚点，`kAudioDevicePropertyZeroTimeStampPeriod` 为 16384 帧。
- 环形缓冲容量 16384 帧，使用原子读写下标；下溢输出静音并重新对齐，上溢丢弃最旧数据；读取端会把积压限制在约 2048 帧（或两个 IO 缓冲）以内，避免输入客户端晚启动时产生过长延迟。
- 采样率固定 48 kHz；应用侧 `AVAudioEngine` 负责把 16 kHz 单声道语音转换到设备格式。

## 构建与测试

```sh
sh scripts/build-audio-driver.sh /tmp/orangebeam-driver
sh scripts/test-audio-driver.sh
```

`test-audio-driver.sh` 会：

1. 编译并签名 `.driver` bundle；
2. 运行 `driver/tests/driver_test.c`，验证属性、格式、IO 回环、上溢/下溢和零时间戳；
3. 运行 `driver/tests/plugin_load_test.c`，通过 CFPlugIn 加载并调用 `QueryInterface`。

## 安装与卸载

应用「语音输入」分页提供两个驱动选项：

- **现有驱动（BlackHole / MiRemoteV）**：使用用户自行安装的成熟驱动。
- **橙现自带驱动（全开源）**：安装应用包内的 `OrangeBeamAudio.driver`。

应用会调用随包的 `scripts/install-audio-driver.sh` / `uninstall-audio-driver.sh`，通过 `osascript` 请求管理员权限，将驱动安装到：

`/Library/Audio/Plug-Ins/HAL/OrangeBeamAudio.driver`

安装或卸载后脚本会尝试重启 `coreaudiod`；如果服务未运行或重启失败，脚本不会把已完成的操作报告为失败，而是提示重启 Mac。

命令行本地测试（不需要管理员权限，不会重启音频服务）：

```sh
ORANGE_BEAM_HAL_DIR=/tmp/hal ORANGE_BEAM_SKIP_AUDIO_RESTART=1 \
  sh scripts/install-audio-driver.sh /tmp/orangebeam-driver/OrangeBeamAudio.driver
ORANGE_BEAM_HAL_DIR=/tmp/hal ORANGE_BEAM_SKIP_AUDIO_RESTART=1 \
  sh scripts/uninstall-audio-driver.sh
```


## 已知边界

- 当前只在 macOS 27 / Apple Silicon 上构建验证；其他版本未建立兼容矩阵。
- 固定 48 kHz 双声道；语音工具如果要求其他采样率，由 CoreAudio 自行转换。
- 驱动安装需要管理员密码；应用本身是 ad-hoc 签名，驱动使用独立 ad-hoc 签名，未公证。
- 驱动只做本机回环，不访问网络、不保存音频。
