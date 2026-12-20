#!/usr/bin/env bash
# Build Swift MirrorUE + freeze CoreDevice engine (Mach-O, no user Python).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# RemotePairing (Wi-Fi tunnel) needs an OpenSSL-based Python: Apple's system
# python3 is LibreSSL and cannot select the PSK ciphers the device requires.
if [[ -n "${PYTHON:-}" ]]; then
  PY="$PYTHON"
else
  PY=""
  for cand in /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    if [[ -x "$cand" ]] && "$cand" -c 'import ssl; raise SystemExit(0 if ssl.OPENSSL_VERSION.startswith("OpenSSL") else 1)' >/dev/null 2>&1; then
      PY="$cand"
      break
    fi
  done
  PY="${PY:-python3}"
fi
echo "==> Python for engine bundle: $PY ($("$PY" -c 'import ssl; print(ssl.OPENSSL_VERSION)' 2>/dev/null || echo unknown))"

echo "==> swift build -c release --product MirrorUE"
swift build -c release --product MirrorUE
BIN_DIR="$ROOT/.build/arm64-apple-macosx/release"
if [[ ! -d "$BIN_DIR" ]]; then
  BIN_DIR="$(swift build -c release --show-bin-path 2>/dev/null | tail -n 1 | tr -d '\r\n')"
fi
BIN="$BIN_DIR/MirrorUE"
if [[ ! -f "$BIN" ]]; then
  BIN="$BIN_DIR/MirrorUEApp"
fi
if [[ ! -f "$BIN" ]]; then
  BIN="$(find "$ROOT/.build" \( -name "MirrorUE" -o -name "MirrorUEApp" \) -type f 2>/dev/null | head -n 1)"
fi
if [[ -z "$BIN" || ! -f "$BIN" ]]; then
  echo "Error: MirrorUE binary build failed or not found." >&2
  exit 1
fi
mkdir -p bin
cp -f "$BIN" bin/MirrorUE
chmod +x bin/MirrorUE

echo "==> PyInstaller MirrorUEEngine (onedir)"
# PyInstaller onefile re-extracts ~2000 files (~78 MB) into $TMPDIR on every
# launch, which costs ~6 s before the engine even starts. A onedir bundle ships
# the already-extracted files next to the executable (no per-launch temp copy).
rm -rf "$ROOT/bin/MirrorUEEngine"
mkdir -p "$ROOT/.build/pyinstaller/MirrorUEEngine"
"$PY" -m PyInstaller \
  --noconfirm --clean --onedir \
  --name MirrorUEEngine \
  --distpath "$ROOT/bin" \
  --workpath "$ROOT/.build/pyinstaller" \
  --specpath "$ROOT/.build/pyinstaller" \
  --paths "$ROOT/tools/engine" \
  --hidden-import=live_mirror \
  --hidden-import=vt_direct \
  --hidden-import=rctl_patch \
  --hidden-import=video_socket \
  --hidden-import=audio_socket \
  --hidden-import=muvs_shm \
  --hidden-import=hid_socket \
  --hidden-import=keyboard_map \
  --hidden-import=pymobiledevice3.remote.userspace_tunnel \
  --hidden-import=pymobiledevice3.remote.core_device.vnc_server \
  --hidden-import=pymobiledevice3.remote.core_device.vt_jpeg \
  --hidden-import=pymobiledevice3.remote.core_device.display_service \
  --hidden-import=pymobiledevice3.remote.core_device.hid_service \
  --hidden-import=pymobiledevice3.remote.core_device.screen_stream \
  --exclude-module=IPython \
  --exclude-module=pymobiledevice3.cli \
  --exclude-module=matplotlib \
  --exclude-module=jupyter \
  --exclude-module=notebook \
  --exclude-module=pandas \
  --exclude-module=numba \
  --exclude-module=PyQt6 \
  --exclude-module=cv2 \
  --exclude-module=numpy \
  --collect-submodules=pymobiledevice3 \
  --collect-submodules=pmd_pytcp \
  --collect-submodules=construct \
  --collect-data=pymobiledevice3 \
  "$ROOT/tools/mirrorue_engine.py"

chmod +x "$ROOT/bin/MirrorUEEngine/MirrorUEEngine"
ls -lh bin/MirrorUE bin/MirrorUEEngine/MirrorUEEngine
echo "Run: ./mirroring"
