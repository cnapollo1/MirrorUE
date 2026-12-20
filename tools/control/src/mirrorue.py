"""MirrorUE HTTP API controller for HID input on a single device.

MirrorUE runs as an HTTP server on 127.0.0.1:8090 (default).
It exposes REST endpoints for tap, swipe, type, home, etc.
"""

from __future__ import annotations

import asyncio
import json
import urllib.request
import urllib.error
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional


@dataclass
class MirrorUEController:
    """Controller for a single MirrorUE instance (one device per port)."""

    udid: str
    api_base: str = "http://127.0.0.1:8090"
    port: int = 8090

    def __post_init__(self):
        self.api_base = f"http://127.0.0.1:{self.port}"

    async def _api(
        self, method: str, path: str, body: dict | None = None, timeout: float = 10.0
    ) -> dict | list | str | None:
        """Make HTTP request to MirrorUE API."""
        url = f"{self.api_base}{path}"
        data = None
        headers = {"Accept": "application/json"}
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"

        def _do():
            req = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    raw = resp.read().decode()
                    if not raw:
                        return {}
                    try:
                        return json.loads(raw)
                    except json.JSONDecodeError:
                        return raw
            except urllib.error.HTTPError as e:
                raw = e.read().decode() if e.fp else ""
                try:
                    return json.loads(raw) if raw else {"error": str(e)}
                except json.JSONDecodeError:
                    return {"error": raw or str(e), "_http": e.code}
            except urllib.error.URLError as e:
                return {"error": str(e.reason), "_unreachable": True}
            except Exception as e:
                return {"error": str(e)}

        return await asyncio.to_thread(_do)

    async def is_ready(self, timeout: float = 5.0) -> bool:
        """True when the worker reports a connected device."""
        result = await self._api("GET", "/v1/status", timeout=timeout)
        return isinstance(result, dict) and bool(result.get("connected"))

    async def wait_ready(self, timeout: float = 60.0) -> bool:
        """Wait until MirrorUE is ready."""
        deadline = asyncio.get_event_loop().time() + timeout
        while asyncio.get_event_loop().time() < deadline:
            if await self.is_ready():
                return True
            await asyncio.sleep(0.6)
        return False

    async def status(self) -> dict:
        """Worker status payload; empty dict when unreachable or errored."""
        result = await self._api("GET", "/v1/status")
        if isinstance(result, dict) and not result.get("error"):
            return result
        return {}

    async def tap(self, x: float, y: float) -> bool:
        """Tap at normalized coordinates (0..1)."""
        result = await self._api("POST", "/v1/tap", {"x": x, "y": y})
        return not (isinstance(result, dict) and result.get("error"))

    async def swipe(
        self, x: float, y: float, x1: float, y1: float, ms: int = 300
    ) -> bool:
        """Swipe from (x,y) to (x1,y1) over ms milliseconds."""
        result = await self._api(
            "POST", "/v1/swipe", {"x": x, "y": y, "x1": x1, "y1": y1, "ms": ms}
        )
        return not (isinstance(result, dict) and result.get("error"))

    async def type_text(self, text: str) -> bool:
        """Type text via HID keyboard."""
        result = await self._api("POST", "/v1/type", {"text": text})
        return not (isinstance(result, dict) and result.get("error"))

    async def home(self) -> bool:
        """Press home button."""
        result = await self._api("POST", "/v1/home", {})
        return not (isinstance(result, dict) and result.get("error"))

    async def key(self, usage: int, mods: int = 0) -> bool:
        """Press HID key by usage code."""
        result = await self._api("POST", "/v1/key", {"usage": usage, "mods": mods})
        return not (isinstance(result, dict) and result.get("error"))

    async def button(self, name: str) -> bool:
        """Press hardware button (home, volume_up, volume_down, power)."""
        result = await self._api("POST", "/v1/button", {"name": name})
        return not (isinstance(result, dict) and result.get("error"))

    async def clear_text(self, backspaces: int = 12) -> bool:
        """Clear focused text field."""
        result = await self._api("POST", "/v1/clear", {"backspaces": backspaces})
        return not (isinstance(result, dict) and result.get("error"))

    async def screenshot(self, output_path: str, max_w: int = 720, fmt: str = "jpg") -> bool:
        """Save latest phone frame to output_path."""
        result = await self._api(
            "GET", f"/v1/vision/frame?maxW={max_w}&format={fmt}&encoding=path"
        )
        if isinstance(result, dict):
            src = result.get("path")
            if src and Path(src).exists():
                import shutil
                shutil.copy2(src, output_path)
                return True
        return False

    async def get_frame_b64(self, max_w: int = 720, fmt: str = "jpg") -> str | None:
        """Get latest frame as base64."""
        result = await self._api(
            "GET", f"/v1/vision/frame?maxW={max_w}&format={fmt}&encoding=b64"
        )
        if isinstance(result, dict):
            return result.get("b64")
        return None

    async def open_app(self, app_name: str) -> bool:
        """Open an app via Spotlight search."""
        result = await self._api("POST", "/v1/open", {"app": app_name}, timeout=120)
        return not (isinstance(result, dict) and result.get("error"))

    async def wait(self, seconds: float = 0.5) -> bool:
        """Wait on device side."""
        result = await self._api("POST", "/v1/wait", {"seconds": seconds})
        return not (isinstance(result, dict) and result.get("error"))

    async def spotlight(self, home: bool = True) -> bool:
        """Open Spotlight."""
        result = await self._api("POST", "/v1/spotlight", {"home": home})
        return not (isinstance(result, dict) and result.get("error"))

    # Convenience methods (normalized coords 0..1)
    async def tap_center(self) -> bool:
        return await self.tap(0.5, 0.5)

    async def swipe_up(self, distance: float = 0.3) -> bool:
        return await self.swipe(0.5, 0.5, 0.5, 0.5 - distance)

    async def swipe_down(self, distance: float = 0.3) -> bool:
        return await self.swipe(0.5, 0.5, 0.5, 0.5 + distance)

    async def swipe_left(self, distance: float = 0.3) -> bool:
        return await self.swipe(0.5, 0.5, 0.5 - distance, 0.5)

    async def swipe_right(self, distance: float = 0.3) -> bool:
        return await self.swipe(0.5, 0.5, 0.5 + distance, 0.5)

    async def volume_up(self) -> bool:
        return await self.button("volume_up")

    async def volume_down(self) -> bool:
        return await self.button("volume_down")

    async def lock(self) -> bool:
        return await self.button("lock")

    async def get_screen_size(self) -> tuple[int, int] | None:
        """Get screen resolution from status."""
        st = await self.status()
        if isinstance(st, dict):
            # MirrorUE status may include screen dimensions
            w = st.get("screenWidth") or st.get("width")
            h = st.get("screenHeight") or st.get("height")
            if w and h:
                return int(w), int(h)
        return None

    async def set_clipboard(self, text: str) -> bool:
        """Set clipboard (not directly supported by MirrorUE API, use pymobiledevice3)."""
        return False  # Use pymobiledevice3 instead

    async def get_clipboard(self) -> str | None:
        """Get clipboard (not directly supported by MirrorUE API, use pymobiledevice3)."""
        return None  # Use pymobiledevice3 instead