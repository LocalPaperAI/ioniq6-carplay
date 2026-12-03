#!/bin/sh
# Capture the DBus traffic AppProjection uses for cluster data while wired CarPlay plays music.
# Run as root on the unit (stock / wiredboot). usage: capture-cluster.sh [seconds] [usb_root]
set -u
T=${1:-120}
USBDIR=${2:-}
OM=${OM_DIR:-/rw_data/om}
OUT=$OM/cluster-dbus.log
# wait for the launcher env (session bus), then fall back to AppProjection's own environ
i=0
while [ ! -f /tmp/session_appmgr.env ] && [ "$i" -lt 120 ]; do sleep 1; i=$((i+1)); done
[ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
	pids=$(pidof AppProjection 2>/dev/null || true)
	[ -z "$pids" ] && pids=$(ps 2>/dev/null | grep '[A]ppProjection' | awk '{print $1}' | head -1)
	for p in $pids; do
		a=$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
		if [ -n "$a" ]; then DBUS_SESSION_BUS_ADDRESS=$a; export DBUS_SESSION_BUS_ADDRESS; break; fi
	done
fi
: > "$OUT"
{
	echo "=== system bus ==="
	dbus-monitor --system \
		"interface='com.lge.car.micom.can'" \
		"interface='com.lge.car.micom.ihu'" \
		"interface='com.lge.car.micom.cem'" \
		"interface='com.lge.car.micom.audio'" \
		"interface='com.lge.hkmc.avn.appprojection'" 2>&1 & p1=$!
	p2=""
	if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
		echo "=== session bus ($DBUS_SESSION_BUS_ADDRESS) ==="
		dbus-monitor --session "interface='com.lge.hkmc.avn.appprojection'" 2>&1 & p2=$!
	else
		echo "=== session bus UNAVAILABLE (no DBUS_SESSION_BUS_ADDRESS) ==="
	fi
	sleep "$T"
	kill "$p1" ${p2:+"$p2"} 2>/dev/null
	wait "$p1" 2>/dev/null
	[ -n "$p2" ] && wait "$p2" 2>/dev/null
} >> "$OUT"
echo "wrote $OUT"
if [ -n "$USBDIR" ] && [ -d "$USBDIR" ]; then
	mkdir -p "$USBDIR/collected"
	cp "$OUT" "$USBDIR/collected/cluster-dbus.log" 2>/dev/null && echo "copied cluster-dbus.log"
	[ -f /run/iap2bt/cpaac.log ] && cp /run/iap2bt/cpaac.log "$USBDIR/collected/cpaac-run.log" 2>/dev/null && echo "copied cpaac-run.log"
	sync
fi
