#!/bin/bash
# Builds the trip-cpr bundle: the receiver (static musl), its native helpers (against the unit's
# glibc 2.25 and libraries) and cpr_on.sh / cpr_status.sh / cpr_off.sh, into ../owner-menu/trip-cpr.
#   ROOTFS=<firmware rootfs> (default ~/ioniq5-fw/rootfs)   TRIP=<out dir> (default ../owner-menu/trip-cpr)
set -eu
D=$(cd "$(dirname "$0")" && pwd)
RF=${ROOTFS:-$HOME/ioniq5-fw/rootfs}
TRIP=${TRIP:-$D/../owner-menu/trip-cpr}
export PATH=$HOME/.cargo/bin:$PATH
mkdir -p "$TRIP" "$D/out"

(cd "$D/receiver" && cargo test --release 2>&1 | grep -E "^test result|FAILED|panicked" && cargo build --release --target x86_64-unknown-linux-musl 2>&1 | tail -1)
cp "$D/receiver/target/x86_64-unknown-linux-musl/release/cpr" "$D/out/cpr"

# native helpers: the unit's crt files, libc and libraries; no host glibc symbols newer than 2.25
native(){ # out src libs...
  local out=$1 src=$2; shift 2
  gcc -O2 -Wall -Wno-unused-parameter -no-pie -fno-pie -nostdlib -fno-stack-protector -U_FORTIFY_SOURCE -o "$D/out/$out" "$D/native/$src" \
    -Wl,--dynamic-linker=/lib/ld-linux-x86-64.so.2 -Wl,-rpath-link,"$RF/usr/lib:$RF/lib:$RF/app/lib" -Wl,--no-as-needed \
    "$RF/usr/lib/crt1.o" "$RF/usr/lib/crti.o" "$RF/lib/libc.so.6" "$RF/usr/lib/libc_nonshared.a" "$RF/lib/ld-2.25.so" \
    "$@" "$RF/usr/lib/crtn.o" "$(gcc -print-libgcc-file-name)" 2>&1 | grep -v -E "libffi|dynsym local" || true
  local bad
  bad=$(objdump -T "$D/out/$out" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | awk -F_ '{split($2,v,"."); if (v[1]>2 || (v[1]==2 && v[2]>25)) print}')
  [ -z "$bad" ] || { echo "$out: symbol versions newer than glibc 2.25: $bad" >&2; exit 1; }
}
native cpr_wm cpr_wm.c "$RF/usr/lib/libivi-window-manager-api.so.1"
native cpr_mdns cpr_mdns.c -L"$RF/app/lib" -ldns_sd
native cpr_surf cpr_surf.c "$RF/usr/lib/libwayland-client.so.0" "$RF/usr/lib/libwayland-ivi.so.0" "$RF/usr/lib/libivi-window-manager-api.so.1"
for b in cpr_wm cpr_mdns cpr_surf; do
  readelf -d "$D/out/$b" | grep NEEDED | grep -q /home && { echo "$b needs a host path" >&2; exit 1; }
done
readelf -lW "$D/out/cpr" | grep -q INTERP && { echo "cpr needs an interpreter" >&2; exit 1; }
readelf -d "$D/out/cpr" | grep -q NEEDED && { echo "cpr needs shared libraries" >&2; exit 1; }

S1=$(sha256sum "$D/out/cpr" | cut -d' ' -f1); S2=$(sha256sum "$D/out/cpr_wm" | cut -d' ' -f1); S3=$(sha256sum "$D/out/cpr_mdns" | cut -d' ' -f1)
for mode in on status off; do
  f=$TRIP/cpr_$mode.sh
  sed -e "s/@@MODE@@/$mode/" -e "s/@@SHA_CPR@@/$S1/" -e "s/@@SHA_WM@@/$S2/" -e "s/@@SHA_MDNS@@/$S3/" "$D/scripts/cpr.sh.in" > "$f"
  "$RF/lib/ld-2.25.so" --library-path "$RF/lib:$RF/usr/lib" "$RF/bin/bash" -n "$f"
  "$RF/lib/ld-2.25.so" --library-path "$RF/lib:$RF/usr/lib" "$RF/bin/busybox" sh -n "$f"
done
for f in "$D/scripts/cpr_audiocap.sh"; do   # plain scripts, no build step
  "$RF/lib/ld-2.25.so" --library-path "$RF/lib:$RF/usr/lib" "$RF/bin/bash" -n "$f"
  "$RF/lib/ld-2.25.so" --library-path "$RF/lib:$RF/usr/lib" "$RF/bin/busybox" sh -n "$f"
  cp "$f" "$TRIP/"
done
cp "$D/out/cpr" "$D/out/cpr_wm" "$D/out/cpr_mdns" "$TRIP/"
echo "trip-cpr: cpr ${S1:0:16} ($(stat -c %s "$D/out/cpr") B), cpr_wm ${S2:0:16}, cpr_mdns ${S3:0:16}"
(cd "$TRIP" && sha256sum cpr_on.sh cpr_status.sh cpr_off.sh cpr_audiocap.sh | cut -c1-16,65-)
