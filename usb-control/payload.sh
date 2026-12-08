#!/bin/sh
# USB payload for the SINON listener (or any jailbreak that runs `payload.sh` from the stick):
# switch the wireless-CarPlay bridge between AP mode and stock mode, offline (no network
# touched). Put this at the USB stick root as `payload.sh`, next to a static busybox
# (`sinon-busybox`, `busybox`, or the unit's `/bin/busybox`) and with one empty marker at the root:
#
#   disable-ap   remove /rw_data/om/iap2/autostart, then reboot -> stock boot, joins the home
#                Wi-Fi, SSH as usual (no need to join the car's AP)
#   enable-ap    create the autostart flag and reset the trial counter, then reboot -> AP/CarPlay
#   sniff-on     remove /rw_data/om/iap2/nosniff, then reboot -> 15-min UDP capture at boot
#   sniff-off    create /rw_data/om/iap2/nosniff, then reboot -> no UDP capture
#   uninstall    remove the boot unit, autostart and bundle, then reboot -> stock
#
# The deploy branch runs scripts/preflight.sh first (supported unit + Broadcom Wi-Fi radio +
# the stock vbtd/framework hashes); a refused deploy changes nothing and leaves INSTALL.log
# on the stick.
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

log "=== control start usb_root=[$usb_root] bb=[$BB]"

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

# --- pull-all: every partition the bench may need, one tar each (read-only) --------------------
# The root tar uses --one-file-system, so the separate ext4 mounts (/vr, /rw_data, /Data/*, /update,
# /log_data, /voicememo) were never taken; that is where the vendor shell plugin and the seeded app
# databases live. One insert, one tar per mount, media excluded, /navi (maps, 36 GB) skipped.
if [ -f "$usb_root/pull-all" ]; then
	O="$usb_root/all-out"; rm -rf "$O"; mkdir -p "$O"
	{
		echo "== mounts"; grep -E '^/dev/|^tmpfs' /proc/mounts | awk '{print $2, $3, $4}' | head -40
		echo "== sizes"; for m in /vr /rw_data /Data /update /log_data /voicememo /navi; do du -sh "$m" 2>/dev/null; done
		echo "== ias"; ls -l /usr/lib/ias 2>/dev/null | head
	} > "$O/manifest.txt" 2>&1
	SKIP=" / /proc /sys /dev /run /tmp /media /mnt /navi /boot "
	for mp in $(awk '{print $2}' /proc/mounts); do
		case "$SKIP" in *" $mp "*) continue;; esac
		case "$mp" in /usr/lib/ias) continue;; esac
		[ -d "$mp" ] || continue
		name=$(echo "$mp" | sed 's|^/||; s|/|_|g'); [ -n "$name" ] || name=root
		size=$(du -sm "$mp" 2>/dev/null | cut -f1)
		if [ "${size:-0}" -gt 6000 ]; then log "pull-all: SKIP $mp (${size} MB)"; continue; fi
		tar -C / -cf "$O/$name.tar" --exclude='*.mp4' --exclude='*.mkv' --exclude='*.avi' \
			--exclude='*.iso' --exclude='*.zip' --exclude='*.gz' --exclude='*.log' \
			".$mp" 2>>"$O/all.err" && log "pull-all: $mp -> $name.tar ($(du -h "$O/$name.tar" | cut -f1))"
	done
	{ [ -d /usr/lib/ias ] && tar -C / -cf "$O/usr-lib-ias.tar" usr/lib/ias; } 2>>"$O/all.err"
	sync; log "pull-all: done - $(ls "$O" | tr '\n' ' ')"
	mv "$usb_root/pull-all" "$usb_root/pull-all.done" 2>/dev/null
fi

# --- pull-rootfs: the whole root filesystem, for a local UI harness -----------------------------
# One tar of the root filesystem (--one-file-system: it does not follow into /Data, /rw_data or the
# stick), plus the GENIVI persistence tree /Data/mnt-c. Stays on the user's stick, never in the repo.
if [ -f "$usb_root/pull-rootfs" ]; then
	O="$usb_root/rootfs-out"; mkdir -p "$O"
	{
		echo "== uname"; uname -a
		echo "== version"; cat /etc/version.txt 2>/dev/null
		echo "== mounts"; cat /proc/mounts | awk '{print $2, $3}' | head -30
		echo "== df"; df -h | head -12
		echo "== sizes"; for d in /app /usr /lib /opt /navi /Data/mnt-c /etc; do du -sh "$d" 2>/dev/null; done
		echo "== layout"; ls -ld /lib /lib64 /usr/lib /usr/lib/x86_64-linux-gnu /usr/lib/qt5 /usr/qml /usr/share/icons /usr/libexec /Data/mnt-c 2>&1
		echo "== top level"; ls -la / | head -40
		for b in /app/bin/AppHomeScreen /app/bin/AppLauncher /app/bin/AppSetup; do
			echo "== ldd $b"; ldd "$b" 2>&1 | head -60; done
	} > "$O/manifest.txt" 2>&1
	log "pull-rootfs: tar / (one file system) -> $O/unit-rootfs.tar"
	rm -f "$O/unit-rootfs.tar"
	if tar --one-file-system -C / -cf "$O/unit-rootfs.tar" \
			--exclude='./lost+found' --exclude='./proc' --exclude='./sys' --exclude='./dev' \
			--exclude='./run' --exclude='./tmp' --exclude='./media' --exclude='./mnt' \
			--exclude='./lib/modules' --exclude='./usr/lib/modules' --exclude='./usr/lib/opkg' \
			--exclude='./lib/opkg' --exclude='./usr/lib/debug' --exclude='./usr/lib/firmware' \
			--exclude='*.a' --exclude='*/__pycache__' . 2>"$O/tar.err"; then
		log "pull-rootfs: root done $(du -h "$O/unit-rootfs.tar" | cut -f1) ($(wc -l < "$O/tar.err") warnings)"
	else
		log "pull-rootfs: tar FAILED - see rootfs-out/tar.err"
	fi
	if [ -d /Data/mnt-c ]; then
		tar -C /Data -cf "$O/unit-data-mnt-c.tar" mnt-c 2>>"$O/tar.err" && \
			log "pull-rootfs: /Data/mnt-c done $(du -h "$O/unit-data-mnt-c.tar" | cut -f1)"
	fi
	sync
	mv "$usb_root/pull-rootfs" "$usb_root/pull-rootfs.done" 2>/dev/null
fi

# --- pull the receiver binaries for offline RE (no SSH) -------------------------------------
# Copies the media framework (where the play position is computed), libAirPlay, the launcher and a
# manifest of /app/lib, so the position arithmetic can be reversed on the Mac. No reboot.
if [ -f "$usb_root/pull-libs" ]; then
	OUT="$usb_root/libtake"
	rm -rf "$OUT"; mkdir -p "$OUT"
	C="cp -Lf"
	[ -f /app/bin/AppProjection ] && $C /app/bin/AppProjection "$OUT"/ 2>/dev/null && log "libtake: AppProjection"
	for f in /app/lib/libCarPlayMediaFramework.so /app/lib/libAirPlay.so /app/lib/libCarPlayAppFramework.so; do
		[ -f "$f" ] && $C "$f" "$OUT"/ && log "libtake: $(basename "$f")"
	done
	# the genuine framework, when the bridge has it bound over /app/lib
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

if [ -f "$usb_root/probe-live" ]; then
	# Everything the running HMI exposes about itself: this is the reference for the macOS bench,
	# where the same binary neither paints nor answers input until its GUI thread is stuck.
	D="$usb_root/live"; rm -rf "$D"; mkdir -p "$D"
	log "probe-live: start"
	{
		echo "== uname"; uname -a 2>/dev/null
		echo "== uptime"; uptime 2>/dev/null; cat /proc/uptime 2>/dev/null
		echo "== ps"; ps -ef 2>/dev/null || ps 2>/dev/null
		echo "== cmdlines"; for p in /proc/[0-9]*; do c=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null); [ -n "$c" ] && echo "${p#/proc/} $c"; done
		echo "== input devices"; cat /proc/bus/input/devices 2>/dev/null
		echo "== event nodes"; ls -l /dev/input 2>/dev/null
		echo "== unix sockets"; cat /proc/net/unix 2>/dev/null
		echo "== tcp"; cat /proc/net/tcp /proc/net/tcp6 2>/dev/null
		echo "== dbus names"; dbus-send --system --dest=org.freedesktop.DBus --type=method_call --print-reply / org.freedesktop.DBus.ListNames 2>/dev/null | head -80
	} > "$D/system.txt" 2>&1
	P=""
	for p in /proc/[0-9]*; do
		case "$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" in *AppHomeScreen*) P=${p#/proc/};; esac
	done
	if [ -n "$P" ]; then
		echo "pid=$P" > "$D/app.txt"
		{
			echo "== status"; cat /proc/$P/status 2>/dev/null
			echo "== environ"; tr '\0' '\n' < /proc/$P/environ 2>/dev/null
			echo "== limits"; cat /proc/$P/limits 2>/dev/null
			echo "== fds"; ls -l /proc/$P/fd 2>/dev/null
			echo "== maps"; cat /proc/$P/maps 2>/dev/null
		} >> "$D/app.txt" 2>&1
		n=0
		while [ $n -lt 3 ]; do
			{
				echo "=== snapshot $n"
				for t in /proc/$P/task/*; do
					echo "-- $(basename $t) $(cat $t/comm 2>/dev/null) wchan=$(cat $t/wchan 2>/dev/null) state=$(cat $t/stat 2>/dev/null | cut -d' ' -f3)"
				done
			} >> "$D/threads.txt" 2>&1
			n=$((n+1)); "$BB" sleep 2 2>/dev/null || sleep 2
		done
	else
		log "probe-live: AppHomeScreen not running"
	fi
	{
		echo "== weston-info"; command -v weston-info >/dev/null 2>&1 && weston-info 2>&1 | head -60
		echo "== wayland-info"; command -v wayland-info >/dev/null 2>&1 && wayland-info 2>&1 | head -60
		echo "== weston procs"; ps 2>/dev/null | grep -iE 'weston|wayland|ias|hmi' | head -20
		echo "== xdg"; ls -l /etc/xdg/weston 2>/dev/null
		echo "== ias libs"; ls -l /usr/lib/ias 2>/dev/null | head -20
	} > "$D/display.txt" 2>&1
	{
		echo "== micom service names"
		dbus-send --system --dest=org.freedesktop.DBus --type=method_call --print-reply / org.freedesktop.DBus.ListNames 2>/dev/null | grep -i micom
		echo "== micom introspection (root)"
		dbus-send --system --print-reply --dest=com.lge.car.micom / org.freedesktop.DBus.Introspectable.Introspect 2>&1 | head -120
		echo "== micom introspection (/com/lge/car/micom)"
		dbus-send --system --print-reply --dest=com.lge.car.micom /com/lge/car/micom org.freedesktop.DBus.Introspectable.Introspect 2>&1 | head -120
		echo "== boot-info calls"
		for m in AskSysBootinfo GetSysBootinfo AskBootInfo GetBootInfo GetVehicleVariant GetGuiVariant; do
			echo "-- $m"
			dbus-send --system --print-reply --dest=com.lge.car.micom /com/lge/car/micom com.lge.car.micom.$m 2>&1 | head -40
		done
	} > "$D/micom-introspect.txt" 2>&1
	log "probe-live: micom-introspect.txt written"
	"$BB" sync 2>/dev/null || sync
	mv "$usb_root/probe-live" "$usb_root/probe-live.done" 2>/dev/null
	log "probe-live: done (live/)"
fi

if [ -f "$usb_root/collect" ] || [ -f "$usb_root/collect-keep" ]; then
	# repeated collects must not overwrite each other: keep the previous set aside
	[ -d "$usb_root/collected" ] && mv "$usb_root/collected" "$usb_root/collected-prev"
	mkdir -p "$usb_root/collected"
	for f in cpaac-live.log iap2bt.log iap2-bridge-boot.log iap2-on.out cluster-dbus.log iap2-udp.pcap iap2-ap.log; do
		[ -f "/rw_data/om/$f" ] && { cp "/rw_data/om/$f" "$usb_root/collected/$f" && log "collected $f"; }
	done
	[ -f /run/iap2bt/cpaac.log ] && { cp /run/iap2bt/cpaac.log "$usb_root/collected/cpaac-run.log"; log "collected cpaac-run.log"; }
	for f in settings-capture.log settings-capture-sys.log settings-capture.done; do
		[ -f "/rw_data/om/$f" ] && { cp "/rw_data/om/$f" "$usb_root/collected/$f"; log "collected $f"; }
	done
	[ -f /rw_data/om/iap2-chanmon.log ] && { cp /rw_data/om/iap2-chanmon.log "$usb_root/collected/chanmon.log"; log "collected chanmon.log"; }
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
		echo "== display override =="; ls -l /rw_data/om/iap2/display.conf 2>&1; cat /rw_data/om/iap2/display.conf 2>&1; echo "-- staged --"; cat /run/iap2bt/cpaac.display 2>&1
		echo "-- descriptor --"; grep -a 'screenDisplay' /run/iap2bt/cpaac.log 2>/dev/null | tail -3; grep -a 'display override' /rw_data/om/iap2-bridge-boot.log 2>/dev/null | tail -2
		echo "== wifi ch_switch =="; dmesg 2>/dev/null | grep -iE 'ch_switch|WLC_E_|deauth|disassoc|AP/GO' | tail -30
		echo "== hostapd chanspec =="; grep -aE 'chanspec|obss|glitch|badplcp|knoise' /rw_data/om/iap2-ap.log 2>/dev/null | tail -20
	} > "$usb_root/diag/system.txt" 2>&1
	if [ -f "$usb_root/collect-keep" ]; then
		log "collect done (collect-keep stays armed for the next insert)"
	else
		mv "$usb_root/collect" "$usb_root/collect.done" 2>/dev/null
		log "collect done (no reboot, diag/display.txt written)"
	fi
	# A deploy in the same insert follows: the collect above already saved the PREVIOUS boot's logs
	# (cpaac-live.log carries the last descriptor/playout), then the deploy replaces the bundle.
	[ -f "$usb_root/deploy" ] && log "collect done - deploy follows in this insert"
	# fall through: an ADAS marker in the same insert runs next (the lane block exits when it acts)
fi

# --- audio-thread priority A/B (opt-in, no reboot) -----------------------------------------
# The 102 read thread is the one that logs `jump: ... tid N`; its wake-up cadence is what the
# play position follows, so this A/B raises it to SCHED_FIFO 30 (rt-on) or back to normal (rt-off).
# rt-on also re-arms a collect marker: insert once to apply, play, insert again to collect after.
if [ -f "$usb_root/rt-on" ] || [ -f "$usb_root/rt-off" ]; then
	tid=$(grep -a 'jump: sample' /run/iap2bt/cpaac.log 2>/dev/null | tail -1 | sed -n 's/.*tid \([0-9]*\).*/\1/p')
	[ -n "$tid" ] || tid=$(grep -a 'decode ran on tid' /run/iap2bt/cpaac.log 2>/dev/null | tail -1 | sed -n 's/.*tid \([0-9]*\).*/\1/p')
	if [ -z "$tid" ]; then
		log "rt: no audio thread tid in cpaac.log yet (play something first) - marker kept"
	elif ! command -v chrt >/dev/null 2>&1; then
		log "rt: chrt not present on the unit - cannot change the scheduler"
	else
		if [ -f "$usb_root/rt-on" ]; then chrt -f -p 30 "$tid" 2>/dev/null; else chrt -o -p 0 "$tid" 2>/dev/null; fi
		log "rt: $( [ -f "$usb_root/rt-on" ] && echo FIFO-30 || echo other-0 ) on tid $tid up $(cut -d' ' -f1 /proc/uptime) -> $(chrt -p "$tid" 2>&1 | tr '\n' ' ')"
		mv "$usb_root/rt-on" "$usb_root/rt-on.done" 2>/dev/null
		mv "$usb_root/rt-off" "$usb_root/rt-off.done" 2>/dev/null
		[ -f "$usb_root/rt-on.done" ] && : > "$usb_root/collect" && log "rt: a collect marker is armed for the next insert"
	fi
	exit 0
fi

# --- delay smoothing, live (no reboot) -----------------------------------------------------
# The caller's position is samplesWritten - snd_pcm_delay(), and that delay moves in whole ms; the
# shim can return a smoothed one (cpaac.delay ema_ms). delay-off = real value, delay-on = 500 ms.
# frames-on/off: exact-frame timeline (cpaac.smooth frames=1), live.
if [ -f "$usb_root/frames-on" ] || [ -f "$usb_root/frames-off" ]; then
	if [ -f "$usb_root/frames-on" ]; then FV=1; else FV=0; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'max_ms=0\nframes=%s\n' "$FV" > /rw_data/om/iap2/smooth.conf
	cp /rw_data/om/iap2/smooth.conf /run/iap2bt/cpaac.smooth
	chmod 666 /run/iap2bt/cpaac.smooth 2>/dev/null
	chsmack -a '*' /run/iap2bt/cpaac.smooth 2>/dev/null
	log "frames: $FV written live (run + persistent); shim reads: '$(cat /run/iap2bt/cpaac.smooth 2>&1 | tr '\n' ' ')'"
	for m in frames-on frames-off; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

if [ -f "$usb_root/delay-off" ] || [ -f "$usb_root/delay-on" ]; then
	if [ -f "$usb_root/delay-off" ]; then DV=0; else DV=500; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'ema_ms=%s\n' "$DV" > /rw_data/om/iap2/delay.conf
	printf 'ema_ms=%s\n' "$DV" > /run/iap2bt/cpaac.delay
	chmod 666 /run/iap2bt/cpaac.delay 2>/dev/null
	chsmack -a '*' /run/iap2bt/cpaac.delay 2>/dev/null
	log "delay: ema_ms=$DV written live (run + persistent); shim reads: '$(cat /run/iap2bt/cpaac.delay 2>&1 | tr -d '\n')'"
	for m in delay-off delay-on; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

# --- probe-ui3: the launcher's app registry and the ADAS/speed-warning settings (read-only) ---
if [ -f "$usb_root/probe-ui3" ]; then
	O="$usb_root/probe-ui3-out"; rm -rf "$O"; mkdir -p "$O"
	{ echo "== vehicle_settings.json"; head -c 20000 /app/share/AppSetup/data/vehicle_settings.json 2>&1;
	  echo; echo "== grep"; grep -inE 'speed|limit|isa|slw|warn|adas|lane' /app/share/AppSetup/data/vehicle_settings.json 2>/dev/null | head -60; } > "$O/vehicle-settings.txt"
	{ echo "== /app/share (all)"; ls /app/share 2>&1;
	  echo "== AppLauncher dir"; ls -la /app/share/AppLauncher 2>&1;
	  echo "== json/xml under /app/share"; find /app/share -maxdepth 2 \( -name '*.json' -o -name '*.xml' \) 2>/dev/null | head -80; } > "$O/share2.txt"
	strings /app/bin/AppLauncher 2>/dev/null | grep -iE 'appData|applist|\.json|\.xml|/app/share|/rw_data|group' | head -80 > "$O/applauncher-paths.txt"
	{ echo "== /rw_data/app_data/AppLauncher"; ls -la /rw_data/app_data/AppLauncher 2>&1; } > "$O/rw-applauncher.txt"
	{ echo "== tree"; busctl tree com.lge.avn.applauncher 2>&1 | head -20;
	  for p in $(busctl tree com.lge.avn.applauncher 2>/dev/null | grep '^ */' | head -5); do echo "-- $p"; busctl introspect com.lge.avn.applauncher "$p" 2>&1 | head -25; done; } > "$O/applauncher-dbus.txt"
	sync; log "probe-ui3: $(find "$O" -type f | wc -l) files"
	mv "$usb_root/probe-ui3" "$usb_root/probe-ui3.done" 2>/dev/null
fi

# --- capture-settings: record the DBus traffic while the settings are changed by hand ---------
# Insert this stick, then change the ADAS / speed-warning settings on screen; the session-bus and
# system-bus traffic is recorded for 100 s. Insert again with `collect` to take the logs.
if [ -f "$usb_root/capture-settings" ]; then
	SES=$(sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' /tmp/session_appmgr.env 2>/dev/null | head -1)
	cat > /tmp/capture-settings.sh <<'CAPEOF'
#!/bin/sh
SES="$1"
: > /rw_data/om/settings-capture.log
: > /rw_data/om/settings-capture-sys.log
chmod 666 /rw_data/om/settings-capture.log /rw_data/om/settings-capture-sys.log 2>/dev/null
busctl --address="$SES" monitor >> /rw_data/om/settings-capture.log 2>&1 &
P1=$!
busctl monitor >> /rw_data/om/settings-capture-sys.log 2>&1 &
P2=$!
sleep 100
kill $P1 $P2 2>/dev/null
echo "capture done" > /rw_data/om/settings-capture.done
CAPEOF
	chmod 755 /tmp/capture-settings.sh
	[ -f /rw_data/om/settings-capture.pid ] && kill "$(cat /rw_data/om/settings-capture.pid)" 2>/dev/null
	rm -f /rw_data/om/settings-capture.done
	setsid /tmp/capture-settings.sh "$SES" >/dev/null 2>&1 &
	echo $! > /rw_data/om/settings-capture.pid
	log "capture-settings: recording session+system bus for 100 s - change the setting on screen now"
	: > "$usb_root/collect"   # armed: the next insert takes the logs
	mv "$usb_root/capture-settings" "$usb_root/capture-settings.done" 2>/dev/null
fi

# --- probe-ui4: launcher on the session bus, and where ADAS/speed-warning settings persist ------
if [ -f "$usb_root/probe-ui4" ]; then
	O="$usb_root/probe-ui4-out"; rm -rf "$O"; mkdir -p "$O"
	SES=$(sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' /tmp/session_appmgr.env 2>/dev/null | head -1)
	{ echo "== session bus: $SES"
	  if [ -n "$SES" ]; then
	    busctl --address="$SES" list 2>&1 | grep -iE 'lge|launcher|app' | head -20
	    busctl --address="$SES" tree com.lge.avn.applauncher 2>&1 | head -10
	    for p in $(busctl --address="$SES" tree com.lge.avn.applauncher 2>/dev/null | grep '^ */' | head -4); do
	      echo "-- $p"; busctl --address="$SES" introspect com.lge.avn.applauncher "$p" 2>&1 | head -30; done
	  fi; } > "$O/session-bus.txt"
	strings /app/bin/AppLauncher 2>/dev/null | grep -E '^/[a-z]' | head -60 > "$O/launcher-fs-paths.txt"
	{ for f in /Data/mnt-c/Settings/*.itz /Data/mnt-c/shared/public/*.itz; do
	    echo "-- $f"; strings "$f" 2>/dev/null | grep -iE 'speed|limit|isa|slw|warning|adas|lane' | head -20; done; } > "$O/itz-adas.txt"
	{ echo "== UserProfileManager"; grep -iE 'speed|limit|isa|slw|warn|adas|lane' /app/share/UserProfileManager/data/systemSetup_Driver1.json 2>/dev/null | head -40; } > "$O/profile-adas.txt"
	strings /app/bin/AppSetup 2>/dev/null | grep -iE 'speedlimit|speed_limit|slw|isa_|adas|WARNING' | head -60 > "$O/appsetup-strings.txt"
	{ echo "== /rw_data/app_data"; ls -la /rw_data/app_data 2>&1 | head -30; } > "$O/rw-appdata.txt"
	{ echo "== home qml"; ls /app/share/AppHomeScreen/qml 2>&1 | head -30;
	  grep -rIl 'AppList\|appList\|tile' /app/share/AppHomeScreen/qml 2>/dev/null | head -10; } > "$O/home-qml.txt"
	sync; log "probe-ui4: $(find "$O" -type f | wc -l) files"
	mv "$usb_root/probe-ui4" "$usb_root/probe-ui4.done" 2>/dev/null
fi

# --- finalize: make the audio fix the permanent state, and dump the evidence ------------------
# Normalises the persistent config to the compiled defaults (exact-frame timeline on, delay
# smoothing 500 ms), re-arms the boot autostart, and writes what the unit actually boots with.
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
	log "finalize: config reset to the compiled defaults (exact frames, delay 500 ms), autostart re-armed, trial 0"
	log "finalize: state written to $O/state.txt"
	mv "$usb_root/finalize" "$usb_root/finalize.done" 2>/dev/null
fi

# --- probe-ui2: how the launcher enumerates apps (read-only) -------------------------------
if [ -f "$usb_root/probe-ui2" ]; then
	O="$usb_root/probe-ui2-out"; rm -rf "$O"; mkdir -p "$O"
	{ echo "== AppLauncher.sh"; cat /app/bin/AppLauncher.sh 2>&1; echo "== AppAutoKey.sh"; cat /app/bin/AppAutoKey.sh 2>&1; } > "$O/scripts.txt"
	{ echo "== /app/share"; ls -la /app/share 2>&1; echo "== AppHomeScreen"; ls -la /app/share/AppHomeScreen 2>&1;
	  echo "== qml"; ls -la /app/share/AppHomeScreen/qml 2>&1; } > "$O/share.txt"
	find /app/share -maxdepth 3 \( -iname '*.xml' -o -iname '*.json' -o -iname '*.conf' -o -iname '*.list' \) 2>/dev/null | head -80 > "$O/cfg-files.txt"
	cat /tmp/session_appmgr.env > "$O/session_appmgr.env.txt" 2>&1
	{ systemctl cat Dbuslaunch pas-daemon 2>&1; } > "$O/services.txt"
	busctl list 2>/dev/null | head -60 > "$O/busctl-list.txt"
	strings /app/bin/AppHomeScreen 2>/dev/null | grep -iE 'appmgr|AppList|applist|tile|\.xml|\.json|launch|package|pas_' | head -80 > "$O/home-strings.txt"
	strings /app/bin/AppLauncher 2>/dev/null | grep -iE 'appmgr|AppList|tile|\.xml|\.json|launch|package|pas_|session' | head -80 > "$O/launcher2-strings.txt"
	sync; log "probe-ui2: $(find "$O" -type f | wc -l) files"
	mv "$usb_root/probe-ui2" "$usb_root/probe-ui2.done" 2>/dev/null
fi

# --- probe-ui: read-only inventory for a launcher app --------------------------------
# Nothing is written on the unit; the output lands in collected/probe-ui/. Answers: which apps the
# launcher knows, how it lists them, whether it verifies signatures, what Qt is available, and where
# the ADAS/speed-warning settings persist.
if [ -f "$usb_root/probe-ui" ]; then
	O="$usb_root/probe-ui-out"; rm -rf "$O"; mkdir -p "$O"
	ls -la /app > "$O/app-ls.txt" 2>&1
	ls -la /app/bin /app/lib 2>/dev/null >> "$O/app-ls.txt"
	find /app -maxdepth 3 -iname '*launcher*' -o -maxdepth 3 -iname '*home*' 2>/dev/null | head -50 > "$O/launcher-files.txt"
	systemctl cat ApplicationLauncher > "$O/launcher-unit.txt" 2>&1
	for b in /app/bin/ApplicationLauncher /app/bin/AppHomeScreen; do
		[ -f "$b" ] && { echo "== $b"; strings "$b" 2>/dev/null | grep -iE 'desktop|qml|\.json|sign|applist|app_list|launcher' | head -60; } >> "$O/launcher-strings.txt"
	done
	find / -maxdepth 4 \( -name '*.desktop' -o -name '*applist*' -o -name '*AppList*' \) 2>/dev/null | head -60 > "$O/desktop-files.txt"
	ls /usr/lib/qt5/lib/libQt5{Qml,Quick,WebEngine,Widgets}.so* /usr/lib/libQt5{Qml,Quick,WebEngine,Widgets}.so* 2>/dev/null > "$O/qt.txt"
	ls -la /Data/mnt-c 2>/dev/null | head -40 > "$O/mnt-c.txt"
	find /Data/mnt-c -maxdepth 3 -iname '*.itz' 2>/dev/null | head -40 > "$O/itz.txt"
	ls -la /run/iap2bt 2>/dev/null > "$O/run-dir.txt"
	sync
	log "probe-ui: inventory written ($(find "$O" -type f | wc -l) files)"
	mv "$usb_root/probe-ui" "$usb_root/probe-ui.done" 2>/dev/null
fi

# --- play-position de-jitter, live (no reboot) ---------------------------------------------
# The shim re-reads /run/iap2bt/cpaac.smooth on every read, so writing it here takes effect at the
# next audio callback. smooth-off = max_ms=0 (de-jitter off, the old behaviour); smooth-max3/6/15 =
# that window. The persistent copy is updated too, so a reboot keeps the choice.
if [ -f "$usb_root/smooth-off" ] || [ -f "$usb_root/smooth-max3" ] || [ -f "$usb_root/smooth-max6" ] || [ -f "$usb_root/smooth-max15" ]; then
	if   [ -f "$usb_root/smooth-off" ];   then SMV=0
	elif [ -f "$usb_root/smooth-max3" ];  then SMV=3
	elif [ -f "$usb_root/smooth-max6" ];  then SMV=6
	else SMV=15; fi
	mkdir -p /rw_data/om/iap2; printf 'max_ms=%s\n' "$SMV" > /rw_data/om/iap2/smooth.conf
	mkdir -p /run/iap2bt; printf 'max_ms=%s\n' "$SMV" > /run/iap2bt/cpaac.smooth
	# The shim runs in AppProjection's Smack domain: a file created by this payload is not readable
	# from there unless the label is opened up (the bridge does the same when it stages the file).
	chmod 666 /run/iap2bt/cpaac.smooth 2>/dev/null
	chsmack -a '*' /run/iap2bt/cpaac.smooth 2>/dev/null
	chsmack -a '*' /rw_data/om/iap2/smooth.conf 2>/dev/null
	chown 0:0 /run/iap2bt/cpaac.smooth 2>/dev/null
	log "smooth: max_ms=$SMV written live (run + persistent) - shim reads: '$(cat /run/iap2bt/cpaac.smooth 2>&1 | tr -d '\n')' $(ls -l /run/iap2bt/cpaac.smooth 2>&1 | sed 's/.* \([^ ]*\)$/\1/')"
	for m in smooth-off smooth-max3 smooth-max6 smooth-max15; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

# --- margin (latency override) live switch -------------------------------------------------
# The shim reads /run/iap2bt/cpaac.margin at every session start, and its one-shot +extra_ms is what
# re-arms after a call/Siri recreates the 102 stream. margin-off writes extra_ms=0 live (no reboot);
# margin-on writes extra_ms=40. Persistent copies are updated too.
if [ -f "$usb_root/margin-off" ] || [ -f "$usb_root/margin-on" ]; then
	if [ -f "$usb_root/margin-off" ]; then MV=0; else MV=40; fi
	mkdir -p /rw_data/om/iap2 /run/iap2bt
	printf 'extra_ms=%s\n' "$MV" > /rw_data/om/iap2/margin.conf
	printf 'extra_ms=%s\n' "$MV" > /run/iap2bt/cpaac.margin
	chmod 666 /run/iap2bt/cpaac.margin 2>/dev/null
	chsmack -a '*' /run/iap2bt/cpaac.margin 2>/dev/null
	chsmack -a '*' /rw_data/om/iap2/margin.conf 2>/dev/null
	log "margin: extra_ms=$MV written live (run + persistent) - applies at the next session start; shim reads: '$(cat /run/iap2bt/cpaac.margin 2>&1 | tr -d '\n')'"
	for m in margin-off margin-on; do mv "$usb_root/$m" "$usb_root/$m.done" 2>/dev/null; done
	exit 0
fi

# --- ADAS indicator byte through the micom (opt-in, one shot per insert) -------------------
# Implements the documented SetCANMicomRecv frame for CAN id 0x04AE, last data byte n:
#   0 = release, 1 = off, 2 = warning, 3 = assist, 4 = information
# The micom daemon checks the caller's program identity, so busctl is copied to /tmp under an
# allowed name. Parked use only: this is a write on the vehicle bus.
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
			log "lane: CAN 0x04AE last byte -> $LANE_N (assist indicator), micom accepted it"
		else
			log "lane: CAN 0x04AE -> $LANE_N FAILED: $(tail -1 /tmp/lane.out 2>/dev/null)"
		fi
		rm -f /tmp/AppHomeScreen
		mv "$LANE_MARK" "$LANE_MARK.done" 2>/dev/null
	fi
	exit 0
fi

if [ -f "$usb_root/uninstall" ]; then
	mount -o remount,rw / 2>/dev/null || true
	rm -f /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service
	rm -f /etc/systemd/system/om-iap2-boot.service
	systemctl daemon-reload 2>/dev/null || true
	rm -rf /rw_data/om/iap2 /rw_data/om/b
	mv "$usb_root/uninstall" "$usb_root/uninstall.done" 2>/dev/null
	log "uninstall: boot unit + autostart + bundle removed - rebooting to stock"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/deploy" ] && [ -d "$usb_root/iap2" ]; then
	if [ -f "$usb_root/scripts/preflight.sh" ]; then
		sh "$usb_root/scripts/preflight.sh" > "$usb_root/INSTALL.log" 2>&1
		if [ $? -ne 0 ]; then
			log "deploy: preflight FAILED - unit untouched (see INSTALL.log)"
			exit 1
		fi
		log "deploy: preflight OK (INSTALL.log)"
	fi
	mkdir -p /rw_data/om/iap2
	for f in iap2_bridge.sh iap2bt libcpaac.so; do
		if [ -f "$usb_root/iap2/$f" ]; then
			cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f.new" && chmod 755 "/rw_data/om/iap2/$f.new" && mv -f "/rw_data/om/iap2/$f.new" "/rw_data/om/iap2/$f" && log "deployed $f"
		else
			log "deploy: missing $f"
		fi
	done
	for f in display.conf margin.conf alsa.conf extra.conf nosniff chanim_off lane_default smooth.conf delay.conf; do
		[ -f "$usb_root/iap2/$f" ] || continue
		if [ "$f" = display.conf ] && [ ! -s "$usb_root/iap2/$f" ]; then
			log "deploy: iap2/display.conf is empty - keeping the unit's override (marker clear-display removes it)"
			continue
		fi
		cp "$usb_root/iap2/$f" "/rw_data/om/iap2/$f"; log "installed $f"
	done
	# capture switch applied in the same insert, so a deploy does not need a second round trip
	if [ -f "$usb_root/sniff-on" ]; then rm -f /rw_data/om/iap2/nosniff; mv "$usb_root/sniff-on" "$usb_root/sniff-on.done"; log "sniff-on with the deploy: nosniff removed"; fi
	if [ -f "$usb_root/sniff-off" ]; then : > /rw_data/om/iap2/nosniff; mv "$usb_root/sniff-off" "$usb_root/sniff-off.done"; log "sniff-off with the deploy: nosniff created"; fi
	if [ -f "$usb_root/wiredboot" ]; then
		: > /rw_data/om/iap2/wiredboot
		mv "$usb_root/wiredboot" "$usb_root/wiredboot.done" 2>/dev/null
		log "wiredboot flag set (deploy)"
	fi
	if [ -f "$usb_root/wireless" ]; then
		rm -f /rw_data/om/iap2/wiredboot
		mv "$usb_root/wireless" "$usb_root/wireless.done" 2>/dev/null
		log "wiredboot flag removed (deploy)"
	fi
	if [ -f "$usb_root/iap2/om-iap2-boot.service" ]; then
		mount -o remount,rw / 2>/dev/null || true
		mkdir -p /etc/systemd/system/multi-user.target.wants
		cp "$usb_root/iap2/om-iap2-boot.service" /etc/systemd/system/om-iap2-boot.service
		ln -sf ../om-iap2-boot.service /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service
		systemctl daemon-reload 2>/dev/null || true
		: > /rw_data/om/iap2/autostart
		echo 0 > /rw_data/om/iap2/boot.trial
		log "boot unit installed + autostart on (trial 0)"
	fi
	mv "$usb_root/deploy" "$usb_root/deploy.done" 2>/dev/null
	: > "$usb_root/collect"   # armed so the next insert collects the session after this reboot
	log "deploy done - rebooting (a collect marker is armed for the next insert)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/sniff-on" ]; then
	rm -f /rw_data/om/iap2/nosniff
	mv "$usb_root/sniff-on" "$usb_root/sniff-on.done" 2>/dev/null
	log "sniff-on: nosniff removed - rebooting (15-min UDP capture at boot)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/chanim-off" ]; then
	: > /rw_data/om/iap2/chanim_off
	mv "$usb_root/chanim-off" "$usb_root/chanim-off.done" 2>/dev/null
	log "chanim-off: CIM disabled (chanim_mode 0 at AP up) - rebooting"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/chanim-on" ]; then
	rm -f /rw_data/om/iap2/chanim_off
	mv "$usb_root/chanim-on" "$usb_root/chanim-on.done" 2>/dev/null
	log "chanim-on: CIM back to the firmware default - rebooting"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/sniff-off" ]; then
	: > /rw_data/om/iap2/nosniff
	mv "$usb_root/sniff-off" "$usb_root/sniff-off.done" 2>/dev/null
	log "sniff-off: nosniff created - rebooting (no UDP capture)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/reboot" ] || [ -f "$usb_root/reboot-hu" ]; then
	# Plain head-unit restart from the stick: no pinhole, and the boot service re-runs the bridge
	# (iap2bt re-offers the AP credentials) exactly like a normal ignition cycle.
	mv "$usb_root/reboot" "$usb_root/reboot.done" 2>/dev/null
	mv "$usb_root/reboot-hu" "$usb_root/reboot-hu.done" 2>/dev/null
	log "reboot marker: restarting the head unit (remove the stick while it reboots)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/clear-smooth" ]; then
	rm -f /rw_data/om/iap2/smooth.conf /run/iap2bt/cpaac.smooth
	mv "$usb_root/clear-smooth" "$usb_root/clear-smooth.done" 2>/dev/null
	log "smooth: play-position de-jitter removed - rebooting"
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

if [ -f "$usb_root/wiredboot" ]; then
	mkdir -p /rw_data/om/iap2
	: > /rw_data/om/iap2/wiredboot
	mv "$usb_root/wiredboot" "$usb_root/wiredboot.done" 2>/dev/null
	log "wiredboot flag set - rebooting to wired/log-only (no AP)"
	reboot_hu
	exit 0
fi

if [ -f "$usb_root/wireless" ]; then
	rm -f /rw_data/om/iap2/wiredboot
	mv "$usb_root/wireless" "$usb_root/wireless.done" 2>/dev/null
	log "wiredboot flag removed - rebooting to AP"
	reboot_hu
	exit 0
fi

if [ ! -f /rw_data/om/iap2/autostart ] && [ -f "$usb_root/payload.wifi.sh" ]; then
	log "no marker, autostart off - resetting the wifi boot guard, handing over to payload.wifi.sh"
	rm -rf /tmp/sinon-wifi-client 2>/dev/null
	exec /bin/sh "$usb_root/payload.wifi.sh" "$usb_root"
fi
log "no marker (disable-ap / enable-ap) - nothing to do"
