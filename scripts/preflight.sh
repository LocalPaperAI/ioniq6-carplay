#!/bin/sh
# preflight.sh - refuse unsupported units before the deploy touches anything.
#
# Runs as root on the head unit (the USB payload's deploy branch), or on a Mac with
#   ROOT_PREFIX=<fake root> SKIP_WIFI=1 sh scripts/preflight.sh
# for tests. Exit 0 = supported; 1 = refused (nothing changed).
# stdout goes to INSTALL.log on the stick; the caller logs a one-line summary.
set -u
ROOT=${ROOT_PREFIX:-}
SKIP_WIFI=${SKIP_WIFI:-0}
VBTD_SHA=55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0
FW_SHA=e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2
say() { printf '%s\n' "$*"; }
fail() { say "FAIL: $*"; exit 1; }
hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

say "== addioCable-HyundaiCarplay preflight =="
say "date: $(date 2>/dev/null)"
say "kernel: $(uname -r 2>/dev/null)"

[ -n "$ROOT" ] || [ "$(id -u 2>/dev/null)" = "0" ] || fail "not root (the payload must run as root)"

VBTD="$ROOT/app/bin/vbtd-51"
FW="$ROOT/app/lib/libCarPlayAppFramework.so"
[ -f "$VBTD" ] || fail "missing $VBTD"
[ -f "$FW" ] || fail "missing $FW"
vh=$(hash "$VBTD"); fh=$(hash "$FW")
say "vbtd-51 sha256: $vh"
say "framework sha256: $fh"
[ "$vh" = "$VBTD_SHA" ] || fail "stock vbtd-51 is not the supported 260128 build (expected $VBTD_SHA)"
# The bridge binds its audio shim over the framework at boot, so on a running unit this path is the
# shim, not the firmware (2026-12-05: 96e999ab… = the socket-only shim, preflight refused a good
# unit). Accept it only when the genuine copy kept by the bridge is the supported build AND the file
# on the path is byte-identical to the shim the bridge staged: that proves a bind, not a mismatch.
REAL="$ROOT/rw_data/om/a/libCarPlayAppFramework.real.so"
SHIM="$ROOT/rw_data/om/a/libcpaac.so"
if [ "$fh" != "$FW_SHA" ]; then
	say "framework: $fh is not the stock build - checking for the bridge's shim"
	[ -f "$REAL" ] || fail "libCarPlayAppFramework.so is not the supported 260128 build and no genuine copy exists at $REAL"
	rh=$(hash "$REAL")
	[ "$rh" = "$FW_SHA" ] || fail "the genuine copy at $REAL is not the supported 260128 build (expected $FW_SHA, got $rh)"
	[ -f "$SHIM" ] && [ "$fh" = "$(hash "$SHIM")" ] || fail "libCarPlayAppFramework.so is not the supported 260128 build and is not the bridge's staged shim"
	say "framework: audio shim bound over it (genuine copy verified at $REAL)"
	fh=$rh
fi

if [ "$SKIP_WIFI" = "0" ]; then
	wifi=0
	wifi_src=""
	if [ -e "$ROOT/sys/class/net/wlan0" ]; then
		wifi=1; wifi_src="wlan0"
	fi
	if [ "$wifi" = "0" ] && [ -d "$ROOT/sys/bus/pci/devices" ]; then
		for d in "$ROOT"/sys/bus/pci/devices/*; do
			[ -r "$d/vendor" ] && [ -r "$d/class" ] || continue
			v=$(cat "$d/vendor" 2>/dev/null)
			c=$(cat "$d/class" 2>/dev/null)
			case "$v:$c" in
				0x14e4:0x0280*) wifi=1; wifi_src="PCIe Broadcom $(cat "$d/device" 2>/dev/null) (driver not yet loaded)" ;;
			esac
		done
	fi
	if [ "$wifi" = "0" ] && [ -d "$ROOT/sys/bus/sdio/devices" ]; then
		for d in "$ROOT"/sys/bus/sdio/devices/*; do
			[ -r "$d/vendor" ] || continue
			[ "$(cat "$d/vendor" 2>/dev/null)" = "0x02d0" ] && { wifi=1; wifi_src="SDIO Broadcom"; }
		done
	fi
	[ "$wifi" = "1" ] || fail "no Wi-Fi radio (wlan0 absent, no Broadcom PCIe/SDIO device) - wireless CarPlay is impossible on this unit"
	say "wifi: Broadcom radio present ($wifi_src)"
else
	say "wifi: skipped (SKIP_WIFI=1)"
fi

[ -d "$ROOT/rw_data" ] || fail "missing /rw_data"
say "rw_data: present"
[ -f "$ROOT/rw_data/om/iap2/iap2_bridge.sh" ] && say "note: updating an existing iap2-bridge install"
say "OK: supported"
exit 0
