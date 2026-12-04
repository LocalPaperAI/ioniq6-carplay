#!/bin/sh
# om_fastconfirm.sh - toggle the startup "Confirm" safety-caution screen between INSTANT and the
# stock ~10 s wait, on your OWN rooted Ioniq 5. Driven by the Owner menu's "STARTUP CONFIRM" card.
#
# The screen is AppStandbyClock's Screen_AppStandbyClock_Confirm*.qml; both buttons are
# `enabled: AppStandbyClockModel.enableBtn`, which a 10000 ms C++ QTimer flips true (that is the
# wait). ON edits them to `enabled: true` IN PLACE (remount / rw, keep a .orig backup, chsmack _ as
# the owner-menu deploy does) so Confirm is pressable the instant the screen shows. OFF restores the
# stock files from .orig. The caution still appears either way; the engine still gets its normal
# CONFIRM_CLICKED event. Persistent across reboots (file edit on the rw rootfs); takes effect at the
# NEXT startup. Fully reversible.
set -u
OM=/rw_data/om; LOG=$OM/fast-confirm.log
BASE=/app/share/AppStandbyClock
FILES="Screen_AppStandbyClock_Confirm.qml Screen_AppStandbyClock_Confirm_Profile.qml"
VARIANTS="qml_eco3.0 new_qml qml_genesis"
mkdir -p "$OM" 2>/dev/null
L(){ echo "[$(date '+%H:%M:%S' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; sync 2>/dev/null; }
paths(){ for v in $VARIANTS; do for f in $FILES; do p="$BASE/$v/$f"; [ -f "$p" ] && echo "$p"; done; done; }

case "${1:-status}" in
  on)
    : > "$LOG"; L "==== STARTUP CONFIRM -> INSTANT (uid $(id -u)) ===="
    mount -o remount,rw / 2>>"$LOG" || L "WARN remount / rw failed (read-only rootfs - change may not persist)"
    n=0
    for p in $(paths); do
      [ -f "$p.orig" ] || cp -p "$p" "$p.orig" 2>/dev/null
      if grep -q 'AppStandbyClockModel\.enableBtn' "$p" 2>/dev/null; then
        sed 's/enabled:\( *\)AppStandbyClockModel\.enableBtn/enabled:\1true/g' "$p.orig" > "$p.tmp" 2>/dev/null
        if cp "$p.tmp" "$p" 2>>"$LOG"; then chsmack -a _ "$p" 2>/dev/null; rm -f "$p.tmp" 2>/dev/null; n=$((n+1)); L "patched $p"
        else L "FAIL write $p (rootfs read-only?)"; rm -f "$p.tmp" 2>/dev/null; fi
      else L "$p already instant"; fi
    done
    L "RESULT: INSTANT, $n file(s) patched - effective at next startup"
    ;;
  off)
    : > "$LOG"; L "==== STARTUP CONFIRM -> STOCK 10s wait (uid $(id -u)) ===="
    mount -o remount,rw / 2>>"$LOG"
    r=0; for p in $(paths); do
      [ -f "$p.orig" ] && { cp "$p.orig" "$p" 2>>"$LOG" && { chsmack -a _ "$p" 2>/dev/null; r=$((r+1)); L "restored $p"; }; }
    done
    L "RESULT: STOCK restored ($r files) - effective at next startup"
    ;;
  status)
    on=0; tot=0
    for p in $(paths); do tot=$((tot+1)); grep -q 'AppStandbyClockModel\.enableBtn' "$p" 2>/dev/null || on=$((on+1)); done
    L "STARTUP CONFIRM: $on/$tot files instant ($([ "$on" -gt 0 ] && echo ON || echo OFF))"
    ;;
  state) o=off; for p in $(paths); do grep -q 'AppStandbyClockModel\.enableBtn' "$p" 2>/dev/null || o=on; done; echo "$o";;
  *) echo "usage: om_fastconfirm.sh {on|off|status}";;
esac
chsmack -a '*' "$OM" "$LOG" 2>/dev/null; sync 2>/dev/null
