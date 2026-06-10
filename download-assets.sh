#!/usr/bin/env bash
# download-assets.sh — Run ONCE on an INTERNET-CONNECTED machine.
# Downloads everything install-vless.sh needs into ./assets, so the actual
# installation can be done completely offline.
#
# Afterwards copy the whole project folder (including assets/) to the offline
# machine and run: sudo bash install-vless.sh
set -euo pipefail

ARCH="${1:-64}"   # 64 = x86_64 | arm64-v8a = ARM servers (usage: bash download-assets.sh arm64-v8a)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSETS="$SCRIPT_DIR/assets"
mkdir -p "$ASSETS"

echo "▶ downloading xray-core (linux-$ARCH) …"
curl -fL --progress-bar -o "$ASSETS/Xray-linux-$ARCH.zip" \
    "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$ARCH.zip"

# pre-extract so the OFFLINE machine needs no unzip tool at all
if command -v unzip >/dev/null 2>&1; then
    echo "▶ extracting xray, geoip.dat, geosite.dat …"
    unzip -oq "$ASSETS/Xray-linux-$ARCH.zip" xray geoip.dat geosite.dat -d "$ASSETS"
    chmod +x "$ASSETS/xray"
    rm -f "$ASSETS/Xray-linux-$ARCH.zip"
else
    echo "⚠ unzip not found — keeping the zip (offline machine will then need unzip)"
fi

echo "▶ downloading static jq binary …"
JQ_ARCH=$([[ "$ARCH" == "64" ]] && echo "amd64" || echo "arm64")
curl -fL --progress-bar -o "$ASSETS/jq" \
    "https://github.com/jqlang/jq/releases/latest/download/jq-linux-$JQ_ARCH"
chmod +x "$ASSETS/jq"

echo ""
echo "✔ done — assets saved to: $ASSETS"
ls -lh "$ASSETS"
echo ""
echo "Now copy this whole folder to the offline machine and run:"
echo "    sudo bash install-vless.sh"
