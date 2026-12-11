#!/bin/bash
# make_bundle.sh — assemble the iap2-bridge bundle for the Gen5W unit.
#
#   ./make_bundle.sh                 # video path (no libcpaac yet)
#   CPINC=.../cpaac.inc ./make_bundle.sh   # after building libcpaac against the unit's framework
#
# Inputs: vbtd51-stock (the unit's own vbtd-51), cave.s, mkpatch_mac.py, the share's template.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
SHARE=${SHARE:-$D/../../third_party/ioniq5-mods/iap2-bridge}
# the repo carries the modified orchestration template; the share is only needed for iap2bt
TPL=${TPL:-$D/../../templates/iap2_bridge.sh.in}
B=$D/bundle
STOCK=$D/vbtd51-stock
SSID=${SSID:-IONIQ6-CarPlay}
PSK_FILE=$D/AP.txt
if [ -s "$PSK_FILE" ]; then PSK=$(cat "$PSK_FILE"); else PSK=$(python3 -c 'import secrets;print(secrets.token_hex(12))'); echo "$PSK" > "$PSK_FILE"; fi

[ -s "$STOCK" ] || { echo "missing $STOCK (the unit's vbtd-51)"; exit 1; }
sha=$(shasum -a 256 "$STOCK" | cut -d' ' -f1)
[ "$sha" = "55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0" ] || { echo "stock vbtd sha mismatch: $sha"; exit 1; }

mkdir -p "$B" "$D/out"
# 1. patched vbtd + blobs
python3 -I "$D/mkpatch_mac.py" "$STOCK" "$D/out/vbtd-51.patched" "$D/out/vbtd_patch.inc" | tail -1
# 2. iap2bt (static musl) — rebuild automatically if missing or older than Rust sources
IAP=$SHARE/target/x86_64-unknown-linux-musl/release/iap2bt
if [ ! -s "$IAP" ] || [ -n "$(find "$SHARE/src" "$SHARE/Cargo.toml" -newer "$IAP" 2>/dev/null | head -1)" ]; then
  echo "building iap2bt..."
  "$D/build_iap2bt.sh" || { echo "iap2bt build failed"; exit 1; }
fi
cp "$IAP" "$B/iap2bt"
# 3. libcpaac (optional)
if [ -n "${CPINC:-}" ] && [ -s "$CPINC" ]; then
  [ "$CPINC" -ef "$D/out/cpaac.inc" ] || cp "$CPINC" "$D/out/cpaac.inc"
  src=$(sed -n 's/^CPAAC_REAL=//p' "$CPINC")
  [ -s "$(dirname "$CPINC")/libcpaac.so" ] && cp "$(dirname "$CPINC")/libcpaac.so" "$B/libcpaac.so"
else
  cat > "$D/out/cpaac.inc" <<'EOF'
# placeholder: libcpaac.so not built for this unit yet (rebuild with the unit's libCarPlayAppFramework.so)
CPAAC_SHA=""
CPAAC_FW_SHA=""
CPAAC_REAL=/rw_data/om/a/libCarPlayAppFramework.real.so
EOF
  rm -f "$B/libcpaac.so"
fi
# 3b. libhudshim.so (optional — filters built-in AppNavi idle compass frames in micommanager)
HUDSHIM_SRC=$SHARE/hudshim/hudshim.c
if [ -n "${HUDSHIM_INC:-}" ] && [ -s "$HUDSHIM_INC" ]; then
  [ "$HUDSHIM_INC" -ef "$D/out/hudshim.inc" ] || cp "$HUDSHIM_INC" "$D/out/hudshim.inc"
  [ -s "$(dirname "$HUDSHIM_INC")/libhudshim.so" ] && cp "$(dirname "$HUDSHIM_INC")/libhudshim.so" "$B/libhudshim.so"
elif [ -s "$D/unitlibs/libc.so.6" ] && [ -s "$D/unitlibs/libdl.so.2" ] && [ -s "$HUDSHIM_SRC" ]; then
  if [ ! -s "$D/out/libhudshim.so" ] || [ ! -s "$D/out/hudshim.inc" ] || \
     [ "$HUDSHIM_SRC" -nt "$D/out/libhudshim.so" ] || [ "$D/build_hudshim_zig.sh" -nt "$D/out/libhudshim.so" ]; then
    echo "building libhudshim.so..."
    LIBS="$D/unitlibs" OUT="$D/out" "$D/build_hudshim_zig.sh"
  fi
  cp "$D/out/libhudshim.so" "$B/libhudshim.so"
else
  cat > "$D/out/hudshim.inc" <<'EOF'
# placeholder: libhudshim.so not built (needs unitlibs/libc.so.6 + libdl.so.2)
HUDSHIM_SHA=""
HUDSHIM_DLT_SHA=""
HUDSHIM_REAL=/rw_data/om/mm/libdlt.real.so
EOF
  rm -f "$B/libhudshim.so"
fi
# 4. script
python3 -I "$D/gen_iap2_bridge.py" "$TPL" "$D/out/vbtd_patch.inc" "$D/out/cpaac.inc" "$B/iap2_bridge.sh" "$SSID" "$PSK" "$D/out/hudshim.inc"
chmod 755 "$B/iap2_bridge.sh" "$B/iap2bt"
[ -s "$B/libhudshim.so" ] && chmod 755 "$B/libhudshim.so"

# 5. checks
bash -n "$B/iap2_bridge.sh" || { echo "generated script fails bash -n"; exit 1; }
file "$B/iap2bt" | grep -q "ELF 64-bit LSB" || { echo "iap2bt is not an x86-64 ELF"; exit 1; }
psha=$(shasum -a 256 "$D/out/vbtd-51.patched" | cut -c1-16)
grep -q "VBTD_PATCHED_SHA=$psha" "$B/iap2_bridge.sh" || { echo "script does not embed our patched vbtd sha"; exit 1; }
grep -qE "ssid=\"$SSID\"|SSID=$SSID" "$B/iap2_bridge.sh" || { echo "ssid not embedded"; exit 1; }

cat > "$B/DEPLOY.md" <<EOF
# iap2-bridge bundle (Gen5W, stock receiver)

Built $(date '+%Y-%m-%d %H:%M') on the Mac.

| file | sha256 (16) |
|---|---|
| iap2bt | $(shasum -a 256 "$B/iap2bt" | cut -c1-16) |
| iap2_bridge.sh | $(shasum -a 256 "$B/iap2_bridge.sh" | cut -c1-16) |
| patched vbtd (built on the unit) | $psha |
$( [ -s "$B/libcpaac.so" ] && echo "| libcpaac.so | $(shasum -a 256 "$B/libcpaac.so" | cut -c1-16) |" )
$( [ -s "$B/libhudshim.so" ] && echo "| libhudshim.so | $(shasum -a 256 "$B/libhudshim.so" | cut -c1-16) |" )

AP: ssid=$SSID  psk=$PSK  (from AP.txt; the script also accepts iap2_ap.txt on a USB stick)

## Run
    ./push_bundle.sh          # pushes the files and starts 'on' DETACHED

The AP takes wlan0 over, so the SSH link you start from drops (the script ACCEPTs INPUT on
wlan0, so the unit stays reachable on its own AP). Then: join \`$SSID\` on the Mac and
\`ssh -p 2222 USER@10.42.0.1\`.

    sh /rw_data/om/iap2/iap2_bridge.sh status
    sh /rw_data/om/iap2/iap2_bridge.sh off     # back to stock; a reboot does the same

Logs: /rw_data/om/iap2-bridge-*.log, /rw_data/om/iap2bt.log, /rw_data/om/vbt-capture.log

## Media audio (optional, needs the unit's framework)
On the Mac, with the unit reachable:
    scp -P 2222 <ssh-user>@<unit>:/app/lib/libCarPlayAppFramework.so unit-framework.so
    mkdir -p unitlibs && scp -P 2222 <ssh-user>@<unit>:'/lib/libc.so.6 /lib/libdl.so.2 /lib/libpthread.so.0 /lib/libm.so.6 /usr/lib/libgcc_s.so.1' unitlibs/
    FW=$PWD/unit-framework.so LIBS=$PWD/unitlibs OUT=$PWD/cpaac-out ./build_cpaac_zig.sh
    CPINC=$PWD/cpaac-out/cpaac.inc ./make_bundle.sh     # regenerates the script + libcpaac.so
Then push libcpaac.so and the new iap2_bridge.sh and run 'on' again.
EOF

echo "bundle: $B"
ls -l "$B"
