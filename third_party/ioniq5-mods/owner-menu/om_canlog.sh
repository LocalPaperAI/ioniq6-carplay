#!/bin/sh
# om_canlog.sh - CAN logging on your OWN rooted Ioniq 5, driven by the Owner menu's "CAN logging"
# switch (om_svc /canlog). Usage: om_canlog.sh on|off|state|mark <text>
#
# Source: the DLT offline trace (/log_data/dltlog), the only CAN source that works on this HU
# (raw CAN over dbus-monitor stays silent). Per line of the capture:
#   TX   0x<id> <8 data bytes>   every frame the head unit sends (micommanager "WRITE Data ... aa 04 00 0b")
#   RX   0x<id> <data bytes>     frames the home app received and logged (QCANControllerListener::debugCANFrame)
#   SIG  <text>                  signals the home app decoded (onCAN_data_received*)
#   MCU< <raw bytes>             everything micom sent to the head unit, undecoded (micommanager "READ Data")
#   MCU> <raw bytes>             non-CAN commands the head unit sent to micom, undecoded
#   MARK <text>                  owner-menu actions (e.g. pre-conditioning Start), stamped with `date`
# The trace is a ring of ~1 MB files that rotate every 3-16 s (the home app logs CAN at FATAL), so
# every 10 s a keeper converts every file from the one it last read onwards (names carry a rising
# counter) and appends only messages it has not seen (dlt-convert numbers each file from 0). The
# first pass reads the newest 2 files, i.e. a few seconds before the switch went on. Full capture:
# /rw_data/om/can/can-<start>.txt (Export -> USB copies it); can-log.log on the Logs page shows
# status + the last lines. Session-only: a reboot stops it. Stops itself at 40 MB.
set -u
OM=${OM_DIR:-/rw_data/om}; D=$OM/can; VIEW=$OM/can-log.log; DLT=${OM_DLTDIR:-/log_data/dltlog}
PIDF=$OM/.canlog.pid; CUR=$OM/.canlog.cur; IDX=$OM/.canlog.idx; MAXF=$OM/.canlog.max   # IDX: "<file> <last msg>"
CAP_BYTES=41943040
mkdir -p "$D" 2>/dev/null; chsmack -a '*' "$OM" "$D" 2>/dev/null

running(){ [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; }
size(){ wc -c < "$1" 2>/dev/null || echo 0; }

# one pass: append every not-yet-seen CAN message of the trace files from the last one read onwards
pass(){
  set -- $(cat "$IDX" 2>/dev/null); lf=${1:-}; li=${2:--1}
  files=""; [ -n "$lf" ] && files=$(ls $DLT/*.dlt 2>/dev/null | L=$lf awk '{n = $0; sub(/.*\//, "", n); if (n >= ENVIRON["L"]) print}')
  [ -n "$files" ] || files=$(ls $DLT/*.dlt 2>/dev/null | tail -n 2)    # first pass, or the counter restarted
  for f in $files; do
    k=$(basename "$f"); last=-1; [ "$k" = "$lf" ] && last=$li
    dlt-convert -a "$f" 2>/dev/null | LAST=${last:--1} MAXF=$MAXF awk '
      function nz(h){ sub(/^0+/, "", h); return (h == "") ? "0" : h }
      function after(s, key){ i = index(s, key); return i ? substr(s, i + length(key)) : "" }
      BEGIN{ l = ENVIRON["LAST"] + 0; m = l }
      $1 ~ /^[0-9]+$/ && $2 ~ /^20[0-9][0-9]\// {
        if ($1 + 0 <= l) next
        if ($1 + 0 > m) m = $1 + 0
        t = $3
        if (index($0, "WRITE Data(")) {
          s = after(after($0, "WRITE Data("), ") "); sub(/\].*/, "", s); n = split(s, b, " ")
          if (n >= 15 && b[1] == "aa" && b[2] == "04" && b[4] == "0b") {
            d = b[8]; for (j = 9; j <= 15; j++) d = d " " b[j]
            print t "  TX   0x" nz(b[5] b[6]) "  " d
          } else print t "  MCU> " s
        } else if (index($0, "READ Data(")) {
          s = after(after($0, "READ Data("), ") "); sub(/\].*/, "", s); print t "  MCU< " s
        } else if (index($0, "debugCANFrame")) {
          s = after($0, "CAN ID: "); sub(/"\].*/, "", s)
          id = s; sub(/,.*/, "", id); dd = after(s, "Data: "); sub(/ +$/, "", dd)
          print t "  RX   " id "  " dd
        } else if (index($0, "onCAN_data_received")) {
          s = after(after(after($0, "onCAN_data_received"), "]["), "] "); sub(/\]$/, "", s)
          print t "  SIG  " s
        }
      }
      END{ print m > ENVIRON["MAXF"] }' >> "$CAP"
    echo "$k $(cat "$MAXF" 2>/dev/null)" > "$IDX"
  done
}

view(){   # the small file the Logs page opens (the full capture can be far too big for it)
  { echo "==== CAN logging: $1 ===="
    echo "full file: can/$(basename "$CAP"), $(wc -l < "$CAP" 2>/dev/null) lines - Export -> USB"
    echo "TX sent by the head unit, RX received, SIG decoded, MARK menu action"
    [ -n "${2:-}" ] && cat "$2"
    echo "---- last 60 TX / RX / SIG / MARK lines (raw MCU< / MCU> only in the full file) ----"
    grep -v -e ' MCU< ' -e ' MCU> ' "$CAP" 2>/dev/null | grep -v '^#' | tail -n 60
  } > "$VIEW.n" 2>/dev/null; mv "$VIEW.n" "$VIEW"
  chsmack -a '*' "$VIEW" "$CAP" 2>/dev/null; sync 2>/dev/null
}

summary(){   # message counts per type and the busiest IDs, written once when logging stops
  awk '$1 !~ /^[0-9][0-9]:/ { next } $2 == "TX" || $2 == "RX" { c[$2 "_" $3]++ } { n[$2]++ }
       END{ for (k in n) printf "  %-5s %d\n", k, n[k]
            for (k in c) printf "  %-14s %d\n", k, c[k] }' "$CAP" 2>/dev/null \
    | sort -k2 -n -r | head -n 40 > "$OM/.canlog.sum"
  { echo "---- counts (type, then ID) ----"; cat "$OM/.canlog.sum"; } > "$OM/.canlog.sum.n"; mv "$OM/.canlog.sum.n" "$OM/.canlog.sum"
}

keeper(){
  CAP=$(cat "$CUR"); : > "$IDX"
  while :; do
    if [ "$(size "$CAP")" -gt $CAP_BYTES ]; then
      echo "$(date '+%H:%M:%S') MARK 40 MB cap reached - logging stopped" >> "$CAP"; view "stopped (40 MB cap)"; rm -f "$PIDF"; exit 0
    fi
    pass; view "ON since $(sed -n '1s/^# started //p' "$CAP")"
    sleep 10
  done
}

case "${1:-state}" in
  on)
    running && { echo "CAN logging already on - $(cat "$CUR" 2>/dev/null)"; exit 0; }
    command -v dlt-convert >/dev/null 2>&1 || { echo "CAN logging unavailable: dlt-convert not found"; exit 0; }
    ls $DLT/*.dlt >/dev/null 2>&1 || { echo "CAN logging unavailable: no DLT offline trace in /log_data/dltlog"; exit 0; }
    CAP="$D/can-$(date +%Y%m%d-%H%M%S).txt"
    { echo "# started $(date '+%Y-%m-%d %H:%M:%S')"
      echo "# times are the DLT clock (same clock as \`date\` on the unit); columns: time type id data"; } > "$CAP"
    echo "$CAP" > "$CUR"; chsmack -a '*' "$CAP" "$CUR" 2>/dev/null
    SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
    "$SS" sh "$0" keeper </dev/null >/dev/null 2>&1 &
    echo $! > "$PIDF"
    echo "CAN logging ON -> $CAP (Logs > can-log.log; first lines in ~10 s)"
    ;;
  keeper)
    keeper
    ;;
  off)
    running || { echo "CAN logging is off"; exit 0; }
    p=$(cat "$PIDF"); kill -TERM "-$p" 2>/dev/null || kill "$p" 2>/dev/null; rm -f "$PIDF"
    CAP=$(cat "$CUR"); pass                     # pick up the last <10 s
    echo "$(date '+%H:%M:%S') MARK logging stopped" >> "$CAP"
    summary; view "stopped $(date '+%H:%M:%S')" "$OM/.canlog.sum"
    echo "CAN logging OFF - $(wc -l < "$CAP" 2>/dev/null) lines in $CAP (Export -> USB to copy it)"
    ;;
  mark)
    running || exit 0
    shift; echo "$(date '+%H:%M:%S') MARK $*" >> "$(cat "$CUR")"
    ;;
  state)
    running && echo on || echo off
    ;;
  *) echo "usage: om_canlog.sh {on|off|state|mark <text>}" ;;
esac
