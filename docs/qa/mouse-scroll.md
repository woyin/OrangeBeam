# 鼠标滚动与应用例外验收

## 离线检查

集成后在工作树根目录执行 `swift run OrangeBeamCoreTests` 和 `swift run OrangeBeamAppTests`。使用内存中的滚动样本和进程信息覆盖以下行为。

| 检查 | 预期 |
| --- | --- |
| 默认设置 | 纵向反转、横向反转、平滑默认关闭。步长 33.6、速度 2.70、时长 4.35。例外列表默认只有 `cc.ffitch.shottr`，同时禁用平滑和反转。 |
| 单项与组合例外 | 全局平滑和双轴反转开启时，`smooth` 仅禁用平滑，`reverse` 仅禁用两轴反转，两项齐全时全部跳过。 |
| 事件归属 | 分别验证由来源和目标命中规则，另测无匹配归属及 Bundle ID 不同的独立 Helper。 |
| 滚动行为 | 验证双轴能独立逆转，离散滚轮平滑会结束，连续触控板和惯性保持原有处理。 |
| 配置读写 | 验证 Bundle ID 去除首尾空白并转小写、单项与双项往返、显式空列表往返，以及新规则优先于旧开关。 |

## 测试构建手动验收

使用独立的测试构建和配置目录。设置 `ORANGE_BEAM_SUPPORT_DIR` 时，配置为该目录下的 `settings.conf`。默认路径为 `~/Library/Application Support/Orange Beam/settings.conf`。

| 步骤 | 通过条件 |
| --- | --- |
| 用全新配置打开「鼠标」页，点击「应用例外…」。 | 打开模态列表，Shottr 条目显示 `cc.ffitch.shottr`，「禁用平滑」「禁用反转」均已勾选。 |
| 通过应用选择器添加一个测试应用，再手填另一个有效 Bundle ID，例如 `COM.Example.ScrollTest`，并尝试输入含内部空格的 ID。 | 选择器填写应用的 Bundle ID，手填 ID 归一化为 `com.example.scrolltest`，无效 ID 无法加入列表。 |
| 为两个应用分别只勾选「禁用平滑」和「禁用反转」，保存后重新打开列表，并完全退出再启动测试构建。 | 两条规则及各自勾选状态保持，配置中分别只有 `smooth` 和 `reverse`。 |
| 从菜单栏完全退出测试构建，再手写下方示例并重新启动。 | 模态列表显示示例中的应用及对应勾选项。 |
| 在列表中删除全部条目并保存，再完全退出并重新启动。另测完全退出后手写空列表。 | 列表保持为空。配置保留 `mouse_scroll_exceptions_explicit=true` 且没有应用例外行。 |
| 每轮完全退出后，依次仅写入旧开关 `mouse_scroll_shottr_compatibility=true` 或 `false`，启动并查看列表。再将旧开关与新规则或显式空列表一起写入后启动。 | 仅有旧开关时，`true` 得到 Shottr 两项例外，`false` 得到空列表。新规则或显式空列表存在时，以新配置为准。 |

手写示例。每个 Bundle ID 一行，值对应要禁用的功能。

```ini
mouse_scroll_exceptions_explicit=true
mouse_scroll_exception.cc.ffitch.shottr=smooth,reverse
mouse_scroll_exception.com.example.scrolltest=reverse
```

手写空列表时仅保留 `mouse_scroll_exceptions_explicit=true`，移除所有 `mouse_scroll_exception.` 行。

## 手动滚动截图验证

在具备输入监控和辅助功能权限的测试环境中，开启平滑和反转，比较普通测试视图与 Shottr 的手动滚动截图。进入选区、在选区内滚动、结束或取消后回到测试视图，分别记录方向、平滑效果及退出后的恢复情况。在测试配置中移除 Shottr 例外后重复，作为对照。

例外依据每次滚动事件可识别的来源或目标应用。若事件由另一个 Bundle ID 的独立 Helper 发出或接收，应先确认其 ID，再添加对应例外后复测。选区可见时，滚动仍可能归属底层应用或无法识别归属。记录各阶段的实际效果，整段截图流程是否受到例外覆盖需要实机确认。
