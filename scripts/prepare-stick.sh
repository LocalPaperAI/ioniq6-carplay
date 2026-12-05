#!/bin/sh
# Prepare the jailbreak USB stick for a car session.
# usage: prepare-stick.sh /Volumes/IONIQ6 [markers...]
#   bundle dir: $BUNDLE or ../build/iap2-bridge/bundle (relative to this script)
# Copies: full payload.sh, iap2/{iap2_bridge.sh,iap2bt,libcpaac.so}, an EMPTY iap2/display.conf
# (clears a stale DPI override), then creates the requested markers (e.g. deploy hud-demo collect).
set -u
V=${1:?usage: prepare-stick.sh /Volumes/IONIQ6 [markers...]}
shift
D=$(cd "$(dirname "$0")" && pwd)
B=${BUNDLE:-$D/../build/iap2-bridge/bundle}
[ -d "$V" ] || { echo "not mounted: $V"; exit 1; }
cp "$D/../usb-control/payload.sh" "$V/payload.sh" && chmod 755 "$V/payload.sh"
mkdir -p "$V/iap2"
for f in iap2_bridge.sh iap2bt libcpaac.so; do
	[ -f "$B/$f" ] || { echo "missing bundle file $B/$f - build first"; exit 1; }
	cp "$B/$f" "$V/iap2/$f"
done
[ -n "${EXTRA_CONF:-}" ] && [ -s "$EXTRA_CONF" ] && cp "$EXTRA_CONF" "$V/iap2/extra.conf"
mkdir -p "$V/scripts"
cp "$D/capture-cluster.sh" "$V/scripts/capture-cluster.sh" && chmod 755 "$V/scripts/capture-cluster.sh"
cp "$D/preflight.sh" "$V/scripts/preflight.sh" && chmod 755 "$V/scripts/preflight.sh"
SVC="$D/../build/iap2-bridge/out/om-iap2-boot.service"
[ -f "$SVC" ] && cp "$SVC" "$V/iap2/om-iap2-boot.service"
# display.conf: only a real one is put on the stick. An empty file used to be written here and a
# deploy installed it, silently dropping the DPI override (seen 2026-12-03: n5/n6 gone, UI small).
# CLEAR_DISPLAY=1 is the explicit way to remove the override.
if [ -n "${DISPLAY_CONF_FILE:-}" ] && [ -s "$DISPLAY_CONF_FILE" ]; then
	cp "$DISPLAY_CONF_FILE" "$V/iap2/display.conf"
elif [ "${CLEAR_DISPLAY:-0}" = 1 ]; then
	: > "$V/iap2/display.conf"
else
	rm -f "$V/iap2/display.conf"   # the stick's own previous override stays only if it is a real file
fi
for m in "$@"; do : > "$V/$m"; done
sync
echo "prepared $V"
ls -l "$V/payload.sh" "$V/iap2" 2>/dev/null | head -12
[ $# -gt 0 ] && { echo "markers:"; for m in "$@"; do echo "  $m"; done; }
