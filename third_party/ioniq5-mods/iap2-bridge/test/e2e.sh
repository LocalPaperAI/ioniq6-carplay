#!/bin/bash
# Desk test of the new plumbing, end to end, without a car:
#   RX: real vbtd tap code (harness; vbtd's UIPC calls stubbed) -> FIFO -> iap2bt -> LIVI link layer
#   TX: iap2bt -> tx FIFO -> the tap's real TX thread -> BrcmSpp_send (stub prints the bytes)
#   D-Bus (mock vbtd): discovery, ListenSPP, SerialPort appearance - and SendData must stay unused
# Run: test/e2e.sh <workdir>   (wraps itself in a private D-Bus session)
set -u
T=$(cd "$(dirname "$0")" && pwd); ROOT=$(dirname "$T")
W=${1:?workdir}
if [ -z "${E2E_INNER:-}" ]; then
  E2E_INNER=1 exec dbus-run-session -- "$0" "$W"
fi
BIN=$ROOT/target/x86_64-unknown-linux-musl/release/iap2bt
rm -rf "$W"; mkdir -p "$W"; mkfifo "$W/rx" "$W/tx"
fail=0; ok(){ echo "PASS  $*"; }; bad(){ echo "FAIL  $*"; fail=1; }
waitfor(){ for _ in $(seq 1 "$3"); do grep -qE "$2" "$1" 2>/dev/null && return 0; sleep 0.25; done; return 1; }

# the real tap, with only its vbtd entry points swapped out
python3 -I - "$ROOT/patch/cave.s" "$W/cave_test.s" "$W" <<'PY'
import re, sys
src, out, w = sys.argv[1:4]
s = open(src).read()
s = re.sub(r"^\s*\.set\s+(UIPC_\w+|SPP_SEND|CON_OF_UIPC|PTHREAD_CREATE|USLEEP|RESUME),.*$", "", s, flags=re.M)
for k, v in (("UIPC_OPEN", "uipc_open_stub"), ("UIPC_READ", "uipc_read_stub"), ("UIPC_IOCTL", "uipc_ioctl_stub"),
             ("SPP_SEND", "spp_send_stub"), ("CON_OF_UIPC", "con_of_uipc_stub"),
             ("PTHREAD_CREATE", "pthread_create"), ("USLEEP", "usleep")):
    s = re.sub(rf"\b{k}\b", v, s)
s = s.replace("_start", "cave_entry")
s = re.sub(r"resume:\n.*?jmp\s+RESUME", "resume:\n        ret", s, flags=re.S)
for f in ("rx", "tx", "txlock"):
    s = s.replace(f'"/run/iap2bt/{f}"', f'"{w}/{f}"')
open(out, "w").write(s)
PY
gcc -O0 -o "$W/harness" "$T/harness.c" "$W/cave_test.s" -lpthread || { echo "harness build failed"; exit 1; }

echo "DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS" > "$W/session.env"
cat > "$W/bridge.conf" <<EOF
bt_mac=02:00:00:00:00:7F
ssid=Ioniq5-CarPlay
passphrase=change-me-carplay
fifo=$W/rx
tx_fifo=$W/tx
session_env=$W/session.env
state_file=$W/state
mfi_dev=/nonexistent
airplay_ports=1
wifi_iface=lo
shim_identity=$W/cpaac.pk
EOF
python3 -I "$T/mock_vbtd.py" "$W/mock.log" 2>/dev/null & MOCK=$!
sleep 1
"$BIN" run "$W/bridge.conf" > "$W/bridge.log" 2>&1 & BR=$!
trap 'kill $BR $MOCK $SERVE 2>/dev/null' EXIT

waitfor "$W/state" waiting_for_phone 80 && ok "bridge found mock vbtd, listening" || bad "bridge never reached waiting_for_phone"
[ "$(grep -c 'ListenSPP 00000000-DECA-FADE-DECA-DEAFDECACAFF iAP2' "$W/mock.log")" = 1 ] && ok "ListenSPP(CAFF) called exactly once" || bad "ListenSPP(CAFF) not called exactly once"
grep -q "ListenSPP EC884348" "$W/mock.log" && ok "ListenSPP(CarPlay record) called" || bad "no ListenSPP for CarPlay record"
# the receiver's public key, as libcpaac.so writes it once AppProjection's AirPlay server is up
printf 'pk=CD38AA0F8A6D121C68CD5BB52CA4A97969BFA0C05A09FD819C180A95051390C9\npi=9b2cc479\n' > "$W/cpaac.pk"
waitfor "$W/bridge.log" "receiver public key from libcpaac.so .*: cd38aa0f8a6d121c" 60 && ok "receiver public key picked up from the shim's file" || bad "shim's receiver public key not picked up"

"$W/harness" serve 11 60 > "$W/h_serve.out" & SERVE=$!      # vbtd opens the channel: RX_READY + TX thread
waitfor "$W/h_serve.out" "ioctl\(ch=11, req=8" 20 && ok "open_kick: real open, then RX_READY (req 8)" || bad "open_kick did not request RX_READY"
waitfor "$W/bridge.log" "TAP: channel 11 opened" 20 && ok "open marker reached the bridge (channel 11)" || bad "no open marker"
waitfor "$W/bridge.log" "TAP: vbtd TX thread running" 20 && ok "TX thread started inside the tap" || bad "TX thread never reported"

kill -USR1 $MOCK                                           # the phone's SerialPort object appears
waitfor "$W/h_serve.out" "spp_send\(con=0, len=6\) ff550200ee10" 40 && ok "detect reached BrcmSpp_send via the TX thread (connection 0)" || bad "detect never reached BrcmSpp_send"
waitfor "$W/bridge.log" "vbtd sent our first frame on channel 11" 20 && ok "TX confirmation marker reached the bridge" || bad "no TX confirmation marker"

"$W/harness" event 5 "" 0 11 > /dev/null                    # TX flow event: marker only
waitfor "$W/bridge.log" "TAP: UIPC event 5 on channel 11" 20 && ok "event 5 -> marker only" || bad "no event-5 marker"

"$W/harness" ready 11 ff550200ee10 > "$W/h_ready.out"       # phone's detect, delivered as data-ready
grep -q "read(ch=11, len=1024) -> 6" "$W/h_ready.out" && grep -q "ioctl(ch=11, req=8" "$W/h_ready.out" \
  && ok "event 4: drained via UIPC_Read and re-armed" || bad "event 4 drain/re-arm wrong: $(tr '\n' ' ' < "$W/h_ready.out")"
waitfor "$W/bridge.log" "RX ch=11 ls=0x000b ev=3 len=6 ff550200ee10" 20 && ok "drained bytes reached the bridge exactly" || bad "drained bytes not seen"
waitfor "$W/h_serve.out" "spp_send\(con=0, len=29\) ff5a001d80" 40 && ok "link layer's SYN went out through BrcmSpp_send" || bad "no SYN at BrcmSpp_send"

"$W/harness" event 3 deadbeef 4 0x000b > /dev/null         # inline data path, payload behind offset 4
waitfor "$W/bridge.log" "RX ch=11 ls=0x000b ev=3 len=4 deadbeef" 20 && ok "inline event-3 data (offset 4) parsed exactly" || bad "inline event-3 data not parsed"
grep -q "SendData" "$W/mock.log" && bad "D-Bus SendData was used" || ok "D-Bus SendData not used"
# SYN params: version 1, outstanding 4, max packet 0x0400, retransmit 0x0bb8 ms, ack 0x0064, retries 0x0a
grep -qE "spp_send\(con=0, len=29\) ff5a001d80[0-9a-f]{8}010404000bb800640a02" "$W/h_serve.out" \
  && ok "SYN advertises max packet 1024, retransmit 3000 ms x 10" || bad "SYN link parameters wrong: $(grep -m1 'len=29' "$W/h_serve.out")"

# nobody answers the SYN -> the link dies (10 s) while the SerialPort still exists -> gated resync
waitfor "$W/bridge.log" "iAP2 session #1 ended" 80 && ok "session #1 ended (no SYN answer)" || bad "session #1 never ended"
waitfor "$W/bridge.log" "starting iAP2 session #2 \(resync 1/5 after the link ended\) - gated" 20 \
  && ok "gated resync session #2 started" || bad "no gated resync session"
waitfor "$W/h_serve.out" "^spp_send\(con=0, len=6\) ff550200ee10" 20
[ "$(grep -c '^spp_send(con=0, len=6) ff550200ee10' "$W/h_serve.out")" -ge 2 ] && ok "resync session sent a new detect marker" || bad "resync sent no detect marker"
"$W/harness" ready 11 deadbeefcafe > /dev/null              # mid-stream bytes from the old link
waitfor "$W/bridge.log" "resync: dropping mid-stream data" 20 && ok "mid-stream data dropped while gated" || bad "mid-stream data not dropped"
"$W/harness" ready 11 0102ff550200ee10 > /dev/null          # the phone's detect, after 2 stray bytes
waitfor "$W/bridge.log" "resync: the phone's detect marker arrived after 6 dropped bytes" 20 \
  && ok "gate opens on the phone's detect marker" || bad "gate did not open"
waitfor "$W/bridge.log" "\[link\] DetectIap2Support -> Negotiate" 20 && ok "resynced link moved on to Negotiate" || bad "resynced link stuck in detect"
"$W/harness" open 11 > /dev/null                            # vbtd opens the channel again: new connection
waitfor "$W/bridge.log" "new connection while session #2 runs - closing it" 20 && ok "open marker closes a session that carried data" || bad "session with data not closed on a new connection"
kill -USR1 $MOCK                                           # race seen on the car (run 6): SerialPort first,
waitfor "$W/bridge.log" "starting iAP2 session #3 \(new SerialPort" 20  # then vbtd's open marker
"$W/harness" open 11 > /dev/null
waitfor "$W/bridge.log" "channel opened for session #3 \(no data yet\) - keeping it" 20 \
  && ok "open marker keeps a fresh session that has no data yet" || bad "fresh session closed by its own open marker"

# start at boot: one car-side ConnectSPP when the phone opens nothing after our listen
kill $BR 2>/dev/null; wait $BR 2>/dev/null
mkfifo "$W/rx2"; : > "$W/state2"
sed -e "s#^fifo=.*#fifo=$W/rx2#" -e "s#^state_file=.*#state_file=$W/state2#" "$W/bridge.conf" > "$W/bridge2.conf"
echo "connect_early=2" >> "$W/bridge2.conf"
n0=$(grep -c '^ConnectSPP' "$W/mock.log")
"$BIN" run "$W/bridge2.conf" > "$W/bridge2.log" 2>&1 & BR=$!
waitfor "$W/bridge2.log" "no iAP2 connection from the phone 2 s after ListenSPP - connecting from the car" 40 \
  && ok "connect_early: car-side connect when the phone opened nothing" || bad "connect_early did not fire"
sleep 0.5
[ "$(grep -c '^ConnectSPP 00000000-DECA-FADE-DECA-DEAFDECACAFE iAP2' "$W/mock.log")" -gt "$n0" ] \
  && ok "connect_early: ConnectSPP(CAFE) reached vbtd" || bad "connect_early: no ConnectSPP at the mock"

# start at boot: ListenSPP refused (7) while vbtd's SPP layer comes up -> quick retry; then one
# car-side ConnectSPP shortly after the phone's Bluetooth connects. As on the car, the phone's
# Device object only shows up after ListenSPP.
kill $BR 2>/dev/null; wait $BR 2>/dev/null
kill -USR2 $MOCK; waitfor "$W/mock.log" "device removed" 10
mkfifo "$W/rx3"; : > "$W/state3"
sed -e "s#^fifo=.*#fifo=$W/rx3#" -e "s#^state_file=.*#state_file=$W/state3#" "$W/bridge.conf" > "$W/bridge3.conf"
printf 'connect_after_bt=1\nconnect_early=30\n' >> "$W/bridge3.conf"
echo 3 > "$W/listen_fail"
"$BIN" run "$W/bridge3.conf" > "$W/bridge3.log" 2>&1 & BR=$!
waitfor "$W/bridge3.log" "ListenSPP\(00000000-DECA-FADE-DECA-DEAFDECACAFF, iAP2\) on .* attempt 3: Ok\(0\)" 80 \
  && ok "ListenSPP retried after 3 refusals (7)" || bad "ListenSPP not retried to success"
t0=$(sed -n 's/^\[ *\([0-9.]*\)\] ListenSPP(00000000-DECA-FADE-DECA-DEAFDECACAFF, iAP2) on .* attempt 0: .*/\1/p' "$W/bridge3.log")
t3=$(sed -n 's/^\[ *\([0-9.]*\)\] ListenSPP(00000000-DECA-FADE-DECA-DEAFDECACAFF, iAP2) on .* attempt 3: .*/\1/p' "$W/bridge3.log")
awk -v a="$t0" -v b="$t3" 'BEGIN{exit !(a != "" && b != "" && b - a < 2)}' \
  && ok "ListenSPP retry is quick ($t0 -> $t3 s)" || bad "ListenSPP retry slow or unparsed ($t0 -> $t3 s)"
waitfor "$W/state3" waiting_for_phone 40
grep -q "(0 device object(s))" "$W/bridge3.log" && ok "connect_after_bt: started with no Device object" \
  || bad "connect_after_bt: the Device object was there from the start"
kill -USR2 $MOCK
waitfor "$W/bridge3.log" "1 device object\(s\) .* s after ListenSPP" 20 \
  && ok "connect_after_bt: found the Device object once it appeared" || bad "connect_after_bt: late Device object not found"
n0=$(grep -c '^ConnectSPP' "$W/mock.log"); sleep 1.5
[ "$(grep -c '^ConnectSPP' "$W/mock.log")" = "$n0" ] && ok "connect_after_bt: nothing while the phone's Bluetooth is off" || bad "connect_after_bt: ConnectSPP before the phone connected"
touch "$W/bt_connected"
waitfor "$W/bridge3.log" "phone Bluetooth connected \(.*\) .* car-side ConnectSPP in 1 s" 20 \
  && ok "connect_after_bt: saw the phone's Bluetooth connect" || bad "connect_after_bt: Connected not seen"
waitfor "$W/bridge3.log" "no iAP2 connection from the phone - connecting from the car" 20 \
  && ok "connect_after_bt: car-side connect after the delay" || bad "connect_after_bt: did not fire"
sleep 0.5
[ "$(grep -c '^ConnectSPP 00000000-DECA-FADE-DECA-DEAFDECACAFE iAP2' "$W/mock.log")" = "$((n0 + 1))" ] \
  && ok "connect_after_bt: exactly one ConnectSPP(CAFE) reached vbtd" || bad "connect_after_bt: ConnectSPP count wrong"

echo "----- h_serve.out -----"; cat "$W/h_serve.out"
echo "----- bridge.log (tail) -----"; grep -vE 'config: Conf' "$W/bridge.log" | tail -16
exit $fail
