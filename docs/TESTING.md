# Car-session checklist

Everything below runs from the SINON USB stick (no SSH needed) unless stated otherwise.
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
4. Wait for `SINON.log` → `Finished successfully`, remove the stick.
5. On the Mac, inspect `collected/cpaac-live.log`:
   - `screenDisplay:` (descriptor values),
   - `playout (102, 10.0 s):` (margin, glitches, decode),
   - `alsa: writei …` / `period_time_near` / `buffer_time_near` / `set_rate_resample`,
   - `iap2sock tx/rx` (socket protocol).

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
| Stop a stuck Wi-Fi payload | Reboot; the listener is single-slot (`SINON.log` `Running.`) |
| Remove the bridge autostart permanently | `disable-ap`, then leave `/rw_data/om/iap2/autostart` absent |
