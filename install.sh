#!/usr/bin/env bash
# install.sh - arm the wireless-CarPlay release on a USB stick.
# usage: ./install.sh [--uninstall] /Volumes/<stick>
# From the release directory (has usb/) or from the repo (runs scripts/make-release.sh).
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
MODE=install
if [ "${1:-}" = "--uninstall" ]; then MODE=uninstall; shift; fi
V=${1:?usage: $0 [--uninstall] /Volumes/<stick>}
[ -d "$V" ] || { echo "not a mounted directory: $V"; exit 1; }
[ -w "$V" ] || { echo "not writable: $V"; exit 1; }
{ [ -f "$V/sinon-busybox" ] || [ -f "$V/busybox" ]; } || echo "warning: no static busybox on the stick; the payload falls back to the unit's /bin/busybox (some applets may be missing)"

if [ "$MODE" = "uninstall" ]; then
	: > "$V/uninstall"
	rm -f "$V/deploy" "$V/deploy.done"
	echo "uninstall armed on $V"
	echo "Insert the stick in the car (engine/accessory on): it removes the boot unit, autostart and"
	echo "bundle, then reboots to stock. The vendor rootfs is untouched."
	exit 0
fi

if [ -d "$D/usb" ]; then
	SRC="$D/usb"
elif [ -x "$D/scripts/make-release.sh" ]; then
	T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
	"$D/scripts/make-release.sh" --out "$T/rel" --no-archive >/dev/null
	SRC="$T/rel/usb"
else
	echo "no usb/ here and no scripts/make-release.sh"; exit 1
fi
[ -f "$SRC/payload.sh" ] || { echo "broken release: $SRC/payload.sh missing"; exit 1; }

if [ -f "$V/payload.sh" ] && ! cmp -s "$V/payload.sh" "$SRC/payload.sh"; then
	cp -p "$V/payload.sh" "$V/payload.sh.before-carplay"
	echo "backed up payload.sh -> payload.sh.before-carplay"
fi
cp -R "$SRC"/. "$V"/
for m in deploy collect sniff-on sniff-off wireless wiredboot uninstall hud-demo clear-display; do rm -f "$V/$m"; done
rm -f "$V"/*.done
: > "$V/deploy"
echo "armed deploy on $V"
echo
echo "Next:"
echo " 1. Engine/accessory on, head unit fully started; insert the stick."
echo " 2. The payload runs scripts/preflight.sh first (INSTALL.log on the stick); if the unit is"
echo "    supported it installs the bundle, the boot unit and autostart, then reboots."
echo "    Remove the stick while it reboots."
echo " 3. Pair the iPhone once over Bluetooth; it receives the AP credentials and starts CarPlay."
echo " Undo: ./install.sh --uninstall $V"
