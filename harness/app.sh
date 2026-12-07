#!/bin/sh
# Run a unit binary in the bench with the unit's loader and libs:
#   ./app.sh /app/bin/AppHomeScreen
set -eu
[ $# -ge 1 ] || { echo "usage: $0 /app/bin/<app> [args]" >&2; exit 2; }
docker exec -i -e QT_QPA_PLATFORM=wayland -e WAYLAND_DISPLAY=wayland-0 -e HOME=/tmp hu-bench sh -c '
	export XDG_RUNTIME_DIR=/tmp/xdg DBUS_SESSION_BUS_ADDRESS=$(cat /tmp/session.addr)
	export QT_PLUGIN_PATH=/hu/usr/lib/qt5/plugins
	LP=/hu/app/lib:/hu/usr/lib:/hu/lib:/hu/lib64:/hu/usr/lib/x86_64-linux-gnu
	exec /hu/lib/ld-linux-x86-64.so.2 --library-path "$LP" "$@"' sh "$@"
