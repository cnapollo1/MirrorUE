"""Example usage of the multi-device control center."""

import asyncio
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

from control_center import ControlCenter


async def main():
    cc = ControlCenter()

    try:
        # Discover and start
        devices = await cc.start()
        print(f"Found {len(devices)} device(s):")
        for d in devices:
            print(f"  - {d.name} ({d.udid[:8]}...) iOS {d.ios_version} [{d.version_group.value}]")

        if not devices:
            print("No devices found. Connect iPhones and try again.")
            return

        # Screenshot all
        print("\nTaking screenshots...")
        screenshots = await cc.screenshot_all("screenshots")
        for udid, path in screenshots.items():
            print(f"  {udid[:8]}: {path}")

        # Get all clipboards
        print("\nGetting clipboards...")
        clipboards = await cc.get_all_clipboards()
        for udid, text in clipboards.items():
            print(f"  {udid[:8]}: {text!r}")

        # Set clipboard on all
        print("\nSetting clipboard on all devices...")
        await cc.set_clipboard_all("Hello from Mac!")

        # Tap all at center (normalized 0..1 coordinates)
        print("\nTapping center on all devices...")
        results = await cc.tap_all(0.5, 0.5)
        for udid, ok in results.items():
            print(f"  {udid[:8]}: {'OK' if ok else 'FAIL'}")

        # Launch app on all
        print("\nLaunching Safari on all devices...")
        results = await cc.launch_app_all("com.apple.mobilesafari")
        for udid, ok in results.items():
            print(f"  {udid[:8]}: {'OK' if ok else 'FAIL'}")

        # Get device info
        print("\nDevice info:")
        for udid, info in cc.status().items():
            print(f"  {udid[:8]}: {info}")

    finally:
        await cc.stop()


if __name__ == "__main__":
    asyncio.run(main())