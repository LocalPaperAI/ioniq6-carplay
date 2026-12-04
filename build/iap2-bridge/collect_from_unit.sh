#!/bin/bash
# Fetch the unit's framework, glibc 2.25 libs and the stock vbtd-51 into this build dir.
# Uses `ssh cat` (no sftp-server on the unit, so scp fails there).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
HOST=${HOST:?usage: HOST=<ssh-user>@<unit> PORT=2222 $0}; PORT=${PORT:-2222}
SSH="ssh -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 $HOST"
echo "=== unit facts ==="
$SSH 'echo -n "vbtd final: "; readlink -f /tmp/vbtd; ls -l /app/bin/vbtd /tmp/vbtd 2>/dev/null
  echo -n "framework: "; sha256sum /app/lib/libCarPlayAppFramework.so 2>/dev/null | cut -d" " -f1
  echo -n "stock vbtd: "; sha256sum /app/bin/vbtd-51 2>/dev/null | cut -d" " -f1
  echo -n "libs: "; sha256sum /lib/libc.so.6 /lib/libdl.so.2 /lib/libpthread.so.0 /lib/libm.so.6 /usr/lib/libgcc_s.so.1 2>/dev/null | cut -c1-16 | tr "\n" " "; echo
  ls -l /dev/i2c-* 2>/dev/null; echo -n "kernel: "; uname -r'
mkdir -p "$D/unit" "$D/unitlibs"
echo "=== copying (ssh cat) ==="
$SSH 'cat /app/lib/libCarPlayAppFramework.so' > "$D/unit/libCarPlayAppFramework.so"
$SSH 'cat /app/bin/vbtd-51' > "$D/vbtd51-stock"
for f in libc.so.6 libdl.so.2 libpthread.so.0 libm.so.6; do
  $SSH "cat /lib/$f" > "$D/unitlibs/$f"
done
$SSH 'cat /usr/lib/libgcc_s.so.1' > "$D/unitlibs/libgcc_s.so.1" || true
vsha=$(shasum -a 256 "$D/vbtd51-stock" | cut -d' ' -f1)
echo "stock vbtd sha: $vsha"
[ "$vsha" = "55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0" ] \
  || echo "WARNING: stock vbtd sha differs from the documented 55e21d07... (patch may not apply)"
shasum -a 256 "$D/unit/libCarPlayAppFramework.so" | cut -c1-24
ls -l "$D/unit" "$D/unitlibs" "$D/vbtd51-stock"
echo "next:"
echo "  FW=$D/unit/libCarPlayAppFramework.so LIBS=$D/unitlibs OUT=$D/cpaac-out $D/build_cpaac_zig.sh"
echo "  CPINC=$D/cpaac-out/cpaac.inc $D/make_bundle.sh"
