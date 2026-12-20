# MirrorUE 本地 Fork 修改说明

> 基座：`KamilBourouiba/MirrorUE`（MIT），本地基线 commit `bae056b`
> 目标：一台 Mac 同时镜像/控制多台 iPhone；修复 H.264 Web 投屏、设置面板、残影等问题；默认 CMIO 视频 + HID-only 引擎。
> 状态：全部修改在工作区，**尚未提交**。

---

## 一、改动总览

| 类别 | 涉及文件 |
|---|---|
| 多设备（多实例隔离） | `Sources/DeviceKit/InstancePaths.swift`（新增）、`TunnelSession.swift`、`DeviceScreenCapture.swift`、`tools/engine/live_mirror.py` |
| 端口映射修复 | `TunnelSession.swift`、`App.swift` |
| 视频源：默认 CMIO + HID-only 引擎 | `tools/engine/live_mirror.py`、`CoreDeviceBridge.swift`、`App.swift` |
| H.264 Web 投屏 | `H264StreamEncoder.swift`、`LocalAPIServer.swift`、`App.swift` |
| 设置（30fps / Web API / 页面设置） | `MirrorUESettings.swift`、`LocalAPIServer.swift`、`App.swift` |
| 面板点击被拦截 | `SettingsPanel.swift`、`AIProviderSettingsPanel.swift`、`AgentPanel.swift`、`PerformancePanel.swift`、`PrivacyPanel.swift`、`FirstUseHintsOverlay.swift` |
| 11 Pro 拖动残影 | `App.swift`（`FrameView.tickFrame`） |
| 引擎诊断 / 兼容 | `rctl_patch.py`、`live_mirror.py` |
| 投屏音频（系统音频） | `DeviceScreenCapture.swift`、`AudioPlayback.swift`（新增）、`App.swift`、`LocalAPIServer.swift`、`MirrorUESettings.swift`、`SettingsPanel.swift` |
| 多设备控制台 `tools/control/` | 从 `ios-multidev` 合并：`src/control_center.py`、`device.py`、`mirrorue.py`、`ios_multidev.py`、`README.md` |
| 状态上报 | `App.swift`（`/v1/status` 增加 `udid` 字段） |
| 投屏快速连接 | `tools/build_engine.sh`、`TunnelSession.swift`、`App.swift`、`ConnectionState.swift`、`mirroring`、`install.sh`、`tools/package_app.sh` |
| 构建 | `Package.swift` |

---

## 二、逐项说明

### 1. 多设备支持（多实例隔离）

同一台 Mac 跑多个 `MirrorUE --web --web-port <port>` 实例时，原本所有实例共用 `/tmp/mirrorue_hid.sock`、`/tmp/mirrorue_video.sock`、`/tmp/mirrorue_video.shm`、`/tmp/mirrorue_rsd.json`，导致互相串扰（一台设备的触摸打到另一台）。

- **新增 `Sources/DeviceKit/InstancePaths.swift`**：按 `httpPort` 派生实例路径。默认实例（8090）保持原名，其它实例加 `-<port>` 后缀：
  - `rsdMeta` → `/tmp/mirrorue_rsd[-<port>].json`
  - `hidSocket` → `/tmp/mirrorue_hid[-<port>].sock`
  - `videoSocket` → `/tmp/mirrorue_video[-<port>].sock`
  - `videoSHM` → `/tmp/mirrorue_video[-<port>].shm`
- **`TunnelSession.swift`**：启动引擎时注入 `MIRRORUE_HID_SOCK`、`MIRRORUE_VIDEO_SOCK`、`MIRRORUE_VIDEO_SHM`、`MIRRORUE_RSD_META`；等待 RSD 元数据改用实例路径（timeout 5 → 10 秒，给多设备隧道建立留余量）。
- **`DeviceScreenCapture.swift`**：`init(deviceUDID:)` 新增；`findScreenDevice` 在多台 muxed 屏幕设备中按 `uniqueID == UDID` 精确匹配，`App` 传入 `session?.device.udid`。
- **`live_mirror.py`**：RSD 元数据写入 `MIRRORUE_RSD_META`（默认 `/tmp/mirrorue_rsd.json`）。

### 2. 端口映射修复

引擎的控制 HTTP 监听在 `--http-port + 1`（例如 8090 → 8091），但 App 与 `TunnelSession` 之前都指向 `httpPort` 本身，导致：

- `controlBaseURL` 指向 App 自己的 LocalAPI 而不是引擎；
- `waitUntilReady` 立刻命中本地 `/status`，不等引擎就绪，`waitForSession` 超时；
- 控制（HID）全部失败，状态显示 `not connected`。

修复：

- `TunnelSession.init`：`controlBaseURL = http://127.0.0.1:\(httpPort + 1)`
- `AppDelegate`：`control.baseURL = http://127.0.0.1:\(args.httpPort + 1)`
- `AppDelegate` 的 LocalAPI 端口：`MIRRORUE_API_PORT` 环境变量不再覆盖，直接用 `args.httpPort`（多实例各自监听自己的 Web 端口）。

### 3. 视频源：默认 CMIO + HID-only 引擎

发现 iOS 27 设备上 CMIO 采集与 CoreDevice 隧道会互相踢掉（开始 CMIO 会让设备断开 tunnel），而 CMIO 本身在 iOS 17+/macOS 14+ 上可用、120 fps、零拷贝。最终策略：

- **引擎默认 HID-only**（`tools/engine/live_mirror.py`）：
  - `MIRRORUE_DISPLAY_STREAM` 默认值 `"1"` → `"0"`；
  - 不启用 display stream 时设 `self._indigo_touch = True`，RSD 元数据写 `"display_stream": False`；
  - `DisplayService` 抛 `DeviceVersionNotSupportedError`（iOS < 27）时不再崩溃，保持 HID-only；
  - 触摸走 Indigo digitizer（`DIGITIZER_EVENT_START / POSITION / END`）；
  - 新增 `_tunnel_watchdog`：`USERSPACE_ACTIVE` 为假即 `os._exit(1)`，让 App 重启引擎（CMIO 启动后设备会踢掉旧 tunnel，重启后的新 tunnel 可稳定存活）。
- **App 选择视频源**（`App.swift` `startVideo`）：
  - `skipCMIO = MIRRORUE_SKIP_CMIO == "1"`；
  - `engineStreamsVideo = rsd?.displayStreamAvailable ?? false`（来自 meta 的 `display_stream`）；
  - `wantCMIO = !skipCMIO && !engineStreamsVideo`；
  - `keepExistingCMIO`：引擎重启期间保留已运行的 CMIO 会话，避免「停采集→重启采集→又踢隧道」循环；
  - `didRevealMirror` → `didFinishBoot`：引擎退出恢复改在 boot 完成后才触发。
- **`CoreDeviceBridge.RsdSession`**：新增 `displayStreamAvailable`（解析 meta 的 `display_stream`，默认 true）。
- **引擎 HEVC 流路径的 H.264/JPEG 推流**（`App.swift` `FrameView.present(slot:)`，仅在 `MIRRORUE_DISPLAY_STREAM=1` 时用到）：
  - 用 `CVPixelBufferCreateWithBytes` 零拷贝包装共享内存 slot（BGRA + ring stride），分别喂给 `H264StreamEncoder` / JPEG 编码器；
  - 引擎流帧也遵守 Frame rate 设置（按 `targetFPS` 节流）。

### 4. H.264 Web 投屏修复

- **`H264StreamEncoder.swift`**：AVCC 长度前缀原来按 `Int32(dataPtr[offset])`（`Int8` 符号扩展）解析，长度字节 ≥ `0x80` 时变成巨大负数，循环 `break`，大关键帧只剩 22 字节的 SPS/PPS，IDR 被整帧丢弃。改为 `UInt8` 无符号解析。
- **`LocalAPIServer.swift`**（WebSocket 服务端）：
  - 先 `requestKeyframe()` 再订阅帧流，避免强制关键帧之前编码出的 delta 漏进连接；
  - 新连接在收到第一个关键帧（`packet[0] == 0x01`）之前丢弃快照帧和 delta 帧。
- **Web 页面 JS**：
  - 新增 `awaitingKey`：连接成功、`configure()`、解码出错时置 `true`；
  - 在关键帧到达之前收到的 delta 直接 `return`，不调用 `decode()`、不打 `Decode chunk error`、不反复请求关键帧。

### 5. 设置：30fps、Web 设置界面、API

- **`MirrorUESettings.swift`**：
  - `FrameRate` 新增 `case fps30 = 30`（标题 `30 fps`，`captureFPS` 返回 30）；Web/App 下拉框自动包含。
  - 新增 `launchEnv` 快照（在 `applyToEnvironment()` 写环境变量之前捕获），`captureFPS` / `keyboardMode` / `landscapeHome` 读它而不是实时 `ProcessInfo.processInfo.environment`，修复「Web/App 改设置后被自己写的 env 读回冻结」的问题。
- **`LocalAPIServer.swift`**：
  - 新增 `GET /v1/settings`、`POST /v1/settings`（同 `/settings`）；
  - payload 返回当前 `settings`（frameRate / keyboard / landscape / showTouches）与 `options`（各下拉项 value/title）；
  - 新增 `onSettingsApplied` 回调（参数：是否需要重启采集）；
  - Web 页面新增 “⚙️ Mirror Settings” 卡片：Frame rate / iPhone keyboard / Landscape touch 下拉 + Show touches 复选框 + 保存状态提示。
- **`App.swift`**：设置回调里重启 CMIO 采集并更新 `metalView.preferredFramesPerSecond`。

### 6. 面板内点击无反应（下拉框、按钮、复选框）

`SettingsPanel` 等面板在覆盖全屏的遮罩层上挂了 `NSClickGestureRecognizer`（用于「点背景关闭面板」）。AppKit 中手势识别器优先于子视图接收鼠标事件，点击落在卡片内时识别器认领但又不关闭面板，控件就收不到点击。

修复（6 个面板统一）：识别器设 `delegate = self`，实现

```swift
func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                       shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
    !effect.frame.contains(convert(event.locationInWindow, from: nil))
}
```

涉及：`SettingsPanel`、`AIProviderSettingsPanel`、`AgentPanel`、`PerformancePanel`、`PrivacyPanel`、`FirstUseHintsOverlay`。`PrivacyPanel` 的 `effect` 由局部变量提升为属性以便 delegate 使用。

### 7. 11 Pro 左右拖动残影

`FrameView.tickFrame()` 通过 `DispatchQueue.main.async { self.draw(in: self) }` 直接调用 MTKViewDelegate 方法，绕过了 `MTKView` 自身的 drawable 生命周期（`currentDrawable` / `currentRenderPassDescriptor` 拿到已 present 过的 drawable → `Each CAMetalLayerDrawable can only be presented once!`），拖动时只在少数帧跳变并留下拖影。改为调用 MTKView 自己的入口 `self.draw()`。

> 13 Pro 走 CMIO 连续路径（`isPaused = false`，MTKView 自己的 display link 驱动），从未经过 `tickFrame()`，所以之前没有残影；11 Pro 走引擎流/共享内存路径时按需绘制，暴露了该 bug。

### 8. 引擎诊断与兼容

- **`tools/engine/rctl_patch.py`**：
  - `vs._is_key_nal(nt)` → `vs.is_key_nal(nt)`（pymobiledevice3 中对应方法没有前导下划线，之前首个 slice NAL 就抛 `AttributeError`，`_udp_recv_and_pipe` 任务静默结束）；
  - 统计 RTP 序号缺口 `_rtp_seq_gaps` 与丢弃的 AU 数 `_rtp_au_dropped`。
- **`tools/engine/live_mirror.py`**：
  - 包装 `_on_decode_error_from_worker` 统计 `_decode_errors`；
  - `/status` 多返回 `decode_errors`、`rtp_seq_gaps`、`rtp_au_dropped`。

### 9. 投屏音频（系统音频）

CMIO 的 muxed 屏幕采集设备除视频外还提供**系统音频输出**（LPCM float32、非交错、48 kHz、2 声道），镜像时把音频一并投送：

- **`DeviceScreenCapture`**：同一 `AVCaptureSession` 上增加 `AVCaptureAudioDataOutput`；回调里用两步法 `CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer`（先取 needed 大小，再以恰好大小调用）取数据，float32 非交错 → 交错 s16le 48 kHz 立体声 PCM，通过 `onAudio` 回调抛出。
- **`AudioPlayback.swift`（新增）**：Mac 本机播放（`AVAudioEngine` + `AVAudioPlayerNode`，float32 缓冲）。
- **`LocalAPIServer`**：`pushAudio` 广播；新增 WebSocket `/v1/audio`（binary 帧，原始 s16le 48 kHz stereo PCM）；`/v1/settings` 增加 `playAudio`。
- **`App.swift`**：`handleCapturedAudio` 把 PCM 推给 `LocalAPIServer`，并按 `MirrorUESettings.playAudio` 交给本机播放；`/status` 增加 `audioBuffers` / `audioClients`。
- **`MirrorUESettings`**：新增 `playAudio`（默认 true，`MIRRORUE_AUDIO=0` 覆盖）。
- **设置界面**：App 设置面板与 Web 设置卡片各加「Play audio on this Mac」；Web 顶栏新增 🔊 Audio 按钮（浏览器需用户点击后才允许播放，默认静音）。
- **Web 页面**：Web Audio API 播放（`AudioContext` 48 kHz + `AudioBufferSourceNode` 抖动缓冲 ~60 ms），断线自动重连。

> 注意：静音期间 CMIO 仍会持续输出零值音频缓冲（48 kHz × 2ch × s16le ≈ 192 KB/s）；无声时不会再有「没有音频缓冲」的情况。
> 只有 CMIO 视频路径（默认）才有音频；`MIRRORUE_DISPLAY_STREAM=1` 引擎流模式下没有此音频流。

### 10. 构建

- **`Package.swift`**：移除 `MirrorUEAppTests` test target（避免本地构建/依赖阻塞）。

### 11. 投屏快速连接（onedir 引擎 + USB 先画面后控件）

原来连接慢的两个来源：PyInstaller `--onefile` 每次启动把 45 MB 归档解包成 78 MB / 2034 个文件（`MirrorUEEngine --help` 约 6 秒，冷启动到 `Tunnel up` 约 10–18 秒）；USB 路径先建隧道再启动 CMIO，CMIO 启动会断开刚建的隧道导致引擎退出重启（再叠加约 11–15 秒）。

- **`tools/build_engine.sh`**：改为 PyInstaller `--onedir`，产物为 `bin/MirrorUEEngine/MirrorUEEngine` + `_internal/`，无需每次解包；移除未使用的 `IPython` 隐藏导入并排除 `pymobiledevice3.cli`。
- **`Sources/DeviceKit/TunnelSession.swift`**：`resolveEngine()` 同时支持 onedir 目录（目录下的 `MirrorUEEngine`）和旧的单文件布局；`MIRRORUE_ENGINE` 也可指向目录或可执行文件。
- **`Sources/MirrorUEApp/App.swift`**：
  - USB（HID-only 引擎，默认）连接改为 **screen-first**：先启动 CMIO 采集，再建立 CoreDevice 隧道/HID，避免 CMIO 打断隧道导致重启；首帧到达立即显示画面，控件就绪后进入 `Connected`。
  - 新增 `controlsReady`：HID/隧道未就绪时控制 API 不暴露控件；`startVideo` 复用已运行的 CMIO 会话（引擎重启恢复时不重复启动采集）。
  - 重试前的固定等待 1.2 秒降为 0.3 秒。
  - 新增 `makeCMIOCapture()` / `startCMIOCaptureFirst()` 抽取 CMIO 创建与等待逻辑。
- **`Sources/MirrorUEApp/ConnectionState.swift`**：新增 `startingScreen`（Starting screen capture…）和 `connectingControls(link:)`（画面已出、控件连接中）两个状态，步骤顺序与 screen-first 一致。
- **`mirroring` / `install.sh` / `tools/package_app.sh`**：查找、复制、签名引擎时兼容 onedir 目录布局（也保留旧单文件布局）。

---

## 三、构建与运行

```bash
cd /Users/mac/projects/MirrorUE

# 一键重建 Swift App + 冻结引擎（约 1.5 分钟）
./tools/build_engine.sh
# 产物：bin/MirrorUE、bin/MirrorUEEngine/（onedir：MirrorUEEngine 可执行文件 + _internal/）

# 只重建 Swift App
swift build -c release --product MirrorUE
cp -f .build/arm64-apple-macosx/release/MirrorUE bin/MirrorUE

# 只重建冻结引擎（PyInstaller onedir）
rm -rf ./bin/MirrorUEEngine
python3 -m PyInstaller --noconfirm --clean --onedir --name MirrorUEEngine \
  --distpath ./bin --workpath ./.build/pyinstaller --specpath ./.build/pyinstaller \
  --paths ./tools/engine --hidden-import=live_mirror --hidden-import=vt_direct \
  --hidden-import=rctl_patch --hidden-import=video_socket --hidden-import=muvs_shm \
  --hidden-import=hid_socket --hidden-import=keyboard_map \
  --exclude-module=IPython --exclude-module=pymobiledevice3.cli \
  --collect-submodules=pymobiledevice3 --collect-submodules=pmd_pytcp \
  --collect-submodules=construct --collect-data=pymobiledevice3 \
  --collect-all=apple_compress --collect-submodules=pyimg4 --collect-data=pyimg4 \
  tools/mirrorue_engine.py
# 可执行文件：./bin/MirrorUEEngine/MirrorUEEngine
```

多设备启动（每台一个 web 端口）：

```bash
./bin/MirrorUE --udid 00008030-001E1C4E2610802E --web --web-port 8090   # 11 Pro → http://127.0.0.1:8090/web
./bin/MirrorUE --udid 00008110-00094D9836E8401E --web --web-port 8092   # 13 Pro → http://127.0.0.1:8092/web
```

无桌面窗口（仅 HTTP/Web 服务；不显示 Dock 图标与菜单栏，需显式指定 `--udid`，按 Ctrl+C 退出）：

```bash
./bin/MirrorUE --headless --udid 00008110-00094D9836E8401E --transport usb --web --web-port 8092
```

别名 `--web-only` / `--no-window`。无窗口模式下网页与 HTTP API 功能与桌面端一致；帧计数、H.264/JPEG 推流与引擎 MUVS slot 回收在 `FrameView` 内走无窗口路径（编码/回收不依赖窗口显示）。

---

## 四、环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `MIRRORUE_DISPLAY_STREAM` | `0` | `1` = 引擎走 CoreDevice display stream（HEVC，需 iOS 27+）；`0` = HID-only，视频由 CMIO 提供（默认） |
| `MIRRORUE_SKIP_CMIO` | 未设置 | `1` = App 不启动 CoreMediaIO 采集（配合上面的 `=1` 使用） |
| `MIRRORUE_CAPTURE_FPS` | 设置值/120 | 启动期覆盖帧率（1–240） |
| `MIRRORUE_KB_PHONE` | 设置值 | 启动期覆盖手机键盘模式 |
| `MIRRORUE_AUDIO` | 设置值/1 | `0`/`false` 关闭 Mac 本机播放投屏音频（网页按钮不受影响） |
| `MIRRORUE_HID_SOCK` / `MIRRORUE_VIDEO_SOCK` / `MIRRORUE_VIDEO_SHM` / `MIRRORUE_RSD_META` | 按端口派生 | 多实例 IPC 路径（`TunnelSession` 自动注入） |

---

## 五、已验证

| 项目 | 结果 |
|---|---|
| 两台 iPhone 同时投屏（11 Pro 8090 / 13 Pro 8092） | 均 `connected: true`、`codec: coremediaio`、~120 fps |
| 两台设备点击 / 滑动 / Home | HID 正常（UniversalHID / Indigo） |
| 剪贴板读/写（CoreDevice pasteboard） | 两台均通过 |
| H.264 Web 投屏 + WebCodecs 硬解 | 两路均正常；新连接在关键帧到达前不调用 `decode()`，console 0 错误 |
| 设置面板下拉框 / 按钮 / 复选框 | 真实鼠标点击可用；60 fps 设置保存并生效；30 fps 可在菜单中选 |
| 引擎日志 | `display stream disabled (MIRRORUE_DISPLAY_STREAM default 0) — HID-only engine, video via MediaKit` |
| 11 Pro 左右拖动 | 无残影 |
| 投屏音频（13 Pro 微信 4″ 语音） | ✅ CMIO 音频流 → 本机播放 + Web `/v1/audio`（s16le 48k stereo）；WebSocket 录得音频并经 whisper 识别出语音内容 |
| 投屏音频（11 Pro） | ✅ `/v1/audio` 正常出流（静音期间为 0 值 PCM，~46.9 帧/秒） |

---

## 六、已知说明

- **状态栏 9:41 + 满电**：CMIO 采集通道激活期间，iOS 会把状态栏替换成演示状态栏（时间固定 09:41、电量 100%、Wi-Fi/信号满格、隐藏运营商）；设备真实时间、电量不受影响，断开/停止采集即恢复。这是 iOS 行为，不是本 fork 的 bug。
- iOS 17/18 设备无法使用引擎 display stream，只能走 CMIO 视频 + HID-only 引擎。
- 本 fork 的所有改动仍在工作区，未 `git commit`，也未推送到任何远端。

---

## 七、多设备控制台（`tools/control/`）

从原 `ios-multidev` 项目合并而来（Python SDK + CLI），作为多设备控制面：
`ControlCenter.start()` 通过 `pymobiledevice3 usbmux list` 发现 USB 设备，按 `8090 + 2*i`
分配每台设备的 worker 端口（引擎占 `port + 1`），逐个启动
`bin/MirrorUE --udid <UDID> --transport <auto|usb|wifi> --web --web-port <port>`，
等待 `/v1/status` 返回 `connected` 且 `udid` 匹配后标记可用；`stop()` 统一终止 worker。

| 修复/改动 | 说明 |
|---|---|
| 端口映射 | `DeviceManager` 改 `base_port=8090, port_step=2`；`ControlCenter.start()` 按设备分配端口并绑定各自的 `MirrorUEController`（原来所有设备默认 8090） |
| 自动启动 worker | `auto_spawn` 默认开启（`--no-spawn` 可关闭）；`mirrorue` 子命令改为手动 attach（`register_mirrorue`） |
| 移除 tunneld | 删除 `pymobiledevice3 remote tunneld` 子进程（引擎自建隧道） |
| 就绪判定 | `is_ready()` 只看 `connected`（不再要求 `displayFps > 1`）；`status()` 不可达时返回 `{}` |
| 滑动时长 | `DeviceHandle.swipe` 把 `duration` 秒转成 `ms` 传给 MirrorUE |
| 截图 | 优先 MirrorUE worker 帧（`/v1/vision/frame`，无隧道/DDI 依赖），失败再回退 DVT |
| 清理 | 删除硬编码 sudo 密码/UDID 的 `start_mirrorue.sh`、旧截图、样例坐标改归一化 0..1 |
| 端口校验 | `/v1/status` 增加 `udid`，worker 就绪时校验端口归属，防串台 |

用法见 `tools/control/README.md`。
