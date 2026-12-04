#!/bin/bash
# Build libcpaac.so for the head unit: compiled on the host, LINKED against the unit's own glibc 2.25
# (firmware rootfs), so no symbol version newer than the unit's is referenced (checked below).
# On the unit it is bind-mounted over /app/lib/libCarPlayAppFramework.so, which AppProjection reaches
# through the trusted /usr/lib symlink even in secure-execution mode (it runs AT_SECURE=1, so
# LD_LIBRARY_PATH/LD_PRELOAD are of no use); its own dependency on the real framework is therefore
# an ABSOLUTE path to a copy of the genuine file: we link against a stub whose SONAME is that path.
# FRAMEWORK= overrides it (the desk test points it into the firmware rootfs).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
RF=${ROOTFS:-$HOME/ioniq5-fw/rootfs}
OUT=${OUT:-$D/../out}
FRAMEWORK=${FRAMEWORK:-/rw_data/om/a/libCarPlayAppFramework.real.so}
mkdir -p "$OUT"
LIBS=("$RF/lib/libc.so.6" "$RF/lib/libdl.so.2" "$RF/lib/libpthread.so.0" "$RF/lib/libm.so.6")
# libopus (the microphone's Opus encoder; the unit has none), compiled in from the release source in
# third_party (opus-1.6.1.tar.gz from downloads.xiph.org, sha256 6ffcb593...a1 as in its SHA256SUMS):
# floating point, plain C (no RTCD/SSE4 paths), no DNN parts; symbols hidden inside libcpaac.so
OPUS=${OPUS:-$D/../third_party/opus-1.6.1}
OPUSOBJ="$OUT/opus-obj"
rm -rf "$OPUSOBJ"; mkdir -p "$OPUSOBJ"
OPUS_SRCS=$(cd "$OPUS" && printf 'include celt_sources.mk\ninclude silk_sources.mk\ninclude opus_sources.mk\nall:\n\t@echo $(CELT_SOURCES) $(SILK_SOURCES) $(SILK_SOURCES_FLOAT) $(OPUS_SOURCES) $(OPUS_SOURCES_FLOAT)\n' | make -s -f - all)
OPUS_VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$OPUS/package_version")
OPUS_CFLAGS=(-std=gnu99 -O2 -fPIC -fvisibility=hidden -fno-stack-protector -U_FORTIFY_SOURCE -DOPUS_BUILD -DUSE_ALLOCA
  -DHAVE_LRINTF -DHAVE_LRINT "-DPACKAGE_VERSION=\"$OPUS_VER\"" -DOPUS_EXPORT=
  -I"$OPUS/include" -I"$OPUS/celt" -I"$OPUS/silk" -I"$OPUS/silk/float")
export OPUS OPUSOBJ
printf '%s\n' $OPUS_SRCS | xargs -P "$(nproc)" -I{} sh -c 'gcc "$@" -c "$OPUS/{}" -o "$OPUSOBJ/$(echo {} | tr / _).o"' sh "${OPUS_CFLAGS[@]}"
[ "$(ls "$OPUSOBJ" | wc -l)" = "$(echo $OPUS_SRCS | wc -w)" ] || { echo "libopus: not every file compiled" >&2; exit 1; }
echo 'void cpaac_framework_stub(void) {}' > "$OUT/fwstub.c"
gcc -shared -fPIC -nostdlib -Wl,-soname,"$FRAMEWORK" -o "$OUT/fwstub.so" "$OUT/fwstub.c"
gcc ${CFLAGS:-} -shared -fPIC -O2 -Wall -Wextra -Wno-unused-parameter -fno-stack-protector -U_FORTIFY_SOURCE \
  -fvisibility=hidden -nostdlib -Wl,--no-as-needed -Wl,-soname,libcpaac.so -Wl,-z,now -Wl,--no-undefined \
  -I"$OPUS/include" -o "$OUT/libcpaac.so" "$D/cpaac.c" "$OPUSOBJ"/*.o "${LIBS[@]}" "$OUT/fwstub.so" "$(gcc -print-libgcc-file-name)"
rm -rf "$OUT/fwstub.c" "$OUT/fwstub.so" "$OPUSOBJ"
nm -D --defined-only "$OUT/libcpaac.so" | grep -q ' opus_' && { echo "libopus symbols exported" >&2; exit 1; }
# every versioned import must exist in glibc 2.25
bad=$(objdump -T "$OUT/libcpaac.so" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | awk -F_ '{split($2,v,"."); if (v[1]>2 || (v[1]==2 && v[2]>25)) print}')
[ -z "$bad" ] || { echo "symbol versions newer than glibc 2.25: $bad" >&2; exit 1; }
readelf -dW "$OUT/libcpaac.so" | grep -E 'NEEDED|SONAME'
readelf -dW "$OUT/libcpaac.so" | grep -qF "NEEDED)             Shared library: [$FRAMEWORK]" \
  || { echo "$FRAMEWORK not NEEDED" >&2; exit 1; }
echo "built $OUT/libcpaac.so ($(stat -c %s "$OUT/libcpaac.so") B, sha $(sha256sum "$OUT/libcpaac.so" | cut -c1-16))"
