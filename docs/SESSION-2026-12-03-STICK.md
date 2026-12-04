# Stick session — 2026-12-03 (wired capture, no SSH)

**Status: TODO.** This is the detailed plan for the remaining stick-only work. The car currently
runs the known-good bundle (`164981b9`): wireless CarPlay + audio + cluster/HUD turn-by-turn work.
This session collects the data needed to close **Now Playing/phone metadata** and the **display
scale (DPI)** on the wireless path, and validates the audio-safe socket-only shim.

Out of scope: CarPlay Ultra (`docs/TODO-CARPLAY-ULTRA-LIVI.md`), vehicle CAN mapping
(`docs/TODO-VEHICLE-MAPPING.md`), audio pops A/B (ALSA, later).

## Open items this session addresses

| # | Item | Data needed |
|---|---|---|
| 1 | Cluster/HU Now Playing + phone metadata | wired `iAP2Service` socket frames + micom cluster frames |
| 2 | Display scale identical to wired (DPI) | wired `DisplayInfo` (view/safe areas + physical) |
| 3 | Audio-safe socket-only shim in wireless | a wireless boot with the socket-only shim, media audio |
| 4 | Validate logs/startup | `iap2bt`/shim logs from the same boot |

## 0. Inputs on the Mac

- Repo `LocalPaperAI/ioniq6-carplay`, unit inputs already collected in `build/iap2-bridge/`
  (`unit/`, `unitlibs/`, `vbtd51-stock`, `AP.txt`).
- The upstream share for `iap2bt`/opus (`SHARE=...`).
- The USB stick (exFAT) with the jailbreak runtime (a static busybox; `sinon-busybox` in our
  runs).

## 1. Prepare Stick A (wired capture)

```sh
cd build/iap2-bridge
OPUS=/path/to/share/third_party/opus-1.6.1 ../../scripts/build-socketonly-shim.sh
CPINC=/tmp/cpaac-sock/cpaac.inc SHARE=/path/to/share ./make_bundle.sh

cd ../..
BUNDLE=build/iap2-bridge/bundle \
  scripts/prepare-stick.sh /Volumes/<stick> deploy wiredboot capture-cluster
```

`prepare-stick.sh` copies the payload, the socket-only bundle, the boot service and the capture
script; `deploy`+`wiredboot`+`capture-cluster` are the markers.

Behavior on insertion:
1. `capture-cluster` sees `deploy` pending → skips.
2. `deploy` copies the bundle, installs `/etc/systemd/system/om-iap2-boot.service` (+ wants
   symlink), sets `autostart` and `boot.trial=0`, sets `wiredboot`, and reboots.
3. At the reboot (stick present) the payload starts the **DBus capture**: the script waits up to
   120 s for `/tmp/session_appmgr.env`, then logs for **600 s**.
4. At the end it copies `cluster-dbus.log` and `cpaac-run.log` to the stick's `collected/` if the
   stick is inserted.

`wiredboot` = the boot unit binds the shim **log-only** before `AppProjection` and does **not**
start the AP. The wired session uses the stock receiver over USB; no AP, no SSH.

## 2. Car procedure (Stick A)

1. Insert Stick A. Wait for the deploy reboot.
2. At the reboot the capture starts; **remove the stick** and plug the iPhone via **USB**
   (wired CarPlay). The stick and the phone may share the only data USB port — remove/reinsert.
3. In wired CarPlay:
   - play music, change tracks (artist/title metadata),
   - make an outgoing and an incoming call (phone state),
   - open Apple Maps with a route (adds HUD/TBT; also useful for the DisplayInfo),
   - change a couple of tracks/stations.
4. **Before the 10 min end**, reinsert the stick: the capture script copies
   `collected/cluster-dbus.log` and `collected/cpaac-run.log`.
5. Check `CONTROL.log` on the stick for `capture-cluster started` / `boot unit installed`.
6. Take the stick back.

## 3. Analysis on the Mac

- `cpaac-run.log`: the shim socket log (`iap2sock tx/rx len=… <hex>`). Decode:
  - `DisplayInfo` / view areas / safe areas / physical size (DPI),
  - NowPlaying (artist/title/album/artwork id), device info, call state.
- `cluster-dbus.log`: the micom cluster traffic (`CANTPSendMsg`, `SetClusterInitialRequest`,
  `E_CLUSTER_OP_STATE`) that AppProjection emits when it has the metadata.
- Compare with the wireless path: `AppProjection`'s `iAP2Client` is silent in wireless (the phone's
  iAP2 goes to `iap2bt`). Two implementation options:
  1. emulate/inject the `iAP2Service` events toward AppProjection (socket proxy/hook), or
  2. forward the phone's data from `iap2bt` to the micom cluster frames directly.
- DPI: the wired `DisplayInfo` is the source of truth; the shim's
  `AirPlayInfoArrayAddScreenDisplay` hook can override the descriptor, but the view/safe areas must
  match (the capture decides). The physical-only override (292×110) alone breaks the viewport.

## 4. Restore / next boot (Stick B)

```sh
cd build/iap2-bridge
CPINC=$PWD/cpaac-out/cpaac.inc SHARE=/path/to/share ./make_bundle.sh   # known-good 164981b9
cd ../..
BUNDLE=build/iap2-bridge/bundle \
  scripts/prepare-stick.sh /Volumes/<stick> deploy wireless
```

Insert Stick B: deploy the known-good bundle, remove `wiredboot`, reboot to AP/CarPlay/audio.

Optional: to validate the socket-only shim's wireless audio, prepare a stick with the socket-only
bundle and `deploy wireless` (no `wiredboot`) and play media; if the audio is clean, the socket-only
can become the default. The known-good remains the fallback.

## 5. Verification checklist

- [ ] Stick A: deploy + reboot to wiredboot, `CONTROL.log` shows the install
- [ ] Capture started after the reboot, 600 s window
- [ ] Wired CarPlay active, music/call/maps done
- [ ] `collected/cluster-dbus.log` and `collected/cpaac-run.log` present and non-empty
- [ ] Socket log contains the DisplayInfo and NowPlaying frames
- [ ] Cluster log contains the corresponding micom frames
- [ ] Stick B: AP `IONIQ6-CarPlay`, wireless CarPlay, audio, TBT/HUD
- [ ] Optional: socket-only shim wireless audio test

## 6. Failure modes and recovery

| Symptom | Cause / action |
|---|---|
| Capture did not start | `CONTROL.log`; the env wait; check `/tmp/cluster-capture.out`; reinsert the stick after the wired session is up |
| No `iap2sock` frames | the wired session is not using `iAP2Service` (phone not wired / AppProjection not in wired mode); check the shim bound (wiredboot) |
| Stick not copied | it was not reinserted before the 600 s end; the logs remain in `/rw_data/om` — reinsert with the `collect` marker (needs a Mac to create it) |
| Unit stuck with no AP | `wiredboot` is set; insert Stick B (`deploy wireless`) or a `wireless` marker to reboot AP |
| No wired CarPlay | check the USB cable/port, the phone lock, the stock receiver; reboot |

No SSH is needed; the serial/USB recovery is the stick. The stock receiver is only terminated by
the wired mode? The capture uses the stock receiver; nothing is replaced permanently.

## 7. After the data

- Implement the wireless metadata path (socket emulation or iap2bt → cluster frames).
- Apply the DPI fix from the wired `DisplayInfo` (shim hook or emulation).
- Re-verify the cluster Now Playing/phone and the display scale in wireless.
- Audio pops: separate ALSA A/B in log-only; not this session.
