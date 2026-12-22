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

---

## 八、iOS 16（< 17.4）BLE HID 控制后端

iOS 16 没有 CoreDeviceProxy，免 root 建不了 CoreDevice HID 隧道（旧逻辑会一直显示
`Couldn’t connect`，只能看画面）。现在 USB 连接时若引擎报告 `CoreDeviceProxy unavailable
(iOS < 17.4)` / `No-root userspace tunnel unavailable`，Mac 会自动切换为 **BLE HID**
控制后端：Mac 通过 CoreBluetooth 广播 HID over GATT（相对鼠标 + 键盘 + Consumer），
iPhone 在辅助触控里把 `MirrorUE` 当作蓝牙鼠标/键盘连接即可。

### 使用步骤（iPhone X / iOS 16.7.16 已验证）

1. iPhone 用 USB 连 Mac、解锁。
2. iPhone `设置 → 辅助功能 → 触控 → 辅助触控` → 打开。
3. 同一页 `设备 → 蓝牙设备` → 选择 **MirrorUE**（Mac 需开启蓝牙并授权 MirrorUE 使用蓝牙）。
4. 正常启动 MirrorUE（`./bin/MirrorUE --udid <UDID> --transport usb --web --web-port 8090`）。
   首次连接时引擎会先报错再自动切换，日志出现：
   `MirrorUE: iOS ? has no CoreDevice HID tunnel — using Bluetooth HID fallback`
   `BLEHID: host subscribed to relativeMouse ...`

### 实现要点

- 新增 target `BLEHIDKit`：
  - `BLEHIDPeripheral`：GATT 服务 0x1812（HID）、0x180A（Device Info）、0x180F（Battery）、0x1801（GATT）；
    报告 ID：1 键盘、3 相对鼠标（buttons/dx/dy/wheel）、4 Consumer；订阅/退订与 pending 队列流控。
  - `PointerFrame` + `BLEHIDBackend`：CMIO 画面做闭环指针定位。iOS 16 的指针加速曲线
    非线性，线性校准不可靠，因此采用「参考帧 + 角标停放」法：
    1. 向离目标最远的屏幕角落发送大量相对移动，把指针压到角落并截取参考帧（角标 ghost blob 忽略半径 170 px）。
    2. 向屏幕内推一下让指针出现在参考帧 diff 中；之后每次相对移动后都在参考帧 diff 里找
       29×29 左右的圆形指针 blob（RGB 最大通道差 > 6，面积/长宽比/填充率过滤图标高亮和状态栏噪声），
       等待连续两帧稳定后再更新位置，按 `HID 位移 → 像素` 实测比例闭环逼近目标。
    3. 指针悬停在主屏图标上时图标动画会与指针合并；最后一步若预测位置已在容差内则直接点击。
  - `tap`：闭环定位 → 鼠标左键按/放（80 ms）。`touch`/`release`（鼠标拖动、脚本 swipe）：
    先闭环定位到起点，再按住左键做相对移动，松手；拖动过程开环使用定位阶段测得的比例。
  - `button`：Home = `Cmd+H`、Lock = `Cmd+L`（iOS 16 上 Consumer AC Home 不触发 Home）；
    Volume/Mute 用 Consumer 0xE9/0xEA/0xE2。键盘修饰键按 ControlKit 位序转换到 HID。
  - `pasteText`：ASCII 直接发键；非 ASCII 的汉字尝试转拼音 + 空格（依赖手机处于拼音输入源），
    其余字符跳过。
- `ControlKit`：新增 `ControlHIDBackend` 协议，`ControlClient` 增加 `backend` 属性；
  设置后 `button/key/touch/tap/releaseTouch/pasteText/keyboardReset` 全部改走 BLE 后端，
  桌面窗口、Web `/v1/*`、Workflow 播放器复用同一入口。
- `App.swift`：`/status` 新增 `controlBackend`（`ble-hid` / `coredevice`）、`controlsReady`、
  `bleHID`（`name/state/advertising/subscribed/reports/pairing`）；`udid` 在无引擎时回退 `lastBootDevice`；
  连接徽标显示 `coremediaio · BLE HID`；诊断输入传输显示 `Bluetooth HID (BLE)`。
  `TunnelSession` 捕获引擎 stderr 里的 `CoreDeviceProxy unavailable / no-root userspace tunnel`
  作为自动切换信号（`MIRRORUE_FORCE_BLE_HID=1` 可跳过引擎直接走 BLE，`MIRRORUE_DISABLE_BLE_HID=1` 禁用回退）。
- `install.sh` Info.plist 增加 `NSBluetoothAlwaysUsageDescription`。

### 环境变量

| 变量 | 说明 |
|---|---|
| `MIRRORUE_DISABLE_BLE_HID` | `1` = 不在引擎失败后回退 BLE（保持旧行为） |
| `MIRRORUE_FORCE_BLE_HID` | `1` = USB 模式直接使用 BLE 后端，不启动引擎 |
| `MIRRORUE_BLE_NAME` | 覆盖广播/配对名（默认 `MirrorUE`） |
| `MIRRORUE_BLE_TRACE` | `1` = 在 stderr 输出指针 blob/定位步骤调试日志 |

### 已知限制

- 每台 iPhone 用单个 BLE HID 外设；同一 Mac 同时开多个 iOS 16 实例时会争用同一 BLE 广播（建议一次一台 iOS 16）。
- 指针为**相对指针**：单指针，不支持双指缩放/旋转；tap 一次约 1–3 秒（含角标泊靠/闭环逼近），
  跨屏幕/切 App 后需要重新建参考帧。`/v1/home` 仍是 CoreDevice 宏（jiggle 点击 + 两次上滑手势），
  BLE 下较慢但最终可达主屏；桌面 Dock 的 Home 按钮走 `button("home")` 的 `Cmd+H`，更快。
- 键盘输入走手机当前硬件键盘输入源；ASCII/数字/标点已验证（Notes 中自动更正/首字母大写属 iOS 行为）。
  中文需手机切到拼音输入源，按拼音首候选输入；emoji 等无 HID 键位的字符不支持。
- `button("lock")` 以 `Cmd+L` 发送，音量使用 Consumer 报告（未逐一实测）。
- 首次启动需要 macOS 蓝牙 TCC 授权；从终端/托管进程启动时授权会记在宿主进程名下。
- 已验证（iPhone X iOS 16.7.16）：BLE 自动回退/订阅；`/v1/tap` 打开设置与电池页；`/v1/swipe` 滚动列表；
  `/v1/type` 英文/数字/空格写入备忘录；`/v1/button home` 的 `Cmd+H` 与 `/v1/home` 宏回主屏。
