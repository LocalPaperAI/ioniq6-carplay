#!/bin/sh
# One-off container reproduction of AppHomeScreen SIGSEGV in the bench.
# Usage: ./repro.sh [gdb|plain|core]
set -eu
MODE=${1:-plain}
HU=${HU:-$HOME/dev/ioniq6/hu-rootfs}
OPTS="--platform linux/amd64"
[ "$MODE" = core ] && OPTS="$OPTS --privileged"
docker run --rm -i $OPTS -v "$HU:/hu:ro" -e MODE="$MODE" --entrypoint sh hu-bench -s <<'EOS'
set -u
/opt/entrypoint.sh >/tmp/entry.log 2>&1 &
sleep 5
export XDG_RUNTIME_DIR=/tmp/xdg DBUS_SESSION_BUS_ADDRESS=$(cat /tmp/session.addr)
export QT_QPA_PLATFORM=wayland WAYLAND_DISPLAY=wayland-0 QT_PLUGIN_PATH=/hu/usr/lib/qt5/plugins
LP=/hu/app/lib:/hu/usr/lib:/hu/lib:/hu/lib64:/hu/usr/lib/x86_64-linux-gnu
case "$MODE" in
gdb)
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq gdb >/dev/null 2>&1 || { echo "gdb install failed"; }
  gdb --batch -ex 'set pagination off' -ex run -ex 'bt' -ex 'info registers' \
      --args /hu/lib/ld-linux-x86-64.so.2 --library-path "$LP" /hu/app/bin/AppHomeScreen 2>&1 | tail -80
  ;;
core)
  ulimit -c unlimited
  echo core > /proc/sys/kernel/core_pattern || echo "core_pattern write FAILED"
  cd /tmp
  /hu/lib/ld-linux-x86-64.so.2 --library-path "$LP" /hu/app/bin/AppHomeScreen > /tmp/app.log 2>&1 || true
  echo "exit=$?"
  ls -la /tmp/core* /core* 2>/dev/null || echo "no core"
  tail -30 /tmp/app.log
  ;;
*)
  /hu/lib/ld-linux-x86-64.so.2 --library-path "$LP" /hu/app/bin/AppHomeScreen > /tmp/app.log 2>&1; echo "exit=$?"
  tail -40 /tmp/app.log
  ;;
esac
EOS
