# IONIQ 6 — Wireless CarPlay (Gen5W_L, 260128)

Native, **dongle-free wireless Apple CarPlay** for rooted Hyundai/Kia **Gen5W_L** head units
(Linux, build `260128`). The car's own stock AirPlay receiver (`AppProjection`) handles the
session — no external CarPlay box is needed.

**Status: WORKING** — starts automatically at every boot with zero-glitch media audio, native
display scaling, and cluster + HUD turn-by-turn navigation (Apple Maps and Google Maps).

| Component | Status | Notes |
|---|---|---|
| Wireless CarPlay at boot (no dongle) | **Working** | `om-iap2-boot.service` + autostart |
| Phone pairing + 5 GHz AP bootstrap | **Working** | BT iAP2 via patched `vbtd` + `iap2bt` (`IONIQ6-CarPlay`) |
| Media audio (AAC-LC 102 via `libcpaac.so`) | **Fixed** | Exact-frame timeline (`frames=1`) + per-handle EMA delay (`ema_ms=500`), 0 glitches ([docs/fixAudio.md](docs/fixAudio.md)) |
| Display scale / DPI (matches wired) | **Fixed** | AirPlay screen descriptor override |
| Cluster + HUD turn-by-turn (Apple Maps & Google Maps) | **Working** | Via iAP2 route guidance (`hud_tty=/dev/ttyS1`) |
| Offline USB install / rollback (`install.sh`) | **Working** | Fail-closed preflight gate + `SHA256SUMS` check |
| Siri / phone calls (Opus 16/24 kHz + ECNR) | **Partial** | Implemented; needs full re-verification |
| Ringtone / alerts in PCM (`iap2_alertpcm`) | **Partial** | Opt-in flag ready |
| Waze → cluster/HUD TBT | **Open** | Waze does not emit iAP2 route guidance |
| Cluster/HU now-playing (artist/title) | **Open** | Needs OEM `iAP2Service`/CAN path |
| ~1 s delay on car-initiated track changes | **Open** | iAP2 tunnel hypothesis |
| CarPlay video on the instrument cluster | **Not possible** | Single `HDMI-A-1` display by OEM hardware design |
| Vehicle CAN/D-Bus mapping | **TODO** | [docs/TODO-VEHICLE-MAPPING.md](docs/TODO-VEHICLE-MAPPING.md) |
| EV routing (Apple Maps charging stops) | **TODO** | [docs/TODO-EV-ROUTING.md](docs/TODO-EV-ROUTING.md) |
| CarPlay Ultra via LIVI | **TODO** | [docs/TODO-CARPLAY-ULTRA-LIVI.md](docs/TODO-CARPLAY-ULTRA-LIVI.md) |

---

## How it works

```mermaid
flowchart LR
  phone[iPhone] -- "BT · iAP2 SPP" --> vbtd["patched vbtd (/tmp/vbtd)"]
  vbtd -- "FIFO tap (RX/TX)" --> iap2bt["iap2bt (LIVI)"]
  iap2bt -- "0x5703 Wi-Fi creds + 0x4301 StartSession" --> phone
  phone -- "Wi-Fi · 5 GHz AP" --> wlan["wlan0 AP"]
  phone -- "AirPlay · RTSP :7000" --> app["AppProjection (stock)"]
  app -- "PCM" --> alsa["DeviceALSA → plug:main_mixer"]
  app -. "AAC/Opus + playout fix + iAP2 tunnel" .-> shim["libcpaac.so (bind-mounted)"]
```

1. **Bluetooth iAP2 bootstrap:** Hyundai shipped this SKU wired-only (`vbtd` SPP listen is a stub).
   A runtime-patched copy of `vbtd` taps the SPP link to `iap2bt`, which authenticates with the
   car's MFi chip and sends the 5 GHz AP credentials + `CarPlayStartSession`.
2. **Audio & playout shim (`libcpaac.so`):** Bind-mounted over `/app/lib/libCarPlayAppFramework.so`
   *before* `AppProjection` starts. It advertises AAC-LC 102 + Opus, decodes via the unit's
   GStreamer, encodes mic audio with statically linked `libopus`, bridges in-session iAP2, and
   eliminates audio pops with an exact-frame timeline + per-handle smoothed `snd_pcm_delay`.

---

## Quick start (USB-only install)

> **Prerequisites:** Rooted Linux Gen5W_L (`260128`) with a Broadcom Wi-Fi radio and writable
> `/rw_data`. Android Gen5W units and Wi-Fi-less units (some EV6 trims) are **not supported**.
> See [docs/SUPPORTED.md](docs/SUPPORTED.md) and [docs/INSTALL.md](docs/INSTALL.md).

### 1. Build from source (macOS)

```sh
# 1. Collect your own unit's proprietary inputs over SSH (never committed)
HOST=<ssh-user>@<unit> PORT=2222 build/iap2-bridge/collect_from_unit.sh

# 2. Build iap2bt (static musl Rust), libcpaac.so (Zig -> glibc 2.25), and the bundle
build/iap2-bridge/build_iap2bt.sh
scripts/build-socketonly-shim.sh
CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh

# 3. Assemble release and arm a USB stick
scripts/make-release.sh
./install.sh /Volumes/<STICK>
```

### 2. Install in the car (parked, no SSH required)

1. Turn ignition/accessory on and wait for the head unit to finish booting.
2. Insert the USB stick. The payload runs `scripts/preflight.sh` (verifying stock hashes and the
   Broadcom Wi-Fi radio) and checks `SHA256SUMS`. If anything mismatches, it exits untouched and
   writes `INSTALL.log`.
3. On success, it installs the bundle + `om-iap2-boot.service`, enables autostart, and reboots.
   Remove the stick during reboot.
4. Pair your iPhone once over Bluetooth and accept the CarPlay prompt.

### 3. Rollback

- **Full uninstall:** `./install.sh --uninstall /Volumes/<STICK>` and insert in the car.
- **Temporary stock boot (home Wi-Fi + SSH):** place an empty `disable-ap` file at the stick root
  and insert; `enable-ap` restores wireless CarPlay. See [usb-control/README.md](usb-control/README.md).

---

## Repository layout

| Path | Description |
|---|---|
| [vendor/cpaac.c](vendor/cpaac.c) | `libcpaac.so` shim: AAC/Opus codecs, `/info` & Bonjour identity, in-session iAP2 tunnel, exact-frame playout fix |
| [templates/iap2_bridge.sh.in](templates/iap2_bridge.sh.in) | Head-unit runtime orchestration (`boot`, `bootrun`, `on`, `status`, `off`) |
| [usb-control/payload.sh](usb-control/payload.sh) | Offline USB stick controller (preflight, deploy, rollback, AP/stock toggle, live audio switches) |
| [usb-control/probes.sh](usb-control/probes.sh) | Optional read-only UI/rootfs/D-Bus probes (not required for CarPlay) |
| [build/iap2-bridge/](build/iap2-bridge/) | Host build pipeline (`collect_from_unit.sh`, `mkpatch_mac.py`, `cave.s`, `build_cpaac_zig.sh`, `make_bundle.sh`) |
| [scripts/](scripts/) | `preflight.sh`, `make-release.sh`, `prepare-stick.sh`, `build-socketonly-shim.sh`, `capture-cluster.sh` |
| [install.sh](install.sh) | One-command USB stick installer / uninstaller |
| [docs/](docs/) | [ARCHITECTURE.md](docs/ARCHITECTURE.md), [INSTALL.md](docs/INSTALL.md), [REPRODUCE.md](docs/REPRODUCE.md), [RUNBOOK.md](docs/RUNBOOK.md), [fixAudio.md](docs/fixAudio.md), [SUPPORTED.md](docs/SUPPORTED.md), and roadmap TODOs |
| [third_party/ioniq5-mods/](third_party/ioniq5-mods/) | Vendored GPL-3.0 upstream base (`iap2bt` Rust source + `opus-1.6.1`) |

---

## Runtime & diagnostics flags

Compiled defaults require **no configuration files** (`frames=1`, `ema_ms=500`, heavy diagnostics
and UDP sniffing **off** by default to protect eMMC flash).

| Stick marker | Effect |
|---|---|
| `disable-ap` / `enable-ap` | Switch between stock boot (home Wi-Fi + SSH) and CarPlay AP |
| `collect` / `collect-keep` | Copy logs + system diagnostics to `collected/` and `diag/` (no reboot) |
| `diag-on` / `diag-off` | Enable/disable heavy diagnostics (DLT live collector, channel monitor, shim WAV/spectral check) |
| `sniff-on` / `sniff-off` | Enable/disable 15-minute UDP pcap capture on `wlan0` at boot |
| `frames-off` / `frames-on` | Live A/B toggle for exact-frame timeline |
| `delay-off` / `delay-on` | Live A/B toggle for `snd_pcm_delay` EMA smoothing |
| `finalize` | Reset persistent audio config to compiled defaults, re-arm autostart, dump state |
| `reboot` | Clean head-unit reboot (no pinhole) |

---

## Hardware & credits

- **Target:** Hyundai IONIQ 6 (EU), Gen5W_L firmware `CE_E.EUR.S5W_L.001.001.260128`, Intel Atom A3930, Broadcom BCM4359 (`bcmdhd`), Linux 4.1, glibc 2.25.
- **Credits & license:** Built on `ioniq5-mods` and [LIVI](https://github.com/f-io/LIVI) (GPL-3.0-or-later). See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md). Proprietary Hyundai/LG binaries, secrets (`AP.txt`), and unit logs are never committed.
