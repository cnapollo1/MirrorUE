#!/usr/bin/env python3
"""iOS Multi-Device Control Center — CLI entry point."""

import asyncio
import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent / "src"))

from control_center import ControlCenter
from device import DeviceManager


def parse_args():
    p = argparse.ArgumentParser(description="iOS Multi-Device Control Center")
    p.add_argument("--transport", choices=["auto", "usb", "wifi"], default="auto",
                   help="Phone link passed to MirrorUE workers (default: auto)")
    p.add_argument("--base-port", type=int, default=8090,
                   help="First MirrorUE worker API port (steps by 2; default: 8090)")
    p.add_argument("--mirrorue-bin", help="Path to MirrorUE binary (default: <repo>/bin/MirrorUE)")
    p.add_argument("--no-spawn", action="store_true",
                   help="Do not start MirrorUE workers; use already-running instances")
    p.add_argument("--log-dir", help="Write per-device MirrorUE worker logs to this directory")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("discover", help="Discover connected devices")

    s = sub.add_parser("screenshot", help="Screenshot one or all devices")
    s.add_argument("--udid", help="Target device UDID (default: all)")
    s.add_argument("--output", "-o", default="screenshots", help="Output dir")

    t = sub.add_parser("tap", help="Tap at (x, y) on one or all devices")
    t.add_argument("x", type=float)
    t.add_argument("y", type=float)
    t.add_argument("--udid", help="Target device UDID (default: all)")

    sw = sub.add_parser("swipe", help="Swipe from (x1,y1) to (x2,y2)")
    sw.add_argument("x1", type=float)
    sw.add_argument("y1", type=float)
    sw.add_argument("x2", type=float)
    sw.add_argument("y2", type=float)
    sw.add_argument("--udid", help="Target device UDID (default: all)")
    sw.add_argument("--duration", type=float, default=0.3)

    ty = sub.add_parser("type", help="Type text on one or all devices")
    ty.add_argument("text")
    ty.add_argument("--udid", help="Target device UDID (default: all)")

    h = sub.add_parser("home", help="Press home on one or all devices")
    h.add_argument("--udid", help="Target device UDID (default: all)")

    lk = sub.add_parser("lock", help="Lock one or all devices")
    lk.add_argument("--udid", help="Target device UDID (default: all)")

    la = sub.add_parser("launch", help="Launch app on one or all devices")
    la.add_argument("bundle_id")
    la.add_argument("--udid", help="Target device UDID (default: all)")

    k = sub.add_parser("kill", help="Kill app on one or all devices")
    k.add_argument("bundle_id")
    k.add_argument("--udid", help="Target device UDID (default: all)")

    cb = sub.add_parser("clipboard", help="Get or set clipboard")
    cb.add_argument("--get", action="store_true", help="Get clipboard")
    cb.add_argument("--set", help="Set clipboard text")
    cb.add_argument("--udid", help="Target device UDID (default: all)")

    loc = sub.add_parser("location", help="Simulate or clear GPS location")
    loc.add_argument("--set", help="Set location as 'lat,lon'")
    loc.add_argument("--clear", action="store_true", help="Clear simulated location")
    loc.add_argument("--udid", help="Target device UDID (default: all)")

    sub.add_parser("info", help="Show device info")

    # Attach to an already-running MirrorUE worker (use with --no-spawn)
    mr = sub.add_parser("mirrorue", help="Attach to an already-running MirrorUE worker")
    mr.add_argument("--udid", required=True, help="Device UDID")
    mr.add_argument("--port", type=int, required=True, help="MirrorUE worker API port")

    return p.parse_args()


async def main():
    args = parse_args()
    auto_spawn = (not args.no_spawn) and args.cmd != "mirrorue"
    cc = ControlCenter(
        manager=DeviceManager(base_port=args.base_port),
        mirrorue_bin=args.mirrorue_bin,
        auto_spawn=auto_spawn,
        transport=args.transport,
        log_dir=Path(args.log_dir) if args.log_dir else None,
    )

    try:
        devices = await cc.start()
        if not devices:
            print("No devices found. Connect iPhones and try again.")
            return

        if args.cmd == "discover":
            for d in devices:
                h = cc.handles[d.udid]
                print(f"{d.udid}  {d.name}  iOS {d.ios_version}  [{d.version_group.value}]  "
                      f"port={d.port}  HID={'✓' if h.mirrorue_available else '✗'}")

        elif args.cmd == "mirrorue":
            ok = await cc.register_mirrorue(args.udid, args.port)
            print(f"MirrorUE {args.udid[:12]} port {args.port}: {'OK' if ok else 'FAIL'}")

        elif args.cmd == "screenshot":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h:
                    print(f"Device {args.udid} not found")
                    return
                path = await h.screenshot(args.output)
                print(path)
            else:
                results = await cc.screenshot_all(args.output)
                for udid, path in results.items():
                    print(f"{udid}: {path}")

        elif args.cmd == "tap":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h or not h.mirrorue_available:
                    print(f"Device {args.udid} has no HID support")
                    return
                ok = await h.tap(args.x, args.y)
                print("OK" if ok else "FAIL")
            else:
                results = await cc.tap_all(args.x, args.y)
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL (no HID)'}")

        elif args.cmd == "swipe":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h or not h.mirrorue_available:
                    print(f"Device {args.udid} has no HID support")
                    return
                ok = await h.swipe(args.x1, args.y1, args.x2, args.y2, args.duration)
                print("OK" if ok else "FAIL")
            else:
                results = await cc.swipe_all(args.x1, args.y1, args.x2, args.y2, args.duration)
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL (no HID)'}")

        elif args.cmd == "type":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h or not h.mirrorue_available:
                    print(f"Device {args.udid} has no HID support")
                    return
                ok = await h.type_text(args.text)
                print("OK" if ok else "FAIL")
            else:
                results = await cc.type_all(args.text)
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL (no HID)'}")

        elif args.cmd == "home":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h or not h.mirrorue_available:
                    print(f"Device {args.udid} has no HID support")
                    return
                ok = await h.home()
                print("OK" if ok else "FAIL")
            else:
                results = await cc.home_all()
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL (no HID)'}")

        elif args.cmd == "lock":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h or not h.mirrorue_available:
                    print(f"Device {args.udid} has no HID support")
                    return
                ok = await h.lock()
                print("OK" if ok else "FAIL")
            else:
                results = await cc.run_on_all(lambda h: h.lock())
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL (no HID)'}")

        elif args.cmd == "launch":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h:
                    print(f"Device {args.udid} not found")
                    return
                ok = await h.launch_app(args.bundle_id)
                print("OK" if ok else "FAIL")
            else:
                results = await cc.launch_app_all(args.bundle_id)
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL'}")

        elif args.cmd == "kill":
            if args.udid:
                h = cc.get_handle(args.udid)
                if not h:
                    print(f"Device {args.udid} not found")
                    return
                ok = await h.kill_app(args.bundle_id)
                print("OK" if ok else "FAIL")
            else:
                results = await cc.run_on_all(lambda h: h.kill_app(args.bundle_id))
                for udid, ok in results.items():
                    print(f"{udid}: {'OK' if ok else 'FAIL'}")

        elif args.cmd == "clipboard":
            if args.set:
                if args.udid:
                    h = cc.get_handle(args.udid)
                    if not h:
                        print(f"Device {args.udid} not found")
                        return
                    ok = await h.set_clipboard(args.set)
                    print("OK" if ok else "FAIL")
                else:
                    results = await cc.set_clipboard_all(args.set)
                    for udid, ok in results.items():
                        print(f"{udid}: {'OK' if ok else 'FAIL'}")
            else:
                if args.udid:
                    h = cc.get_handle(args.udid)
                    if not h:
                        print(f"Device {args.udid} not found")
                        return
                    cb = await h.get_clipboard()
                    print(cb)
                else:
                    results = await cc.get_all_clipboards()
                    for udid, cb in results.items():
                        print(f"{udid}: {cb!r}")

        elif args.cmd == "location":
            if args.clear:
                if args.udid:
                    h = cc.get_handle(args.udid)
                    if not h:
                        print(f"Device {args.udid} not found")
                        return
                    ok = await h.clear_location()
                    print("OK" if ok else "FAIL")
                else:
                    results = await cc.run_on_all(lambda h: h.clear_location())
                    for udid, ok in results.items():
                        print(f"{udid}: {'OK' if ok else 'FAIL'}")
            elif args.set:
                lat, lon = args.set.split(",")
                if args.udid:
                    h = cc.get_handle(args.udid)
                    if not h:
                        print(f"Device {args.udid} not found")
                        return
                    ok = await h.simulate_location(float(lat), float(lon))
                    print("OK" if ok else "FAIL")
                else:
                    results = await cc.run_on_all(lambda h: h.simulate_location(float(lat), float(lon)))
                    for udid, ok in results.items():
                        print(f"{udid}: {'OK' if ok else 'FAIL'}")

        elif args.cmd == "info":
            import json
            print(json.dumps(cc.status(), indent=2))

    finally:
        await cc.stop()


if __name__ == "__main__":
    asyncio.run(main())
