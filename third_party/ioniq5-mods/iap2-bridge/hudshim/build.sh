#!/bin/bash
# Build libhudshim.so for the head unit (see hudshim.c), LINKED against the unit's own glibc 2.25 like
# libcpaac.so, and render the Run-from-USB scripts hud_shim.sh / hud_shim_off.sh with it embedded.
# Its dependency on the genuine libdlt is an ABSOLUTE path to a copy (a stub with that SONAME).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
RF=${ROOTFS:-$HOME/ioniq5-fw/rootfs}
OUT=${OUT:-$D/../out}
DLT=libdlt.so.2.17.0
REAL=/rw_data/om/mm/libdlt.real.so
mkdir -p "$OUT"
echo 'void hudshim_dlt_stub(void) {}' > "$OUT/dltstub.c"
gcc -shared -fPIC -nostdlib -Wl,-soname,"$REAL" -o "$OUT/dltstub.so" "$OUT/dltstub.c"
gcc -shared -fPIC -O2 -Wall -Wextra -fno-stack-protector -U_FORTIFY_SOURCE -fvisibility=hidden -nostdlib \
  -Wl,--no-as-needed -Wl,-soname,libdlt.so.2 -Wl,-z,now -Wl,--no-undefined -o "$OUT/libhudshim.so" "$D/hudshim.c" \
  "$OUT/dltstub.so" "$RF/lib/libc.so.6" "$RF/lib/libdl.so.2" "$(gcc -print-libgcc-file-name)"
rm -f "$OUT/dltstub.c" "$OUT/dltstub.so"
bad=$(objdump -T "$OUT/libhudshim.so" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | awk -F_ '{split($2,v,"."); if (v[1]>2 || (v[1]==2 && v[2]>25)) print}')
[ -z "$bad" ] || { echo "symbol versions newer than glibc 2.25: $bad" >&2; exit 1; }
exp=$(nm -D --defined-only "$OUT/libhudshim.so" | awk '{print $3}' | sort | tr '\n' ' ')
[ "$exp" = "hudshim_filter write " ] || { echo "unexpected exports: $exp" >&2; exit 1; }
readelf -dW "$OUT/libhudshim.so" | grep -E 'NEEDED|SONAME'
SHA=$(sha256sum "$OUT/libhudshim.so" | cut -d' ' -f1)
DSHA=$(sha256sum "$RF/usr/lib/$DLT" | cut -d' ' -f1)
for mode in on off; do
  f=$OUT/hud_shim.sh; [ $mode = off ] && f=$OUT/hud_shim_off.sh
  { sed -e "s/@@MODE@@/$mode/" -e "s/@@SHA@@/$SHA/" -e "s/@@DLT_SHA@@/$DSHA/" -e "s|@@REAL@@|$REAL|" -e "s/@@DLT@@/$DLT/" "$D/hud_shim.sh.in"
    echo "payload(){"
    if [ $mode = on ]; then echo "base64 -d <<'OM_SHIM_EOF'"; base64 -w 76 "$OUT/libhudshim.so"; echo "OM_SHIM_EOF"; else echo "return 1"; fi
    echo "}"; echo "main"; } > "$f"
  F=$RF; "$F/lib/ld-2.25.so" --library-path "$F/lib:$F/usr/lib" "$F/bin/bash" -n "$f"
  "$F/lib/ld-2.25.so" --library-path "$F/lib:$F/usr/lib" "$F/bin/busybox" sh -n "$f"
done
echo "libhudshim.so $SHA"; sha256sum "$OUT/hud_shim.sh" "$OUT/hud_shim_off.sh" | cut -c1-16,65-
