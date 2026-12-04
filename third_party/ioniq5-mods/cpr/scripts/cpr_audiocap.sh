#!/bin/sh
# cpr_audiocap.sh - Owner menu: Run from USB, Run as root. Records how the car's OWN CarPlay receiver
# (AppProjection) gets its media audio onto the speakers, so cpr can do the same: on 2026-12-01 cpr's
# audio reached the mixer (hw:0,2 running) but the car stayed on AV mode 1, where stock CarPlay is on 76.
#
# Use it with stock wireless CarPlay (Owner menu: Start; cpr NOT running), the phone connected, music
# paused. When the first pop-up says so: play music, pause it, play again, over about a minute.
# Records for 75 s, then a pop-up says it is done. Logs (Logs page):
#   cpr-audiocap.log         what ran, AV mode and the ALSA playback devices every 2 s
#   cpr-audiocap-session.log dbus-monitor of the session bus (app manager, launcher, AppProjection)
#   cpr-audiocap-system.log  dbus-monitor of the system bus
# Nothing is changed; it only listens.
set -u
OM=/rw_data/om; LOG=$OM/cpr-audiocap.log; SES=$OM/cpr-audiocap-session.log; SYS=$OM/cpr-audiocap-system.log
SECS=75; MAXB=30000000
L(){ echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }
popup(){ [ -f "$OM/om_popup.sh" ] && OM_POPUP_WAIT=10 sh "$OM/om_popup.sh" "$1" "$2" "${3:-12000}" >/dev/null 2>&1; }
session_bus(){ sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' /tmp/session_appmgr.env 2>/dev/null | tr -d "'\"" | head -1; }
appm(){ DBUS_SESSION_BUS_ADDRESS=$(session_bus) dbus-send --session --print-reply --dest=com.lge.hyundai.avn.appmanager /Information "com.lge.avn.appmanager.info.$1" 2>/dev/null | awk '/int32/{print $2}'; }
alsa(){
  for f in /proc/asound/card*/pcm*p/sub*/status; do
    [ -f "$f" ] || continue; st=$(tr '\n' ' ' < "$f" | tr -s ' '); [ "$st" = "closed " ] && continue
    echo "${f#/proc/asound/} $(echo "$st" | sed -n 's/.*state: \([A-Z]*\).*hw_ptr *: *\([0-9]*\).*/\1 hw_ptr \2/p')"
  done | tr '\n' ' '
}

: > "$LOG"; : > "$SES"; : > "$SYS"
L "cpr_audiocap: $(cut -d' ' -f1 /proc/uptime) s up, label $(cat /proc/self/attr/current 2>/dev/null), uid $(id -u)"
L "AppProjection pid '$(pidof AppProjection 2>/dev/null)', cpr pid '$(pidof cpr 2>/dev/null)', iap2bt pid '$(pidof iap2bt 2>/dev/null)'"
[ -n "$(pidof cpr 2>/dev/null)" ] && L "NOTE: cpr runs - this capture is meant for the car's own receiver (run cpr_off.sh first)"
command -v dbus-monitor >/dev/null 2>&1 || { L "no dbus-monitor on this unit - FAILED"; popup "cpr_audiocap - FAILED" "no dbus-monitor"; exit 0; }
SB=$(session_bus); L "session bus: ${SB:-NOT FOUND}"
L "before: AV mode $(appm ask_current_micom_avmode), audio $(appm ask_appmanager_audio); alsa: $(alsa)"

DBUS_SESSION_BUS_ADDRESS=$SB dbus-monitor --session > "$SES" 2>&1 &
P1=$!
dbus-monitor --system > "$SYS" 2>&1 &
P2=$!
sleep 1
L "dbus-monitor session pid $P1, system pid $P2"
popup "Recording CarPlay audio (75 s)" "Play music on the phone now, pause it, then play again." 10000 &

i=0
while [ $i -lt $SECS ]; do
  sleep 2; i=$((i + 2))
  L "t+${i}s AV mode $(appm ask_current_micom_avmode), audio $(appm ask_appmanager_audio); alsa: $(alsa)"
  for f in "$SES" "$SYS"; do
    [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -gt $MAXB ] && { L "$f reached $MAXB bytes - stopping early"; i=$SECS; }
  done
done
kill $P1 $P2 2>/dev/null; sleep 1; kill -9 $P1 $P2 2>/dev/null
L "session capture $(stat -c %s "$SES" 2>/dev/null) bytes, $(grep -c '^method call' "$SES" 2>/dev/null) method calls; system capture $(stat -c %s "$SYS" 2>/dev/null) bytes"
L "first lines of the session capture: $(head -n 3 "$SES" | tr '\n' ' ' | cut -c1-300)"
n=$(grep -c "audiomode\|audio_play_request\|notify_event" "$SES" 2>/dev/null)
L "app manager audio calls seen: $n"
chsmack -a '*' "$LOG" "$SES" "$SYS" 2>/dev/null; sync
L "DONE"
popup "cpr_audiocap - done" "$n audio call(s) recorded - export cpr-audiocap*.log (Logs page)"
