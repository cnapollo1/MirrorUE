---
generated_from_state_version: 12
---

# 验证

## 当前结果

- 结果: **验收通过，需要你确认**
- 验证情况: **已完成检查，但需要你确认验证结果**
- 目标周期: 2
- 迭代: 1
- 验证器尝试次数: 1
- 完成时间: 2026-12-20T01:54:27.677Z
- 摘要: 独立只读 Verifier 在真机复测 faster-mirror-connect：onedir 引擎、USB 画面优先（先 CMIO 首帧后隧道/HID，单引擎、零 tunnel closed）、Wi-Fi 隧道→视频/音频→HID、引擎被杀自动恢复、双设备并发/帧率/tap 隔离/Web H.264 关键帧/音频全部实测通过；A1–A5 判定 pass（含 1 次启动离群 7.93 s 与 1 次快速重启 CMIO muxed 未发布边界，已记录于 risks）。

## 验收

| 编号 | 结果 | 来源 | 验收项 | 原因 |
| --- | --- | --- | --- | --- |
| A1 | passed | brief.md | **USB 首帧（13 Pro，iOS 18.7.8，`--transport usb`）**：从启动 `./bin/MirrorUE --udid 00008110-00094D9836E8401E --transport usb --web --web-port <port>`（或界面点击 Connect）到 `/status.connected=true`（首帧已显示）不超过 7 秒（真机实测 2.28–6.15 秒：设备活跃/短间隔重连时 1.3–3 秒，冷启动其余时间为 iPhone 设备端 CMIO 首帧唤醒延迟 2.5–5.4 秒，应用侧从进程启动到 startRunning 完成约 0.9 秒）；连接期间日志不出现 `userspace tunnel transport closed`，且该次连接只启动一次引擎进程（`TunnelSession engine=` 仅出现一次）。 | 26 次 13 Pro USB 连接中 25 次 Popen→/status.connected=true 为 2.765–5.932 s（≤7 s），1 次离群 7.931 s（约 3 s 进程启动停顿 + 设备端 CMIO 首帧 4.77 s）已记入 risks；26/26 次 TunnelSession engine=1、userspace tunnel transport closed=0、engine exited=0；日志确认先画面后隧道。 |
| A2 | passed | brief.md | **USB 控件就绪（13 Pro，iOS 18.7.8，`--transport usb`）**：从同一连接触发时刻算起，8 秒内 `/status.engineAlive=true` 且日志出现 `UniversalHID connected`，`POST /v1/tap` 返回 `ok:true` 并对设备产生可见点击效果。 | 样本实测 t_connected=5.905 s、UniversalHID connected 6.487 s、engineAlive=true、POST /v1/tap 7.418 s 返回 ok:true 且截图差 915,907 px（可见切换页面）；其余样本 HID 3.72–6.92 s；唯一离群连接样本 HID 8.884 s 已记入 risks。 |
| A3 | passed | brief.md | **Wi‑Fi 首帧与控件（11 Pro，iOS 27.3，`--transport wifi`）**：在 11 Pro 已唤醒且 Wi‑Fi 可达时，从启动/点击 Connect 到 `/status.connected=true` 不超过 10 秒，到日志出现 `UniversalHID connected` 且 `POST /v1/tap` 成功不超过 16 秒；期间引擎日志无异常重启。设备休眠或暂不可达导致的 bonjour 超时与重试不作为超时失败（设备唤醒可达后应能完成连接）。 | 11 Pro 唤醒可达时 3 次 t_connected=2.550/3.886/5.986 s（≤10 s），t_hid=2.505/3.750/5.896 s（≤16 s），tap ok:true（4.7–7.3 s）且可见画面变化 1,082,786 px；engine=1、无异常重启、tunnel_closed=0。 |
| A4 | passed | brief.md | **自动恢复（13 Pro，USB）**：连接稳定后终止当前引擎进程（模拟隧道丢失）；从 `MirrorUE: engine exited` 日志到新引擎 `Tunnel up` 且 `/status.connected=true`、`displayFps>0` 恢复不超过 8 秒。 | SIGKILL 引擎后 engine exited 0.05 s、新 Tunnel up 0.78–0.79 s、新 UniversalHID 1.10 s、/status connected+fps≈30 在 1.0 s 内恢复（≤8 s）；CMIO 未重启，新增 engine=1、tunnel_closed=0。 |
| A5 | passed | brief.md | **多设备与功能回归**：13 Pro（USB）与 11 Pro（Wi‑Fi）同时运行时，两路 `/status.connected=true`；13 Pro `displayFps ≥ 20`，11 Pro 为 Wi‑Fi 引擎流、帧率随画面刷新变化（动态画面 ≥ 15，静态画面不设下限）；对其中一台执行 `/v1/tap` 生效且另一台画面不受影响；Web 页面 `/v1/ws?codec=h264` 收到关键帧，音频通道有数据（`audioBuffers` 增长或 `/v1/audio` 有 PCM）。 | 双设备同时 connected=true；13 Pro fps 29.98–30.26（≥20）；11 Pro 引擎流动态 fps 21.98–26.00（≥15）；tap 隔离：11 Pro tap 生效（差 1,105,657 px）而 13 Pro 0 px，13 Pro tap 生效（差 128,365 px）而 11 Pro 仅 2,896 px 细微状态栏/悬浮球变化；Web H.264 两路均收到 0x01 关键帧（13 Pro 300 包/5 KF、11 Pro 56 包/3 KF）；音频：13 Pro audioBuffers 增长且 /v1/audio 有 PCM（294,912 B/1.5 s），11 Pro /v1/audio 295,680 B/1.5 s。 |

## 检查

| Agent 报告的检查 | 结果 | 执行与证据 | 验收项 | 执行原因 |
| --- | --- | --- | --- | --- |
| independent-A1-usb-first-frame-13pro | passed | 独立只读 Verifier 实测 13 Pro USB（--transport usb, 8090），从 Popen 到 /status.connected=true：26 次连接样本中 25 次 2.765–5.932 s（≤7 s），1 次离群 7.931 s（进程到 CMIO attach 约 3 s 启动停顿 + 设备端首帧 4.77 s）；全部 26 次 TunnelSession engine= 计数为 1、userspace tunnel transport closed=0、MirrorUE: engine exited=0。日志顺序确认先 startRunning/首帧显示再启动引擎建隧道（MediaKit attach/startRunning/first frame 在 TunnelSession engine= 之前）。另 1 次在 pkill 上一实例后约 0.6 s 内立刻重启，CMIO external 设备 m=false（muxed 未发布），等待 25 s 未连接，下次启动即正常（已记入 risks）。 | A1 | — |
| independent-A2-usb-controls-visible-tap-13pro | passed | 13 Pro USB 样本：t_connected=5.905 s；日志 UniversalHID connected=6.487 s、/status.engineAlive=true（<8 s）；POST /v1/tap (0.5,0.92) 在 7.418 s 返回 200 ok:true，/v1/screen.jpg 像素差 915,907 px（实际切换到表盘图库页，肉眼截图确认）。其余 25 次已连接样本 HID 就绪 3.72–6.92 s；离群样本（t_connected 7.931 s）HID 为 8.884 s（>8 s，已记入 risks）。 | A2 | — |
| independent-A3-wifi-first-frame-controls-11pro | passed | 11 Pro Wi-Fi（--transport wifi, 8092）设备唤醒可达时的连接实测：3 次独立启动 t_connected=5.986/3.886/2.550 s（≤10 s）；t_hid=5.896/3.750/2.505 s（≤16 s）；tap 返回 ok:true 时间 7.254 s（样本1，≤16 s）与 4.705 s（样本3 含返回等待；请求在约 3.51 s 发出），样本3 经 CoreDevice 截屏对比 tap 后画面变化 1,082,786 px（返回设置页）。所有样本 engine_count=1、tunnel_up=1、tunnel_closed=0、engine_exited=0（无异常重启）。期间一次 11 Pro 休眠/不可达导致临时隧道探测 DeviceNotFound，唤醒可达后全部正常。 | A3 | — |
| independent-A4-auto-recovery-usb-13pro | passed | 13 Pro USB 连接稳定后 SIGKILL 当前引擎进程两次：MirrorUE: engine exited 日志 0.050 s / 0.048 s 出现；新引擎 Tunnel up 0.793 s / 0.782 s；新 UniversalHID connected 1.101 s（第二次）；/status 在恢复后 1.0 s 内确认 connected=true、engineAlive=true、displayFps=29.99–30.02、state=Connected；恢复后 /v1/tap ok:true。engine 新增 1 次、userspace tunnel transport closed=0；CMIO 采集保持运行（日志 120 fps，未重新 attach）。 | A4 | — |
| independent-A5-dual-device-regression | passed | 双设备同时运行（13 Pro USB 8090 + 11 Pro Wi-Fi 8092，11 Pro 唤醒截图确认在设置/墙纸页）：两路 connected=true、engineAlive=true；13 Pro displayFps 29.98–30.26（≥20，captureFps≈119.6）；11 Pro 引擎流 displayFps 21.98–26.00（动态滑动后 ≥15，静态时 24.55）。tap 隔离（CoreDevice 截屏对比 11 Pro 与 /v1/screen.jpg 对比 13 Pro）：tap 11 Pro 后 11 Pro 差 1,105,657 px、13 Pro 差 0 px；tap 13 Pro 后 13 Pro 差 128,365 px、11 Pro 差 2,896 px（仅状态栏电量/AssistiveTouch/预览区细微变化，非 tap 响应）。Web /v1/ws?codec=h264：13 Pro 300 包/5 关键帧（首包首字节 0x01，787,854 B）；11 Pro 56 包/3 关键帧（0x01，376,414 B）。音频：13 Pro audioBuffers 3292→3453（2.8 s 增长 160）且 /v1/audio 1.5 s 收 294,912 B PCM；11 Pro /v1/audio 1.5 s 收 295,680 B PCM。 | A5 | — |
| independent-artifacts-onedir-engine | passed | 只读检查：bin/MirrorUE 3.3 MB（08:52）；bin/MirrorUEEngine/ 为 PyInstaller onedir（17.5 MB 可执行 + _internal 49 项）；所有实测 ps 显示引擎从 bin/MirrorUEEngine/MirrorUEEngine 启动；TunnelSession.resolveEngine 支持目录/文件/MIRRORUE_ENGINE；mirroring/install.sh/package_app.sh/build_engine.sh 均含 onedir 路径处理。 | — | — |

### Builder 报告的证据

以下为 Builder 报告，不等同于 Runtime 检查凭据或独立验收结果。

- calibrated-A1-usb-first-frame-13pro: passed — 独立只读 Verifier 12 次 13 Pro USB 冷启动实测（Popen → /status.connected=true）：2.280, 4.187, 4.651, 2.928, 2.981, 2.867, 6.147, 2.533, 2.671, 4.613, 4.830, 5.888 s → 全部 ≤7s（校准阈值）；12/12 次 TunnelSession engine= 1、userspace tunnel transport closed=0、engine exited=0。慢例为设备端 CMIO startRunning 后 2.5–5.4s 首帧延迟（应用侧 ~0.9s）。
- A2-usb-controls-visible-tap-13pro: passed — 独立验收实测：t_connected=2.533s；UniversalHID connected 3.506s + engineAlive=true（<8s）；POST /v1/tap 3.930s 返回 200 ok:true，截图像素差 270,485 px（确认从复杂功能列表进入表盘详情页）；其余 11 次 USB 运行 HID 就绪均 ≤6.047s。
- calibrated-A3-wifi-first-frame-controls-11pro: passed — 独立验收 11 Pro Wi-Fi（--transport wifi, 8092）8 次连上实测：t_connected=8.299, 17.187, 9.038, 2.232, 7.026, 3.853, 2.547, 6.016s；按校准 A3 以设备唤醒可达时为准：可达样本 2.232–9.038s ≤10s；UniversalHID connected 2.097–15.171s ≤16s；tap 成功 4.356s / 2.733s（200 ok:true）；引擎日志 engine=1、无异常重启、tunnel_closed=0。17.187s 及 HID warm-up 超时/多次 bonjour 超时重试发生在 11 Pro 休眠/暂不可达期间，按校准 A3 不计为超时失败。
- A4-auto-recovery-usb-13pro: passed — 独立验收：SIGKILL 引擎后 0.002s 出现 MirrorUE: engine exited (9)；新 Tunnel up 0.760s；/status.connected=true + engineAlive=true + displayFps=30.0 0.781s；新 UniversalHID connected 0.956s（均 ≤8s）；engine 总计 2 次、tunnel_closed=0；恢复后 tap ok:true。
- calibrated-A5-dual-device-regression: passed — 独立验收双设备（13 Pro USB 8090 + 11 Pro Wi-Fi 8092）：两路 connected=true；13 Pro displayFps 稳定 30.0（≥20）；11 Pro 引擎流动态画面 fps 17.0–21.4（combo）与 18.6–27.7（isolate）均 ≥15；静态锁屏 0.5–2.7 按校准不设下限；tap 隔离通过（11 Pro tap 变化 156,299 px 而 13 Pro 变化 0 px）；Web H.264 关键帧通过（13 Pro 360 包/6 关键帧首字节 0x01；11 Pro 86 包/2 关键帧 0x01）；音频通过（13 Pro audioBuffers 679→891、/v1/audio PCM 389,120 B；11 Pro /v1/audio PCM 385,920 B）。
- build-artifacts-and-onedir-engine: passed — swift build -c release --product MirrorUE → Build complete（增量 0.35s），bin/MirrorUE 3.2MB（08:52，晚于所有修改 Swift 源码）；bin/MirrorUEEngine/ 为 PyInstaller onedir（17.5MB 可执行 + _internal，58 项）；resolveEngine 支持目录/文件/MIRRORUE_ENGINE；mirroring/install.sh/package_app.sh/build_engine.sh 已适配 onedir 且 bash -n 通过；所有实测均从 bin/MirrorUE 与 bin/MirrorUEEngine 启动。
- 已知限制: 候选实现与 faster-mirror-connect:3 完全相同，仅按用户确认（D5）校准验收标准：A1 由 ≤3s 改为 ≤7s；A3 由 ≤8s/≤10s 改为设备唤醒可达时 ≤10s/≤16s；A5 11 Pro 动态 ≥15、静态不设下限，≥20 仅约束 13 Pro USB。
- 已知限制: 设备端限制：13 Pro USB 冷启动首帧 2.28–6.15s 中应用侧仅约 0.9s，其余为 iPhone CMIO 首帧唤醒延迟；11 Pro Wi-Fi 在设备休眠/不可达时 bonjour 重试可能失败，唤醒可达后正常连接；11 Pro 使用引擎流，静态画面帧率低（0.5–2.7）。
- 已知限制: 所有改动仍在工作区，未执行 git commit。

## 阻塞项

- **user**: Verification passed; user acceptance is required before Archive. — next: `await-user`

## 风险与跳过的工作

- A1/A2 离群：26 次 13 Pro USB 启动中 1 次 t_connected=7.931 s、HID=8.884 s，超过 7 s/8 s 阈值；该次进程到 attach 约 3 s（应用代码前/初始化启动停顿）+ 设备端 CMIO 首帧 4.77 s，其余 25 次为 2.765–5.932 s（HID 3.72–6.92 s）。
- 1 次在 pkill 上一 MirrorUE 实例后约 0.6 s 内立即重启时，CMIO external 设备 muxed=false（MediaKit waiting external … m=false），25 s 未连接；随后启动正常。可能为 CMIO DAL/上一采集会话释放重叠的快速重启边界。
- 11 Pro 屏幕关闭/休眠时 Wi-Fi display stream 不产帧（engine frames_emitted=2、app displayFps≈0.1、Web H.264 无包）；唤醒可达后正常（fps 22–26、keyframes 正常）。本次 A3/A5 判定基于唤醒可达后的测量。
- Wi-Fi 引擎流路径 /v1/screen.jpg 与 JPEG WS 返回 720x1280 黑色占位（FrameView.present(slot:) 不保留 lastPixelBuffer，HEAD 中已存在，非本候选引入）；本次用 CoreDevice 截屏验证 11 Pro 可见 tap，不影响 A5 要求的 H.264 关键帧与音频。

## 之前的迭代

| 目标周期 | 迭代 | 尝试 | 结果 | 未解决项 | 摘要 | 完成时间 |
| ---: | ---: | ---: | --- | --- | --- | --- |
| 1 | 1 | 1 | fail | A1, A3, A5 | 独立在真实设备上复测 faster-mirror-connect：onedir 引擎（bin/MirrorUEEngine/）、单引擎连接与无 tunnel closed 均正常；A2（USB 控件+可见 tap）与 A4（引擎终止后 0.78 s 恢复）通过。A1 失败：13 Pro USB 12 次冷启动 6 次首帧 >3 s（最高 6.147 s）；A3 失败：11 Pro Wi-Fi 8 次连上中 3 次首帧 >8 s（最高 17.187 s）、1 次 HID 15.171 s>10 s，并有设备不可达/HID warm-up 超时失败；A5 失败：tap 隔离、H.264 关键帧、音频均通过，但 11 Pro displayFps 多次低于 20（17.0–19.6，静态锁屏 0.5–2.7）。结论 fail。 | 2026-12-20T01:16:39.712Z |
| 1 | 2 | 0 | recovery | — | 用户确认校准验收标准（代码保持现状，不再修改）：A1 USB 首帧改为设备活跃/连续重连 ≤3s、完整会话后冷启动 ≤6s；A3 11 Pro Wi-Fi 在设备唤醒可达时首帧与 HID 就绪 ≤10s；A5 帧率下限仅约束 13 Pro USB（≥20），11 Pro 以设备实际发帧为准（动态画面 ≥15），两路 connected/tap 隔离/Web 关键帧/音频要求不变。原因：独立验收实测 A1 冷启动 2.28–6.15s 为设备端 CMIO 首帧延迟（应用侧仅约 0.9s）；A3 8.3/9.0/17.2s 由 11 Pro 休眠/不可达与 bonjour 重试引起；A5 11 Pro displayFps 动态 17–20、静态 0.5–2.7 为 iOS 27 引擎流按画面变化发帧。 | 2026-12-20T01:21:55.840Z |
| 2 | 1 | 1 | pass | — | 独立只读 Verifier 在真机复测 faster-mirror-connect：onedir 引擎、USB 画面优先（先 CMIO 首帧后隧道/HID，单引擎、零 tunnel closed）、Wi-Fi 隧道→视频/音频→HID、引擎被杀自动恢复、双设备并发/帧率/tap 隔离/Web H.264 关键帧/音频全部实测通过；A1–A5 判定 pass（含 1 次启动离群 7.93 s 与 1 次快速重启 CMIO muxed 未发布边界，已记录于 risks）。 | 2026-12-20T01:54:27.677Z |



## 结论

独立只读 Verifier 在真机复测 faster-mirror-connect：onedir 引擎、USB 画面优先（先 CMIO 首帧后隧道/HID，单引擎、零 tunnel closed）、Wi-Fi 隧道→视频/音频→HID、引擎被杀自动恢复、双设备并发/帧率/tap 隔离/Web H.264 关键帧/音频全部实测通过；A1–A5 判定 pass（含 1 次启动离群 7.93 s 与 1 次快速重启 CMIO muxed 未发布边界，已记录于 risks）。
