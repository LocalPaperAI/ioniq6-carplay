#!/bin/sh
# om_starkey.sh - what the physical star (custom) button under the screen does as well, on your OWN
# rooted Ioniq 5.  Usage: om_starkey.sh owner | precond | off | state | watch | restart
#   owner    the button opens the Owner page. Set it to "Home" in the car's own settings first: the stock
#            Home action brings the home screen forward, and the home screen then opens the Owner page.
#   precond  the button starts battery pre-conditioning, or stops it when it runs (om_precond.sh, as the
#            Owner page's Start / Stop), and a pop-up says which (om_popup.sh).
#   Owner menu card "STAR BUTTON": two switches, at most one on. The stock action of the button runs too.
#
# The press arrives on the system D-Bus as a micom broadcast (no eavesdrop policy needed):
#   interface=com.lge.car.micom.can  member=NotifyKeyFrontPannelEvent  bytes "17 01 01"
# (0x17 = the star key, 01 = press; release is "17 02 02"). In owner mode the watcher keeps
# "<presses> <epoch s of the last>" in .starkey.n; the home screen waits on om_svc /starkey?wait=<count>
# and opens Owner when the count moves - or, when it has just been (re)loaded (it is, each time it comes
# forward from another app), when the last press is at most 3 s old.
# The choice survives a reboot (.starkey_on holds the mode; om_svc starts the watcher at boot). It
# changes nothing in the firmware and does not touch the stock button handling.
set -u
OM=/rw_data/om; LOG=$OM/starkey.log; FLAG=$OM/.starkey_on; PGF=$OM/.starkey.pgid; CNT=$OM/.starkey.n
log(){ echo "[$(date '+%H:%M:%S' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; }
running(){ p=$(cat "$PGF" 2>/dev/null); [ -n "$p" ] && grep -q om_starkey "/proc/$p/cmdline" 2>/dev/null; }
mode(){ m=$(cat "$FLAG" 2>/dev/null); case "$m" in precond) echo precond;; *) echo owner;; esac; }

# precond mode: start, or stop a running request, then say so on the screen. The pop-up waits 1.5 s:
# one sent while the button's stock action (Home) is still switching the screen was accepted by
# NotificationManager but never shown (VM).
precond_press(){
  if [ "$(sh "$OM/om_precond.sh" state 2>/dev/null)" = on ]; then
    sh "$OM/om_precond.sh" stop >/dev/null 2>&1
    log "star pressed -> pre-conditioning STOP"
    sleep 1.5; sh "$OM/om_popup.sh" "Battery pre-conditioning stopped" "Stopped from the star button." 5000
  else
    sh "$OM/om_precond.sh" start >/dev/null 2>&1
    log "star pressed -> pre-conditioning START"
    sleep 1.5; sh "$OM/om_popup.sh" "Battery pre-conditioning requested" \
      "The car starts heating the battery in about a minute if it is cold (Battery conditioning mode must be on). Press the star button again to stop." 8000
  fi
}

case "${1:-state}" in
  owner|precond)
    echo "$1" > "$FLAG"; chsmack -a '*' "$FLAG" 2>/dev/null
    # a plain background command (not "running || ... &", whose subshell would wait for the watcher
    # with the caller's stdout open, so the menu's request never got its reply)
    if ! running; then setsid sh "$OM/om_starkey.sh" watch </dev/null >/dev/null 2>&1 & fi
    log "mode: $1"
    if [ "$1" = owner ]; then echo "star button -> Owner page: ON (set the button to Home in the car's settings)"
    else echo "star button -> battery pre-conditioning: ON (a press starts it, the next stops it)"; fi;;
  off)
    rm -f "$FLAG"
    p=$(cat "$PGF" 2>/dev/null); running && kill -TERM "-$p" 2>/dev/null
    rm -f "$PGF"; log "watcher stopped"
    echo "star button: OFF (it does only what the car's settings say)";;
  state) if [ -f "$FLAG" ] && running; then mode; else echo off; fi;;
  restart)                            # after an update (om_svc.sh helpers): the new watcher code runs
    p=$(cat "$PGF" 2>/dev/null); running && kill -TERM "-$p" 2>/dev/null; rm -f "$PGF"
    if [ -f "$FLAG" ]; then setsid sh "$OM/om_starkey.sh" watch </dev/null >/dev/null 2>&1 & fi;;
  watch)
    running && exit 0
    echo $$ > "$PGF"                  # own process group (started under setsid): off kills the group
    [ -s "$CNT" ] || echo "0 0" > "$CNT"; chsmack -a '*' "$CNT" "$PGF" 2>/dev/null
    log "==== watcher started (uid $(id -u), mode $(mode)) - press the star button ===="
    dbus-monitor --system "type='signal',interface='com.lge.car.micom.can',member='NotifyKeyFrontPannelEvent'" 2>>"$LOG" |
    while read -r a b c; do
      # each signal prints as: the header line, "array of bytes [", "17 01 01", "]" (seen in the VM)
      [ "$a" = 17 ] && [ "$b" = 01 ] || continue
      if [ "$(mode)" = precond ]; then
        precond_press &               # the pop-up may take a few seconds: keep reading presses
      else
        set -- $(cat "$CNT" 2>/dev/null); n=$((${1:-0} + 1)); echo "$n $(date +%s)" > "$CNT"
        log "star pressed (#$n) -> Owner page"
      fi
    done
    rm -f "$PGF"; log "watcher ended (dbus-monitor exited)";;
  *) echo "usage: om_starkey.sh owner|precond|off|state|watch|restart"; exit 1;;
esac
chsmack -a '*' "$LOG" 2>/dev/null
exit 0
