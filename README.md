# IONIQ 6 — wireless CarPlay (Gen5W, 260128)

Private working repo for the **iap2-bridge wireless CarPlay** setup on our IONIQ 6.
Same Gen5W firmware family as the IONIQ 5 (the update method differs, the runtime stack does
not; the unit is **not** ccNC). Rooted unit, SSH on port 2222.

**Status: WORKING (2026-12-02).** Wireless CarPlay starts by itself at every boot and media
audio plays from the car's speakers.

## What works

- Patched `vbtd` (SPP tap + open-kick) installed as a real file at `/tmp/vbtd`, so the unit's
  service `/app/bin/vbtd -> /tmp/vbtd -> /app/bin/vbtd-51` runs the patched image.
- `iap2bt` (LIVI iAP2 stack) over the Bluetooth SPP link, 5 GHz AP `IONIQ6-CarPlay` (ch149),
  DHCP, IPv6 link-local on `wlan0`, `CarPlayStartSession` handed to the phone.
- `libcpaac.so` bound over the AirPlay framework **before** `AppProjection` starts, which adds
  the `102/media` AAC-LC stream and decodes it with the car's GStreamer `avdec_aac`.
- Start at boot: `/etc/systemd/system/om-iap2-boot.service` runs `iap2_bridge.sh boot`
  before `ApplicationLauncher` and `vbtd`; the `trial` counter is reset on a good boot and
  the service falls back to stock after two failed boots.

Full details, failure signatures, RE notes and the measurement plan: **`docs/RUNBOOK.md`**.

## Open items (measured/fix candidates)

| Item | State | Next step |
|---|---|---|
| DPI/scale differs from wired CarPlay | RE done: the display is negotiated **only** in the AirPlay `displayInfo/viewAreas` descriptor (`widthPixels`, `heightPixels`, `maxFPS`, `widthPhysical`, `heightPhysical`, `features`), not over iAP2 | runtime override in the shim (`cpaac.display`, keys `n1..n6`) — values come from the `screenDisplay:` log line |
| Occasional audio crackle | Upstream-documented receiver underruns (late 102 bursts discarded whole) | playout margin knob (`cpaac.margin`, `extra_ms=`) + `playout (102, 10.0 s)` diagnostics in `/rw_data/om/cpaac-live.log` |
| ~1 s delay on track changes from the car | Suspect the iAP2 tunnel (BT SPP + FIFOs) | A/B with `iap2_notunnel`; if it is the tunnel, decide the trade-off |
| No artist/title on cluster/HU | The phone sends `disableBluetooth` after the session starts, so AVRCP disappears; in wired mode the OEM `iAP2Service` fed the media UI. RE: `AppMediaPlayer` uses GENIVI media manager + `BluetoothHMI`, and `com.lge.hkmc.avn.appprojection` only has AA/AOAP signals | integration work (feed the media UI or keep AVRCP), not a shim tweak |

## Layout

```
docs/RUNBOOK.md                     full working recipe (build, deploy, verify, recovery, RE)
build/iap2-bridge/                  generator, bundle/push scripts, vbtd patch data, cpaac incs
build/iap2-bridge/out/              om-iap2-boot.service
templates/iap2_bridge.sh.in         modified share template (ensure_ll6, boot one-shot, log copy)
vendor/cpaac.c                      modified shim (screen descriptor hook/override, playout margin)
scripts/install-boot-unit.sh        install the boot unit + autostart + reset trial over SSH
usb-control/                        offline AP<->stock toggle via the SINON USB listener
CHANGES.md                          our changes vs the upstream ioniq5-mods share
```

Binaries (`iap2bt`, `libcpaac.so`, patched `vbtd`, the unit's framework) and `AP.txt` are
**not** committed; build them locally (see the runbook) and keep secrets out of git.

## Quick start (from a Mac with the build tree populated)

```sh
# build the shim for this unit's framework (sha e3603e6b…), then the bundle
CPINC=$PWD/cpaac-diag/cpaac.inc \
SHARE=/tmp/mods/ioniq5-mods-share/iap2-bridge \
  bash build/iap2-bridge/make_bundle.sh

# push + start one session (the AP takes wlan0, the SSH link drops)
bash build/iap2-bridge/push_bundle.sh

# or install the permanent boot unit
scripts/install-boot-unit.sh sinon@192.168.68.150 2222
```

To get SSH at home **without joining the AP**, use the USB control payload
(`usb-control/README.md`): a `disable-ap` marker on the stick removes autostart and reboots the
unit to stock (home Wi-Fi + SSH); `enable-ap` restores AP/CarPlay.

The diagnostic shim logs `screenDisplay:` and `playout (102, …)` lines; `dlt_keeper` copies
`/run/iap2bt/cpaac.log` to `/rw_data/om/cpaac-live.log` every 15 s so it survives a reboot.
Runtime knobs (persistent or USB stick):

```
/rw_data/om/iap2/display.conf      n1=… n2=… n3=… n4=… n5=… n6=…
/rw_data/om/iap2/margin.conf       extra_ms=150
USB: iap2_display.conf / iap2_margin.conf
```

## Artifact hashes (this unit)

- `iap2bt` `5fb8e4ea4f3b55a3e8ccfecc51a77e998708a563294b68a5c0de8e54e51bcf1b`
- `libcpaac.so` known-good `164981b9202e2b2951d8dd2b6467ebad3d38ba7dbe2c02f0324345f67c9a6446`;
  diagnostic/fix build `6730a7e1dd328183a899768ad764b26e8f4bfcea3a39d264c18b45d13d90e443`
  (FW sha `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2`)
- patched vbtd `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc`
  (stock `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0`)

## Credits

Builds on the `ioniq5-mods` iap2-bridge share and **LIVI**
(https://github.com/f-io/LIVI, GPL-3.0-or-later); `vendor/cpaac.c` and
`templates/iap2_bridge.sh.in` are derived from it and keep its license.
