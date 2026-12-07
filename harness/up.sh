#!/bin/sh
# Build and start the bench. HU=~/dev/ioniq6/hu-rootfs by default.
set -eu
cd "$(dirname "$0")"
HU=${HU:-$HOME/dev/ioniq6/hu-rootfs}
DOCKER_DEFAULT_PLATFORM=linux/amd64 docker build -q -t hu-bench . >/dev/null
docker rm -f hu-bench >/dev/null 2>&1 || true
docker run -d --name hu-bench --platform linux/amd64 -v "$HU:/hu:ro" -e W=${W:-1280} -e H=${H:-480} hu-bench >/dev/null
sleep 4
docker exec hu-bench sh -c 'echo "sono vivo: $(pgrep -c weston) weston"; tail -4 /tmp/weston.log; echo "-- micom:"; tail -2 /tmp/micom-stub.log; ls /tmp/xdg' 2>&1 | tail -12
