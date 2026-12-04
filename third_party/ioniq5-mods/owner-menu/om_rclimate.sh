#!/bin/sh
# om_rclimate.sh - heat the front seats when Bluelink heats the cabin remotely, on your OWN rooted
# Ioniq 5, and log what a remote climate start asks for and sends.
# Usage: om_rclimate.sh on | off | seats 6|7|8|off | state | seatstate | watch | restart
#        (Owner menu card "REMOTE CLIMATE": "Heat front seats" + level, "Log remote climate")
#
# Remote climate is run by the head unit itself (/app/bin/TmsRemoteApp, DLT app TMSS). It logs the
# server's request (car, 2026-11-30):
#   [REQUEST]Remote Start URI[/evc/startFATC]
#   [REQUEST]Center Receive Data : duration[0], airctrl[1], defrost[1], heating1[4], tempvalue[e],
#            seatdrv[0], seatast[0], seatrl[0], seatrr[0]
# The app on this car never asks for the seats (all 0), so TmsRemoteApp sends only the heated
# features (wheel / rear glass): 0x4A2 `ff ff 5f ff ff ff ff ff`. Its EV climate code (sub_1c2400 /
# sub_1c0f50) would add the seats by itself for any non-zero seat field: the seat-only frame
# (RemoteServiceSendSeatHeating, 3GEN) is 0x4A2 `ff ff ff ff <drv<<4|ast> <rl<<4|rr> ff ff`, F = no
# request, levels as the server's (6/7/8 = low/medium/high heat; the seats report 2 = off, 6 = low).
# With "Heat front seats" on, the watcher does that step itself: a /evc/startFATC request with no
# seats but heated features or defrost on (= cold), once the start went through ("[Climate]DoorState"),
# gets the seat frame for driver + passenger, written straight to the micom UART as om_precond.sh does
# (micommanager ignores SetCANMicomRecv from us). When the climate stops (/stop, or IG3 off) the
# neutral all-FF frame follows, as TmsRemoteApp sends at start-up.
#
# The watcher scans the DLT offline trace (/log_data/dltlog, ~1 MB files that rotate every few
# seconds) every 5 s: a cheap grep of each new file first, dlt-convert only for a file that has a hit.
# Kept: TmsRemoteApp lines about remote start / climate / seats / power, and micommanager's writes of
# 0x4A2 / 0x03D (the seat frame actually going out). Output: /rw_data/om/remote-climate.log (Logs page).
# It stays on across restarts (.rclimate_on; om_svc starts it at boot): a remote start wakes the head
# unit (car: watcher up 7 s after boot, request 3 s later). It notes each start-up and every wake-up.
set -u
OM=${OM_DIR:-/rw_data/om}; LOG=$OM/remote-climate.log; FLAG=$OM/.rclimate_on; PGF=$OM/.rclimate.pgid
IDX=$OM/.rclimate.idx; MAXF=$OM/.rclimate.max; DLT=${OM_DLTDIR:-/log_data/dltlog}   # IDX: "<file> <last msg>"
SEATF=$OM/.rclimate_seats; ST=$OM/.rclimate.st; NEW=$OM/.rclimate.new; TTY=${OM_TTY:-/dev/ttyS1}
# on the raw trace bytes (DLT keeps string arguments as plain text) - keep it to rare words
PAT='\[RSC\]|\[REQUEST\]|\[Climate\]|\[POWER\]|\[CAR_IF\]|SHVU|SeatHeat|seatheatopt|HeatVent|Seat/Vent|RemoteService|Teleheating|TeleSeat|04 a2 08|00 3d 08'
log(){ echo "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) $*" >> "$LOG" 2>/dev/null; }
running(){ p=$(cat "$PGF" 2>/dev/null); [ -n "$p" ] && grep -q om_rclimate "/proc/$p/cmdline" 2>/dev/null; }
trim(){ [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -gt 3000 ] && { tail -n 2000 "$LOG" > "$LOG.n"; mv -f "$LOG.n" "$LOG"; }; }
level(){ case "$(cat "$SEATF" 2>/dev/null)" in 6) echo 6;; 7) echo 7;; 8) echo 8;; *) echo off;; esac; }

# 0x4A2 to the micom in micommanager's wire form: AA 04 00 0B 04 A2 08 <d0..d7> <xor of all before>
tx4a2(){
  x=0; s=""
  for b in 0xaa 0x04 0x00 0x0b 0x04 0xa2 0x08 "$@"; do x=$((x ^ b)); s="$s\\x${b#0x}"; done
  s="$s\\x$(printf %02x $x)"
  printf '%b' "$s" > "$TTY" 2>/dev/null || { log "SEATS: write to $TTY failed"; return 1; }
  log "SEATS: sent 0x4A2 $(echo "$*" | sed 's/0x//g')"
  sh "$OM/om_canlog.sh" mark "om_rclimate TX 0x4a2 $(echo "$*" | sed 's/0x//g')" >/dev/null 2>&1
}
seats_on(){ l=$(level); [ "$l" = off ] && return 1
  tx4a2 0xff 0xff 0xff 0xff "0x$l$l" 0xff 0xff 0xff; sleep 2
  tx4a2 0xff 0xff 0xff 0xff "0x$l$l" 0xff 0xff 0xff; }    # once more, in case the first got lost
neutral(){ tx4a2 0xff 0xff 0xff 0xff 0xff 0xff 0xff 0xff; }
field(){ echo "$2" | sed -n "s/.*[ ,:]$1\[\([0-9a-fA-F]*\)\].*/\1/p"; }

# what TmsRemoteApp last saved about the car (seat heater options are among it, layout unknown)
snapshot(){
  for f in /app/data/Remote/VehicleStartupOff.dat /app/data/Remote/VssData.dat; do
    if [ -r "$f" ]; then
      log "file $f ($(wc -c < "$f") bytes, $(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)):"
      od -A x -t x1 -v "$f" 2>/dev/null | head -n 24 | sed 's/^/    /' >> "$LOG"
    else log "file $f: not readable"; fi
  done
}

# the seat step, over the lines this pass added. State in .rclimate.st:
#   idle -> start (/evc/startFATC seen) -> want (no seats asked, cold) -> sent (frame out) -> idle
act(){
  [ -s "$NEW" ] || return 0
  while IFS= read -r l; do
    st=$(cat "$ST" 2>/dev/null)
    case "$l" in
      *"Remote Start URI[/evc/startFATC/stop]"*)
        [ "$st" = sent ] && { log "SEATS: remote climate stopped - neutral frame"; neutral; }
        echo idle > "$ST";;
      *"Remote Start URI[/evc/startFATC]"*)
        echo start > "$ST";;
      *"Center Receive Data :"*)
        [ "$st" = start ] || continue
        sd=$(field seatdrv "$l"); sa=$(field seatast "$l"); sl=$(field seatrl "$l"); sr=$(field seatrr "$l")
        h=$(field heating1 "$l"); df=$(field defrost "$l")
        if [ "$(level)" = off ]; then echo idle > "$ST"
        elif [ "${sd:-0}${sa:-0}${sl:-0}${sr:-0}" != 0000 ]; then
          log "SEATS: the app asked for seats itself ($sd $sa $sl $sr) - left to the car"; echo idle > "$ST"
        elif [ "${h:-0}" != 0 ] || [ "${df:-0}" != 0 ]; then
          log "SEATS: remote heating (heated features $h, defrost $df), no seats asked - front seats at $(level) once it starts"
          echo want > "$ST"
        else
          log "SEATS: remote climate without heated features or defrost (not cold) - seats left off"; echo idle > "$ST"
        fi;;
      *"[Climate]DoorState["*)
        [ "$st" = want ] && { seats_on; echo sent > "$ST"; };;
      *"[POWER]0x8340 "*"IGN3[0]"*)
        [ "$st" = sent ] && { log "SEATS: IG3 off (climate ended) - neutral frame"; neutral; }
        case "$st" in sent|want) echo idle > "$ST";; esac;;
    esac
  done < "$NEW"
  : > "$NEW"
}

pass(){
  set -- $(cat "$IDX" 2>/dev/null); lf=${1:-}; li=${2:--1}
  files=""; [ -n "$lf" ] && files=$(ls $DLT/*.dlt 2>/dev/null | L=$lf awk '{n = $0; sub(/.*\//, "", n); if (n >= ENVIRON["L"]) print}')
  [ -n "$files" ] || files=$(ls $DLT/*.dlt 2>/dev/null | tail -n 3)    # first pass, or the counter restarted
  for f in $files; do
    k=$(basename "$f"); last=-1; [ "$k" = "$lf" ] && last=$li
    if grep -a -q -E "$PAT" "$f" 2>/dev/null; then
      dlt-convert -a "$f" 2>/dev/null | LAST=$last MAXF=$MAXF awk '
        BEGIN{ l = ENVIRON["LAST"] + 0; m = l }
        $1 ~ /^[0-9]+$/ && $2 ~ /^20[0-9][0-9]\// {
          if ($1 + 0 <= l) next
          if ($1 + 0 > m) m = $1 + 0
          s = $0; i = index(s, " V "); if (i) s = substr(s, i + 5); else next
          if ($7 == "TMSS") {
            if (s !~ /\[RSC\]|\[REQUEST\]|\[Climate\]|\[POWER\]|\[CAR_IF\]|SHVU|SeatHeat|seatheatopt|HeatVent|Seat\/Vent|RemoteService|Teleheating|TeleSeat/) next
            if (!sub(/^\[\[REMOTE\]/, "", s)) sub(/^\[/, "", s)
          } else if (index(s, "WRITE Data(")) {
            if (s !~ /aa 04 00 0b (04 a2|00 3d) 08/) next
            sub(/^\[/, "", s); s = "TX " s
          } else next
          sub(/\]$/, "", s); d = $2; gsub(/\//, "-", d); split($3, t, "."); print d " " t[1] "  " s
        }
        END{ print m > ENVIRON["MAXF"] }' >> "$NEW.t"
      cat "$NEW.t" >> "$LOG"; cat "$NEW.t" >> "$NEW"; rm -f "$NEW.t"
      echo "$k $(cat "$MAXF" 2>/dev/null)" > "$IDX"
    else
      [ "$k" = "$lf" ] || echo "$k -1" > "$IDX"
    fi
  done
}

start_watch(){ if ! running; then setsid sh "$OM/om_rclimate.sh" watch </dev/null >/dev/null 2>&1 & fi; }
case "${1:-state}" in
  on)
    touch "$FLAG"; chsmack -a '*' "$FLAG" 2>/dev/null
    start_watch
    echo "Remote climate log: ON (remote-start once, then Logs > remote-climate.log)";;
  off)                                # the watcher is the seat step too: both stop
    rm -f "$FLAG" "$SEATF"
    p=$(cat "$PGF" 2>/dev/null); running && kill -TERM "-$p" 2>/dev/null
    rm -f "$PGF"; log "==== logging stopped (seat heating off too) ===="
    echo "Remote climate log: OFF";;
  seats)
    case "${2:-off}" in
      6|7|8) echo "$2" > "$SEATF"; touch "$FLAG"; chsmack -a '*' "$SEATF" "$FLAG" 2>/dev/null; start_watch
             log "==== seat heating with remote climate: ON, level $2 ===="
             echo "Front seats heat with remote climate (level $2)";;
      *)     rm -f "$SEATF"; log "==== seat heating with remote climate: OFF ===="
             echo "Seat heating with remote climate: OFF";;
    esac;;
  state) if [ -f "$FLAG" ] && running; then echo on; else echo off; fi;;
  seatstate) if [ -f "$FLAG" ] && running; then level; else echo off; fi;;
  restart)                            # after an update (om_svc.sh helpers): the new watcher code runs
    p=$(cat "$PGF" 2>/dev/null); running && kill -TERM "-$p" 2>/dev/null; rm -f "$PGF"
    if [ -f "$FLAG" ]; then setsid sh "$OM/om_rclimate.sh" watch </dev/null >/dev/null 2>&1 & fi;;
  watch)
    running && exit 0
    echo $$ > "$PGF"; chsmack -a '*' "$PGF" 2>/dev/null
    command -v dlt-convert >/dev/null 2>&1 || { log "dlt-convert not found - cannot log"; rm -f "$PGF"; exit 0; }
    up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
    log "==== watcher started (head unit up ${up:-?} s, TmsRemoteApp $(grep -q -l -a '^/app/bin/TmsRemoteApp' /proc/[0-9]*/cmdline 2>/dev/null && echo running || echo "not running yet"), seat heating $(level)) ===="
    ls $DLT/*.dlt >/dev/null 2>&1 || log "no DLT trace in $DLT yet - waiting"
    # keep reading from where the last watcher stopped (a restart, or the boot lines of this start-up)
    set -- $(cat "$IDX" 2>/dev/null); { [ -n "${1:-}" ] && [ -f "$DLT/$1" ]; } || : > "$IDX"
    : > "$NEW"; [ "$(cat "$ST" 2>/dev/null)" = sent ] || echo idle > "$ST"
    snapshot; prev=$(date +%s)
    while :; do
      pass; act; trim; chsmack -a '*' "$LOG" 2>/dev/null
      sleep 5; now=$(date +%s)
      [ $((now - prev)) -gt 60 ] && log "==== woke up after $((now - prev)) s (head unit was asleep) ===="
      prev=$now
    done;;
  *) echo "usage: om_rclimate.sh on|off|seats 6|7|8|off|state|seatstate|watch|restart"; exit 1;;
esac
chsmack -a '*' "$LOG" 2>/dev/null
exit 0
