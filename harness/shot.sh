#!/bin/sh
# Capture the compositor's framebuffer to a PNG on the host: ./shot.sh out.png
set -eu
OUT=${1:-shot.png}
docker exec hu-bench sh -c 'export XDG_RUNTIME_DIR=/tmp/xdg WAYLAND_DISPLAY=wayland-0; /usr/libexec/weston-screenshooter /tmp/shot.png' || true
docker cp hu-bench:/tmp/shot.png "$OUT" && echo "wrote $OUT"
