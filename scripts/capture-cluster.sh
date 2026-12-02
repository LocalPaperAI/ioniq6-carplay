#!/bin/sh
# Capture the DBus traffic AppProjection uses for cluster data while wired CarPlay plays music.
# Run as root on the unit (stock / wiredboot). usage: capture-cluster.sh [seconds]
set -u
T=${1:-120}
OM=${OM_DIR:-/rw_data/om}
OUT=$OM/cluster-dbus.log
[ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null
: > "$OUT"
{
	echo "=== system bus ==="
	timeout "$T" dbus-monitor --system \
		"interface='com.lge.car.micom.can'" \
		"interface='com.lge.car.micom.ihu'" \
		"interface='com.lge.car.micom.cem'" \
		"interface='com.lge.car.micom.audio'" \
		"interface='com.lge.hkmc.avn.appprojection'" 2>&1 &
	timeout "$T" dbus-monitor --session \
		"interface='com.lge.hkmc.avn.appprojection'" 2>&1 &
	wait
} >> "$OUT"
echo "wrote $OUT"
