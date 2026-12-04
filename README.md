# IONIQ 6 — Wireless CarPlay (Gen5W, 260128)

Working repository for the **wireless CarPlay bridge** on our Hyundai IONIQ 6 head unit.
Same Gen5W firmware family as the IONIQ 5 (not ccNC; only the update method differs). The unit is
rooted and there is **no external CarPlay dongle**: the car's own receiver does the AirPlay.

**Status: WORKING** — wireless CarPlay starts by itself at every boot, with media audio from the
car's speakers; Apple Maps turn-by-turn draws on cluster + HUD; the display scale matches wired.
Status as of 2026-12-04.

| Component | State |
|---|---|
| Wireless CarPlay at boot (no dongle, no Mac) | Working |
| Phone pairing + AP bootstrap (BT iAP2, `IONIQ6-CarPlay`) | Working |
| Media audio (AAC-LC 102 via `libcpaac`) | Working |
| Cluster/HUD turn-by-turn (Apple Maps) | Working |
| Waze / Google Maps → cluster/HUD TBT | Open — the iAP2 route guidance is the system/Apple Maps path; needs a receiver-side CarPlay maneuver tap (UWP `src/carplay-ar`/DiPO reference) |
| Display scale / DPI (matches wired) | Fixed |
| USB-only install/uninstall (`install.sh`, preflight gate) | Working |
| Siri / phone calls (Opus 16/24 kHz, echo cancelling) | Partial — implemented, not fully re-verified |
| Ringtone / alerts in PCM (`iap2_alertpcm`) | Partial — flag ready |
| Intermittent audio pops | Open — output sample-time jumps; Wi-Fi channel/CIM lead |
| ~1 s delay on car-initiated track changes | Open — iAP2 tunnel hypothesis |
| Cluster/HU now-playing (artist/title) | Open — no AVRCP; OEM `iAP2Service`/CAN path |
| CarPlay video on the cluster | Not possible — single AirPlay display by OEM design |
| CarPlay Ultra via LIVI | TODO — `docs/TODO-CARPLAY-ULTRA-LIVI.md` |
| Vehicle CAN/DBus mapping | TODO — `docs/TODO-VEHICLE-MAPPING.md` |
| EV routing (Apple Maps charging stops) | TODO — `docs/TODO-EV-ROUTING.md` |
| Next car session | TODO — `sniff-on` + `collect` (channel-switch/stutter); wired Now Playing/phone capture in `docs/SESSION-2026-12-03-STICK.md` |

## Install (USB-only)

`./install.sh /Volumes/<STICK>` arms the stick; on insert the payload runs
`scripts/preflight.sh` (stock `vbtd`/framework hashes + Wi-Fi radio) and refuses unsupported
units, changing nothing and leaving `INSTALL.log`. Full steps: `docs/INSTALL.md` (from the
release or from the vendored sources in `third_party/ioniq5-mods/`); target matrix:
`docs/SUPPORTED.md`; the agent runbook: `AGENTS.md`. Undo:
`./install.sh --uninstall /Volumes/<STICK>`.

## How it works

```mermaid
flowchart LR
  phone[iPhone] -- "BT · iAP2 SPP" --> vbtd["patched vbtd"]
  vbtd -- "FIFO tap (RX/TX)" --> iap2bt["iap2bt · LIVI"]
  iap2bt -- "0x5703 Wi-Fi creds + 0x4301 StartSession" --> phone
  phone -- "Wi-Fi · 5 GHz AP" --> wlan["wlan0 AP"]
  phone -- "AirPlay · RTSP :7000" --> app["AppProjection"]
  app -- "PCM" --> alsa["DeviceALSA → plug:main_mixer"]
  app -. "log-only diagnostics" .-> shim["libcpaac (shim)"]
```

The bridge supplies the iAP2-over-Bluetooth bootstrap that this wired-only SKU lacks, records the
Bluetooth SPP link with a patched `vbtd`, and hands the phone the AP credentials so it reaches the
car's own AirPlay receiver. Audio needs `libcpaac.so` bound **before** `AppProjection` starts (it
adds the AAC-LC 102 stream and decodes it with the car's GStreamer).

## Repository map

| Path | What it is |
|---|---|
| `docs/REPRODUCE.md` | **From-zero reproducible recipe** (inputs → build → bundle → no-SSH stick activation → verify) |
| `docs/ARCHITECTURE.md` | Data path, boot sequence, OEM integration, USB control state machine |
| `docs/RUNBOOK.md` | Operating recipe: build → deploy → verify → troubleshoot |
| `docs/TESTING.md` | Car-session checklist (AP toggle, deploy, captures, A/B, recovery) |
| `docs/FINDINGS-2026-12-02.md` | Measurements: display descriptors, HUD/playout, audio output path |
| `docs/FINDINGS-2026-12-03.md` | Wired iAP2Service capture: frames, NowPlaying/artwork, display 292x110, session-bus issue |
| `build/iap2-bridge/` | Generator, bundle/push scripts, `build_iap2bt.sh`, `build_cpaac_zig.sh`, `cave.s`/vbtd patch, `collect_from_unit.sh`, boot unit |
| `templates/iap2_bridge.sh.in` | Modified upstream orchestration script |
| `vendor/cpaac.c` | Modified shim (audio fix + diagnostics) |
| `usb-control/` | Offline AP↔stock toggle, deploy (installs boot unit + autostart), collect — via the jailbreak's USB payload listener (SINON in our runs) |
| `scripts/` | `prepare-stick.sh`, `build-socketonly-shim.sh`, `capture-cluster.sh`, `install-boot-unit.sh` |
| `CHANGES.md` | What we changed vs the upstream ioniq5-mods share |

## Reading path

1. `docs/ARCHITECTURE.md` — get the mental model (5 minutes).
2. `docs/REPRODUCE.md` — build and activate from a clean checkout.
3. `docs/RUNBOOK.md` — day-to-day operating recipe and troubleshooting.
4. `docs/TESTING.md` — what to do in the car.
5. `docs/FINDINGS-2026-12-02.md` — the evidence behind the open items.

## Quick start (reproducible)

The full from-zero recipe is in **`docs/REPRODUCE.md`**; short version:

```sh
cd build/iap2-bridge
HOST=uname@<unit> PORT=2222 ./collect_from_unit.sh   # unit framework/libs/stock vbtd
SHARE=/path/to/iap2-bridge-share ./build_iap2bt.sh   # or the share's prebuilt iap2bt
OPUS=/path/to/share/third_party/opus-1.6.1 ../../scripts/build-socketonly-shim.sh
CPINC=/tmp/cpaac-sock/cpaac.inc SHARE=/path/to/share ./make_bundle.sh

cd ../..
BUNDLE=build/iap2-bridge/bundle scripts/prepare-stick.sh /Volumes/<stick> deploy
```

The `deploy` marker copies the bundle, installs the systemd boot unit, sets autostart and reboots;
pair the phone once. **No SSH is needed for the activation.**

Runtime A/B knobs (persistent files or USB stick):

```
/rw_data/om/iap2/display.conf   n1=… n2=… n3=… n4=… n5=… n6=…
/rw_data/om/iap2/alsa.conf      buffer_us=… period_us=… resample=0|1
/rw_data/om/iap2/margin.conf    extra_ms=…
/rw_data/om/iap2/extra.conf     hud_tty=/dev/ttyS1   (cluster/HUD turn-by-turn)
USB: iap2_display.conf / iap2_alsa.conf / iap2_margin.conf
```

## Access & recovery

- While the bridge runs, `wlan0` is the AP (`IONIQ6-CarPlay`, 5 GHz ch149). The unit is reachable
  from an AP client at the address `wlan0` has (runs: `192.168.68.150:2222`; upstream documents
  `10.42.0.1`). The Mac loses home internet on that AP: tether via iPhone USB or Ethernet.
- To get SSH at home **without joining the AP**, use the USB control payload: a `disable-ap` marker
  removes autostart, reboots stock, and the Wi-Fi/SSH payload brings up the home network.
  `enable-ap` restores AP/CarPlay. See `usb-control/README.md`.
- Emergency with no AP: insert the jailbreak payload stick at boot (station Wi-Fi + dropbear). The two
  are mutually exclusive on `wlan0`.
- Rollback: `sh /rw_data/om/iap2/iap2_bridge.sh off`, remove `/rw_data/om/iap2/autostart`, reboot.

## Hardware / environment

| | |
|---|---|
| Car | Hyundai IONIQ 6, EU (same Gen5W firmware as the IONIQ 5; not ccNC) |
| Firmware | `CE_E.EUR.S5W_L.001.001.260128` (update method differs from the IONIQ 5; stack does not) |
| Unit | rooted , dropbear SSH :2222, `/rw_data` writable |
| SoC / Wi-Fi / BT | Intel Atom A3930, BCM4359 (dhd), kernel 4.1 |

## Credits & license

Builds on the `ioniq5-mods` iap2-bridge share and **LIVI** (https://github.com/f-io/LIVI,
GPL-3.0-or-later). `vendor/cpaac.c` and `templates/iap2_bridge.sh.in` are derived from it and keep
its license. See `LICENSE` and `NOTICE.md`. Binaries, secrets (`AP.txt`, PSK) and the unit's
firmware files are **not** committed.
