#!/bin/sh
# hud_demo.sh - parked: a made-up CarPlay route on the cluster/HUD through the bridge's own code
# (`iap2bt hud-demo`, src/hud.rs): a right turn with lanes from 600 m, a left turn, arrival, ~35 s,
# then back to no guidance. Needs the bridge with HUD support installed by the Owner-menu deploy
# (/rw_data/om/iap2/iap2bt). Owner menu: Run from USB, pick this file, Run as root.
# Log: hud-demo.log on the Logs page.
set -u
OM=${OM_DIR:-/rw_data/om}; LOG=$OM/hud-demo.log; BIN=$OM/iap2/iap2bt; C=/tmp/hud-demo.conf
: > "$LOG"; chsmack -a '*' "$LOG" 2>/dev/null
[ -x "$BIN" ] || { echo "no $BIN - run the Owner-menu deploy first - FAILED" | tee -a "$LOG"; exit 1; }
printf 'ssid=hud-demo\npassphrase=hud-demo-0\nhud_tty=%s\n' "${OM_TTY:-/dev/ttyS1}" > "$C"
"$BIN" hud-demo "$C" >> "$LOG" 2>&1; rc=$?
rm -f "$C"
if grep -q "hud-demo done" "$LOG"; then echo "DONE" | tee -a "$LOG"; else echo "FAILED (rc $rc)" | tee -a "$LOG"; fi
sync 2>/dev/null
