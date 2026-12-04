#!/bin/sh
# om_popup.sh - an on-screen system pop-up from a root script:  om_popup.sh "<title>" "<text>" [ms]
# Asks the head unit's NotificationManager on the session D-Bus (NotifySystemPopupRequest, type 250).
# Payload: ten little-endian u32 (1, 1, 0, 1028, <ms>, <title bytes>, <text bytes>, 1, 0, 0), then
# the title bytes, then the text bytes. Layout from a third-party ioniq6 script (2026-11-26); what the
# fixed fields mean is unknown. Title <= 100 bytes, text <= 380. Early after boot NotificationManager
# may not be up yet: retried for OM_POPUP_WAIT s (default 20). Every attempt goes to popup.log.
set -u
OM=${OM_DIR:-/rw_data/om}; LOG=$OM/popup.log
T=$(printf %s "${1:-Owner menu}" | cut -c1-100); B=$(printf %s "${2:-}" | cut -c1-380); MS=${3:-6000}
WAIT=${OM_POPUP_WAIT:-20}

L(){ echo "[$(date '+%H:%M:%S')] $*" >> "$LOG"; }
le(){ echo "$(($1 & 255)),$(($1 >> 8 & 255)),$(($1 >> 16 & 255)),$(($1 >> 24 & 255))"; }
bytes(){ printf %s "$1" | od -An -v -tu1 | tr -s ' \n' ',' | sed 's/^,//; s/,$//'; }

[ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env
[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || DBUS_SESSION_BUS_ADDRESS=$(cat /tmp/session_appmgr 2>/dev/null)
export DBUS_SESSION_BUS_ADDRESS

p="$(le 1),$(le 1),$(le 0),$(le 1028),$(le "$MS"),$(le "$(printf %s "$T" | wc -c)"),$(le "$(printf %s "$B" | wc -c)"),$(le 1),$(le 0),$(le 0)"
tb=$(bytes "$T"); bb=$(bytes "$B")
[ -n "$tb" ] && p="$p,$tb"; [ -n "$bb" ] && p="$p,$bb"

i=0
while :; do
  r=$(dbus-send --session --print-reply --reply-timeout=3000 --dest=com.lge.hkmc.avn.appfunc.NotificationManager \
      /com/lge/hkmc/avn/appfunc/notification com.lge.hkmc.avn.appfunc.appInterface.NotifySystemPopupRequest \
      int32:250 "array:byte:$p" 2>&1) && { L "shown: '$T' / '$B' (${MS} ms)"; exit 0; }
  i=$((i + 1)); [ $i -ge "$WAIT" ] && break; sleep 1
done
L "FAILED after $i tries: '$T' / '$B': $(echo "$r" | tail -n 1)"
exit 1
