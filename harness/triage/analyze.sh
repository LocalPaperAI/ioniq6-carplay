#!/bin/sh
# Inspect the collected core with gdb inside a throwaway container.
set -eu
HU=${HU:-$HOME/dev/ioniq6/hu-rootfs}
OUT=$(cd "$(dirname "$0")" && pwd)
CORE=$(ls "$OUT"/core.* 2>/dev/null | head -1)
[ -n "$CORE" ] || { echo "no core in $OUT"; exit 1; }
docker run --rm -i --platform linux/amd64 -v "$HU:/hu:ro" -v "$OUT:/out:ro" --entrypoint sh hu-bench -s <<EOS
set -u
apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq gdb >/dev/null 2>&1 || { echo "gdb install FAILED"; exit 1; }
LP=/hu/app/lib:/hu/usr/lib:/hu/lib:/hu/lib64:/hu/usr/lib/x86_64-linux-gnu
gdb --batch -q -nx \
  -ex 'set pagination off' \
  -ex 'info files' \
  -ex 'info registers' \
  -ex 'x/12i \$pc-32' \
  -ex 'bt' \
  -ex 'thread apply all bt' \
  -ex 'info sharedlibrary' \
  /hu/lib/ld-linux-x86-64.so.2 /out/$(basename "$CORE") 2>&1 | head -200
EOS
