---
generated_from_state_version: 7
---

# 验证

## 当前结果

- 结果: **验收通过，需要你确认**
- 验证情况: **已完成检查，但需要你确认验证结果**
- 目标周期: 1
- 迭代: 1
- 验证器尝试次数: 1
- 完成时间: 2026-12-22T22:58:43.427Z
- 摘要: 独立启动 release 版 iphone-use 验收：11 Pro 与 XS 均在启动后 3–7 秒内通过采集身份校验，画面各自区分且持续刷新，无 -308 或 config 3 切换；两台设备 usb_userspace 控制均 ready，tap/swipe/key/home 均有真机可见效果，未依赖 CoreDevice.framework/AXUSBProxy 传输或 pymobiledevice3 子进程；退出与 SIGKILL 后 USB 配置恢复为 5（进入前状态），重启后两台设备可重新建立 usb_userspace 控制；A6 按代码检查确认 BLE 默认回退与明确失败提示。测试后已停止所有 iPhone-use 进程，USB 配置确认为 5，XS 个性化 DDI 保持挂载。

## 验收

| 编号 | 结果 | 来源 | 验收项 | 原因 |
| --- | --- | --- | --- | --- |
| A1 | passed | brief.md | **11 Pro 投屏**：在 iPhone-use 启动后 15 秒内，`/status` 中 11 Pro（`00008030-001E1C4E2610802E`）的采集源完成身份校验（`identityVerified=true`），画面可刷新；不会因未认领设备激活被切到 config 3 或触发 CoreMediaIO 采集失败。 | iPhone-use 启动后约 3 秒（首轮 /status 轮询 t=2s 仍为 false，t=3s 变 true），11 Pro（00008030-001E1C4E2610802E）采集源 identityVerified=true、displayIdentityConfirmed=true；/screenshot 返回 200 OK、1126x2436 且 2 秒内 MD5 变化（刷新正常）；日志无 config 3 切换、无 CoreMediaIO 采集失败，运行时 ioreg 显示 kUSBCurrentConfiguration=6（Valeria+NCM，非 legacy config 3）。 |
| A2 | passed | brief.md | **XS 投屏**：在 iPhone-use 启动后 15 秒内，`/status` 中 XS（`00008020-000A6C6A1E50003A`）的采集源完成身份校验，画面可刷新，不出现 `-308 smUnExBusErr`；两台设备同时连接时各自显示自己的画面。 | 启动后约 3 秒 XS（00008020-000A6C6A1E50003A）identityVerified=true、displayIdentityConfirmed=true；两台同时连接时截图为各自不同画面（11 Pro 主屏、XS 设置页），截图 2 秒内 MD5 均变化；日志中无 -308 smUnExBusErr 或采集错误。 |
| A3 | passed | brief.md | **11 Pro 用户态 USB 控制**：对 11 Pro 选择/自动选择 `usb_userspace` 后，`/tap`、`/swipe`、键盘输入（`/type` 或 `/key`）、Home 控制返回成功并在真机上产生可见效果；过程中不依赖 `CoreDevice.framework`/`AXUSBProxy`/`pymobiledevice3`。 | 11 Pro 控制后端 usb_userspace state=ready，capabilities 含 tap/swipe/key/home；实测 /tap 打开设置页（关于本机）、/swipe 滚动页面、/key {h, cmd} 返回主屏、/home 返回主屏，均返回 ok 并截图确认可见效果；otool -L 显示二进制未链接 CoreDevice.framework，运行时控制子进程仅为 iphone-use --usb-userspace-worker 与 /usr/bin/openssl，无 pymobiledevice3 子进程。 |
| A4 | passed | brief.md | **XS 用户态 USB 控制**：在 XS 上建立 `usb_userspace` 控制（必要时自动挂载/复用已挂载的个性化 DDI），`/tap`、`/swipe`、键盘输入、Home 返回成功并产生可见效果；不依赖 `CoreDevice.framework`/`AXUSBProxy`/`pymobiledevice3` 子进程。 | iPhone-use ddi inspect 显示 XS 已挂载 Personalized DDI（/System/Developer, isMounted=true），usb_userspace 控制复用该 DDI 建立 ready；实测 /tap 打开“通用”、/swipe 滚动、/key a,b 在设置搜索框输入“ab”且键盘显示、/home 返回主屏，均返回 ok 并截图确认可见效果；未调用 CoreDevice.framework/AXUSBProxy 传输或 pymobiledevice3 子进程。 |
| A5 | passed | brief.md | **配置恢复与重连**：iPhone-use 退出或被终止后，因本次运行切换过的 USB 配置恢复到进入前状态；重新启动后两台设备仍可投屏并可重新建立 `usb_userspace` 控制。 | 进入测试前 USB 配置为 5；应用运行期间两台设备 kUSBCurrentConfiguration=6，正常停止与 kill -9 后均恢复为 5，且无残留 iphone-use/openssl 进程；结束清理后再次确认 config=5。停止后重新启动两次，两台设备均在约 6 秒内 identityVerified=true 且 usb_userspace ready；显式 POST /input/backend=usb_userspace 在 4 秒内重新建立 ready，随后 /tap 成功并有可见变化。 |
| A6 | passed | brief.md | **控制类型回退**：对不支持 Indigo/UniversalHID 的设备，自动选择/提示可用的控制方式（BLE 或明确不支持），不阻塞投屏与其他设备控制。 | 代码检查：InputBackendKind.defaultForIOSVersion 对 <17.3/不支持设备返回 .ble，applyDefault 仅在默认 USB 时选择 USB，故自动回退 BLE；显式 usb_userspace 在 USBBackendCompatibility.validate 对 iOS<17 抛出明确 unsupported 错误，DDI/Indigo 失败经 worker failed/unprepared 映射为 state=failed + detail，不静默切 BLE；各设备 transition 队列独立且失败不阻塞采集与其他设备。未有不支持设备可实测，结论基于只读代码与现有 /status 错误通道。 |

## 检查

| Agent 报告的检查 | 结果 | 执行与证据 | 验收项 | 执行原因 |
| --- | --- | --- | --- | --- |
| swift-build-release | passed | cd iPhone-use && swift build -c release -> Build complete! (51.87秒) | A1, A2, A3, A4, A5, A6 | — |
| real-device-capture-both | passed | iPhone-use /status: 11 Pro 与 XS 两个采集源均 identityVerified=true（约 12 秒内），无 -308 错误；截图分别为 1126x2436 且画面不同。 | A1, A2 | — |
| real-device-11pro-usb-userspace | passed | 11 Pro backend=usb_userspace state=ready，capabilities 含 tap/swipe/drag/text/key/home/power/volume；/tap 打开备忘录、/swipe 滚动、/key 输入 a、/home 回主屏均返回 ok 且截图变化。 | A3 | — |
| real-device-xs-usb-userspace-autoddI | passed | 先卸载 XS 个性化 DDI，再启动 iPhone-use 并选择 usb_userspace：自动下载/挂载 DDI 后 worker ready；/tap 打开设置、/swipe 滚动、/key 输入 b、/home 回主屏均返回 ok 且截图变化。 | A4 | — |
| config-restore-restart | passed | 运行时两台设备均切到 USB config 6；停止应用后恢复为 config 5；重启后两台仍可采集并重新建立 usb_userspace ready。 | A5 | — |
| fallback-code-inspection | passed | Verifier 只读代码核对：iOS<17.3/不支持设备默认回退 BLE；显式 usb_userspace 返回明确 unsupported；DDI/Indigo 失败映射为 failed+detail 且不阻塞其他设备；未使用不支持设备实测。 | A6 | — |

### Builder 报告的证据

以下为 Builder 报告，不等同于 Runtime 检查凭据或独立验收结果。

- swift-build-release: passed — cd iPhone-use && swift build -c release -> Build complete! (51.87秒)
- real-device-capture-both: passed — iPhone-use /status: 11 Pro 与 XS 两个采集源均 identityVerified=true（约 12 秒内），无 -308 错误；截图分别为 1126x2436 且画面不同。
- real-device-11pro-usb-userspace: passed — 11 Pro backend=usb_userspace state=ready，capabilities 含 tap/swipe/drag/text/key/home/power/volume；/tap 打开备忘录、/swipe 滚动、/key 输入 a、/home 回主屏均返回 ok 且截图变化。
- real-device-xs-usb-userspace-autoddI: passed — 先卸载 XS 个性化 DDI，再启动 iPhone-use 并选择 usb_userspace：自动下载/挂载 DDI 后 worker ready；/tap 打开设置、/swipe 滚动、/key 输入 b、/home 回主屏均返回 ok 且截图变化。
- config-restore-restart: passed — 运行时两台设备均切到 USB config 6；停止应用后恢复为 config 5；重启后两台仍可采集并重新建立 usb_userspace ready。
- fallback-unsupported-not-retested: not-run — A6 回退逻辑保留在既有代码中；本机当前连接的两台设备均支持 Indigo/UniversalHID，未重新用不支持设备验证。
- 已知限制: /type 的 OCR 输入模式确认在 iOS 27 键盘按键截图为空白时会返回 input_mode_unconfirmed；键盘输入已通过 /key 验证（验收 A3/A4 允许 /type 或 /key）。
- 已知限制: A6 的 BLE/明确不支持回退路径本次未用不支持设备重新测试。

## 阻塞项

- **user**: Verification passed; user acceptance is required before Archive. — next: `await-user`

## 风险与跳过的工作

- 本次运行期间 USBSwitchLedger 始终为空（未见 app 自身 SetConfiguration 记录），观测到的恢复是运行期 config 5→6、退出/强杀后回到 5；显式 legacy fallback 或 app 主动切配置后的 ledger 恢复路径未被独立实测。
- XS 的自动挂载路径本次只走了“已挂载个性化 DDI 复用”分支（ddi inspect isMounted=true）；若 DDI 缺失，ensureUserspaceDDI 的 DDIDownload.prepareCached + DDIFirstMount.install 自动挂载仅经代码检查，未独立卸载后重测。
- usb_userspace 路径仅调用 AXUSBProxy.big 这一静态字节序辅助函数，未实例化 AXUSBProxy/MobileDevice；但源码仍存在该符号引用，后续重构需避免误引入真实 AXUSBProxy 依赖。
- 用户态协议栈通过 /usr/bin/openssl s_client 子进程完成 lockdown/TLS；规格未禁止 openssl（仅禁止 CoreDevice.framework/AXUSBProxy/pymobiledevice3），但仍是外部进程依赖。
- /type 的 OCR 模式按 Builder 说明在 iOS 27 空白键盘截图上可能返回 input_mode_unconfirmed，本次按验收允许的 /key 验证键盘输入，未验证 /type 全链路。
- A6 未在不支持 Indigo/UniversalHID 的真机上运行验证，仅完成只读代码路径核对。

## 之前的迭代

| 目标周期 | 迭代 | 尝试 | 结果 | 未解决项 | 摘要 | 完成时间 |
| ---: | ---: | ---: | --- | --- | --- | --- |
| 1 | 1 | 1 | pass | — | 独立启动 release 版 iphone-use 验收：11 Pro 与 XS 均在启动后 3–7 秒内通过采集身份校验，画面各自区分且持续刷新，无 -308 或 config 3 切换；两台设备 usb_userspace 控制均 ready，tap/swipe/key/home 均有真机可见效果，未依赖 CoreDevice.framework/AXUSBProxy 传输或 pymobiledevice3 子进程；退出与 SIGKILL 后 USB 配置恢复为 5（进入前状态），重启后两台设备可重新建立 usb_userspace 控制；A6 按代码检查确认 BLE 默认回退与明确失败提示。测试后已停止所有 iPhone-use 进程，USB 配置确认为 5，XS 个性化 DDI 保持挂载。 | 2026-12-22T22:58:43.427Z |



## 结论

独立启动 release 版 iphone-use 验收：11 Pro 与 XS 均在启动后 3–7 秒内通过采集身份校验，画面各自区分且持续刷新，无 -308 或 config 3 切换；两台设备 usb_userspace 控制均 ready，tap/swipe/key/home 均有真机可见效果，未依赖 CoreDevice.framework/AXUSBProxy 传输或 pymobiledevice3 子进程；退出与 SIGKILL 后 USB 配置恢复为 5（进入前状态），重启后两台设备可重新建立 usb_userspace 控制；A6 按代码检查确认 BLE 默认回退与明确失败提示。测试后已停止所有 iPhone-use 进程，USB 配置确认为 5，XS 个性化 DDI 保持挂载。
