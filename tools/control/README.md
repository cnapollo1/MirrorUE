# iOS Multi-Device Control Center (`tools/control`)

Python control plane for **multiple iPhones at once**, built on the MirrorUE fork in this repo.

- **MirrorUE workers** (Swift app + Python engine, one process per iPhone) provide screen mirroring and HID input (`tap`, `swipe`, `type`, `home`, buttons).
- **pymobiledevice3** covers clipboard, simulated location, app management and DVT screenshots.

```
ControlCenter (this package)
 ├─ worker 1: bin/MirrorUE --udid <UDID> --web --web-port 8090  → engine on 8091
 ├─ worker 2: bin/MirrorUE --udid <UDID> --web --web-port 8092  → engine on 8093
 └─ ...
```

`ControlCenter.start()` discovers USB iPhones via `pymobiledevice3 usbmux list`, assigns each
device a worker port (`8090 + 2 * index`, because the worker's engine listens on `httpPort + 1`),
spawns the workers, waits until each `/v1/status` reports `connected` and its `udid` matches,
and terminates them all in `stop()`.

## Prerequisites

- macOS 14+, built MirrorUE fork in this repository:
  - `bin/MirrorUE` (Swift app):
    `swift build -c release --product MirrorUE && cp .build/out/Products/Release/MirrorUE bin/MirrorUE`
  - `bin/MirrorUEEngine` (Python engine): `./tools/build_engine.sh`
- `pymobiledevice3` on `PATH` (installed via `uv tool install pymobiledevice3` or `pipx`)
- Each iPhone: Developer Mode on, unlocked, trusted by this Mac

## Quick start (CLI)

```bash
# discover devices + spawn one MirrorUE worker per device (ports 8090, 8092, ...)
python3 tools/control/ios_multidev.py discover

# tap center on ALL devices (normalized 0..1 coordinates)
python3 tools/control/ios_multidev.py tap 0.5 0.5

# target one device
python3 tools/control/ios_multidev.py tap 0.5 0.5 --udid <UDID>

# swipe on all devices (duration in seconds)
python3 tools/control/ios_multidev.py swipe 0.5 0.7 0.5 0.3 --duration 0.4

# type text on one device
python3 tools/control/ios_multidev.py type "hello" --udid <UDID>

# screenshot (MirrorUE frame first, DVT fallback)
python3 tools/control/ios_multidev.py screenshot -o screenshots

# clipboard / app / location (pymobiledevice3)
python3 tools/control/ios_multidev.py clipboard --get
python3 tools/control/ios_multidev.py clipboard --set "hello"
python3 tools/control/ios_multidev.py launch com.apple.mobilesafari
python3 tools/control/ios_multidev.py location --set 31.23,121.47
```

Global options (before the subcommand):

| Option | Description |
|---|---|
| `--transport auto\|usb\|wifi` | Link passed to workers (default `auto`) |
| `--base-port N` | First worker port (default `8090`, step 2) |
| `--mirrorue-bin PATH` | MirrorUE binary (default `<repo>/bin/MirrorUE`) |
| `--no-spawn` | Do not launch workers; use already-running instances |
| `--log-dir DIR` | Write per-device worker logs to `DIR` |

Attach to an already-running worker manually:

```bash
python3 tools/control/ios_multidev.py --no-spawn mirrorue --udid <UDID> --port 8090
```

Each worker also serves the Web Mirror Studio at `http://127.0.0.1:<port>/web`.

## Python API

```python
import asyncio
from control_center import ControlCenter

async def main():
    cc = ControlCenter()          # auto_spawn=True, base ports 8090 + 2*i
    try:
        devices = await cc.start()          # discover + spawn workers + wait connected
        for d in devices:
            print(d.udid, d.name, d.port)

        # single device
        h = cc.get_handle(devices[0].udid)
        await h.tap(0.5, 0.5)
        await h.swipe(0.5, 0.7, 0.5, 0.3, duration=0.3)
        await h.type_text("hello")
        await h.screenshot("screenshots")
        print(await h.get_clipboard())

        # all devices in parallel
        await cc.tap_all(0.5, 0.5)
        await cc.home_all()
        results = await cc.screenshot_all("screenshots")
    finally:
        await cc.stop()                     # kills the spawned workers
```

## DeviceHandle methods

| Method | Source | Notes |
|---|---|---|
| `screenshot(dir)` | MirrorUE `/v1/vision/frame`, DVT fallback | `.jpg` from worker, `.png` from DVT |
| `tap(x, y)` | MirrorUE HID | normalized 0..1 |
| `swipe(x1, y1, x2, y2, duration=0.3)` | MirrorUE HID | duration in seconds |
| `type_text(text)` | MirrorUE HID | |
| `home()` / `lock()` | MirrorUE HID | |
| `get_clipboard()` / `set_clipboard(text)` | pymobiledevice3 CoreDevice pasteboard | |
| `launch_app(bundle_id)` / `kill_app(bundle_id)` | pymobiledevice3 | |
| `simulate_location(lat, lon)` / `clear_location()` | pymobiledevice3 | |
| `get_device_info()` | pymobiledevice3 | |

## Notes / limits

- **Ports step by 2** (`8090, 8092, 8094, ...`): every worker's `MirrorUEEngine` listens on `httpPort + 1`.
- **Transport**: `usb` = CoreMediaIO screen capture + USB HID; `wifi` = Wi‑Fi RemotePairing tunnel
  (iOS 27+ for the CoreDevice display stream; iOS 17/18 devices need USB CMIO or the AirPlay source).
- **AirPlay source** (`--source airplay`) is one device at a time (single AirPlay receiver window on macOS).
- Windows: each spawned worker opens its own MirrorUE window.
- Soft-keyboard coordinates for WeChat (iPhone 13 Pro) are in `docs/KEYBOARD-LAYOUTS.md`.
