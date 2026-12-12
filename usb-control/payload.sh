#!/bin/sh
# USB payload for the head unit's jailbreak listener (SINON or any listener that runs payload.sh
# as root from the USB stick). Drives CarPlay deployment, offline AP/stock toggling, live audio
# A/B switches, log collection, and clean rollback.
#
# Key markers (empty files at the stick root; renamed to <marker>.done after running):
#   deploy         preflight gate -> install bundle + boot unit + autostart -> reboot
#   uninstall      remove boot unit, autostart and bundle -> reboot to stock
#   disable-ap     remove autostart -> reboot to stock (home Wi-Fi + SSH)
#   enable-ap      enable autostart + reset trial -> reboot to wireless CarPlay AP
#   collect        copy logs + system diagnostics to collected/ and diag/ (no reboot)
#   collect-keep   same as collect, stays armed across inserts
#   finalize       reset audio config to compiled defaults, re-arm autostart, dump state
#   diag-on/off    enable/disable heavy DLT/channel/shim diagnostics (off by default)
#   sniff-on/off   enable/disable 15-min UDP pcap capture at boot (off by default)
#   frames-on/off  live exact-frame playout timeline toggle (default: on)
#   delay-on/off   live snd_pcm_delay EMA smoothing toggle (default: 500 ms)
#   set-display    install custom iap2_display.conf -> reboot
#   clear-display  remove display.conf/display_stock (restore panel default) -> reboot
#   display-stock  opt into framework 243x91 default on 12.3" panels -> reboot
#   probe-wifi     read-only Wi-Fi hardware/bus/driver probe -> WIFI-PROBE.log (no reboot)
#   reboot         reboot the head unit cleanly (no pinhole)

usb_root=$1
if [ -z "$usb_root" ] || [ ! -d "$usb_root" ]; then
	case "$0" in */*) usb_root=${0%/*} ;; *) usb_root=. ;; esac
fi
if [ ! -f "$usb_root/payload.sh" ]; then
	for d in /media/usb/*/* /media/usb/* /mnt/*; do
		[ -f "$d/payload.sh" ] && { usb_root=$d; break; }
	done
fi

# exFAT has no execute bit; stage static busybox into /tmp if provided on the stick.
if [ -f "$usb_root/sinon-busybox" ]; then BB="$usb_root/sinon-busybox"
elif [ -f "$usb_root/busybox" ]; then BB="$usb_root/busybox"
else BB=/bin/busybox; fi
if [ -f "$BB" ]; then
	cp "$BB" /tmp/.ctlbb 2>/dev/null && chmod 755 /tmp/.ctlbb && BB=/tmp/.ctlbb
fi

log() { echo "$(date 2>/dev/null) $*" >> "$usb_root/CONTROL.log"; "$BB" sync 2>/dev/null || sync; }
reboot_hu() {
	"$BB" sync 2>/dev/null || sync
	/sbin/reboot 2>/dev/null || systemctl reboot 2>/dev/null || reboot
}
open_smack() {
	chmod 666 "$1" 2>/dev/null
	chsmack -a '*' "$1" 2>/dev/null
}

log "=== control start usb_root=[$usb_root] bb=[$BB]"

# Optional read-only reverse-engineering probes (only if placed on the stick).
[ -f "$usb_root/probes.sh" ] && . "$usb_root/probes.sh"

# ---- Read-only Wi-Fi hardware probe (no reboot) --------------------------------------------
if [ -f "$usb_root/probe-wifi" ]; then
	if [ -f "$usb_root/scripts/probe-wifi.sh" ]; then
		sh "$usb_root/scripts/probe-wifi.sh" "$usb_root"
		log "probe-wifi done -> WIFI-PROBE.log (no reboot)"
	else
		log "probe-wifi: missing scripts/probe-wifi.sh on the stick"
	fi
	mv "$usb_root/probe-wifi" "$usb_root/probe-wifi.done" 2>/dev/null
	exit 0
fi

# ---- HUD demo & cluster D-Bus capture (no reboot) ------------------------------------------
if [ -f "$usb_root/hud-demo" ]; then
	BIN=/rw_data/om/iap2/iap2bt
	if [ -x "$BIN" ]; then
		C=/tmp/hud-demo.conf
		printf 'ssid=hud-demo\npassphrase=hud-demo-0\nhud_tty=%s\n' "${OM_TTY:-/dev/ttyS1}" > "$C"
		: > "$usb_root/HUD-DEMO.log"
		"$BIN" hud-demo "$C" >> "$usb_root/HUD-DEMO.log" 2>&1
		rc=$?
		rm -f "$C"
		log "hud-demo finished rc=$rc (see HUD-DEMO.log)"
	else
		log "hud-demo: no $BIN (deploy the bundle first)"
	fi
	mv "$usb_root/hud-demo" "$usb_root/hud-demo.done" 2>/dev/null
	log "hud-demo done (no reboot)"
	exit 0
fi

if [ -f "$usb_root/capture-cluster" ]; then
	if [ -f "$usb_root/deploy" ]; then
		log "capture-cluster: deploy pending - starts after the deploy reboot"
	else
		if [ -f "$usb_root/scripts/capture-cluster.sh" ]; then
			cp "$usb_root/scripts/capture-cluster.sh" /tmp/.cluster-cap.sh 2>/dev/null && chmod 755 /tmp/.cluster-cap.sh
			if command -v setsid >/dev/null 2>&1; then
				setsid sh /tmp/.cluster-cap.sh "${CLUSTER_CAPTURE_SECS:-600}" "$usb_root" > /tmp/cluster-capture.out 2>&1 < /dev/null &
			else
				sh /tmp/.cluster-cap.sh "${CLUSTER_CAPTURE_SECS:-600}" "$usb_root" > /tmp/cluster-capture.out 2>&1 < /dev/null &
			fi
			log "capture-cluster started (DBus ${CLUSTER_CAPTURE_SECS:-600}s, no reboot)"
		else
			log "capture-cluster: missing scripts/capture-cluster.sh on the stick"
		fi
		mv "$usb_root/capture-cluster" "$usb_root/capture-cluster.done" 2>/dev/null
		exit 0
	fi
fi

# ---- Pull receiver libraries for offline RE (no reboot) ------------------------------------
if [ -f "$usb_root/pull-libs" ]; then
	OUT="$usb_root/libtake"
	rm -rf "$OUT"; mkdir -p "$OUT"
	C="cp -Lf"
	[ -f /app/bin/AppProjection ] && $C /app/bin/AppProjection "$OUT"/ 2>/dev/null && log "libtake: AppProjection"
	for f in /app/lib/libCarPlayMediaFramework.so /app/lib/libAirPlay.so /app/lib/libCarPlayAppFramework.so; do
		[ -f "$f" ] && $C "$f" "$OUT"/ && log "libtake: $(basename "$f")"
	done
	[ -f /rw_data/om/a/libCarPlayAppFramework.real.so ] && $C /rw_data/om/a/libCarPlayAppFramework.real.so "$OUT"/libCarPlayAppFramework.real.so && log "libtake: genuine framework copy"
	for f in /app/lib/*CarPlay*.so* /app/lib/*AirPlay*.so* /app/lib/*Media*.so* /app/lib/*Audio*.so* /app/lib/libasound*; do
		[ -f "$f" ] && [ ! -f "$OUT/$(basename "$f")" ] && $C "$f" "$OUT"/ 2>/dev/null
	done
	{
		echo "== uname =="; uname -a
		echo "== cpu =="; head -20 /proc/cpuinfo 2>/dev/null
		echo "== /app/lib =="; ls -l /app/lib 2>/dev/null
		echo "== /app/bin (carplay/projection) =="; ls -l /app/bin 2>/dev/null | grep -iE 'projection|carplay|airplay|media|audio'
		echo "== ldd AppProjection =="; ldd /app/bin/AppProjection 2>&1
		echo "== carplay.conf =="; cat /etc/carplay.conf 2>/dev/null
		echo "== ld.so.preload / env =="; cat /etc/ld.so.preload 2>/dev/null
	} > "$OUT/manifest.txt" 2>&1
	( cd "$OUT" && sha256sum * > SHA256SUMS 2>/dev/null )
	mv "$usb_root/pull-libs" "$usb_root/pull-libs.done" 2>/dev/null
	log "libtake done: $(ls "$OUT" | wc -l) files, $(du -sk "$OUT" | cut -f1) KB"
	exit 0
fi

# ---- Log & diagnostics collection (no reboot) ----------------------------------------------
if [ -f "$usb_root/collect" ] || [ -f "$usb_root/collect-keep" ]; then
	if [ -d "$usb_root/collected" ]; then
		rm -rf "$usb_root/collected-prev"
		mv "$usb_root/collected" "$usb_root/collected-prev"
	fi
	mkdir -p "$usb_root/collected"
	for f in cpaac-live.log iap2bt.log iap2-bridge-boot.log iap2-on.out cluster-dbus.log iap2-udp.pcap iap2-ap.log; do
		[ -f "/rw_data/om/$f" ] && { cp "/rw_data/om/$f" "$usb_root/collected/$f" && log "collected $f"; }
	done
	[ -f /run/iap2bt/cpaac.log ] && { cp /run/iap2bt/cpaac.log "$usb_root/collected/cpaac-run.log"; log "collected cpaac-run.log"; }
	[ -f /run/iap2bt/hud-shim.log ] && { cp /run/iap2bt/hud-shim.log "$usb_root/collected/hud-shim.log"; log "collected hud-shim.log"; }
	for f in /run/iap2bt/iap2-chanmon.log /rw_data/om/iap2-chanmon.log; do
		[ -f "$f" ] && { cp "$f" "$usb_root/collected/chanmon.log"; log "collected chanmon.log"; break; }
	done
	for f in settings-capture.log settings-capture-sys.log settings-capture.done; do
		[ -f "/rw_data/om/$f" ] && { cp "/rw_data/om/$f" "$usb_root/collected/$f"; log "collected $f"; }
	done
	[ -f /tmp/cluster-capture.out ] && { cp /tmp/cluster-capture.out "$usb_root/collected/cluster-capture.out"; log "collected cluster-capture.out"; }
	mkdir -p "$usb_root/diag"
	{
		echo "== drm =="; ls /sys/class/drm 2>/dev/null
		for st in /sys/class/drm/*/status; do [ -f "$st" ] && echo "$st: $(cat "$st" 2>/dev/null)"; done
		echo "== connectors/modes =="; for m in /sys/class/drm/*/modes; do [ -f "$m" ] && echo "$m: $(head -3 "$m" 2>/dev/null | tr '\n' ' ')"; done
		echo "== fb/graphics =="; ls -l /dev/fb* 2>/dev/null; ls /sys/class/graphics 2>/dev/null
		echo "== dri =="; ls -l /dev/dri 2>/dev/null
		echo "== wayland =="; command -v wayland-info >/dev/null 2>&1 && wayland-info 2>/dev/null | head -80
		echo "== weston =="; command -v weston-info >/dev/null 2>&1 && weston-info 2>/dev/null | head -40
		echo "== cmdline =="; cat /proc/cmdline 2>/dev/null
		echo "== drm log =="; dmesg 2>/dev/null | grep -iE 'drm|display|cluster|dsi|panel|hdmi' | tail -40
		echo "== procs =="; ps 2>/dev/null | grep -iE 'cluster|display|weston|wayland|qt' | head -20
	} > "$usb_root/diag/display.txt" 2>&1
	{
		echo "== loadavg =="; cat /proc/loadavg 2>/dev/null
		echo "== top =="; top -bn1 2>/dev/null | head -30
		echo "== ps =="; ps 2>/dev/null | head -40
		echo "== free =="; free 2>/dev/null
		echo "== thermal/errors =="; dmesg 2>/dev/null | grep -iE 'thermal|throttl|watchdog|soft lockup|hung|oom|killed' | tail -40
		echo "== wifi wl =="; command -v wl >/dev/null 2>&1 && { wl -i wlan0 status 2>&1; wl -i wlan0 rate 2>&1; wl -i wlan0 counters 2>&1; wl -i wlan0 assoclist 2>&1; }
		echo "== wifi iw =="; command -v iw >/dev/null 2>&1 && { iw dev wlan0 info 2>&1; iw dev wlan0 link 2>&1; iw dev wlan0 station dump 2>&1; }
		echo "== wifi chanspec =="; command -v wl >/dev/null 2>&1 && { wl -i wlan0 chanspec 2>&1; wl -i wlan0 chanim_mode 2>&1; wl -i wlan0 chanim_stats 2>&1; wl -i wlan0 interference 2>&1; }
		echo "== chanim switch =="; ls -l /rw_data/om/iap2/chanim_off 2>&1; grep -a 'CIM ' /rw_data/om/iap2-ap.log 2>/dev/null | tail -4
		echo "== boot service =="; cat /rw_data/om/iap2/boot.trial 2>&1; ls -l /rw_data/om/iap2/autostart /rw_data/om/iap2/once 2>&1
		systemctl is-enabled om-iap2-boot.service 2>&1; systemctl is-active om-iap2-boot.service 2>&1
		echo "-- failed units --"; systemctl --failed --no-legend 2>&1 | head -10
		echo "-- boot time --"; uptime 2>&1; cat /proc/uptime 2>&1; dmesg 2>/dev/null | grep -iE 'watchdog|soft lockup|oom|killed process|reboot' | tail -10
		echo "== display override =="; ls -l /rw_data/om/iap2/display.conf /rw_data/om/iap2/display_stock 2>&1; cat /rw_data/om/iap2/display.conf 2>&1; echo "-- staged --"; cat /run/iap2bt/cpaac.display 2>&1
		echo "-- descriptor --"; grep -a 'screenDisplay' /run/iap2bt/cpaac.log 2>/dev/null | tail -3; grep -a 'display override' /rw_data/om/iap2-bridge-boot.log 2>/dev/null | tail -2
		echo "== wifi ch_switch =="; dmesg 2>/dev/null | grep -iE 'ch_switch|WLC_E_|deauth|disassoc|AP/GO' | tail -30
		echo "== hostapd chanspec =="; grep -aE 'chanspec|obss|glitch|badplcp|knoise' /rw_data/om/iap2-ap.log 2>/dev/null | tail -20
	} > "$usb_root/diag/system.txt" 2>&1
	if [ -f "$usb_root/collect-keep" ]; then
		log "collect done (collect-keep stays armed for the next insert)"
	else
		mv "$usb_root/collect" "$usb_root/collect.done" 2>/dev/null
		log "collect done (no reboot)"
	fi
	[ -f "$usb_root/deploy" ] && log "collect done - deploy follows in this insert"
fi

# ---- Live audio A/B switches (no reboot) ---------------------------------------------------
if [ -f "$usb_root/rt-on" ] || [ -f "$usb_root/rt-off" ]; then
	tid=$(grep -a 'jump: sample' /run/iap2bt/cpaac.log 2>/dev/null | tail -1 | sed -n 's/.*tid \([0-9]*\).*/\1/p')
	[ -n "$tid" ] || tid=$(grep -a 'decode ran on tid' /run/iap2bt/cpaac.log 2>/dev/null | tail -1 | sed -n 's/.*tid \([0-9]*\).*/\1/p')
	if [ -z "$tid" ]; then
		log "rt: no audio thread tid in cpaac.log yet (play something first) - marker kept"
	elif ! command -v chrt >/dev/null 2>&1; then
		log "rt: chrt not present on the unit - cannot change the scheduler"
	else
		if [ -f "$usb_root/rt-on" ]; then chrt -f -p 30 "$tid" 2>/dev/null; else chrt -o -p 0 "$tid" 2>/dev/null; fi
		log "rt: $( [ -f "$usb_root/rt-on" ] && echo FIFO-30 || echo other-0 ) on tid $tid -> $(chrt -p "$tid" 2>&1 | tr '\n' ' ')"
		mv "$usb_root/rt-on" "$usb_root/rt-on.done" 2>/dev/null
		mv "$usb_root/rt-off" "$usb_root/rt-off.done" 2>/dev/null
		[ -f "$usb_root/rt-on.done" ] && : > "$usb_root/collect" && log "rt: collect armed for next insert"
	fi
	exit 0
fi

if [ -f "$usb_root/frames-on" ] || [ -f "$usb_root/frames-off" ]; then
	if [ -f "$usb_root/frames-on" ]; then FV=1; else FV=0; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'max_ms=0\nframes=%s\n' "$FV" > /rw_data/om/iap2/smooth.conf
	cp /rw_data/om/iap2/smooth.conf /run/iap2bt/cpaac.smooth
	open_smack /rw_data/om/iap2/smooth.conf
	open_smack /run/iap2bt/cpaac.smooth
	log "frames: $FV written live (run + persistent)"
	for m in frames-on frames-off; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

if [ -f "$usb_root/delay-off" ] || [ -f "$usb_root/delay-on" ]; then
	if [ -f "$usb_root/delay-off" ]; then DV=0; else DV=500; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'ema_ms=%s\n' "$DV" > /rw_data/om/iap2/delay.conf
	printf 'ema_ms=%s\n' "$DV" > /run/iap2bt/cpaac.delay
	open_smack /rw_data/om/iap2/delay.conf
	open_smack /run/iap2bt/cpaac.delay
	log "delay: ema_ms=$DV written live (run + persistent)"
	for m in delay-off delay-on; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

if [ -f "$usb_root/smooth-off" ] || [ -f "$usb_root/smooth-max3" ] || [ -f "$usb_root/smooth-max6" ] || [ -f "$usb_root/smooth-max15" ]; then
	if   [ -f "$usb_root/smooth-off" ];   then SMV=0
	elif [ -f "$usb_root/smooth-max3" ];  then SMV=3
	elif [ -f "$usb_root/smooth-max6" ];  then SMV=6
	else SMV=15; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'max_ms=%s\n' "$SMV" > /rw_data/om/iap2/smooth.conf
	printf 'max_ms=%s\n' "$SMV" > /run/iap2bt/cpaac.smooth
	open_smack /rw_data/om/iap2/smooth.conf
	open_smack /run/iap2bt/cpaac.smooth
	log "smooth: max_ms=$SMV written live (run + persistent)"
	for m in smooth-off smooth-max3 smooth-max6 smooth-max15; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

if [ -f "$usb_root/margin-off" ] || [ -f "$usb_root/margin-on" ]; then
	if [ -f "$usb_root/margin-off" ]; then MV=0; else MV=40; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'extra_ms=%s\n' "$MV" > /rw_data/om/iap2/margin.conf
	printf 'extra_ms=%s\n' "$MV" > /run/iap2bt/cpaac.margin
	open_smack /rw_data/om/iap2/margin.conf
	open_smack /run/iap2bt/cpaac.margin
	log "margin: extra_ms=$MV written live (run + persistent)"
	for m in margin-off margin-on; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

if [ -f "$usb_root/diag-on" ] || [ -f "$usb_root/diag-off" ]; then
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	if [ -f "$usb_root/diag-on" ]; then
		: > /rw_data/om/iap2/diag
		: > /run/iap2bt/cpaac.diag
		open_smack /run/iap2bt/cpaac.diag
		mv "$usb_root/diag-on" "$usb_root/diag-on.done" 2>/dev/null
		log "diag-on: enabled (takes full effect on next boot; shim diag live now)"
	else
		rm -f /rw_data/om/iap2/diag /run/iap2bt/cpaac.diag
		mv "$usb_root/diag-off" "$usb_root/diag-off.done" 2>/dev/null
		log "diag-off: disabled"
	fi
	exit 0
fi

# ---- Finalize: normalize persistent config to compiled defaults ----------------------------
if [ -f "$usb_root/finalize" ]; then
	O="$usb_root/finalize-out"; rm -rf "$O"; mkdir -p "$O"
	{
		echo "== boot log (this boot)"; for bl in /rw_data/om/iap2-bridge-boot.log /run/iap2bt/iap2-bridge-boot.log; do [ -s "$bl" ] && { echo "-- $bl"; grep -aE 'media audio fix|shim bound|play-position|delay smoothing|preflight|failed' "$bl" | head -12; }; done
		echo "== persistent shim"; sha256sum /rw_data/om/iap2/libcpaac.so 2>&1
		echo "== bound framework file"; sha256sum /app/lib/libCarPlayAppFramework.so 2>&1
		echo "== genuine framework"; sha256sum /rw_data/om/a/libCarPlayAppFramework.real.so 2>&1
		echo "== unit"; ls -l /etc/systemd/system/om-iap2-boot.service /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service 2>&1
		echo "== enabled"; systemctl is-enabled om-iap2-boot.service 2>&1
		echo "== autostart / trial"; ls -l /rw_data/om/iap2/autostart /rw_data/om/iap2/boot.trial 2>&1; echo -n "trial="; cat /rw_data/om/iap2/boot.trial 2>&1
		echo "== config"; for f in /rw_data/om/iap2/*.conf; do [ -f "$f" ] && { echo "-- $f"; cat "$f"; }; done 2>&1
	} > "$O/state.txt" 2>&1
	rm -f /rw_data/om/iap2/smooth.conf /rw_data/om/iap2/delay.conf
	: > /rw_data/om/iap2/autostart
	echo 0 > /rw_data/om/iap2/boot.trial
	systemctl enable om-iap2-boot.service >/dev/null 2>&1
	log "finalize: config reset to compiled defaults, autostart re-armed, trial 0 (see finalize-out/state.txt)"
	mv "$usb_root/finalize" "$usb_root/finalize.done" 2>/dev/null
fi

# ---- ADAS indicator byte via micom (opt-in, parked use only) -------------------------------
LANE_N=""; LANE_MARK=""
for m in lane-release:0 lane-off:1 lane-warn:2 lane-assist:3 lane-info:4; do
	f=${m%:*}; n=${m#*:}
	[ -f "$usb_root/$f" ] && { LANE_N=$n; LANE_MARK="$usb_root/$f"; break; }
done
if [ -n "$LANE_N" ]; then
	if [ -f "$usb_root/deploy" ]; then
		log "lane: a deploy is pending - marker kept for the next insert"
	else
		cp /usr/bin/busctl /tmp/AppHomeScreen 2>/dev/null && chmod 755 /tmp/AppHomeScreen
		if /tmp/AppHomeScreen call com.lge.car.micom /Can com.lge.car.micom.can SetCANMicomRecv ay 11 4 174 8 0 2 8 32 0 0 0 "$LANE_N" > /tmp/lane.out 2>&1; then
			log "lane: CAN 0x04AE last byte -> $LANE_N, micom accepted"
		else
			log "lane: CAN 0x04AE -> $LANE_N FAILED: $(tail -1 /tmp/lane.out 2>/dev/null)"
		fi
		rm -f /tmp/AppHomeScreen
		mv "$LANE_MARK" "$LANE_MARK.done" 2>/dev/null
	fi
	exit 0
fi

# ---- Uninstall (full rollback to stock) ----------------------------------------------------
if [ -f "$usb_root/uninstall" ]; then
	mount -o remount,rw / 2>/dev/null || true
	rm -f /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service
	rm -f /etc/systemd/system/om-iap2-boot.service
	systemctl daemon-reload 2>/dev/null || true
	umount -l /app/lib/libCarPlayAppFramework.so 2>/dev/null || true
	rm -rf /rw_data/om/iap2 /rw_data/om/a /rw_data/om/b /rw_data/om/mm
	mv "$usb_root/uninstall" "$usb_root/uninstall.done" 2>/dev/null
	log "uninstall: boot unit + autostart + bundle removed - rebooting to stock"
	reboot_hu
	exit 0
fi

# ---- Deploy (preflight-gated, integrity-checked) -------------------------------------------
if [ -f "$usb_root/deploy" ] && [ -d "$usb_root/iap2" ]; then
	if [ ! -f "$usb_root/scripts/preflight.sh" ]; then
		log "deploy: REFUSED - missing scripts/preflight.sh on the stick (fail-closed)"
		exit 1
	fi
	sh "$usb_root/scripts/preflight.sh" > "$usb_root/INSTALL.log" 2>&1
	if [ $? -ne 0 ]; then
		log "deploy: preflight FAILED - unit untouched (see INSTALL.log)"
		exit 1
	fi
	log "deploy: preflight OK (INSTALL.log)"

	# Verify bundle integrity (fail closed: SHA256SUMS must exist and list iap2/ entries).
	if [ ! -f "$usb_root/SHA256SUMS" ]; then
		log "deploy: REFUSED - missing SHA256SUMS on the stick (fail-closed)"
		exit 1
	fi
	if ! command -v sha256sum >/dev/null 2>&1; then
		log "deploy: REFUSED - missing sha256sum on unit (fail-closed)"
		exit 1
	fi
	grep ' iap2/' "$usb_root/SHA256SUMS" > /tmp/iap2.sums 2>/dev/null || true
	if [ ! -s /tmp/iap2.sums ]; then
		rm -f /tmp/iap2.sums
		log "deploy: REFUSED - no iap2/ entries in SHA256SUMS (fail-closed)"
		exit 1
	fi
	if ! ( cd "$usb_root" && sha256sum -c /tmp/iap2.sums >> "$usb_root/INSTALL.log" 2>&1 ); then
		rm -f /tmp/iap2.sums
		log "deploy: SHA256SUMS verification FAILED - unit untouched (see INSTALL.log)"
		exit 1
	fi
	rm -f /tmp/iap2.sums
	log "deploy: SHA256SUMS verified"

	for f in iap2_bridge.sh iap2bt libcpaac.so; do
		if [ ! -f "$usb_root/iap2/$f" ]; then
			log "deploy: missing required $f - aborting"
			exit 1
		fi
	done
	mkdir -p /rw_data/om/iap2 || { log "deploy: FAILED creating /rw_data/om/iap2 - aborting"; exit 1; }
	chsmack -a '_' /rw_data/om /rw_data/om/iap2 2>/dev/null || true
	rm -f /rw_data/om/iap2/hudshim_on
	for f in iap2_bridge.sh iap2bt libcpaac.so libhudshim.so; do
		[ -f "$usb_root/iap2/$f" ] || continue
		if ! ( cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f.new" && chmod 755 "/rw_data/om/iap2/$f.new" && mv -f "/rw_data/om/iap2/$f.new" "/rw_data/om/iap2/$f" ); then
			rm -f "/rw_data/om/iap2/$f.new"
			log "deploy: FAILED copying $f - aborting"
			exit 1
		fi
		chsmack -a '_' "/rw_data/om/iap2/$f" 2>/dev/null || true
		log "deployed $f"
	done
	for f in display.conf display_stock margin.conf alsa.conf extra.conf sniff nosniff diag chanim_off lane_default smooth.conf delay.conf nohudshim; do
		[ -f "$usb_root/iap2/$f" ] || continue
		if [ "$f" = display.conf ] && [ ! -s "$usb_root/iap2/$f" ]; then
			log "deploy: iap2/display.conf is empty - keeping the unit's override (clear-display removes it)"
			continue
		fi
		if ! cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f"; then
			log "deploy: FAILED copying $f - aborting"
			exit 1
		fi
		open_smack "/rw_data/om/iap2/$f"
		log "installed $f"
	done
	if [ -f "$usb_root/sniff-on" ]; then : > /rw_data/om/iap2/sniff; open_smack /rw_data/om/iap2/sniff; rm -f /rw_data/om/iap2/nosniff; mv "$usb_root/sniff-on" "$usb_root/sniff-on.done"; log "sniff-on with deploy"; fi
	if [ -f "$usb_root/sniff-off" ]; then rm -f /rw_data/om/iap2/sniff; : > /rw_data/om/iap2/nosniff; open_smack /rw_data/om/iap2/nosniff; mv "$usb_root/sniff-off" "$usb_root/sniff-off.done"; log "sniff-off with deploy"; fi
	if [ -f "$usb_root/wiredboot" ]; then : > /rw_data/om/iap2/wiredboot; open_smack /rw_data/om/iap2/wiredboot; mv "$usb_root/wiredboot" "$usb_root/wiredboot.done" 2>/dev/null; log "wiredboot flag set (deploy)"; fi
	if [ -f "$usb_root/wireless" ]; then rm -f /rw_data/om/iap2/wiredboot; mv "$usb_root/wireless" "$usb_root/wireless.done" 2>/dev/null; log "wiredboot flag removed (deploy)"; fi
	if [ -f "$usb_root/display-stock" ]; then rm -f /rw_data/om/iap2/display.conf; : > /rw_data/om/iap2/display_stock; open_smack /rw_data/om/iap2/display_stock; mv "$usb_root/display-stock" "$usb_root/display-stock.done" 2>/dev/null; log "display-stock flag set (deploy)"; fi
	if [ -f "$usb_root/iap2/om-iap2-boot.service" ]; then
		if ! mount -o remount,rw / 2>/dev/null; then
			log "deploy: warning - mount -o remount,rw / failed"
		fi
		if ! mkdir -p /etc/systemd/system/multi-user.target.wants || \
		   ! cp "$usb_root/iap2/om-iap2-boot.service" /etc/systemd/system/om-iap2-boot.service || \
		   ! ln -sf ../om-iap2-boot.service /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service; then
			log "deploy: FAILED installing om-iap2-boot.service - aborting"
			exit 1
		fi
		chsmack -a '_' /etc/systemd/system/om-iap2-boot.service 2>/dev/null || true
		systemctl daemon-reload 2>/dev/null || true
		if ! : > /rw_data/om/iap2/autostart || ! echo 0 > /rw_data/om/iap2/boot.trial; then
			log "deploy: FAILED writing autostart/boot.trial - aborting"
			exit 1
		fi
		chsmack -a '_' /rw_data/om/iap2/autostart /rw_data/om/iap2/boot.trial 2>/dev/null || true
		log "boot unit installed + autostart on (trial 0)"
	fi
	mv "$usb_root/deploy" "$usb_root/deploy.done" 2>/dev/null
	: > "$usb_root/collect"
	log "deploy done - rebooting (collect armed for next insert)"
	reboot_hu
	exit 0
fi

# ---- Rebooting mode toggles ----------------------------------------------------------------
if [ -f "$usb_root/sniff-on" ]; then
	mkdir -p /rw_data/om/iap2; : > /rw_data/om/iap2/sniff; rm -f /rw_data/om/iap2/nosniff
	mv "$usb_root/sniff-on" "$usb_root/sniff-on.done" 2>/dev/null
	log "sniff-on: 15-min UDP capture enabled for next boot - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/sniff-off" ]; then
	mkdir -p /rw_data/om/iap2; rm -f /rw_data/om/iap2/sniff; : > /rw_data/om/iap2/nosniff
	mv "$usb_root/sniff-off" "$usb_root/sniff-off.done" 2>/dev/null
	log "sniff-off: UDP capture disabled - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/chanim-off" ]; then
	mkdir -p /rw_data/om/iap2; : > /rw_data/om/iap2/chanim_off
	mv "$usb_root/chanim-off" "$usb_root/chanim-off.done" 2>/dev/null
	log "chanim-off: CIM disabled - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/chanim-on" ]; then
	rm -f /rw_data/om/iap2/chanim_off
	mv "$usb_root/chanim-on" "$usb_root/chanim-on.done" 2>/dev/null
	log "chanim-on: CIM restored to firmware default - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/reboot" ] || [ -f "$usb_root/reboot-hu" ]; then
	mv "$usb_root/reboot" "$usb_root/reboot.done" 2>/dev/null
	mv "$usb_root/reboot-hu" "$usb_root/reboot-hu.done" 2>/dev/null
	log "reboot marker: restarting head unit"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/clear-smooth" ]; then
	rm -f /rw_data/om/iap2/smooth.conf /run/iap2bt/cpaac.smooth
	mv "$usb_root/clear-smooth" "$usb_root/clear-smooth.done" 2>/dev/null
	log "clear-smooth: removed - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/clear-display" ]; then
	rm -f /rw_data/om/iap2/display.conf /rw_data/om/iap2/display_stock /run/iap2bt/cpaac.display
	mv "$usb_root/clear-display" "$usb_root/clear-display.done" 2>/dev/null
	log "clear-display: removed display.conf/display_stock - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/set-display" ] && [ -f "$usb_root/iap2_display.conf" ]; then
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	rm -f /rw_data/om/iap2/display_stock
	cp "$usb_root/iap2_display.conf" /rw_data/om/iap2/display.conf
	cp "$usb_root/iap2_display.conf" /run/iap2bt/cpaac.display
	open_smack /rw_data/om/iap2/display.conf
	open_smack /run/iap2bt/cpaac.display
	mv "$usb_root/set-display" "$usb_root/set-display.done" 2>/dev/null
	log "set-display: applied from stick - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/display-stock" ]; then
	mkdir -p /rw_data/om/iap2
	rm -f /rw_data/om/iap2/display.conf /run/iap2bt/cpaac.display
	: > /rw_data/om/iap2/display_stock
	open_smack /rw_data/om/iap2/display_stock
	mv "$usb_root/display-stock" "$usb_root/display-stock.done" 2>/dev/null
	log "display-stock: opting into framework 243x91 default (display.conf removed) - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/disable-ap" ]; then
	rm -f /rw_data/om/iap2/autostart
	mv "$usb_root/disable-ap" "$usb_root/disable-ap.done" 2>/dev/null
	log "disable-ap: autostart removed -> rebooting to stock (home Wi-Fi + SSH)"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/enable-ap" ]; then
	mkdir -p /rw_data/om/iap2
	: > /rw_data/om/iap2/autostart
	echo 0 > /rw_data/om/iap2/boot.trial
	mv "$usb_root/enable-ap" "$usb_root/enable-ap.done" 2>/dev/null
	log "enable-ap: autostart set, trial reset -> rebooting to CarPlay AP"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/wiredboot" ]; then
	mkdir -p /rw_data/om/iap2; : > /rw_data/om/iap2/wiredboot
	mv "$usb_root/wiredboot" "$usb_root/wiredboot.done" 2>/dev/null
	log "wiredboot: log-only shim, no AP - rebooting"
	reboot_hu; exit 0
fi

if [ -f "$usb_root/wireless" ]; then
	rm -f /rw_data/om/iap2/wiredboot
	mv "$usb_root/wireless" "$usb_root/wireless.done" 2>/dev/null
	log "wireless: wiredboot cleared - rebooting to AP"
	reboot_hu; exit 0
fi

# ---- Fallback: stock-mode SSH handover -----------------------------------------------------
if [ ! -f /rw_data/om/iap2/autostart ] && [ -f "$usb_root/payload.wifi.sh" ]; then
	log "no marker, autostart off - handing over to payload.wifi.sh"
	rm -rf /tmp/sinon-wifi-client 2>/dev/null
	exec /bin/sh "$usb_root/payload.wifi.sh" "$usb_root"
fi
log "no marker - nothing to do"
