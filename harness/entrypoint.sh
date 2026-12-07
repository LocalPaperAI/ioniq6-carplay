#!/bin/sh
# Bring up the two buses, the micom stand-in and the unit's own weston (headless, pixman).
set -u
mkdir -p /run/dbus /tmp/xdg && chmod 700 /tmp/xdg
[ -S /run/dbus/system_bus_socket ] || dbus-daemon --system --fork
DBUS_SESSION_BUS_ADDRESS=$(dbus-daemon --session --fork --print-address)
export DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR=/tmp/xdg
echo "$DBUS_SESSION_BUS_ADDRESS" > /tmp/session.addr
python3 /opt/stub/micom-stub.py > /tmp/micom-stub.log 2>&1 &
export LD_LIBRARY_PATH=/hu/app/lib:/hu/usr/lib:/hu/lib:/hu/lib64
/hu/lib/ld-linux-x86-64.so.2 --library-path "$LD_LIBRARY_PATH" \
    /hu/usr/bin/weston --backend=headless-backend.so --use-pixman --socket=wayland-0 \
    --width="${W:-1280}" --height="${H:-480}" --idle-time=0 -v > /tmp/weston.log 2>&1 &
exec sleep infinity
