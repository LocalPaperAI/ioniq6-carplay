#!/bin/bash
# Build everything the car needs and stage it in owner-menu/trip/ (the USB payload):
#   iap2bt (static musl), iap2_bridge.sh + _status + _off (patch bytes inlined).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
TRIP=${TRIP:-$D/../owner-menu/trip}     # TRIP=... stages a test bundle elsewhere
STOCK=${VBTD_STOCK:-$HOME/ioniq5-fw/rootfs/app/bin/vbtd-51}
export PATH=$HOME/.cargo/bin:$PATH

(cd "$D" && cargo build --release --target x86_64-unknown-linux-musl)
mkdir -p "$D/out"
python3 -I "$D/patch/mkpatch.py" "$STOCK" "$D/out/vbtd-51.patched" "$D/out/vbtd_patch.inc"
python3 -I - "$D/car/iap2_bridge.sh.in" "$D/out/vbtd_patch.inc" "$D/out/iap2_bridge.sh" <<'PY'
import sys
tpl, inc, out = sys.argv[1:4]
s = open(tpl).read().replace("@@PATCH_INC@@", open(inc).read().rstrip("\n"))
open(out, "w").write(s)
PY
dash -n "$D/out/iap2_bridge.sh"
busybox sh -n "$D/out/iap2_bridge.sh"

mkdir -p "$TRIP"; rm -f "${TRIP:?}"/*
cp "$D/target/x86_64-unknown-linux-musl/release/iap2bt" "$TRIP/iap2bt"
for n in iap2_bridge.sh iap2_bridge_status.sh iap2_bridge_off.sh; do cp "$D/out/iap2_bridge.sh" "$TRIP/$n"; done
ls -l "$TRIP"
