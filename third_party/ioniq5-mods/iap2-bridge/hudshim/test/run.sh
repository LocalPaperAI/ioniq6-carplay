#!/bin/bash
# desk test of libhudshim.so's write() interposer and frame filter (host build): a pty stands in for
# the micom UART, test/fake_mm.c (named micommanager_userspace) for micommanager.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
W=${1:-$(mktemp -d)}; mkdir -p "$W"; rm -f "$W"/*
gcc -shared -fPIC -O2 -Wall -Wextra -fvisibility=hidden -Wl,-soname,libhudshim_host.so \
  -DSHIM_TTY="\"$W/tty\"" -DSHIM_FLAG="\"$W/flag\"" -DSHIM_LOG="\"$W/shim.log\"" \
  -o "$W/libhudshim_host.so" "$D/hudshim.c" -ldl
gcc -O2 -Wall -o "$W/micommanager_userspace" "$D/test/fake_mm.c" -L"$W" -Wl,--no-as-needed -lhudshim_host -Wl,-rpath,"$W"
readelf -dW "$W/micommanager_userspace" | grep NEEDED | head -1 | grep -q libhudshim_host || { echo "FAIL shim not first"; exit 1; }
python3 -I - "$W" <<'PY'
import os, sys, subprocess, tty, time, select
w = sys.argv[1]
m, s = os.openpty(); tty.setraw(s)
os.symlink(os.ttyname(s), w + "/tty")
p = subprocess.Popen([w + "/micommanager_userspace", w + "/tty", w + "/flag"])
got = b""
while True:
    r, _, _ = select.select([m], [], [], 1.0)
    if r:
        got += os.read(m, 4096)
    elif p.poll() is not None:
        break
def fr(op, id, d):
    b = bytes([0xAA, 4, op, 0x0B if op == 0 else 2 + 1 + len(d) + 1, id >> 8, id & 255, 8 if op == 0 else len(d)]) + d + (b"\0" if op == 3 else b"")
    x = 0
    for c in b: x ^= c
    return b + bytes([x])
nav1 = fr(0, 0x4CC, bytes([8, 0, 0, 0x1e, 0, 0, 0, 0])); oth = fr(0, 0x4D8, bytes.fromhex("ff13ffff7fffffff"))
nav2 = fr(0, 0x4E8, bytes.fromhex("ffffff1effff6000")); txt = fr(3, 0x6E7, b"\xF0\0\0")
free = nav1 + oth + nav2 + oth + txt + b"hello"
own = oth + oth + b"hello"
ok = got == free + own
print("PASS" if ok else "FAIL", "without the flag everything goes through, with it the nav frames are left out")
if not ok:
    print("expected", (free + own).hex()); print("got     ", got.hex())
log = open(w + "/shim.log").read()
print(log)
for want in ("loaded into micommanager_userspace", "CarPlay guides", "not whole micom frames"):
    print("PASS" if want in log else "FAIL", "log:", want)
sys.exit(0 if ok and all(x in log for x in ("loaded into micommanager_userspace", "CarPlay guides")) else 1)
PY
