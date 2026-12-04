#!/bin/sh
# probe 1a: a full-screen surface on top of the HMI + touches. Run as label _ (like the Owner menu).
D=$(dirname "$0"); L=/rw_data/om/cpr/probe1.log; exec >> "$L" 2>&1
export XDG_RUNTIME_DIR=/var/run/user/root
echo "=== probe 1a $(date +%T) label $(cat /proc/self/attr/current) uid $(id -u)"
case "${1:-start}" in
start)
  setsid gst-launch-1.0 -q videotestsrc pattern=ball is-live=true ! video/x-raw,width=1920,height=720,framerate=30/1 \
    ! waylandsink ivi-surface-id=4010 > /rw_data/om/cpr/gst1.log 2>&1 < /dev/null &
  echo $! > /rw_data/om/cpr/gst1.pid; sleep 3
  echo "gst pid $(cat /rw_data/om/cpr/gst1.pid) alive: $(kill -0 $(cat /rw_data/om/cpr/gst1.pid) 2>/dev/null && echo yes || echo no)"; cat /rw_data/om/cpr/gst1.log
  ;;
fg) "$D/cpr_wm" fg 1 4010; "$D/cpr_wm" top 4010 ;;
touchdev)
  awk '/^I:/{dev=$0} /^N:/{name=$0} /^H:/{h=$0} /^B: ABS=/{print name " | " h " | " $0}' /proc/bus/input/devices ;;
touch)
  for e in /dev/input/event*; do ( timeout 8 hexdump -v -e '24/1 "%02x " "\n"' "$e" > /rw_data/om/cpr/ev-$(basename $e).txt 2>&1 & ) ; done
  sleep 9; for f in /rw_data/om/cpr/ev-*.txt; do echo "$f: $(wc -l < $f) events"; done ;;
stop) kill $(cat /rw_data/om/cpr/gst1.pid) 2>/dev/null; echo stopped ;;
esac
