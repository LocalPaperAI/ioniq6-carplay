#!/bin/sh
# om_precond.sh - manual battery pre-conditioning on your OWN rooted Ioniq 5: makes the request the
# built-in navigation makes when it routes to a fast charger, without a destination. Driven by the
# Owner menu's Start / Stop (om_svc /precond?on=1|0). Usage: om_precond.sh start|stop|state
#
# Sequence = paytondevs/gen5w-preconditioning (Launchpad, HEV service transactions 62/65/66) and the
# M-CAN captures of tylerharvey/Ioniq5_CAN:
#   start   route metadata 0x4ED (9 km, 18 min to the "charger"), 10 ms, station event 0x0C7 = (2,3),
#           130 ms later the event back to (7,7) "invalid" (the stock service pulses it), then the
#           metadata again every 5 s. The event is never repeated.
#   stop    metadata invalid (2047 km, 1023 min), event (0,0), 130 ms, event (7,7).
# Frames use this head unit's own templates, as its navigation writes them (DLT 2026-11-28:
# 0x4ED `ff 00 00 00 00 ff ff 1f`, 0x0C7 `ff 00 00 00 00 00 00 00`): 0x4ED d5..d7 = distance (11 bits)
# | minutes (10 bits) << 11; 0x0C7 d3 bits 5-7 + d4 bits 0-2 = the station event. They go straight to
# the micom UART in micommanager's wire form (AA 04 00 0B <id> 08 <8 data> <xor>): micommanager
# ignores SetCANMicomRecv from dbus-send.
# The car decides: it needs "Battery conditioning mode" on (EV settings), a pack below ~21 degC and
# enough charge, and takes ~60-70 s to start. A session runs until Stop, or 30 min (the car's own limit).
set -u
OM=${OM_DIR:-/rw_data/om}; TTY=${OM_TTY:-/dev/ttyS1}; LOG=$OM/precond.log
PIDF=$OM/.precond.pid; MAX_S=1800
META_ON='\xAA\x04\x00\x0B\x04\xED\x08\xFF\x00\x00\x00\x00\x09\x90\x00\x22'
META_OFF='\xAA\x04\x00\x0B\x04\xED\x08\xFF\x00\x00\x00\x00\xFF\xFF\x1F\xA4'
EVT_START='\xAA\x04\x00\x0B\x00\xC7\x08\xFF\x00\x00\x40\x03\x00\x00\x00\xD6'
EVT_INVALID='\xAA\x04\x00\x0B\x00\xC7\x08\xFF\x00\x00\xE0\x07\x00\x00\x00\x72'
EVT_CANCEL='\xAA\x04\x00\x0B\x00\xC7\x08\xFF\x00\x00\x00\x00\x00\x00\x00\x95'

L(){ echo "[$(date '+%H:%M:%S')] $*" >> "$LOG"; }
send(){ printf '%b' "$1" > "$TTY" 2>/dev/null || { L "write to $TTY failed"; return 1; }; }
mark(){ sh "$OM/om_canlog.sh" mark "$*" >/dev/null 2>&1; }   # into a running CAN log, if any
running(){ [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; }

cancel(){
  send "$META_OFF"; send "$EVT_CANCEL"; sleep 0.13; send "$EVT_INVALID"
  mark "precond STOP sent directly to micom: TX 0x4ed ff 00 00 00 00 ff ff 1f, TX 0xc7 ff 00 00 00 00 00 00 00 then ff 00 00 e0 07 00 00 00"
}

session(){   # runs detached; its pid is in $PIDF
  trap 'exit 0' TERM
  send "$META_ON" || exit 1; sleep 0.01; send "$EVT_START"; sleep 0.13; send "$EVT_INVALID"
  L "START sent (0x4ED 9 km / 18 min, 0x0C7 (2,3) then (7,7)); refreshing 0x4ED every 5 s"
  mark "precond START sent directly to micom: TX 0x4ed ff 00 00 00 00 09 90 00, TX 0xc7 ff 00 00 40 03 00 00 00 then ff 00 00 e0 07 00 00 00"
  t=0
  while [ $t -lt $MAX_S ]; do sleep 5; t=$((t + 5)); send "$META_ON"; done
  L "30 min reached - cancelling"; rm -f "$PIDF"; cancel
}

case "${1:-state}" in
  start)
    running && { echo "Pre-conditioning already requested - press Stop to cancel"; exit 0; }
    : > "$LOG"; chsmack -a '*' "$LOG" 2>/dev/null
    SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
    "$SS" sh "$0" session </dev/null >/dev/null 2>&1 &
    echo $! > "$PIDF"
    echo "Pre-conditioning requested - the car takes ~1 min to start (needs Battery conditioning mode on, pack below ~21 C)"
    ;;
  session)
    session
    ;;
  stop)
    if running; then p=$(cat "$PIDF"); kill -TERM "-$p" 2>/dev/null || kill "$p" 2>/dev/null; fi   # its group: no 5 s wait on sleep
    rm -f "$PIDF"; cancel; L "STOP sent (0x4ED invalid, 0x0C7 (0,0) then (7,7))"
    echo "Pre-conditioning cancelled"
    ;;
  state)
    running && echo on || echo off
    ;;
  *) echo "usage: om_precond.sh {start|stop|state}" ;;
esac
