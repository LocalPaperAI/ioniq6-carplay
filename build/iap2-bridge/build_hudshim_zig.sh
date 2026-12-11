#!/bin/bash
# build_hudshim_zig.sh - cross-build libhudshim.so for Gen5W_L (glibc 2.25) with zig cc.
#
# Usage:
#   LIBS=unitlibs OUT=out ./build_hudshim_zig.sh
#
# Links against a stub SONAME (/rw_data/om/mm/libdlt.real.so) plus the unit's glibc 2.25
# libc.so.6 and libdl.so.2. Exports ONLY `hudshim_filter` and `write`.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
SRC=${SRC:-$D/../../third_party/ioniq5-mods/iap2-bridge/hudshim/hudshim.c}
LIBS=${LIBS:-$D/unitlibs}
OUT=${OUT:-$D/out}
DLT_SONAME=${DLT_SONAME:-/rw_data/om/mm/libdlt.real.so}
DLT_SHA=${DLT_SHA:-f40763fb5019fe36bc2f42dc3c706e690776ee0fcb199d7bb012943986f02325}
ZIG=${ZIG:-zig}
TGT=x86_64-linux-gnu.2.25
CC="$ZIG cc -target $TGT"

find_llvm_tool() {
  local name="$1"
  if command -v "$name" >/dev/null 2>&1; then command -v "$name"; return; fi
  local d
  for d in /opt/homebrew/opt/llvm/bin /opt/homebrew/opt/llvm@*/bin /usr/local/opt/llvm/bin /usr/local/opt/llvm@*/bin; do
    if [ -x "$d/$name" ]; then echo "$d/$name"; return; fi
  done
  echo "missing $name (install llvm or set ${name^^})" >&2
  exit 1
}

NM=${NM:-$(find_llvm_tool llvm-nm)}
READELF=${READELF:-$(find_llvm_tool llvm-readelf)}
OBJDUMP=${OBJDUMP:-$(find_llvm_tool llvm-objdump)}

for f in libc.so.6 libdl.so.2; do
  [ -s "$LIBS/$f" ] || { echo "missing $LIBS/$f" >&2; exit 1; }
done
[ -s "$SRC" ] || { echo "missing $SRC" >&2; exit 1; }

mkdir -p "$OUT"
echo 'void hudshim_dlt_stub(void) {}' > "$OUT/dltstub.c"
$CC -shared -fPIC -nostdlib -Wl,-soname,"$DLT_SONAME" -o "$OUT/dltstub.so" "$OUT/dltstub.c"

$CC -c -fPIC -O2 -Wall -Wextra -fno-stack-protector -U_FORTIFY_SOURCE \
  -fvisibility=hidden -o "$OUT/hudshim.o" "$SRC"

$CC -shared -fPIC -nostdlib \
  -Wl,--no-as-needed -Wl,-soname,libdlt.so.2 -Wl,-z,now -Wl,--no-undefined \
  -o "$OUT/libhudshim.so" "$OUT/hudshim.o" \
  "$OUT/dltstub.so" "$LIBS/libc.so.6" "$LIBS/libdl.so.2"

rm -f "$OUT/dltstub.c" "$OUT/dltstub.so" "$OUT/hudshim.o"

bad=$("$OBJDUMP" -T "$OUT/libhudshim.so" | grep -oE 'GLIBC_[0-9.]+' | sort -u | awk -F_ '{split($2,v,"."); if (v[1]>2 || (v[1]==2 && v[2]>25)) print}' || true)
[ -z "$bad" ] || { echo "symbol versions newer than glibc 2.25: $bad" >&2; exit 1; }

exp=$("$NM" -D --defined-only "$OUT/libhudshim.so" | awk '{print $3}' | sort | tr '\n' ' ')
[ "$exp" = "hudshim_filter write " ] || { echo "unexpected exports: [$exp]" >&2; exit 1; }

"$READELF" -dW "$OUT/libhudshim.so" | grep -E 'NEEDED|SONAME'

SHA=$(shasum -a 256 "$OUT/libhudshim.so" | cut -d' ' -f1)
cat > "$OUT/hudshim.inc" <<EOF
HUDSHIM_SHA=$SHA
HUDSHIM_DLT_SHA=$DLT_SHA
HUDSHIM_REAL=$DLT_SONAME
EOF
echo "built $OUT/libhudshim.so ($(wc -c < "$OUT/libhudshim.so" | tr -d ' ') B, sha ${SHA:0:16})"
