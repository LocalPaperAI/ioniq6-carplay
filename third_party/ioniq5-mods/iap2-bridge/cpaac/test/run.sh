#!/bin/bash
# Desk test of libcpaac.so against the head unit's own GStreamer/libav, on the host: everything is
# built against and run with the unit's glibc 2.25 loader + libraries from the firmware rootfs.
# Also exercises the kill switch and the log (the shim is built with a private run dir).
set -eu
D=$(cd "$(dirname "$0")" && pwd)
RF=${ROOTFS:-$HOME/ioniq5-fw/rootfs}
W=${TMPDIR:-/tmp}/cpaac-test.$$
mkdir -p "$W/run"
trap '[ -n "${KEEP:-}" ] || rm -rf "$W"' EXIT
LINK=(-nostdlib -Wl,--no-as-needed -Wl,-rpath-link,"$RF/app/lib:$RF/usr/lib:$RF/lib" "$RF/lib/libc.so.6" "$RF/lib/ld-2.25.so")
gcc -shared -fPIC -O2 -fno-stack-protector -U_FORTIFY_SOURCE -o "$W/libfakeairplay.so" "$D/fake_airplay.c" "${LINK[@]}"
# the playout check reads session fields only behind the real libAirPlay's ReadAudio; here, the fake's
RA=$(printf '%#x' 0x$(nm -D --defined-only "$W/libfakeairplay.so" | awk '$3 == "AirPlayReceiverSessionReadAudio" {print $1}'))
CFLAGS="-DCPAAC_RUNDIR=\"$W/run\" -DCPAAC_RA_OFFSET=$RA" OUT="$W" FRAMEWORK="$RF/app/lib/libCarPlayAppFramework.so" "$D/../build.sh" >/dev/null
# NEEDED order = search order: the shim, then the fake originals (RTLD_NEXT lands there), then gst
gcc -O2 -fno-stack-protector -U_FORTIFY_SOURCE -fno-pie -no-pie -o "$W/cpaac_test" "$D/cpaac_test.c" \
  -nostdlib "$RF/usr/lib/crt1.o" "$RF/usr/lib/crti.o" \
  -Wl,--no-as-needed -Wl,-rpath-link,"$RF/app/lib:$RF/usr/lib:$RF/lib" -Wl,--dynamic-linker=/lib/ld-linux-x86-64.so.2 \
  "$W/libcpaac.so" "$W/libfakeairplay.so" "$RF/usr/lib/libgstreamer-1.0.so.0" "$RF/usr/lib/libgstapp-1.0.so.0" \
  "$RF/lib/libm.so.6" "$RF/lib/libc.so.6" "$RF/usr/lib/libc_nonshared.a" "$RF/lib/ld-2.25.so" "$RF/usr/lib/crtn.o" "$(gcc -print-libgcc-file-name)"
: > "$W/run/cpaac.log"
printf 'deviceID=02:00:00:00:00:80\nsourceVersion=950.7.1\nenabledFeatures=iAPChannel,altScreen\nextendedFeatures=vocoderInfo,enhancedRequestCarUI\n' > "$W/run/cpaac.ids"
mkfifo "$W/run/cptun.up" "$W/run/cptun.down"
export CPAAC_TEST_RUN="$W/run"
# iAP data stream frames as the phone seals them (IETF ChaCha20-Poly1305, nonce = 4 zero bytes + LE
# frame counter, aad = the 2-byte LE length), key = what the fake pairing derivation hands out
export CPAAC_TEST_COREUTILS="$RF/app/lib/libCoreUtils.so"
CPAAC_TEST_DS=$(python3 -I - <<'PYEOF'
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
import struct
def pkg(kind, mtype, body):
    return struct.pack('>I4sQ4sQI', 32 + len(body), kind, 0, mtype, 0, 0) + body
plain = pkg(b'asyn', b'comm', b'hello-iap2') + pkg(b'sync', b'cmnd', b'skip me') + pkg(b'asyn', b'comm', b'second')
c, out = ChaCha20Poly1305(b'\x11' * 32), b''
for i, chunk in enumerate([plain[:50], plain[50:]]):
    h = struct.pack('<H', len(chunk))
    out += h + c.encrypt(b'\0\0\0\0' + struct.pack('<Q', i), chunk, h)
print(out.hex())
PYEOF
)
export CPAAC_TEST_DS
export GST_PLUGIN_SYSTEM_PATH="$RF/usr/lib/gstreamer-1.0" GST_PLUGIN_PATH= GST_REGISTRY="$W/registry.bin" GST_REGISTRY_FORK=no
run(){ "$RF/lib/ld-2.25.so" --library-path "$W:$RF/lib:$RF/usr/lib:$RF/app/lib" "$W/cpaac_test" 2> "$W/stderr"; }
rc=0; run || rc=$?
echo "--- shim log ---"; cat "$W/run/cpaac.log"
grep -q '/info reply #1 (9 bytes binary plist):' "$W/run/cpaac.log" && grep -qx 'bplist-hex: 62706c697374303001' "$W/run/cpaac.log" \
  && [ "$(grep -c 'features = 0x6104040280 -> 0x6144540380' "$W/run/cpaac.log")" = 1 ] \
  && grep -q 'SETUP response #1 (9 bytes binary plist):' "$W/run/cpaac.log" && grep -q 'SETUP request #1: (none)' "$W/run/cpaac.log" \
  && grep -q 'enabledFeatures: \[iAPChannel\] added to the session SETUP reply' "$W/run/cpaac.log" \
  && grep -q 'ids: extendedFeatures (none) -> \[vocoderInfo,enhancedRequestCarUI\]' "$W/run/cpaac.log" \
  && grep -q 'log level AirPlayReceiverCore: default 50 -> 20, current -1 -> -1' "$W/run/cpaac.log" \
  && grep -q 'log level AirPlayReceiverServer: default 50 -> 30, current 50 -> 30' "$W/run/cpaac.log" \
  && grep -q 'log level AirPlayReceiverStats: default 50 -> 20, current 50 -> 20' "$W/run/cpaac.log" \
  && grep -q 'audio check (whole stream, 1.0 s): level -15.[0-9] dBFS, treble >11.0 kHz -[5-9][0-9].[0-9] dB, rms frequency 44[0-9] Hz' "$W/run/cpaac.log" \
  && grep -q 'stereo width mono, ' "$W/run/cpaac.log" && grep -q 'audio check (whole stream): quiet' "$W/run/cpaac.log" \
  && echo "ok   /info reply, SETUP exchange + features logged, enabledFeatures echoed, AirPlay log levels lowered, audio check reads the 440 Hz tone / mono / quiet" || { echo "FAIL /info reply / SETUP / features not logged as expected"; rc=1; }
# the 48 kHz Opus round trip (run_mic 48000 x1, then x2) is recorded: a WAV with the 440 Hz tone
grep -q "recording the decoded stream to $W/run/cpaac-1.wav (first 15 s)" "$W/run/cpaac.log" \
  && grep -q "recording: $W/run/cpaac-1.wav, [0-9.]* s" "$W/run/cpaac.log" \
  && python3 -I - "$W/run/cpaac-1.wav" "$W/run/cpaac-2.wav" <<'PY' && echo "ok   48 kHz Opus streams recorded to cpaac-<n>.wav (440 Hz tone, mono and stereo)" || { echo "FAIL recording of the decoded 48 kHz Opus stream"; rc=1; }
import sys, wave, struct, math
for path, ch in zip(sys.argv[1:], (1, 2)):
    w = wave.open(path)
    assert w.getframerate() == 48000 and w.getnchannels() == ch and w.getsampwidth() == 2, (path, w.getparams())
    n = w.getnframes(); x = struct.unpack("<%dh" % (n * ch), w.readframes(n))[::ch]
    zc = sum(1 for a, b in zip(x, x[1:]) if (a < 0) != (b < 0))
    hz = zc / 2 / (n / 48000)
    assert n >= 20000 and 400 < hz < 480, (path, n, hz)
PY
grep -q 'playout check on (ReadAudio at .*libfakeairplay.so+'"$RA"')' "$W/run/cpaac.log" \
  && grep -q 'playout (102) first read: sample time 5000 (start 5000), 1024 frames, rate 48000, latency 48000 samples (sender 48000), rtp offset 0, ' "$W/run/cpaac.log" \
  && grep -q 'playout (102): latency 48000 -> 24000 samples, rtp offset 0 -> 0' "$W/run/cpaac.log" \
  && grep -qE 'playout \(102, 10.0 s\): 469 reads every [0-9.]+ ms \([0-9.]+-[0-9.]+\), margin -21 / 499 / 500 ms \(min/avg/max\), 1 below zero, glitches \+3 \(3 session\), 1 sample-time jumps; decode [1-9][0-9]* packets, [0-9.]+ ms avg, [0-9.]+ max' "$W/run/cpaac.log" \
  && [ "$(grep -c 'playout (102, ' "$W/run/cpaac.log")" = 1 ] \
  && echo "ok   playout check: margin, short reads, glitches, sample-time jumps, latency change and decode time in the 10 s line" \
  || { echo "FAIL playout check lines not as expected"; rc=1; }
# kill switch: nothing added, nothing taken
touch "$W/run/cpaac.off"; export CPAAC_OFF=1
if run > "$W/off.out"; then echo "FAIL kill switch: the test still passed with cpaac.off present"; rc=1
else
  grep -q 'FAIL 102/media AAC-LC 48k entry' "$W/off.out" && grep -q 'FAIL 44100 Hz x2: AAC-LC converter taken' "$W/off.out" \
    && grep -q 'ok   features 0x6104040280 ' "$W/off.out" && grep -q 'ok   session SETUP reply untouched (switched off)' "$W/off.out" \
    && grep -q 'ok   iAP data stream left to the SDK (switched off)' "$W/off.out" && grep -q 'ok   Bonjour TXT untouched (switched off)' "$W/off.out" \
    && grep -q 'FAIL microphone: lpcm 24000 Hz x1 -> Opus taken' "$W/off.out" && grep -q 'FAIL streamType 102 set as 100' "$W/off.out" \
    && grep -q 'playout check off (switched off)' "$W/run/cpaac.log" \
    && echo "ok   kill switch: no 102 entry, no feature bits, no enabledFeatures, no converter taken, stream type untouched, no playout check with cpaac.off" \
    || { echo "FAIL kill switch output unexpected:"; cat "$W/off.out"; rc=1; }
fi
grep -v -E 'Failed to load plugin|Media-Ctl|^$' "$W/stderr" | head -5
exit $rc
