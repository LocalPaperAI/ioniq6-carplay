#!/bin/sh
# Capture the DBus traffic AppProjection uses for cluster data while wired CarPlay plays music.
# Run as root on the unit (stock / wiredboot). usage: capture-cluster.sh [seconds]
set -u
T=${1:-120}
USBDIR=${2:-}
OM=${OM_DIR:-/rw_data/om}
OUT=$OM/cluster-dbus.log
# at boot the launcher env appears a few seconds later: wait for it (session bus)
i=0
while [ ! -f /tmp/session_appmgr.env ] && [ "$i" -lt 120 ]; do sleep 1; i=$((i+1)); done
[ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null
: > "$OUT"
{
	echo "=== system bus ==="
	dbus-monitor --system \
		"interface='com.lge.car.micom.can'" \
		"interface='com.lge.car.micom.ihu'" \
		"interface='com.lge.car.micom.cem'" \
		"interface='com.lge.car.micom.audio'" \
		"interface='com.lge.hkmc.avn.appprojection'" 2>&1 & p1=$!
	dbus-monitor --session \
		"interface='com.lge.hkmc.avn.appprojection'" 2>&1 & p2=$!
	sleep "$T"
	kill "$p1" "$p2" 2>/dev/null
	wait "$p1" "$p2" 2>/dev/null
} >> "$OUT"
echo "wrote $OUT"
if [ -n "$USBDIR" ] && [ -d "$USBDIR" ]; then
	mkdir -p "$USBDIR/collected"
	cp "$OUT" "$USBDIR/collected/cluster-dbus.log" 2>/dev/null && echo "copied cluster-dbus.log"
	[ -f /run/iap2bt/cpaac.log ] && cp /run/iap2bt/cpaac.log "$USBDIR/collected/cpaac-run.log" 2>/dev/null && echo "copied cpaac-run.log"
	sync
fi
