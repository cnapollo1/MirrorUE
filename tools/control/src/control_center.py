"""Multi-device control center orchestrating MirrorUE workers + pymobiledevice3."""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from device import Device, DeviceManager
from mirrorue import MirrorUEController
from pymobile import PymobileDevice

# tools/control/src/control_center.py -> MirrorUE repo root
REPO_ROOT = Path(__file__).resolve().parents[3]


@dataclass
class DeviceHandle:
    """Handle for a single device with both controllers.

    HID operations go through the device's MirrorUE worker (HTTP API on the
    device's own port); pymobiledevice3 covers clipboard / location /
    app management.
    """

    device: Device
    mirrorue: MirrorUEController
    pymobile: PymobileDevice
    mirrorue_available: bool = False

    async def screenshot(self, output_dir: str | Path = "screenshots") -> str:
        """Capture the current screen.

        Prefers the MirrorUE worker frame (no tunnel/DDI needed); falls back to
        pymobiledevice3 DVT screenshot.
        """
        Path(output_dir).mkdir(parents=True, exist_ok=True)
        stamp = int(asyncio.get_event_loop().time())
        if self.mirrorue_available:
            path = Path(output_dir) / f"{self.device.udid[:8]}_{stamp}.jpg"
            if await self.mirrorue.screenshot(str(path)):
                return str(path)
        path = Path(output_dir) / f"{self.device.udid[:8]}_{stamp}.png"
        ok = await self.pymobile.screenshot(path)
        return str(path) if ok else ""

    async def get_clipboard(self) -> str | None:
        """Get iOS clipboard text (pymobiledevice3 CoreDevice pasteboard)."""
        return await self.pymobile.get_clipboard()

    async def get_clipboard_raw(self) -> dict | None:
        """Get iOS clipboard raw snapshot (may include images/videos)."""
        return await self.pymobile.get_clipboard_raw()

    async def set_clipboard(self, text: str) -> bool:
        """Set iOS clipboard."""
        ok = await self.pymobile.set_clipboard(text)
        if not ok:
            ok = await self.mirrorue.set_clipboard(text)
        return ok

    async def tap(self, x: float, y: float) -> bool:
        """Tap at normalized coordinates (0..1)."""
        if self.mirrorue_available:
            return await self.mirrorue.tap(x, y)
        return False

    async def swipe(
        self, x1: float, y1: float, x2: float, y2: float, duration: float = 0.3
    ) -> bool:
        """Swipe from (x1,y1) to (x2,y2) (normalized 0..1) over `duration` seconds."""
        if self.mirrorue_available:
            ms = max(1, round(duration * 1000))
            return await self.mirrorue.swipe(x1, y1, x2, y2, ms)
        return False

    async def type_text(self, text: str) -> bool:
        if self.mirrorue_available:
            return await self.mirrorue.type_text(text)
        return False

    async def home(self) -> bool:
        if self.mirrorue_available:
            return await self.mirrorue.home()
        return False

    async def lock(self) -> bool:
        if self.mirrorue_available:
            return await self.mirrorue.lock()
        return False

    async def launch_app(self, bundle_id: str) -> bool:
        return await self.pymobile.launch_app(bundle_id)

    async def kill_app(self, bundle_id: str) -> bool:
        return await self.pymobile.kill_app(bundle_id)

    async def simulate_location(self, lat: float, lon: float) -> bool:
        return await self.pymobile.simulate_location(lat, lon)

    async def clear_location(self) -> bool:
        return await self.pymobile.clear_location()

    async def get_screen_size(self) -> tuple[int, int] | None:
        if self.mirrorue_available:
            return await self.mirrorue.get_screen_size()
        return None

    async def get_device_info(self) -> dict:
        return await self.pymobile.get_device_info()


@dataclass
class ControlCenter:
    """Multi-device control center.

    ``start()`` discovers connected iPhones via usbmuxd and, when ``auto_spawn``
    is enabled, launches one MirrorUE worker per device::

        bin/MirrorUE --udid <UDID> --transport <auto|usb|wifi> --web --web-port <port>

    Worker ports are ``base_port + 2 * index`` (8090, 8092, 8094, ...): each
    worker's MirrorUEEngine listens on ``httpPort + 1``, so ports must step by 2.
    """

    manager: DeviceManager = field(default_factory=DeviceManager)
    handles: dict[str, DeviceHandle] = field(default_factory=dict)
    workers: dict[str, asyncio.subprocess.Process] = field(default_factory=dict)
    mirrorue_bin: str | Path | None = None
    auto_spawn: bool = True
    transport: str = "auto"  # auto | usb | wifi
    ready_timeout: float = 45.0
    log_dir: Path | None = None
    _log_files: dict = field(default_factory=dict, repr=False)

    async def start(self) -> list[Device]:
        """Discover devices and (if auto_spawn) launch one MirrorUE worker each."""
        devices = await self.manager.discover()
        for index, dev in enumerate(devices):
            dev.port = self.manager.base_port + index * self.manager.port_step
            mirrorue = MirrorUEController(udid=dev.udid, port=dev.port)
            available = False
            if not self.auto_spawn:
                try:
                    available = await mirrorue.is_ready(timeout=2)
                except Exception:
                    available = False
            self.handles[dev.udid] = DeviceHandle(
                device=dev,
                mirrorue=mirrorue,
                pymobile=PymobileDevice(udid=dev.udid),
                mirrorue_available=available,
            )
        if self.auto_spawn and devices:
            results = await asyncio.gather(
                *(self._spawn_worker(udid) for udid in self.handles),
                return_exceptions=True,
            )
            for udid, result in zip(self.handles, results):
                if isinstance(result, Exception):
                    print(f"[control] worker {udid[:8]} failed: {result}")
        return devices

    def _bin_path(self) -> Path:
        if self.mirrorue_bin:
            return Path(self.mirrorue_bin).expanduser()
        return REPO_ROOT / "bin" / "MirrorUE"

    async def _spawn_worker(self, udid: str) -> bool:
        handle = self.handles[udid]
        dev = handle.device
        binary = self._bin_path()
        if not binary.is_file():
            raise FileNotFoundError(
                f"MirrorUE binary not found: {binary} "
                "(build with: swift build -c release --product MirrorUE && "
                "cp .build/out/Products/Release/MirrorUE bin/MirrorUE)"
            )
        log_file = None
        if self.log_dir is not None:
            self.log_dir = Path(self.log_dir)
            self.log_dir.mkdir(parents=True, exist_ok=True)
            log_path = self.log_dir / f"mirrorue-{udid[-6:]}.log"
            log_file = open(log_path, "wb")
        cmd = [
            str(binary),
            "--udid", dev.udid,
            "--transport", self.transport,
            "--web",
            "--web-port", str(dev.port),
        ]
        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=log_file if log_file else asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.STDOUT if log_file else asyncio.subprocess.DEVNULL,
        )
        if log_file is not None:
            self._log_files[udid] = log_file
        self.workers[udid] = proc
        dev.mirrorue_pid = proc.pid
        handle.mirrorue_available = await self._wait_for_worker(handle)
        return handle.mirrorue_available

    async def _wait_for_worker(self, handle: DeviceHandle, timeout: float | None = None) -> bool:
        """Wait until the worker reports connected and (when available) its UDID matches."""
        timeout = self.ready_timeout if timeout is None else timeout
        udid = handle.device.udid
        deadline = asyncio.get_event_loop().time() + timeout
        while asyncio.get_event_loop().time() < deadline:
            proc = self.workers.get(udid)
            if proc is not None and proc.returncode is not None:
                return False
            st = await handle.mirrorue.status()
            if st:
                worker_udid = st.get("udid")
                if worker_udid and worker_udid != udid:
                    print(
                        f"[control] port {handle.device.port} is bound to "
                        f"{worker_udid[:8]}, expected {udid[:8]}"
                    )
                    return False
                if st.get("connected"):
                    return True
            await asyncio.sleep(0.5)
        return await handle.mirrorue.is_ready(timeout=2)

    async def register_mirrorue(self, udid: str, port: int) -> bool:
        """Attach to an already-running MirrorUE instance for a device."""
        handle = self.handles.get(udid)
        if not handle:
            return False
        handle.device.port = port
        handle.mirrorue = MirrorUEController(udid=udid, port=port)
        st = await handle.mirrorue.status()
        worker_udid = st.get("udid")
        if worker_udid and worker_udid != udid:
            return False
        ok = bool(st.get("connected"))
        handle.mirrorue_available = ok
        return ok

    async def stop(self):
        """Terminate spawned MirrorUE workers and close log files."""
        procs = list(self.workers.values())
        for proc in procs:
            if proc.returncode is None:
                try:
                    proc.terminate()
                except ProcessLookupError:
                    pass
        for proc in procs:
            if proc.returncode is None:
                try:
                    await asyncio.wait_for(proc.wait(), timeout=5)
                except asyncio.TimeoutError:
                    proc.kill()
                    await proc.wait()
        self.workers.clear()
        for fh in self._log_files.values():
            try:
                fh.close()
            except OSError:
                pass
        self._log_files.clear()

    def get_handle(self, udid: str) -> DeviceHandle | None:
        return self.handles.get(udid)

    def get_all_handles(self) -> list[DeviceHandle]:
        return list(self.handles.values())

    # --- Batch operations (normalized coordinates 0..1) ---

    async def screenshot_all(self, output_dir: str = "screenshots") -> dict[str, str]:
        """Screenshot all devices in parallel."""
        tasks = {
            h.device.udid: h.screenshot(output_dir)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else "")
            for udid, r in zip(tasks.keys(), results)
        }

    async def tap_all(self, x: float, y: float) -> dict[str, bool]:
        """Tap all devices in parallel."""
        tasks = {
            h.device.udid: h.tap(x, y)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def swipe_all(
        self, x1: float, y1: float, x2: float, y2: float, duration: float = 0.3
    ) -> dict[str, bool]:
        """Swipe all devices in parallel."""
        tasks = {
            h.device.udid: h.swipe(x1, y1, x2, y2, duration)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def type_all(self, text: str) -> dict[str, bool]:
        """Type text on all devices in parallel."""
        tasks = {
            h.device.udid: h.type_text(text)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def home_all(self) -> dict[str, bool]:
        """Press home on all devices."""
        tasks = {
            h.device.udid: h.home()
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def launch_app_all(self, bundle_id: str) -> dict[str, bool]:
        """Launch app on all devices."""
        tasks = {
            h.device.udid: h.launch_app(bundle_id)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def get_all_clipboards(self) -> dict[str, str | None]:
        """Get clipboard from all devices."""
        tasks = {
            h.device.udid: h.get_clipboard()
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else None)
            for udid, r in zip(tasks.keys(), results)
        }

    async def set_clipboard_all(self, text: str) -> dict[str, bool]:
        """Set clipboard on all devices."""
        tasks = {
            h.device.udid: h.set_clipboard(text)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else False)
            for udid, r in zip(tasks.keys(), results)
        }

    async def run_on_device(self, udid: str, func: Callable, *args, **kwargs):
        """Run a function on a specific device."""
        handle = self.handles.get(udid)
        if not handle:
            raise ValueError(f"Device {udid} not found")
        return await func(handle, *args, **kwargs)

    async def run_on_all(self, func: Callable, *args, **kwargs):
        """Run a function on all devices."""
        tasks = {
            h.device.udid: func(h, *args, **kwargs)
            for h in self.handles.values()
        }
        results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        return {
            udid: (r if not isinstance(r, Exception) else r)
            for udid, r in zip(tasks.keys(), results)
        }

    def status(self) -> dict:
        """Get status of all devices."""
        return {
            udid: {
                "name": h.device.name,
                "ios_version": h.device.ios_version,
                "version_group": h.device.version_group.value,
                "port": h.device.port,
                "mirrorue_pid": h.device.mirrorue_pid,
                "mirrorue_available": h.mirrorue_available,
                "hid_capable": h.mirrorue_available,
                "screenshot_capable": True,
                "clipboard_capable": True,
            }
            for udid, h in self.handles.items()
        }
