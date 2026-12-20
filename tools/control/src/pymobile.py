"""pymobiledevice3 wrapper for screenshot, clipboard, location, process control."""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass
from pathlib import Path
from typing import Optional


@dataclass
class PymobileDevice:
    """Wrapper around pymobiledevice3 CLI for a single device."""

    udid: str

    async def _run(self, *args: str, timeout: float = 30.0) -> tuple[int, str, str]:
        cmd = ["pymobiledevice3", *args, "--udid", self.udid]
        proc = await asyncio.create_subprocess_exec(
            *cmd,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=timeout)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()
            return -1, "", "timeout"
        return proc.returncode, stdout.decode(), stderr.decode()

    async def screenshot(self, output_path: str | Path) -> bool:
        """Take a screenshot and save to output_path."""
        rc, out, err = await self._run(
            "developer", "dvt", "screenshot", str(output_path),
        )
        return rc == 0

    async def get_clipboard(self) -> str | None:
        """Get iOS clipboard content (text). Uses CoreDevice pasteboard service."""
        rc, out, err = await self._run("developer", "core-device", "paste")
        if rc == 0 and out.strip():
            return out.strip()
        return None

    async def get_clipboard_raw(self) -> dict | None:
        """Get iOS clipboard raw snapshot (may include images/videos)."""
        rc, out, err = await self._run("developer", "core-device", "paste", "--raw")
        if rc == 0 and out.strip():
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                return None
        return None

    async def set_clipboard(self, text: str) -> bool:
        """Set iOS clipboard content."""
        rc, out, err = await self._run(
            "developer", "core-device", "copy", text,
        )
        return rc == 0

    async def monitor_clipboard(self, callback, interval: float = 1.0):
        """Monitor clipboard changes and call callback(new_text)."""
        last = None
        while True:
            current = await self.get_clipboard()
            if current is not None and current != last:
                last = current
                await callback(current)
            await asyncio.sleep(interval)

    async def simulate_location(self, lat: float, lon: float) -> bool:
        """Simulate GPS location."""
        rc, out, err = await self._run(
            "developer", "simulate-location", "set", f"{lat},{lon}",
        )
        return rc == 0

    async def clear_location(self) -> bool:
        """Clear simulated location."""
        rc, out, err = await self._run("developer", "simulate-location", "clear")
        return rc == 0

    async def list_apps(self) -> list[dict]:
        """List installed apps."""
        rc, out, err = await self._run("apps", "list")
        if rc == 0:
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                return []
        return []

    async def launch_app(self, bundle_id: str) -> bool:
        """Launch an app by bundle ID."""
        rc, out, err = await self._run("apps", "launch", bundle_id)
        return rc == 0

    async def kill_app(self, bundle_id: str) -> bool:
        """Kill an app by bundle ID."""
        rc, out, err = await self._run("apps", "kill", bundle_id)
        return rc == 0

    async def list_processes(self) -> list[dict]:
        """List running processes."""
        rc, out, err = await self._run("developer", "dvt", "proclist")
        if rc == 0:
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                return []
        return []

    async def get_device_info(self) -> dict:
        """Get device info."""
        rc, out, err = await self._run("lockdown", "info")
        if rc == 0:
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                return {}
        return {}

    async def start_tunnel(self) -> bool:
        """Start remote tunnel (iOS 17+)."""
        rc, out, err = await self._run("remote", "tunneld", "--daemon")
        return rc == 0

    async def get_tunnel_info(self) -> dict | None:
        """Get tunnel info."""
        rc, out, err = await self._run("remote", "tunneld", "--info")
        if rc == 0:
            try:
                return json.loads(out)
            except json.JSONDecodeError:
                return None
        return None