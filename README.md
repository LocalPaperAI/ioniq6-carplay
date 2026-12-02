# IONIQ 6 — Wireless CarPlay (Gen5W, 260128)

Private working repository for the **wireless CarPlay bridge** on our Hyundai IONIQ 6 head unit.
Same Gen5W firmware family as the IONIQ 5 (not ccNC; only the update method differs). The unit is
rooted and there is **no external CarPlay dongle**: the car's own receiver does the AirPlay.

**Status: WORKING** — wireless CarPlay starts by itself at every boot, with media audio from the
car's speakers. Last car test: 2026-12-02.

| Open item | State |
|---|---|
| Display scale (DPI) differs from wired CarPlay | Cause identified; a physical-size-only override breaks the viewport. Needs the OEM DisplayInfo (iAP2) or matching view areas |
| Occasional audio pops | Output-side sample-time jumps; ALSA diagnostics built, A/B pending |
| ~1 s delay on car-initiated track changes | Suspect the iAP2 tunnel; A/B pending |
| No artist/title on cluster/HU | The phone drops Bluetooth (no AVRCP); the OEM path is `iAP2Service`/`/tmp/iAp2Socket` or the cluster CAN/IL channel |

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
| `docs/ARCHITECTURE.md` | Data path, boot sequence, OEM integration, USB control state machine |
| `docs/RUNBOOK.md` | Complete build → deploy → verify → troubleshoot recipe |
| `docs/TESTING.md` | Car-session checklist (AP toggle, deploy, captures, A/B, recovery) |
| `docs/FINDINGS-2026-12-02.md` | Measurements: display descriptors, playout, audio output path |
| `build/iap2-bridge/` | Generator, bundle/push scripts, vbtd patch data, cpaac incs, boot unit |
| `templates/iap2_bridge.sh.in` | Modified upstream orchestration script |
| `vendor/cpaac.c` | Modified shim (audio fix + diagnostics) |
| `usb-control/` | Offline AP↔stock toggle, deploy, collect — via the SINON USB listener |
| `scripts/install-boot-unit.sh` | Installs the systemd boot unit + autostart flag |
| `CHANGES.md` | What we changed vs the upstream ioniq5-mods share |

## Reading path

1. `docs/ARCHITECTURE.md` — get the mental model (5 minutes).
2. `docs/RUNBOOK.md` — the reproducible recipe.
3. `docs/TESTING.md` — what to do in the car.
4. `docs/FINDINGS-2026-12-02.md` — the evidence behind the open items.

## Current capabilities

| Capability | Status |
|---|---|
| Wireless CarPlay + media audio | Working |
| Start at boot (no Mac needed) | Working |
| Media audio AAC-LC 102 | Working via `libcpaac` |
| Siri / phone calls | Implemented (Opus 16/24 kHz, echo cancelling); not fully re-verified |
| Ringtone / alerts in PCM | Flag ready (`iap2_alertpcm`) |
| Cluster/HU now-playing | Not working in wireless (path identified) |
| CarPlay video on the cluster | Not supported by the OEM design (one AirPlay display; cluster is a data channel) |
| Display scale identical to wired | Open (see findings) |

## Quick start (Mac with the build tree populated)

```sh
# 1. build the shim for this unit's framework, then the bundle
cd build/iap2-bridge
CPINC=$PWD/cpaac-diag/cpaac.inc \
SHARE=/tmp/mods/ioniq5-mods-share/iap2-bridge \
  bash make_bundle.sh

# 2. push + start one session (the AP takes wlan0, the SSH link drops)
bash push_bundle.sh

# 3. or install the permanent boot unit
scripts/install-boot-unit.sh sinon@192.168.68.150 2222
```

Runtime A/B knobs (persistent files or USB stick):

```
/rw_data/om/iap2/display.conf   n1=… n2=… n3=… n4=… n5=… n6=…
/rw_data/om/iap2/alsa.conf      buffer_us=… period_us=… resample=0|1
/rw_data/om/iap2/margin.conf    extra_ms=…
USB: iap2_display.conf / iap2_alsa.conf / iap2_margin.conf
```

## Access & recovery

- While the bridge runs, `wlan0` is the AP (`IONIQ6-CarPlay`, 5 GHz ch149). The unit is reachable
  from an AP client at the address `wlan0` has (runs: `192.168.68.150:2222`; upstream documents
  `10.42.0.1`). The Mac loses home internet on that AP: tether via iPhone USB or Ethernet.
- To get SSH at home **without joining the AP**, use the USB control payload: a `disable-ap` marker
  removes autostart, reboots stock, and the Wi-Fi/SSH payload brings up the home network.
  `enable-ap` restores AP/CarPlay. See `usb-control/README.md`.
- Emergency with no AP: insert the SINON payload stick at boot (station Wi-Fi + dropbear). The two
  are mutually exclusive on `wlan0`.
- Rollback: `sh /rw_data/om/iap2/iap2_bridge.sh off`, remove `/rw_data/om/iap2/autostart`, reboot.

## Hardware / environment

| | |
|---|---|
| Car | Hyundai IONIQ 6, EU (same Gen5W firmware as the IONIQ 5; not ccNC) |
| Firmware | `CE_E.EUR.S5W_L.001.001.260128` (update method differs from the IONIQ 5; stack does not) |
| Unit | rooted (SINON), dropbear SSH :2222, `/rw_data` writable |
| SoC / Wi-Fi / BT | Intel Atom A3930, BCM4359 (dhd), kernel 4.1 |

## Credits & license

Builds on the `ioniq5-mods` iap2-bridge share and **LIVI** (https://github.com/f-io/LIVI,
GPL-3.0-or-later). `vendor/cpaac.c` and `templates/iap2_bridge.sh.in` are derived from it and keep
its license. See `LICENSE` and `NOTICE.md`. Binaries, secrets (`AP.txt`, PSK) and the unit's
firmware files are **not** committed.
