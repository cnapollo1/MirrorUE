# iphone-use

iPhone-use 桌面应用连接当前 USB 连接的 iPhone 时的投屏与控制完整行为。

## 投屏采集与设备映射

### USB 配置选择

- 对已连接 iPhone，优先使用 CoreMediaIO 可直接采集的当前 USB 配置；仅当设备明确暴露 Valeria 配置且需要切换时才切换到 Valeria 配置。
- 不得在未认领设备激活路径中默认回退到旧版 `PTP + Apple Mobile Device`（config 3）；旧版回退只在调用方显式请求 legacy fallback 时使用。
- 多台设备同时插入时，USB 配置切换必须串行化，并在切换后等待设备重新枚举与身份校验完成，避免并发切换导致采集源错配或 CoreMediaIO BusError。
- 多台设备的 CoreMediaIO 采集启动必须串行化并等待首帧（参考 `iphone-capture/CTs/IPhoneKit/AvCaptureSource.cs`），避免多设备帧流对调；采集源失败不得阻塞其他设备创建投屏源。
- 进程退出、切换失败或被终止时，恢复本次运行中切换过的 USB 配置（能确认设备仍连接时）。
- 对 iPhone XS 等设备，采集不得触发 `-308 smUnExBusErr`；若采集源失败，必须给出明确错误并可恢复，不得阻塞其他设备的投屏源创建。

Scenario: 11 Pro 投屏
- 连接 iPhone 11 Pro（iOS 27.3，USB），启动 iPhone-use 后，设备被识别为已连接 iPhone，采集源在身份校验完成后可显示实时画面；11 Pro 的 USB 配置不会被错误切到 config 3。

Scenario: XS 投屏
- 连接 iPhone XS（iOS 18.7.13，USB），启动 iPhone-use 后，XS 采集源完成身份校验并显示实时画面，不出现 `-308 smUnExBusErr`。

Scenario: 多设备投屏
- 同时连接 11 Pro 与 XS 时，设备列表显示两台设备，采集状态按设备物理 UDID/序列号区分；两台均能显示各自画面，已正常工作的设备投屏不因另一台设备的 USB 配置切换而中断。

Scenario: 配置恢复
- 运行期间切换过 USB 配置的设备在应用正常退出或被终止后恢复到进入前配置（设备仍连接时），再次启动仍可被识别和采集。

## 用户态 USB 控制

### 控制后端

- `iPhone-use` 提供 `usb_userspace` 控制类型，使用纯用户态协议栈完成 CoreDevice 隧道建立与控制，不依赖 `CoreDevice.framework`、`AXUSBProxy` 或 `pymobiledevice3` 子进程。
- 协议栈包含 usbmux、lockdown、TLS、CoreDeviceProxy/CDTunnel、用户态 IPv6/TCP、RSD 服务发现、Indigo（触摸/按键）和 UniversalHID（键盘）。
- 建立控制前确保目标设备已挂载提供 CoreDevice HID 服务所需的个性化 DeveloperDiskImage；未挂载时使用 iPhone-use 既有原生 DDI 管理/挂载能力（或等价原生实现），挂载完成后重新发现 RSD 服务。
- 参考 `iphone-capture/CTs/IPhoneKit/IPhoneControlSession.cs`：RSD 缺少 Indigo 服务时自动挂载个性化 DDI 并重连刷新服务列表；控制链路被设备断开时在锁内重建连接（有限次重试）。
- 支持触摸点击、滑动、按住/拖动、Home/锁屏/音量等按键以及键盘/文本输入；命令结果通过现有控制 API/worker 协议返回成功或明确失败原因。

Scenario: 11 Pro 用户态控制
- 对 iPhone 11 Pro 建立 `usb_userspace` 控制后，执行点击、滑动、键盘输入和 Home 命令均成功，真机画面出现对应变化；控制过程中不调用系统 CoreDevice 框架或 pymobiledevice3。

Scenario: XS 用户态控制
- 对 iPhone XS 建立 `usb_userspace` 控制（自动挂载或复用已挂载个性化 DDI 后 RSD 提供 Indigo/UniversalHID），执行点击、滑动、键盘输入和 Home 命令均成功，真机画面出现对应变化；控制过程中不调用系统 CoreDevice 框架或 pymobiledevice3。

Scenario: 设备能力自动选择
- 设备 RSD 提供 Indigo/UniversalHID 时，控制后端可选择或自动使用 `usb_userspace`；设备未挂载 DDI 时先尝试挂载，仍不提供这些服务时按可用能力回退到 BLE HID 或明确提示不支持，不阻塞投屏与其他设备控制。

### 生命周期与恢复

- worker 进程退出或隧道断开后，控制状态正确更新，允许重新建立连接；失败时返回明确原因，不产生 CPU 空转或残留进程。
- 控制建立/退出不得破坏已启动的 CoreMediaIO 投屏采集。

## 状态与兼容性

- 保留既有 `usb`、`ble-hid` 控制类型与现有 API 字段语义；新增 `usb_userspace` 不破坏已有调用方。
- 设备列表、投屏状态和控制状态对多设备并行保持独立。
- BLE HID 既有能力（iOS 16 设备辅助触控配对、指针闭环、键盘输入）保持不回归。

## 非目标

- 不为 iOS 设备增加不存在的 RSD HID 服务，不替换系统框架或绕过系统兼容性检查。
- 不修改 MirrorUE 主应用、其 `mirror-connect` 规格或其他无关 UI 功能。
