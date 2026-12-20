# 目标

缩短 MirrorUE 投屏从触发连接到画面出现、触摸/键盘可用的等待时间。覆盖 USB（CoreMediaIO 画面 + CoreDevice 隧道 HID）与 Wi‑Fi（CoreDevice display stream + 隧道 HID）两种链路，以及连接中断后的自动恢复；不改变现有画质、帧率、输入能力和设备支持范围。

# 范围

已调查到的现状与瓶颈（2026-12-19/20 实测日志）：

1. **引擎冷启动开销**：引擎是 PyInstaller `--onefile` 冻结产物（45 MB，内含 Python 解释器、pymobiledevice3 及依赖，约 2034 个文件）。每次启动 PyInstaller bootloader 先把压缩包解压到 `$TMPDIR/_MEI*/`（实测解压后 78 MB、2034 个文件），再启动 Python 并导入模块，退出后删除临时目录。`./bin/MirrorUEEngine --help` 实测约 5.8–6.0 秒；带无效 UDID 启动到设备查找失败约 9.8 秒；真实 Wi‑Fi 启动引擎到 `Tunnel up` 实测约 9.9 秒（隧道握手本身通常约 1–2 秒）。历史日志中 app 启动到 `Tunnel up` 约 10–18 秒（13 Pro USB 10.1–18.4 秒，11 Pro Wi‑Fi 16.1 秒）。`Tunnel up` 之后到 control/HID/采集就绪只需约 0.3–0.8 秒。
2. **USB 首次连接时 CMIO 采集打断隧道**：当前流程先建立 CoreDevice 隧道，再启动 CMIO 屏幕采集。实测 4 份 USB 启动日志中 3 份在 `MediaKit: presenting via ...` 后数秒出现 `userspace tunnel transport closed (device disconnected?)`、引擎退出并重启（额外约 11–15 秒）。例：13 Pro 14:48:02 启动 → 14:48:20 Tunnel up → 14:48:24 隧道断开 → 14:48:40 重启后 Tunnel up。此前的验证已确认：CMIO 启动会杀掉已存在的隧道，但 CMIO 运行之后新建的隧道不受影响。
3. **启动路径中的固定等待**：`boot` 失败重试前等待 1.2 秒；`DeviceScreenCapture.findScreenDevice` 最多 15 次（每次 RunLoop 0.05s + sleep 0.05s）；`TunnelSession.start` 同步执行 `lsof | xargs kill` 等。可评估优化。
4. **引擎退出后的自动恢复**：当前重启引擎走完整冷启动（约 11–18 秒），随冷启动优化同步缩短。

具体实现方法由 Build 决定，方向包括：
- 引擎改为 onedir 目录形态，消除每次启动的重复解包开销（用户已确认 Q2）。
- USB 链路先启动屏幕采集、再建立隧道并附加 HID，避免 CMIO 打断首次连接隧道；画面先于控件显示（用户已确认 Q1）。
- 缩短引擎退出后的自动恢复耗时，并去除不必要的固定等待。
- 保持双设备并行（独立端口与 socket/shm 路径）、Web 投屏、音频、HID 输入与现有 API 行为。

## 目录结构

预计修改（按实际改动调整）：

- `tools/build_engine.sh`：引擎构建方式与产物布局（onedir）。
- `Sources/DeviceKit/TunnelSession.swift`：引擎路径查找（兼容 onedir 目录）、进程启动与就绪等待。
- `Sources/MirrorUEApp/App.swift`：连接启动顺序、状态推进（先画面后控件）与恢复。
- `Sources/MediaKit/DeviceScreenCapture.swift`：采集启动/设备发现时序（如需）。
- `install.sh`、`tools/package_app.sh`、`mirroring`、`tools/control/`：随产物布局更新引擎路径处理。
- `README.md`、`docs/FORK-CHANGES.md`：更新构建与产物说明（产物布局变化）。

# 非目标

- 不改变画面质量、分辨率、帧率（CMIO 120fps、Web H.264 编码等）。
- 不新增 UI 树/WDA 等自动化能力，不修改键盘坐标、输入法、剪贴板逻辑。
- 不改变 iOS 版本支持矩阵与 `--source airplay`（iOS 18 无线 AirPlay）采集机制。
- 不修改 AI/Agent 面板及其他无关功能。

# 验收示例

1. **USB 首帧（13 Pro，iOS 18.7.8，`--transport usb`）**：从启动 `./bin/MirrorUE --udid 00008110-00094D9836E8401E --transport usb --web --web-port <port>`（或界面点击 Connect）到 `/status.connected=true`（首帧已显示）不超过 7 秒（真机实测 2.28–6.15 秒：设备活跃/短间隔重连时 1.3–3 秒，冷启动其余时间为 iPhone 设备端 CMIO 首帧唤醒延迟 2.5–5.4 秒，应用侧从进程启动到 startRunning 完成约 0.9 秒）；连接期间日志不出现 `userspace tunnel transport closed`，且该次连接只启动一次引擎进程（`TunnelSession engine=` 仅出现一次）。
2. **USB 控件就绪（13 Pro，iOS 18.7.8，`--transport usb`）**：从同一连接触发时刻算起，8 秒内 `/status.engineAlive=true` 且日志出现 `UniversalHID connected`，`POST /v1/tap` 返回 `ok:true` 并对设备产生可见点击效果。
3. **Wi‑Fi 首帧与控件（11 Pro，iOS 27.3，`--transport wifi`）**：在 11 Pro 已唤醒且 Wi‑Fi 可达时，从启动/点击 Connect 到 `/status.connected=true` 不超过 10 秒，到日志出现 `UniversalHID connected` 且 `POST /v1/tap` 成功不超过 16 秒；期间引擎日志无异常重启。设备休眠或暂不可达导致的 bonjour 超时与重试不作为超时失败（设备唤醒可达后应能完成连接）。
4. **自动恢复（13 Pro，USB）**：连接稳定后终止当前引擎进程（模拟隧道丢失）；从 `MirrorUE: engine exited` 日志到新引擎 `Tunnel up` 且 `/status.connected=true`、`displayFps>0` 恢复不超过 8 秒。
5. **多设备与功能回归**：13 Pro（USB）与 11 Pro（Wi‑Fi）同时运行时，两路 `/status.connected=true`；13 Pro `displayFps ≥ 20`，11 Pro 为 Wi‑Fi 引擎流、帧率随画面刷新变化（动态画面 ≥ 15，静态画面不设下限）；对其中一台执行 `/v1/tap` 生效且另一台画面不受影响；Web 页面 `/v1/ws?codec=h264` 收到关键帧，音频通道有数据（`audioBuffers` 增长或 `/v1/audio` 有 PCM）。

# 约束与不变量

- 默认路径保持 USB CMIO 画面 + HID-only 引擎；iOS 27+ Wi‑Fi 保持 CoreDevice display stream + HID。
- 保留 `/status`、`/v1/*` API 字段和语义（`connected` 表示首帧已显示；`engineAlive` 表示引擎存活）。
- 保留多设备并行能力：每个实例使用独立端口与 `/tmp/mirrorue_*` socket/shm 路径。
- 引擎产物改为 onedir 目录后，`./tools/build_engine.sh`、`bin/MirrorUE` 的引擎定位、`mirroring`、`install.sh`、`package_app.sh` 必须保持一致并可用；保留 `MIRRORUE_ENGINE` 覆盖。
- Swift 构建与 Python 引擎构建均需通过。

# 决策

- D1（已定）：工作区隔离使用 current。
- D2（已定，Q1）：USB 连接时先显示画面、触摸/键盘稍后可用；控件就绪前状态明确提示正在连接控制。
- D3（已定，Q2）：引擎改为 PyInstaller onedir 目录形态，不再使用每次启动都解包的 onefile 单文件。
- D4（实现选择）：USB 链路先启动 CMIO 采集再建立 CoreDevice 隧道，以消除 CMIO 打断首次连接隧道导致的引擎重启；Wi‑Fi 链路维持隧道→视频→HID 顺序。
- D5（已定，需求校准 2026-12-20）：独立验收后按真机实测校准 A1/A3/A5 的验收阈值，候选实现保持 `faster-mirror-connect:3` 不变——A1 USB 首帧 ≤7 秒（覆盖设备端 CMIO 冷启动唤醒延迟）；A3 11 Pro 已唤醒且可达时首帧 ≤10 秒、HID+tap ≤16 秒；A5 帧率下限仅约束 13 Pro USB（≥20），11 Pro 以设备实际发帧为准（动态画面 ≥15）。原因：A1 冷启动实测 2.28–6.15 秒，应用侧仅约 0.9 秒；A3 慢例由 11 Pro 休眠/不可达与 bonjour 重试引起；A5 11 Pro 动态 17–21、静态 0.5–2.7，为 iOS 27 引擎流按画面变化发帧。

# 待解决问题

无。

# 验证预期

- 使用真实设备测量连接耗时并与基线对比：iPhone 13 Pro（USB，CMIO；iOS 18.7.8）与 iPhone 11 Pro（Wi‑Fi，muvs3；iOS 27.3），按校准后的验收示例 1–5 判定（A1 首帧 ≤7 秒；A3 设备唤醒可达时首帧 ≤10 秒、HID+tap ≤16 秒；A5 13 Pro ≥20fps、11 Pro 动态 ≥15fps）。
- 测量方式：启动 `./bin/MirrorUE --udid <UDID> ... --web --web-port <port>` 或通过设备选择器触发连接，记录从触发到 `/status.connected=true`（首帧显示）以及到日志 `UniversalHID connected` / `/v1/tap` 成功（HID 可用）的耗时；同时检查引擎日志与 `/status.engineAlive`。
- 检查连接建立期间日志不再出现 `userspace tunnel transport closed` 导致的首次连接引擎重启。
- 验证 `./tools/build_engine.sh` 生成的 onedir 引擎被 `bin/MirrorUE` 正确找到并启动；`mirroring`、`install.sh`、`package_app.sh` 的引擎路径处理同步更新且可用。
- 回归检查：Swift 构建、引擎构建、双设备同时运行、Web 投屏与音频、HID 点击/输入。
