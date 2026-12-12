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

ALL_MARKERS=(
	deploy uninstall
	enable-ap disable-ap wiredboot wireless
	collect collect-keep
	diag-on diag-off sniff-on sniff-off chanim-on chanim-off
	frames-on frames-off delay-on delay-off
	smooth-off smooth-max3 smooth-max6 smooth-max15 clear-smooth
	margin-on margin-off rt-on rt-off
	set-display clear-display display-stock finalize reboot reboot-hu
	hud-demo capture-cluster pull-libs probe-wifi
)

clear_markers() {
	local m
	for m in "${ALL_MARKERS[@]}"; do rm -f "$V/$m"; done
	rm -f "$V"/*.done
}

if [ "$MODE" = "uninstall" ]; then
	if [ ! -f "$V/payload.sh" ]; then
		if [ -f "$D/usb/payload.sh" ]; then
			cp "$D/usb/payload.sh" "$V/payload.sh"
		elif [ -f "$D/usb-control/payload.sh" ]; then
			cp "$D/usb-control/payload.sh" "$V/payload.sh"
		else
			echo "error: no payload.sh on $V and none found in $D"; exit 1
		fi
		echo "installed payload.sh on $V"
	fi
	clear_markers
	: > "$V/uninstall"
	sync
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
[ -f "$SRC/scripts/preflight.sh" ] || { echo "broken release: $SRC/scripts/preflight.sh missing"; exit 1; }

if [ -f "$V/payload.sh" ] && ! cmp -s "$V/payload.sh" "$SRC/payload.sh"; then
	cp -p "$V/payload.sh" "$V/payload.sh.before-carplay"
	echo "backed up payload.sh -> payload.sh.before-carplay"
fi
rm -rf "$V/iap2" "$V/scripts"
cp -R "$SRC"/. "$V"/
clear_markers
: > "$V/deploy"
if [ -f "$V/SHA256SUMS" ]; then
	( cd "$V" && shasum -a 256 -c SHA256SUMS >/dev/null ) || { echo "error: SHA256SUMS verification failed on $V"; exit 1; }
fi
sync
echo "armed deploy on $V (SHA256SUMS verified)"
echo
echo "Next:"
echo " 1. Engine/accessory on, head unit fully started; insert the stick."
echo " 2. The payload runs scripts/preflight.sh and verifies SHA256SUMS first (INSTALL.log on the stick);"
echo "    if the unit is supported it installs the bundle, the boot unit and autostart, then reboots."
echo "    Remove the stick while it reboots."
echo " 3. Pair the iPhone once over Bluetooth; it receives the AP credentials and starts CarPlay."
echo " Undo: ./install.sh --uninstall $V"
