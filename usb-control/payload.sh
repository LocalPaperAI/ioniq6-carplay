#!/bin/sh
# SINON-listener payload: switch the wireless-CarPlay bridge between AP mode and stock mode,
# offline (no network touched). Put this at the USB stick root as payload.sh, next to the
# static sinon-busybox and with one empty marker file at the root:
#
#   disable-ap   remove /rw_data/om/iap2/autostart, then reboot -> stock boot, joins the home
#                Wi-Fi, SSH as usual (no need to join the car's AP)
#   enable-ap    create the autostart flag and reset the trial counter, then reboot -> AP/CarPlay
#
# The marker is renamed to <marker>.done before rebooting, so a stick left in the car cannot
# cause a boot loop. Log: CONTROL.log on the stick (synced on every line).

usb_root=$1
if [ -z "$usb_root" ] || [ ! -d "$usb_root" ]; then
	case "$0" in */*) usb_root=${0%/*} ;; *) usb_root=. ;; esac
fi
if [ ! -f "$usb_root/payload.sh" ]; then
	for d in /media/usb/*/* /media/usb/* /mnt/*; do
		[ -f "$d/payload.sh" ] && { usb_root=$d; break; }
	done
fi

# exFAT has no exec bit; use the stick's static busybox (the vendor one lacks sync/date/...)
BB="$usb_root/sinon-busybox"
if [ -f "$BB" ]; then
	cp "$BB" /tmp/.ctlbb 2>/dev/null && chmod 755 /tmp/.ctlbb && BB=/tmp/.ctlbb
else
	BB=/bin/busybox
fi

log() { echo "$(date 2>/dev/null) $*" >> "$usb_root/CONTROL.log"; "$BB" sync 2>/dev/null || sync; }
reboot_hu() {
	"$BB" sync 2>/dev/null || sync
	/sbin/reboot 2>/dev/null || systemctl reboot 2>/dev/null || reboot
}

log "=== control start usb_root=[$usb_root] bb=[$BB]"

if [ -f "$usb_root/collect" ]; then
	mkdir -p "$usb_root/collected"
	for f in cpaac-live.log iap2bt.log iap2-bridge-boot.log iap2-on.out; do
		[ -f "/rw_data/om/$f" ] && { cp "/rw_data/om/$f" "$usb_root/collected/$f" && log "collected $f"; }
	done
	mv "$usb_root/collect" "$usb_root/collect.done" 2>/dev/null
	log "collect done (no reboot)"
	exit 0
fi

if [ -f "$usb_root/deploy" ] && [ -d "$usb_root/iap2" ]; then
	mkdir -p /rw_data/om/iap2
	for f in iap2_bridge.sh iap2bt libcpaac.so; do
		if [ -f "$usb_root/iap2/$f" ]; then
			cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f.new" && chmod 755 "/rw_data/om/iap2/$f.new" && mv -f "/rw_data/om/iap2/$f.new" "/rw_data/om/iap2/$f" && log "deployed $f"
		else
			log "deploy: missing $f"
		fi
	done
	for f in display.conf margin.conf alsa.conf; do
		[ -f "$usb_root/iap2/$f" ] && { cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f"; log "installed $f"; }
	done
	mv "$usb_root/deploy" "$usb_root/deploy.done" 2>/dev/null
	log "deploy done - rebooting"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/clear-display" ]; then
	rm -f /rw_data/om/iap2/display.conf /run/iap2bt/cpaac.display
	mv "$usb_root/clear-display" "$usb_root/clear-display.done" 2>/dev/null
	log "display override cleared - rebooting"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/set-display" ] && [ -f "$usb_root/iap2_display.conf" ]; then
	mkdir -p /rw_data/om/iap2
	cp "$usb_root/iap2_display.conf" /rw_data/om/iap2/display.conf
	cp "$usb_root/iap2_display.conf" /run/iap2bt/cpaac.display
	mv "$usb_root/set-display" "$usb_root/set-display.done" 2>/dev/null
	log "display override set from stick - rebooting"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/disable-ap" ]; then
	rm -f /rw_data/om/iap2/autostart
	mv "$usb_root/disable-ap" "$usb_root/disable-ap.done" 2>/dev/null
	log "autostart removed -> rebooting to stock (home Wi-Fi + SSH)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/enable-ap" ]; then
	mkdir -p /rw_data/om/iap2
	: > /rw_data/om/iap2/autostart
	echo 0 > /rw_data/om/iap2/boot.trial
	mv "$usb_root/enable-ap" "$usb_root/enable-ap.done" 2>/dev/null
	log "autostart set, trial reset -> rebooting to AP (CarPlay)"
	reboot_hu
	exit 0
fi

if [ ! -f /rw_data/om/iap2/autostart ] && [ -f "$usb_root/payload.wifi.sh" ]; then
	log "no marker, autostart off - resetting the wifi boot guard, handing over to payload.wifi.sh"
	rm -rf /tmp/sinon-wifi-client 2>/dev/null
	exec /bin/sh "$usb_root/payload.wifi.sh" "$usb_root"
fi
log "no marker (disable-ap / enable-ap) - nothing to do"
