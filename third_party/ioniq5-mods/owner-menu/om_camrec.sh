#!/bin/sh
# om_camrec.sh - find the head unit's camera input and take stills from it (step 1 towards a dashcam),
# on your OWN rooted Ioniq 5.  Usage: om_camrec.sh [shots] [every_s] | state
#   Owner menu: "Find cameras" = 1 still, "Stills for 3 min" = 12 stills every 15 s (start it parked,
#   then drive / reverse / press the camera button - no need to touch the screen while moving).
#
# What the firmware says (/etc/cam_launch.sh): the head unit has ONE camera input, picked at boot from
# the micom camera_type, and AppEarlyCamera (the rear-view picture) runs on it all the time:
#   0/8/16  analog rear camera         LGE-RVC        720x480 interlaced (adv7282 decoder)
#   24/32   Surround View (SVM)        LGE-AVM        1920x720 (max9288) = the SVM unit's composed view
#   40      digital rear camera        LGE-RVM-LVDS   1280x720 (max9288)
#   48      Surround View over S-Video LGE-RVC
# AppCamera (the parking-camera screen) opens LGE-INCAM 1280x720 (max9288 on another CSI port).
# Stills use icamerasrc (Intel libcamhal: opens the input by name and sets the media links itself,
# like AppCamera) with the environment cam_launch.sh uses. This never stops AppEarlyCamera and never
# changes media-ctl links by hand. Results: camera.log, cam/still-<time>-<input>.jpg (newest 60 kept;
# Owner > Logs shows them), cam/media-ctl.txt (the full camera graph).
set -u
OM=/rw_data/om; LOG=$OM/camera.log; DEST=$OM/cam; PIDF=$OM/.camrec.pid; OKF=$OM/.cam_ok
LOCK_A=/sys/devices/pci0000:00/0000:00:16.0/i2c_designware.0/i2c-0/0-a042/adv7282m_lock
LOCK_D=/sys/devices/pci0000:00/0000:00:17.1/i2c_designware.5/i2c-5/5-a048/max9288_lock
export cameraMipiCapture=true LIBVA_DRIVER_NAME=iHD LIBVA_DRIVERS_PATH=/usr/lib
export LD_LIBRARY_PATH=/usr/lib/media-libva:/opt/intel/mediasdk/samples/_bin/x64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}

log(){ echo "[$(date '+%H:%M:%S' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; }
running(){ [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; }
locks(){ echo "lock analog='$(cat "$LOCK_A" 2>/dev/null)' digital='$(cat "$LOCK_D" 2>/dev/null)'"; }
# run_for <s> <cmd...>: run it, output to $GST + the log, stop it after <s> s (no `timeout` on the service PATH)
GST=$OM/.gst.out
run_for(){
  s=$1; shift
  "$@" > "$GST" 2>&1 & p=$!; i=0
  while kill -0 "$p" 2>/dev/null && [ $i -lt $((s * 4)) ]; do sleep 0.25; i=$((i + 1)); done
  if kill -0 "$p" 2>/dev/null; then kill "$p" 2>/dev/null; sleep 0.5; kill -9 "$p" 2>/dev/null; echo "  (no frames within ${s} s - stopped)" >> "$GST"; fi
  wait "$p" 2>/dev/null; cat "$GST" >> "$LOG"
}
# grab <input> <caps> [icamerasrc props]: the last of 20 frames as JPEG (the first ones can be dark)
grab(){
  d=$1; c=$2; shift 2
  run_for 12 gst-launch-1.0 -q icamerasrc device-name="$d" num-buffers=20 io-mode=2 "$@" \
    ! "$c" ! videoconvert ! jpegenc quality=85 ! multifilesink location="$DEST/.snap-%03d.jpg" max-files=1
}
# snap <input> <w> <h>: one still -> prints its name. The analog rear camera is interlaced: fields woven
# (AppEarlyCamera does the same, -I::ipu_weaving). If the fixed size is refused, retry with any size.
snap(){
  rm -f "$DEST"/.snap-*.jpg
  case "$1" in LGE-RVC) set -- "$@" interlace-mode=alternate deinterlace-method=sw_weaving;; esac
  d=$1; w=$2; h=$3; shift 3
  grab "$d" "video/x-raw,format=UYVY,width=$w,height=$h" "$@"
  if ! ls "$DEST"/.snap-*.jpg >/dev/null 2>&1 && grep -q 'not-negotiated' "$GST"; then
    echo "  size ${w}x${h} refused - again with any size" >> "$LOG"; grab "$d" "video/x-raw,format=UYVY" "$@"
  fi
  f=$(ls "$DEST"/.snap-*.jpg 2>/dev/null | tail -n 1)
  [ -n "$f" ] && [ -s "$f" ] || return 1
  out="$DEST/still-$(date +%Y%m%d-%H%M%S 2>/dev/null)-$d.jpg"
  mv "$f" "$out" && chsmack -a '*' "$out" 2>/dev/null; echo "cam/$(basename "$out")"
}

case "${1:-1}" in
  state) running && echo on || echo off; exit 0;;
  *[!0-9]*) echo "usage: om_camrec.sh [shots] [every_s] | state"; exit 1;;
esac
SHOTS=${1:-1}; EVERY=${2:-15}
running && { echo "camera stills already running - see camera.log"; exit 0; }
echo $$ > "$PIDF"
mkdir -p "$DEST" 2>/dev/null; chsmack -a '*' "$OM" "$DEST" 2>/dev/null
: > "$LOG"; chsmack -a '*' "$LOG" 2>/dev/null

log "==== cameras: $SHOTS still(s), every ${EVERY} s (uid $(id -u)) ===="
ct=$(cat /sys/module/micom/parameters/camera_type 2>/dev/null)
case "$ct" in
  0|8|16) IN=LGE-RVC;      what="analog rear camera";;
  24|32)  IN=LGE-AVM;      what="Surround View (SVM) - the SVM unit's composed picture";;
  40)     IN=LGE-RVM-LVDS; what="digital rear camera";;
  48)     IN=LGE-RVC;      what="Surround View over S-Video";;
  *)      IN=LGE-RVC;      what="unknown type - the firmware falls back to LGE-RVC";;
esac
log "camera_type (micom): ${ct:-missing} -> $IN = $what"
log "$(locks)   (non-empty = the camera chip is there; cam_launch.sh only starts the camera when its lock reads)"
log "-- boot messages --"
dmesg 2>/dev/null | grep -E 'CAMERA TYPE|CAR TYPE|EarlyCamera|CamLauncher|max9288|adv728' | tail -n 20 >> "$LOG"
for n in AppEarlyCamera AppCamera; do
  p=$(pidof "$n" 2>/dev/null); p=${p%% *}
  if [ -n "$p" ]; then log "$n: pid $p - $(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)"; else log "$n: not running"; fi
done
log "-- /tmp/appcamera.log (AppEarlyCamera), last 30 lines --"; tail -n 30 /tmp/appcamera.log >> "$LOG" 2>&1
log "-- icamerasrc device names --"; gst-inspect-1.0 icamerasrc 2>&1 | grep -A 20 'device-name' | head -n 24 >> "$LOG"
media-ctl -d /dev/media0 -p > "$DEST/media-ctl.txt" 2>&1; chsmack -a '*' "$DEST/media-ctl.txt" 2>/dev/null
log "-- camera chips on the media graph (all of it: cam/media-ctl.txt) --"
grep '^- entity' "$DEST/media-ctl.txt" 2>/dev/null | grep -v 'Intel IPU4' >> "$LOG"

# the first still tries every input (the one camera_type names first); later ones only those that gave a
# picture, or - if none did yet (e.g. the camera is only on in reverse) - the two likely ones, ~13 s each
ALL="$IN LGE-INCAM LGE-AVM LGE-RVM-LVDS LGE-RVC"; rm -f "$OKF"
n=0
while [ $n -lt "$SHOTS" ]; do
  n=$((n + 1)); t0=$(date +%s 2>/dev/null)
  if [ $n -eq 1 ]; then try=$ALL; elif [ -s "$OKF" ]; then try=$(cat "$OKF"); else try="$IN LGE-INCAM"; fi
  log "-- still $n/$SHOTS  $(locks)  AppEarlyCamera $(pidof AppEarlyCamera >/dev/null 2>&1 && echo running || echo NOT running) --"
  done_l=""; got=""
  for d in $try; do
    case " $done_l " in *" $d "*) continue;; esac; done_l="$done_l $d"
    case "$d" in LGE-AVM) w=1920; h=720;; LGE-RVC) w=720; h=480;; *) w=1280; h=720;; esac
    log "  $d ${w}x${h} ..."
    if f=$(snap "$d" "$w" "$h"); then log "  $d: picture -> $f ($(stat -c %s "$DEST/${f#cam/}" 2>/dev/null) bytes)"; got="$got $d"
    else log "  $d: no picture"; fi
  done
  [ -n "$got" ] && [ ! -s "$OKF" ] && echo "$got" > "$OKF"
  ls -t "$DEST"/still-*.jpg 2>/dev/null | tail -n +61 | while read -r f; do rm -f "$f"; done   # keep the newest 60
  sync 2>/dev/null
  [ $n -lt "$SHOTS" ] || break
  wt=$((EVERY - ($(date +%s 2>/dev/null) - t0))); [ $wt -gt 0 ] && sleep "$wt"
done
log "==== done: $(ls "$DEST"/still-*.jpg 2>/dev/null | wc -l) still(s) in cam/ - Owner > Logs shows them ===="
rm -f "$PIDF" "$GST" "$DEST"/.snap-*.jpg; chsmack -a '*' "$LOG" 2>/dev/null; sync 2>/dev/null
# the menu button runs this in the background: say on the screen that it has finished
[ -f "$OM/om_popup.sh" ] && OM_POPUP_WAIT=10 sh "$OM/om_popup.sh" "Camera stills - done" \
  "${got:+pictures from:$got - }$(ls "$DEST"/still-*.jpg 2>/dev/null | wc -l) still(s) in cam/ - Owner > Logs: cam/, camera.log" 12000 >/dev/null 2>&1
