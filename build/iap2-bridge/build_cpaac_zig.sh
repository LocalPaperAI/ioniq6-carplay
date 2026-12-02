#!/bin/bash
# build_cpaac_zig.sh — cross-build libcpaac.so for Gen5W (glibc 2.25) on macOS with zig cc.
#
# The real build MUST use the head unit's own libCarPlayAppFramework.so (copy it here first):
#   FW=/path/libCarPlayAppFramework.so LIBS=/path/to/glibc-2.25/lib OUT=out ./build_cpaac_zig.sh
# FW is only used for the ABI (any build of the framework links); the runtime NEEDED name is
# FW_SONAME (default: the path the bridge script expects on the unit).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
SRC=${SRC:-/tmp/mods/ioniq5-mods-share/iap2-bridge/cpaac}
OPUS=${OPUS:-/tmp/mods/ioniq5-mods-share/iap2-bridge/third_party/opus-1.6.1}
FW=${FW:?set FW to the unit libCarPlayAppFramework.so}
LIBS=${LIBS:-/tmp/labengine/lib}
OUT=${OUT:-$D/out}
FW_SONAME=${FW_SONAME:-/rw_data/om/a/libCarPlayAppFramework.real.so}
ZIG=zig
TGT=x86_64-linux-gnu.2.25
CC="$ZIG cc -target $TGT"
NM=/opt/homebrew/opt/llvm@22/bin/llvm-nm
READELF=/opt/homebrew/opt/llvm@22/bin/llvm-readelf
OBJDUMP=/opt/homebrew/opt/llvm@22/bin/llvm-objdump

for f in libc.so.6 libdl.so.2 libpthread.so.0 libm.so.6; do
  [ -s "$LIBS/$f" ] || { echo "missing $LIBS/$f" >&2; exit 1; }
done
[ -s "$FW" ] || { echo "missing framework $FW" >&2; exit 1; }

mkdir -p "$OUT"; OBJ="$OUT/opus-obj"; rm -rf "$OBJ"; mkdir -p "$OBJ"
JOBS=${JOBS:-$(sysctl -n hw.ncpu)}

OPUS_SRCS=$(cd "$OPUS" && printf 'include celt_sources.mk\ninclude silk_sources.mk\ninclude opus_sources.mk\nall:\n\t@echo $(CELT_SOURCES) $(SILK_SOURCES) $(SILK_SOURCES_FLOAT) $(OPUS_SOURCES) $(OPUS_SOURCES_FLOAT)\n' | make -s -f - all)
OPUS_VER=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$OPUS/package_version")
OPUS_CFLAGS=(-std=gnu99 -O2 -fPIC -fvisibility=hidden -fno-stack-protector -U_FORTIFY_SOURCE -DOPUS_BUILD -DUSE_ALLOCA
  -DHAVE_LRINTF -DHAVE_LRINT "-DPACKAGE_VERSION=\"$OPUS_VER\"" -DOPUS_EXPORT=
  -I"$OPUS/include" -I"$OPUS/celt" -I"$OPUS/silk" -I"$OPUS/silk/float")
echo "opus: $(echo $OPUS_SRCS | wc -w) files, $JOBS jobs"
export OPUS OBJ
i=0
for s in $OPUS_SRCS; do
  $CC -c "$OPUS/$s" -o "$OBJ/$(echo "$s" | tr / _).o" "${OPUS_CFLAGS[@]}" &
  i=$((i+1)); [ $((i % JOBS)) -eq 0 ] && wait
done
wait
[ "$(ls "$OBJ" | wc -l)" = "$(echo $OPUS_SRCS | wc -w)" ] || { echo "opus: incomplete build" >&2; exit 1; }

echo 'void cpaac_framework_stub(void) {}' > "$OUT/fwstub.c"
$CC -shared -fPIC -nostdlib -Wl,-soname,"$FW_SONAME" -o "$OUT/fwstub.so" "$OUT/fwstub.c"

LIBS_ABS=("$LIBS/libc.so.6" "$LIBS/libdl.so.2" "$LIBS/libpthread.so.0" "$LIBS/libm.so.6")
[ -s "$LIBS/libgcc_s.so.1" ] && LIBS_ABS+=("$LIBS/libgcc_s.so.1")

$CC -c -fPIC -O2 -Wall -Wextra -Wno-unused-parameter -fno-stack-protector -U_FORTIFY_SOURCE \
  -fvisibility=hidden -I"$OPUS/include" -o "$OUT/cpaac.o" "$SRC/cpaac.c"
$CC -shared -fPIC -nostdlib -Wl,--no-as-needed -Wl,-soname,libcpaac.so -Wl,-z,now -Wl,--no-undefined \
  -o "$OUT/libcpaac.so" "$OUT/cpaac.o" "$OBJ"/*.o "${LIBS_ABS[@]}" "$OUT/fwstub.so"
rm -rf "$OUT/fwstub.c" "$OUT/fwstub.so" "$OBJ" "$OUT/cpaac.o"

"$NM" -D --defined-only "$OUT/libcpaac.so" | grep -q ' opus_' && { echo "libopus symbols exported" >&2; exit 1; }
bad=$("$OBJDUMP" -T "$OUT/libcpaac.so" | grep -oE 'GLIBC_[0-9.]+' | sort -uV | awk -F_ '{split($2,v,"."); if (v[1]>2 || (v[1]==2 && v[2]>25)) print}')
[ -z "$bad" ] || { echo "symbol versions newer than glibc 2.25: $bad" >&2; exit 1; }
"$READELF" -dW "$OUT/libcpaac.so" | grep -qF "Shared library: [$FW_SONAME]" || { echo "$FW_SONAME not NEEDED" >&2; exit 1; }
echo "built $OUT/libcpaac.so ($(stat -f %z "$OUT/libcpaac.so") B, sha $(shasum -a 256 "$OUT/libcpaac.so" | cut -c1-16))"
SHA=$(shasum -a 256 "$OUT/libcpaac.so" | cut -d' ' -f1)
FWSHA=$(shasum -a 256 "$FW" | cut -d' ' -f1)
{ echo "CPAAC_SHA=$SHA"; echo "CPAAC_FW_SHA=$FWSHA"; echo "CPAAC_REAL=$FW_SONAME"; } > "$OUT/cpaac.inc"
cat "$OUT/cpaac.inc"
