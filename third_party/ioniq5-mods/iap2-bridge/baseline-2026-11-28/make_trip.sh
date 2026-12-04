#!/bin/bash
# Build everything the car needs and stage it in owner-menu/trip/ (the USB payload):
#   iap2bt (static musl), libcpaac.so (media audio shim), iap2_bridge.sh + _status + _off (patch bytes inlined).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
TRIP=${TRIP:-$D/../owner-menu/trip}     # TRIP=... stages a test bundle elsewhere
STOCK=${VBTD_STOCK:-$D/../firmware-inputs/app/bin/vbtd-51}   # self-contained; override with $VBTD_STOCK
export PATH=$HOME/.cargo/bin:$PATH

(cd "$D" && cargo build --release --target x86_64-unknown-linux-musl)
mkdir -p "$D/out"
python3 -I "$D/patch/mkpatch.py" "$STOCK" "$D/out/vbtd-51.patched" "$D/out/vbtd_patch.inc"
# media audio shim: built against + desk-tested with the unit's own glibc/GStreamer (firmware rootfs)
ROOTFS=${ROOTFS:-$HOME/ioniq5-fw/rootfs}; export ROOTFS
[ -x "$ROOTFS/lib/ld-2.25.so" ] || { echo "need the firmware rootfs for libcpaac.so (ROOTFS=$ROOTFS)" >&2; exit 1; }
"$D/cpaac/build.sh"
if [ -z "${SKIP_CPAAC_TEST:-}" ]; then
  t=$("$D/cpaac/test/run.sh" 2>&1) || { echo "$t" | grep -E '^(FAIL|FAILED)' >&2; echo "libcpaac desk test FAILED" >&2; exit 1; }
  echo "$t" | grep -E '^PASSED|kill switch'
fi
# the shim NEEDs this copy of the genuine framework by absolute path (cpaac/build.sh FRAMEWORK)
real=$(readelf -dW "$D/out/libcpaac.so" | sed -n 's/.*NEEDED.*\[\(\/[^]]*\)\].*/\1/p')
[ -n "$real" ] || { echo "libcpaac.so has no absolute framework dependency" >&2; exit 1; }
{ echo "CPAAC_SHA=$(sha256sum "$D/out/libcpaac.so" | cut -d' ' -f1)"
  echo "CPAAC_FW_SHA=$(sha256sum "$ROOTFS/app/lib/libCarPlayAppFramework.so" | cut -d' ' -f1)"
  echo "CPAAC_REAL=$real"; } > "$D/out/cpaac.inc"
python3 -I - "$D/car/iap2_bridge.sh.in" "$D/out/vbtd_patch.inc" "$D/out/cpaac.inc" "$D/out/iap2_bridge.sh" <<'PY'
import sys
tpl, inc, cpinc, out = sys.argv[1:5]
s = open(tpl).read().replace("@@PATCH_INC@@", open(inc).read().rstrip("\n"))
s = s.replace("@@CPAAC_INC@@", open(cpinc).read().rstrip("\n"))
open(out, "w").write(s)
PY
dash -n "$D/out/iap2_bridge.sh"
busybox sh -n "$D/out/iap2_bridge.sh"
bash -n "$D/out/iap2_bridge.sh"
# The car runs the script with ITS shells: /bin/sh -> GNU bash 3.2.57, tools from BusyBox 1.23.2 -
# both accept/reject things the host's don't (run 21 never started: bash 3.2 parse error).
FW=${ROOTFS:-$HOME/ioniq5-fw/rootfs}
if [ -x "$FW/lib/ld-2.25.so" ]; then
  fwsh(){ "$FW/lib/ld-2.25.so" --library-path "$FW/lib:$FW/usr/lib" "$@"; }
  fwsh "$FW/bin/bash" -n "$D/out/iap2_bridge.sh" && fwsh "$FW/bin/busybox" sh -n "$D/out/iap2_bridge.sh" || { echo "!! the car's own shells reject iap2_bridge.sh" >&2; exit 1; }
else echo "!! no firmware rootfs at $FW - the car's own shells were NOT checked" >&2
fi

mkdir -p "$TRIP"; rm -f "${TRIP:?}"/*
cp "$D/target/x86_64-unknown-linux-musl/release/iap2bt" "$TRIP/iap2bt"
cp "$D/out/libcpaac.so" "$TRIP/libcpaac.so"
for n in iap2_bridge.sh iap2_bridge_status.sh iap2_bridge_off.sh iap2_bridge_wired.sh; do cp "$D/out/iap2_bridge.sh" "$TRIP/$n"; done
ls -l "$TRIP"
