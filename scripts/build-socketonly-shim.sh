#!/bin/sh
# Build a socket-hook-only libcpaac (no ALSA hooks) for the iAP2Service capture.
# The ALSA hooks added for the output diagnostics killed CarPlay at playback start when the
# shim was active; this variant keeps the audio fix + iAP2Service logging only.
#
# Needs: zig, the ioniq5-mods cpaac source, opus, the unit's libCarPlayAppFramework.so,
#        glibc 2.25 libs (LIBS). Override paths with CPAAC_SRC/OPUS/FW/LIBS/OUT.
set -eu
D=$(cd "$(dirname "$0")" && pwd)
B=${BRIDGE_BUILD:-$HOME/dev/ioniq6/build/iap2-bridge}
SRC=${CPAAC_SRC:-/tmp/mods/ioniq5-mods-share/iap2-bridge/cpaac/cpaac.c}
OPUS=${OPUS:-/tmp/mods/ioniq5-mods-share/iap2-bridge/third_party/opus-1.6.1}
FW=${FW:-$B/unit/libCarPlayAppFramework.so}
LIBS=${LIBS:-/tmp/labengine/lib}
OUT=${OUT:-/tmp/cpaac-sock}
WORK=$OUT/src
[ -s "$B/build_cpaac_zig.sh" ] || { echo "missing $B/build_cpaac_zig.sh" >&2; exit 1; }
for f in "$SRC" "$FW"; do [ -s "$f" ] || { echo "missing $f" >&2; exit 1; }; done
[ -d "$OPUS" ] || { echo "missing opus dir $OPUS" >&2; exit 1; }
mkdir -p "$WORK"
awk '
  /\/\* ALSA \(libasound/ { skip=1 }
  /__attribute__\(\(constructor\)\)/ { skip=0 }
  !skip
' "$SRC" > "$WORK/cpaac.c"
grep -q 'snd_pcm_mmap_writei' "$WORK/cpaac.c" && { echo "ALSA hooks still present" >&2; exit 1; }
# keep more socket messages for the wired capture (default cap 300)
sed 's/g_iap2_msgs < 300/g_iap2_msgs < 2000/' "$WORK/cpaac.c" > "$WORK/cpaac.new" && mv "$WORK/cpaac.new" "$WORK/cpaac.c"
FW="$FW" LIBS="$LIBS" OPUS="$OPUS" SRC="$WORK" OUT="$OUT" bash "$B/build_cpaac_zig.sh"
sha=$(shasum -a 256 "$OUT/libcpaac.so" | cut -d' ' -f1)
fsha=$(shasum -a 256 "$FW" | cut -d' ' -f1)
printf 'CPAAC_SHA=%s\nCPAAC_FW_SHA=%s\nCPAAC_REAL=/rw_data/om/a/libCarPlayAppFramework.real.so\n' "$sha" "$fsha" > "$OUT/cpaac.inc"
echo "socket-only shim: $OUT/libcpaac.so"
echo "sha256: $sha"
echo "bundle: CPINC=$OUT/cpaac.inc make_bundle.sh   (restore the audio bundle afterwards)"
