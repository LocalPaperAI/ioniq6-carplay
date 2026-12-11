#!/usr/bin/env bash
# make-release.sh - assemble the USB-stick release (install.sh + usb/ + docs).
# usage: make-release.sh [--out DIR] [--no-archive]
set -euo pipefail
D=$(cd "$(dirname "$0")/.." && pwd)
OUT=""; ARCHIVE=1
while [ $# -gt 0 ]; do
	case "$1" in
		--out) OUT=${2:?}; shift 2 ;;
		--no-archive) ARCHIVE=0; shift ;;
		*) echo "usage: $0 [--out DIR] [--no-archive]"; exit 2 ;;
	esac
done
V=$(cd "$D" && git describe --tags --always --dirty 2>/dev/null || date +%Y-%m-%d)
[ -n "$OUT" ] || OUT="$D/dist/addioCable-HyundaiCarplay-$V"
B="$D/build/iap2-bridge/bundle"
SVC="$D/build/iap2-bridge/out/om-iap2-boot.service"
for f in iap2bt iap2_bridge.sh; do
	[ -s "$B/$f" ] || { echo "missing $B/$f - build the bundle first (docs/REPRODUCE.md)"; exit 1; }
done
[ -s "$SVC" ] || { echo "missing $SVC"; exit 1; }
mkdir -p "$OUT/usb/iap2" "$OUT/usb/scripts" "$OUT/docs"
install -m 755 "$D/usb-control/payload.sh" "$OUT/usb/payload.sh"
install -m 755 "$B/iap2bt" "$OUT/usb/iap2/iap2bt"
install -m 755 "$B/iap2_bridge.sh" "$OUT/usb/iap2/iap2_bridge.sh"
if [ -s "$B/libcpaac.so" ]; then install -m 755 "$B/libcpaac.so" "$OUT/usb/iap2/libcpaac.so"; else echo "warn: no libcpaac.so (video-only bundle)"; fi
if [ -s "$B/libhudshim.so" ]; then install -m 755 "$B/libhudshim.so" "$OUT/usb/iap2/libhudshim.so"; fi
install -m 644 "$SVC" "$OUT/usb/iap2/om-iap2-boot.service"
install -m 755 "$D/scripts/capture-cluster.sh" "$OUT/usb/scripts/capture-cluster.sh"
install -m 755 "$D/scripts/preflight.sh" "$OUT/usb/scripts/preflight.sh"
install -m 755 "$D/scripts/probe-wifi.sh" "$OUT/usb/scripts/probe-wifi.sh"
install -m 755 "$D/install.sh" "$OUT/install.sh"
for f in docs/INSTALL.md docs/SUPPORTED.md AGENTS.md README.md LICENSE NOTICE.md; do
	if [ -s "$D/$f" ]; then install -m 644 "$D/$f" "$OUT/$f"; else echo "warn: missing $D/$f"; fi
done
( cd "$OUT/usb" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | xargs shasum -a 256 > SHA256SUMS )
( cd "$OUT" && find usb -type f | sort | xargs shasum -a 256 > SHA256SUMS )
echo "release: $OUT"
( cd "$OUT" && shasum -a 256 -c SHA256SUMS >/dev/null && echo "SHA256SUMS OK" )
if [ "$ARCHIVE" = 1 ]; then
	( cd "$(dirname "$OUT")" && tar -czf "$(basename "$OUT").tar.gz" "$(basename "$OUT")" )
	echo "archive: $OUT.tar.gz"
fi
