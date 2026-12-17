#!/bin/zsh
set -eu
cd "${0:A:h}"
ICONSET="$PWD/.build/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
python3 - "$ICONSET" <<'ICONPY'
from pathlib import Path
import struct, sys
iconset = Path(sys.argv[1])
entries = [("icp4", "16x16"), ("ic11", "16x16@2x"),
           ("icp5", "32x32"), ("ic12", "32x32@2x"),
           ("ic07", "128x128"), ("ic13", "128x128@2x"),
           ("ic08", "256x256"), ("ic14", "256x256@2x"),
           ("ic09", "512x512"), ("ic10", "512x512@2x")]
chunks = []
for kind, name in entries:
    png = (iconset / ("icon_" + name + ".png")).read_bytes()
    assert png.startswith(b"\x89PNG\r\n\x1a\n")
    chunks.append(kind.encode("ascii") + struct.pack(">I", len(png) + 8) + png)
payload = b"".join(chunks)
Path("assets/AppIcon.icns").write_bytes(b"icns" + struct.pack(">I", len(payload) + 8) + payload)
ICONPY
