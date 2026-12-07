#!/bin/sh
# Build and start the bench container. HU=~/dev/ioniq6/hu-rootfs by default.
set -eu
cd "$(dirname "$0")"
HU=${HU:-$HOME/dev/ioniq6/hu-rootfs}
docker build -q -t hu-bench . >/dev/null
docker rm -f hu-bench >/dev/null 2>&1 || true
docker run -d --name hu-bench --platform linux/amd64 -v "$HU:/hu:ro" -e W=${W:-1280} -e H=${H:-480} hu-bench >/dev/null
sleep 3
docker exec hu-bench sh -c 'cat /tmp/session.addr; tail -3 /tmp/weston.log; tail -3 /tmp/micom-stub.log' || true
