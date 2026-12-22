# 目标

修复 `iPhone-use` 应用中当前连接的 iPhone 投屏与控制：保证当前连接的两台 iPhone（iPhone 11 Pro，iOS 27.3；iPhone XS，iOS 18.7.13）投屏正常（画面可刷新、设备可区分），并让移植到 `iPhone-use` 的用户态 CoreDevice/USB 控制后端在两台设备上都可用（触摸、滑动、键盘/文本输入、Home 等控制命令），不依赖 `CoreDevice.framework` / `AXUSBProxy` / `pymobiledevice3` 子进程。

调查结论：XS 未挂载个性化 DeveloperDiskImage 时 RSD 不发布 `com.apple.coredevice.hid.indigo` / `universalhidservice`；挂载 DDI 后 RSD 发布这些服务，且用户态 worker 可 ready。因此 XS 的 USB 用户态控制可通过 iPhone-use 既有原生 DDI 挂载能力实现。

# 范围

- 对象：`/Users/mac/projects/MirrorUE/iPhone-use` 应用及其 `usb_userspace` 控制后端；不修改 MirrorUE 主应用。
- 投屏：修复 USB 采集配置选择与设备发现时序，避免未认领设备被错误切换到旧版 USB 配置导致 CoreMediaIO 无法采集；保证 11 Pro 与 XS 在 iPhone-use 中都能正常显示并区分来源；切换配置后正确恢复；修复 XS 采集的 `-308 smUnExBusErr` 问题。
- 控制：完成移植的纯用户态协议栈（usbmux + lockdown + TLS + CoreDeviceProxy/CDTunnel + 用户态 IPv6/TCP + RSD + Indigo + UniversalHID），在 UI/API 中提供 `usb_userspace` 控制类型并按设备能力自动选择；11 Pro 与 XS 都必须可用；在建立用户态控制前确保设备已挂载所需个性化 DDI（使用 iPhone-use 既有原生 DDI 管理，不依赖外部 pymobiledevice3 子进程）。
- 兼容：保留现有 `usb`、`ble-hid`、`usb_userspace` 控制类型与 API 行为，保留多设备同时显示能力。

## 目录结构

- `iPhone-use/Sources/iPhoneUse/Input/Userspace/`：纯用户态 CoreDevice 隧道、用户态 TCP、RSD、Indigo、UniversalHID 与 `usb_userspace` 控制后端。
- `iPhone-use/Sources/iPhoneUse/Input/USB/`：现有 USB 触摸/键盘 worker、DDI 管理/挂载与协议封装（适配新后端与状态上报）。
- `iPhone-use/Sources/iPhoneUse/Input/InputBackend.swift`、`Input/USB/USBInputController.swift`、`Input/USB/USBTouchWorker.swift`：控制类型选择、worker 生命周期、设备能力判定与自动回退。
- `iPhone-use/Sources/iPhoneUse/Capture/ScreenCapture.swift`、`Capture/USBValeriaConfigurator.swift`、`Capture/CaptureValeriaRecovery.swift`：USB 采集发现、Valeria 配置激活/恢复、多设备串行化。
- `iPhone-use/Sources/iPhoneUse/API/ControlAPI.swift`、`UI/ControlSidebar.swift`、`UI/ControlWindow.swift`、`UI/PhoneControlView.swift`、`UI/WorkbenchWindow.swift`、`main.swift`：`usb_userspace` 选项、状态展示与 API 路由。
- `iPhone-use/Sources/iPhoneUse/MCP/MCPTools.swift`：控制工具适配（如适用）。
- 不修改 MirrorUE 主应用源码；不新增 iOS 端 App 或越狱/WDA 依赖。

# 非目标

- 不修改 MirrorUE 主应用（`Sources/MirrorUEApp` 等）及其既有 `mirror-connect` 能力规格。
- 不实现 XS 上不存在的 RSD HID 服务，不替换系统框架或绕过系统兼容性检查。
- 不新增 iOS 版本支持矩阵、不引入 WDA/越狱/私有框架签名安装。
- 不改变现有投屏分辨率/帧率策略、BLE HID 协议与已发布的 API 字段语义。
- 不处理与本次无关的 UI 重构或性能优化。

# 验收示例

1. **11 Pro 投屏**：在 iPhone-use 启动后 15 秒内，`/status` 中 11 Pro（`00008030-001E1C4E2610802E`）的采集源完成身份校验（`identityVerified=true`），画面可刷新；不会因未认领设备激活被切到 config 3 或触发 CoreMediaIO 采集失败。
2. **XS 投屏**：在 iPhone-use 启动后 15 秒内，`/status` 中 XS（`00008020-000A6C6A1E50003A`）的采集源完成身份校验，画面可刷新，不出现 `-308 smUnExBusErr`；两台设备同时连接时各自显示自己的画面。
3. **11 Pro 用户态 USB 控制**：对 11 Pro 选择/自动选择 `usb_userspace` 后，`/tap`、`/swipe`、键盘输入（`/type` 或 `/key`）、Home 控制返回成功并在真机上产生可见效果；过程中不依赖 `CoreDevice.framework`/`AXUSBProxy`/`pymobiledevice3`。
4. **XS 用户态 USB 控制**：在 XS 上建立 `usb_userspace` 控制（必要时自动挂载/复用已挂载的个性化 DDI），`/tap`、`/swipe`、键盘输入、Home 返回成功并产生可见效果；不依赖 `CoreDevice.framework`/`AXUSBProxy`/`pymobiledevice3` 子进程。
5. **配置恢复与重连**：iPhone-use 退出或被终止后，因本次运行切换过的 USB 配置恢复到进入前状态；重新启动后两台设备仍可投屏并可重新建立 `usb_userspace` 控制。
6. **控制类型回退**：对不支持 Indigo/UniversalHID 的设备，自动选择/提示可用的控制方式（BLE 或明确不支持），不阻塞投屏与其他设备控制。

# 约束与不变量

- 工作区隔离方式使用 current（当前目录、当前分支），沿用现有未提交改动继续实现。
- `usb_userspace` 为纯用户态实现：不链接/调用 `CoreDevice.framework`、不依赖 `AXUSBProxy` 或 `pymobiledevice3` 子进程；DDI 挂载使用 iPhone-use 既有原生实现或自实现。
- 不得把未认领设备默认切换到旧版 config 3；只有在显式 legacy fallback 且设备确实需要时才允许；设备已有可用配置时应保持不变。
- 多设备采集配置切换必须串行化并等待设备重新枚举/稳定，不能破坏已正常工作的投屏源。
- 多设备采集启动必须串行化并等待首帧，避免两台设备帧流对调；该行为需覆盖 iPhone-use 的采集启动路径。
- 退出/失败时恢复本次切换过的 USB 配置，避免影响后续 MirrorUE/iPhone-use 启动。
- 构建必须通过：`cd iPhone-use && swift build -c release`；真机验证使用当前连接的 11 Pro 与 XS。
- 现有 `usb`/`ble-hid` 控制类型与 API 不得回归；BLE HID 既有 iPhone X/iOS 16 行为保持。

# 决策

- D1（已定）：工作区隔离使用 current。
- D2（已定）：本次目标是 iPhone-use 应用，不修改 MirrorUE 主应用；不沿用自动关联的 `mirror-connect` 能力，使用独立 `iphone-use` 能力规格。
- D3（已定，Q1=C）：11 Pro 与 XS 都要求投屏正常且 USB 用户态控制可用。XS 在挂载个性化 DDI 后 RSD 提供 Indigo/UniversalHID；iPhone-use 需确保 DDI 已挂载（使用既有原生 DDI 管理，不依赖 pymobiledevice3 子进程）。
- D4（实现选择）：保留并完善纯用户态协议栈，控制类型暴露为 `usb_userspace`，按设备 RSD 服务能力自动选择/回退；对未挂载 DDI 的设备先挂载再建立控制。
- D5（参考实现）：参考 `/Users/mac/.local/share/opencode/worktree/dcd636/iphone-capture`：
  - `CTs/IPhoneKit/IPhoneControlSession.cs`：RSD 缺少 Indigo 服务时自动挂载个性化 DDI 并重连刷新 RSD；控制链路断开时在锁内重建（最多 3 次）。
  - `CTs/IPhoneKit/AvCaptureSource.cs`：多设备采集启动串行化（跨进程锁）并等待首帧后再启动下一台，避免 CMIO 帧流对调。

# 待解决问题

无。

# 验证预期

- 编译：`cd /Users/mac/projects/MirrorUE/iPhone-use && swift build -c release` 通过。
- 真机：启动 iPhone-use，检查 `/status` 与窗口，确认 11 Pro 与 XS 投屏源身份校验、帧刷新；分别调用控制 API 做 tap/swipe/type/home 并截图或设备画面验证；插入/拔出设备后检查配置恢复与重新连接。
- 多设备：同时连接 11 Pro 与 XS，确认设备列表、投屏源与配置切换互不破坏；XS 的 DDI 挂载/复用后用户态控制可用。
- 回归：确认 BLE HID 与既有 API 不回归；检查退出后 USB 配置恢复。
