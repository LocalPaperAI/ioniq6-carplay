#!/bin/sh
# Buses, the micom stand-in, and the unit's own weston 1.10 (headless, pixman, fullscreen shell).
set -u
mkdir -p /run/dbus /tmp/xdg && chmod 700 /tmp/xdg
mkdir -p /etc/dbus-1/system.d
cat > /etc/dbus-1/system.d/hu-bench.conf <<'EOB'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <policy user="root">
    <allow own="com.lge.car.micom"/>
    <allow send_destination="com.lge.car.micom"/>
    <allow receive_sender="com.lge.car.micom"/>
  </policy>
</busconfig>
EOB
[ -S /run/dbus/system_bus_socket ] || dbus-daemon --system --fork
DBUS_SESSION_BUS_ADDRESS=$(dbus-daemon --session --fork --print-address)
export DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/tmp/xdg
echo "$DBUS_SESSION_BUS_ADDRESS" > /tmp/session.addr

# weston 1.10 execs helpers from absolute paths and loads modules from /usr/lib/weston: point both at
# the unit's tree (read-only at /hu), and wrap the helpers so they run with the unit's loader.
mkdir -p /usr/libexec
ln -sfn /hu/usr/lib/weston /usr/lib/weston
[ -e /usr/share/X11 ] || ln -sfn /hu/usr/share/X11 /usr/share/X11
# fonts and compositor assets the OEM apps/desktop-shell expect at absolute paths
[ -e /etc/fonts ] || ln -sfn /hu/etc/fonts /etc/fonts
[ -e /usr/share/fonts ] || ln -sfn /hu/usr/share/fonts /usr/share/fonts
[ -e /usr/share/weston ] || ln -sfn /hu/usr/share/weston /usr/share/weston
[ -e /usr/share/icons ] || ln -sfn /hu/usr/share/icons /usr/share/icons
for b in weston-desktop-shell weston-screenshooter weston-simple-im weston-keyboard; do
	[ -e /usr/libexec/$b ] && continue
	printf '#!/bin/sh\nexec /hu/lib/ld-linux-x86-64.so.2 --library-path /hu/usr/lib:/hu/lib:/hu/app/lib:/opt/unitlib/usr/lib/x86_64-linux-gnu /hu/usr/libexec/%s "$@"\n' "$b" > /usr/libexec/$b
	chmod +x /usr/libexec/$b
done
ln -sfn /usr/libexec/weston-screenshooter /usr/bin/weston-screenshooter

python3 /opt/stub/micom-stub.py > /tmp/micom-stub.log 2>&1 &

printf '[core]\nshell=desktop-shell.so\n[shell]\nauto-launch=\npanel-color=0xff101010\n' > /tmp/weston.ini
# weston quits when its stdin hits EOF: keep a pipe open for its lifetime.
setsid sh -c "sleep 1000000 | exec /hu/lib/ld-linux-x86-64.so.2 --library-path /hu/usr/lib:/hu/lib:/hu/app/lib \
	/hu/usr/bin/weston --backend=headless-backend.so --use-pixman --socket=wayland-0 \
	--width=${W:-1280} --height=${H:-480} --config=/tmp/weston.ini" > /tmp/weston.log 2>&1 &

exec sleep infinity
