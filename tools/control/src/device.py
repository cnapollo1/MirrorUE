"""Device model and management."""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass, field
from enum import Enum
from typing import Optional


class IOSVersion(Enum):
    IOS_27_PLUS = "27+"
    IOS_17_26 = "17-26"


@dataclass
class Device:
    """Represents a connected iPhone."""

    udid: str
    name: str = ""
    ios_version: str = ""
    # MirrorUE worker API port (the worker's engine listens on port + 1).
    port: int = 0
    mirrorue_pid: Optional[int] = None

    @property
    def version_group(self) -> IOSVersion:
        major = int(self.ios_version.split(".")[0]) if self.ios_version else 0
        if major >= 27:
            return IOSVersion.IOS_27_PLUS
        return IOSVersion.IOS_17_26

    def __hash__(self):
        return hash(self.udid)

    def __eq__(self, other):
        if not isinstance(other, Device):
            return False
        return self.udid == other.udid


@dataclass
class DeviceManager:
    """Manages multiple connected iPhones."""

    devices: dict[str, Device] = field(default_factory=dict)
    # MirrorUE worker ports: 8090, 8092, 8094, ... (step 2; engine uses port + 1).
    base_port: int = 8090
    port_step: int = 2

    async def discover(self) -> list[Device]:
        """Discover all connected iPhones via pymobiledevice3."""
        proc = await asyncio.create_subprocess_exec(
            "pymobiledevice3", "usbmux", "list",
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout, stderr = await proc.communicate()
        if proc.returncode != 0:
            raise RuntimeError(f"usbmux list failed: {stderr.decode()}")

        data = json.loads(stdout.decode())
        devices = []
        for entry in data:
            udid = entry.get("Identifier") or entry.get("UniqueDeviceID") or entry.get("udid")
            if not udid:
                continue
            name = entry.get("DeviceName", f"iPhone-{udid[:8]}")
            ios_ver = entry.get("ProductVersion", "")
            port = self.base_port + len(devices) * self.port_step
            dev = Device(
                udid=udid,
                name=name,
                ios_version=ios_ver,
                port=port,
            )
            self.devices[udid] = dev
            devices.append(dev)
        return devices

    async def _get_device_info(self, udid: str) -> dict:
        """Get device info via pymobiledevice3."""
        try:
            proc = await asyncio.create_subprocess_exec(
                "pymobiledevice3", "lockdown", "info",
                "--udid", udid,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            stdout, stderr = await proc.communicate()
            if proc.returncode == 0:
                return json.loads(stdout.decode())
        except Exception:
            pass
        return {}

    def get(self, udid: str) -> Optional[Device]:
        return self.devices.get(udid)

    def list_udids(self) -> list[str]:
        return list(self.devices.keys())
