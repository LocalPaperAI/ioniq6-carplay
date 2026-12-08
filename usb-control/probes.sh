#!/bin/sh
# Optional read-only UI/rootfs/D-Bus reverse-engineering probes for the head unit.
# Sourced by usb-control/payload.sh when present on the stick; not required for CarPlay.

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

if [ -f "$usb_root/probe-live" ]; then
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
					echo "-- $(basename "$t") $(cat "$t/comm" 2>/dev/null) wchan=$(cat "$t/wchan" 2>/dev/null) state=$(cat "$t/stat" 2>/dev/null | cut -d' ' -f3)"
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
	"$BB" sync 2>/dev/null || sync
	mv "$usb_root/probe-live" "$usb_root/probe-live.done" 2>/dev/null
	log "probe-live: done (live/)"
fi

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
	log "capture-settings: recording session+system bus for 100 s"
	: > "$usb_root/collect"
	mv "$usb_root/capture-settings" "$usb_root/capture-settings.done" 2>/dev/null
fi
