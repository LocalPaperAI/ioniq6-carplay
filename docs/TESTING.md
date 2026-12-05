# Car-session checklist

Everything below runs from the jailbreak's USB stick (SINON in our runs; no SSH needed) unless
stated otherwise.
Marker files are empty files at the stick root; they are consumed to `*.done` before a reboot.

## Before you start

- Car parked/accessory, head unit on.
- Stick at hand, `payload.sh` = `usb-control/payload.sh`.
- Optional: the bundle to deploy in `iap2/` (`iap2_bridge.sh`, `iap2bt`, `libcpaac.so`).

## A. Revert a bad display override

1. Create `clear-display` at the stick root.
2. Insert the stick → the payload removes `display.conf`, reboots.
3. Expect full-screen CarPlay again (default 243x91 physical).
4. `CONTROL.log`: `display override cleared - rebooting`.

## B. Deploy a diagnostic/fix bundle

1. Copy `iap2_bridge.sh`, `iap2bt`, `libcpaac.so` into `iap2/` on the stick.
2. Create `deploy`.
3. Insert → the payload installs them in `/rw_data/om/iap2/` and reboots.
4. `CONTROL.log`: `deployed iap2_bridge.sh`, `deployed iap2bt`, `deployed libcpaac.so`,
   `deploy done - rebooting`.

## C. AP media session + collect (wireless)

1. Unplug the phone from USB; wait for wireless CarPlay.
2. Play music 2–3 minutes (change track once).
3. Insert the stick with a fresh `collect` marker: it copies logs, **no reboot**.
4. Wait for the listener log (e.g. `SINON.log`) → `Finished successfully`, remove the stick.
5. On the Mac, inspect `collected/cpaac-live.log`:
   - `screenDisplay:` (descriptor values),
   - `playout (102, 10.0 s):` (margin, glitches, jumps, decode),
   - `jump:` (one line per sample-time discontinuity, with monotonic timestamp and size),
   - `alsa: writei …` / `period_time_near` / `buffer_time_near` / `set_rate_resample`,
   - `iap2sock tx/rx` (socket protocol).

## C-bis. Channel/CIM round (pop attribution)

Purpose: decide whether the sample-time jumps (the pops) follow Wi-Fi channel events.

1. Stick: `collect` + `deploy` + `sniff-on` in one insert. The collect runs **first** and saves the
   previous boot (`cpaac-live.log` keeps the last descriptor/playout), then the deploy replaces the
   bundle, applies the sniff marker and reboots; all markers are consumed to `*.done`.
2. Drive: music 5–10 min, 2–3 track changes, one Apple Maps route; then `collect` (**C**).
3. Read `collected/cpaac-run.log` (the `jump:` lines), `collected/chanmon.log` (chanspec/chanim_mode
   every 5 s), `diag/system.txt` (`ch_switch`, `WLAN`, `chanim_stats`, the `CIM` switch state).
4. `python3 scripts/correlate-jumps.py <the collected root>`: a jump ratio well above 1 around the
   channel events is the CIM lead; ~1 sends the work to the sync/IO, RT/mlock and C-state levers.
5. A/B with the **`chanim-off`** marker: `wl chanim_mode 0` is applied at every AP up and logged
   (`CIM off: …`); repeat 2–4 and compare jumps per 10 s. Revert with **`chanim-on`**.
   The channel monitor and the `chanim_apply` lines are always on (one `wl` ioctl per 5 s).

## D. Wired baseline (OEM iAP2Service traffic)

Needs SSH on the home network (see `usb-control/README.md`, `disable-ap`).

```sh
: > /rw_data/om/iap2/wiredboot
rm -f /rw_data/om/iap2/autostart
echo 0 > /rw_data/om/iap2/boot.trial
sync; systemctl reboot
```

After the boot, `iap2-bridge-boot.log` shows `wired baseline boot: log-only shim, no AP` and
`wired boot: shim bound over the framework, log-only`. Plug the iPhone via USB, play music, then:

```sh
cat /run/iap2bt/cpaac.log
```

This captures the `iap2sock` protocol (NowPlaying/DeviceInfo/DisplayInfo) and the wired ALSA path.
Revert afterwards: remove `wiredboot`, create `autostart`, reboot.

## E. ALSA A/B (pops)

Put the values in `iap2/alsa.conf` on the stick (the `deploy` marker copies it) or
`/rw_data/om/iap2/alsa.conf`, one change at a time:

```
buffer_us=200000
# period_us=20000
# resample=0
```

Expected log after the next boot/audio start: `alsa: buffer_time_near … -> 200000 us [override]`.
Compare `playout` glitches per 10 s and the perceived pops. Revert by deleting the file.

## F. Display A/B

**Never ship an empty `iap2/display.conf`.** A deploy installs it and the DPI override silently
disappears (the AirPlay descriptor falls back to the framework default `243x91`; the real panel is
`292x110`) — that is the 2026-12-03 regression. The payload now refuses an empty one and the boot
log says `display override: none`; `clear-display` is the explicit way to remove the override.


Use `set-display` + `iap2_display.conf` (the payload installs it and reboots):

```
n5=0
n6=0
```

or `n5=292`, `n6=110` (real panel). Note: the physical size alone created a smaller viewport in the
wireless path; do not ship it without matching the view areas.

## G. Emergency / rollback

| Goal | Markers |
|---|---|
| Stock boot + home Wi-Fi + SSH | `disable-ap` (hands over to the Wi-Fi payload) |
| Back to AP/CarPlay | `enable-ap` |
| Stop a stuck Wi-Fi payload | Reboot; the listener is single-slot (the listener log, e.g. `SINON.log`, says `Running.`) |
| Remove the bridge autostart permanently | `disable-ap`, then leave `/rw_data/om/iap2/autostart` absent |

## H. Parked HUD demo (turn-by-turn)

1. Create `hud-demo` at the stick root (bridge files must already be in `/rw_data/om/iap2/`).
2. Insert → the payload runs `iap2bt hud-demo` with `hud_tty=/dev/ttyS1` (~35 s).
3. `HUD-DEMO.log` on the stick should end with `hud-demo done`; the cluster/HUD should draw a
   demo route (right turn with lanes, left turn, arrival, then no guidance).
4. No reboot. **Parked only.**

## I. Drive HUD (Apple Maps guidance)

1. Put `usb-control/examples/iap2_extra.hud.conf` on the stick as `iap2_extra.conf`
   (or `/rw_data/om/iap2/extra.conf`).
2. Boot AP and start Apple Maps guidance: the cluster/HUD should show maneuvers.
3. Boot log: `appended iap2_extra.conf (boot)`; `iap2bt.log`: `hud: maneuver …` / `hud: lane set`.

## J. Cluster data capture (Now Playing / phone)

1. In stock or wiredboot with SSH: `sh scripts/capture-cluster.sh 180`.
2. Play music in wired CarPlay (and a call/Siri for phone data).
3. Pull `/rw_data/om/cluster-dbus.log`; look for `CANTPSendMsg`, `SetClusterInitialRequest` and the
   cluster payloads to replay from `iap2bt`.
