# mirror-connect

MirrorUE 建立与恢复 iPhone 投屏连接的完整行为。

## 连接启动与就绪顺序

### USB（CMIO 画面 + CoreDevice 隧道 HID）

- 触发连接（启动 `bin/MirrorUE --udid <UDID>` 或设备选择器 Connect）后，先启动 CoreMediaIO 屏幕采集并尽快呈现首帧；画面显示不等待 CoreDevice 隧道建立。
- 在 CMIO 采集已启动并运行后，再启动/连接 CoreDevice 隧道并附加 HID（UniversalHID）与键盘控制；CMIO 启动不得导致隧道被断开、引擎退出或触发二次重启。
- 画面显示后，若 HID 尚未就绪，界面状态明确显示正在连接控制；HID 就绪后进入 Connected。触摸/键盘操作在 HID 就绪后可用。
- 同一已有 CMIO 采集在引擎重启期间保持运行，避免停止/重启采集再次打断新隧道。
- 时序预期：设备活跃或短间隔重连时首帧通常 1.3–3 秒；前一次完整会话后冷启动受 iPhone 设备端 CMIO 首帧唤醒延迟影响，首帧可达 4–6 秒；验收上限为从进程启动到 `/status.connected=true` ≤7 秒。应用侧负责在进程启动早期同步启动 CMIO 采集（约 0.9 秒内完成 startRunning）。

### Wi‑Fi（iOS 27+ CoreDevice display stream + 隧道 HID）

- 维持先建立 CoreDevice 隧道、再启动视频/音频流与 HID 的顺序。
- 引擎进程启动不再重复解包冻结包；连接总耗时满足验收示例中的时间目标。
- 保持既有双设备并行能力：每个实例使用独立端口与 `/tmp/mirrorue_*` socket/shm 路径。
- 时序预期：在 11 Pro 已唤醒且 Wi‑Fi 可达时，从启动/点击 Connect 到 `/status.connected=true` ≤10 秒，到 HID 就绪且 `/v1/tap` 成功 ≤16 秒；设备休眠或暂不可达导致的 bonjour 超时与重试不计为超时失败，设备唤醒可达后应能完成连接。
- 帧率语义：13 Pro USB（CMIO）稳定 ≥20 fps；11 Pro Wi‑Fi（引擎 display stream）帧率随设备画面刷新变化，动态画面 ≥15 fps，静态画面可显著低于该值且不设下限。

## 引擎构建与产物

- 引擎使用 PyInstaller onedir 目录形态构建与发布：`./tools/build_engine.sh` 生成包含可执行文件及其依赖的 `bin/MirrorUEEngine/` 目录，不再生成每次启动都解包的 onefile 单文件。
- `MirrorUE` 的引擎定位与启动逻辑支持 onedir 目录（同时保留 `MIRRORUE_ENGINE` 环境变量覆盖与 `bin/MirrorUEEngine` 既有查找约定，兼容可执行文件或包含同名可执行文件的目录）。
- `mirroring`、`install.sh`、`tools/package_app.sh` 等安装/打包脚本随 onedir 布局更新引擎复制路径，保证 `MirrorUE.app` 内的引擎可被定位与启动。
- 构建脚本仍可通过 `./tools/build_engine.sh` 一次完成 Swift app 与 Python 引擎构建。

## 状态与 API 语义

- `/status`：`connected` 在首帧显示后为 `true`；`engineAlive` 反映当前引擎进程是否存活；`state` 在画面显示后、HID 就绪前为连接控制中的提示，HID 就绪后为 `Connected`。多设备并行时两路均应为 `connected=true`；`displayFps` 反映实际呈现帧率（13 Pro USB ≥20；11 Pro Wi‑Fi 随画面刷新变化）。
- `/v1/*` 接口（tap/swipe/type/clipboard/frame/ws/settings 等）保持既有字段与行为；Web 投屏与音频采集保持可用。

## 自动恢复

- 引擎意外退出或隧道丢失后，自动重启引擎并重建隧道，恢复首帧与 HID；恢复耗时不出现因 CMIO 启动而额外触发一次的引擎重启。
- 连接失败时保持既有重试与失败提示行为，不出现无限阻塞。

## 非目标

- 不改变分辨率、帧率、编码器与画质策略；不修改键盘坐标、输入法、剪贴板逻辑；不改变 iOS 版本支持矩阵与 `--source airplay` 采集机制。
