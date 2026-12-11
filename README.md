<div align="center">

# addioCable — Native Wireless CarPlay for Hyundai Gen5W_L

**Dongle-free wireless Apple CarPlay for rooted Hyundai/Kia Linux Gen5W_L head units**

[![Status](https://img.shields.io/badge/status-working-2ea44f?style=flat-square)](docs/RUNBOOK.md)
[![Firmware](https://img.shields.io/badge/Gen5W__L-260128-0969da?style=flat-square)](docs/SUPPORTED.md)
[![Audio](https://img.shields.io/badge/audio-0%20glitches-2ea44f?style=flat-square)](docs/fixAudio.md)
[![Install](https://img.shields.io/badge/install-USB%20only%20%2F%20reversible-6f42c1?style=flat-square)](docs/INSTALL.md)
[![License](https://img.shields.io/badge/license-GPL--3.0--or--later-blue?style=flat-square)](LICENSE)

*No external CarPlay box. No firmware flashing. Starts automatically at every boot using the car's own stock AirPlay receiver.*

[Quick Start](#quick-start) · [How It Works](#how-it-works) · [Status](#feature-status) · [USB Controls](#usb-control-markers) · [Docs](#documentation)

</div>

---

> [!IMPORTANT]
> **Supported vehicles (Linux Gen5W_L `260128` + Broadcom Wi-Fi + writable `/rw_data`):**
> - **Hyundai IONIQ 6** — **Verified** (`3gen` cluster TBT, `IONIQ6-CarPlay` AP)
> - **Hyundai Inster** — **Verified** (auto-detected `2D` cluster TBT, `Inster-CarPlay` AP)
> - **Hyundai IONIQ 5** — **Potentially supported (untested)** (same Linux Gen5W_L `260128` stack & `3gen` cluster)
>
> Android-based Gen5W units and Wi-Fi-less units (some EV6 trims) are **not supported**.
> The USB installer runs a fail-closed [preflight check](scripts/preflight.sh) and refuses unsupported units without changing a single file.

---

## Highlights

- **Zero external hardware** — unlocks wireless CarPlay directly on the stock `AppProjection` receiver.
- **Starts at boot** — `om-iap2-boot.service` binds the shim and patches `vbtd` before `AppProjection` launches.
- **Glitch-free media audio** — AAC-LC 102 decoding via the unit's GStreamer plus an exact-frame playout timeline & per-handle EMA delay smoothing (**0 AirPlay glitches, 0 sample-time jumps**; see [docs/fixAudio.md](docs/fixAudio.md)).
- **Cluster & HUD navigation** — turn-by-turn directions work on both the instrument cluster and HUD with **Apple Maps** and **Google Maps**.
- **Native display scaling** — matches wired CarPlay DPI (`1920×720`, `292×110 mm`).
- **Safe & 100% reversible** — no firmware partitions are modified; rollback with a single USB stick (`./install.sh --uninstall`).

---

## Feature Status

| Feature | State | Details |
|---|:---:|---|
| Wireless CarPlay at boot | **Working** | Automatic via `om-iap2-boot.service` + autostart |
| BT iAP2 pairing & 5 GHz AP | **Working** | Patched `vbtd` + `iap2bt` (auto-named `IONIQ6-CarPlay` / `Inster-CarPlay`, ch149) |
| Media audio (AAC-LC 102) | **Fixed** | Exact-frame timeline (`frames=1`) + EMA delay (`ema_ms=500`) |
| Cluster + HUD turn-by-turn | **Working** | Verified on **IONIQ 6** (`3gen`) and **Inster** (`2D`, auto-detected) with **Apple Maps** & **Google Maps** |
| Display scale / DPI | **Fixed** | Matches wired CarPlay |
| Offline USB install & rollback | **Working** | Fail-closed `preflight.sh` + `SHA256SUMS` verification |
| Siri & phone calls | **Working** | Opus 16/24 kHz + echo cancelling (ECNR) |
| Ringtone / alerts in PCM | **Partial** | Opt-in flag (`iap2_alertpcm`) ready |
| Waze cluster/HUD TBT | **Open** | Waze does not emit iAP2 route guidance |
| Now Playing metadata & album art (HU + cluster) | **Working** | Bridged via `iap2bt` -> `/run/iap2bt/cpnp.down` -> `libcpaac.so` `/tmp/iAp2Socket` proxy (car-verified) |
| CarPlay video on cluster | **Not possible** | Hardware limit: single `HDMI-A-1` output |

<details>
<summary><strong>Roadmap (separate TODO tracks)</strong></summary>

- **Vehicle CAN / D-Bus Mapping Toolkit** — [docs/TODO-VEHICLE-MAPPING.md](docs/TODO-VEHICLE-MAPPING.md) *(shared foundation for EV routing, cluster metadata, and climate)*
- **EV Routing in Apple Maps** — [docs/TODO-EV-ROUTING.md](docs/TODO-EV-ROUTING.md) *(live SOC, range, and charging stops via iAP2)*
- **CarPlay Ultra via LIVI** — [docs/TODO-CARPLAY-ULTRA-LIVI.md](docs/TODO-CARPLAY-ULTRA-LIVI.md) *(evaluating LIVI on the main display for climate/radio dock)*

</details>

---

## How It Works

```mermaid
flowchart LR
  subgraph Phone["iPhone"]
    ios["iOS CarPlay"]
  end

  subgraph HU["Head Unit (Linux Gen5W_L)"]
    vbtd["patched vbtd<br/>(/tmp/vbtd)"]
    iap2bt["iap2bt (LIVI)<br/>iAP2 + MFi + HUD"]
    wlan["wlan0 · 5 GHz AP<br/>IONIQ6-CarPlay"]
    app["AppProjection<br/>(stock AirPlay receiver)"]
    shim["libcpaac.so<br/>(bind-mounted shim)"]
    alsa["DeviceALSA<br/>plug:main_mixer"]
  end

  ios -- "BT RFCOMM · iAP2" --> vbtd
  vbtd -- "RX/TX FIFOs" --> iap2bt
  iap2bt -- "Wi-Fi creds + StartSession" --> ios
  ios -- "5 GHz Wi-Fi · AirPlay :7000" --> wlan --> app
  app -. "AAC/Opus · playout fix · iAP2 tunnel" .-> shim
  app -- "PCM" --> alsa
```

1. **Bluetooth bootstrap:** Hyundai shipped this SKU wired-only (`vbtd`'s SPP listener is a stub). A runtime-patched copy of `vbtd` taps SPP bytes to `iap2bt`, which authenticates using the car's own MFi chip and hands the iPhone the 5 GHz AP credentials + `CarPlayStartSession`.
2. **Audio & session shim (`libcpaac.so`):** Bind-mounted over `/app/lib/libCarPlayAppFramework.so` *before* `AppProjection` starts (so `AppProjection` stays signature-intact). It advertises AAC-LC 102 and Opus, decodes via GStreamer, encodes mic audio with statically linked `libopus`, bridges in-session iAP2, and eliminates audio pops by replacing the unit's 1 ms-quantised `snd_pcm_delay` with an exact-frame timeline + per-handle EMA.

---

## Quick Start

### 1. Build on macOS

> Requires `zig`, Homebrew `llvm`, `rustup` (`x86_64-unknown-linux-musl`), and `python3`.
> Proprietary unit files are **never** included in this repo — collect them from your own head unit first.

```sh
# 1. Collect your own unit's stock framework, glibc 2.25 libs, and vbtd-51 over SSH
HOST=<ssh-user>@<unit> PORT=2222 build/iap2-bridge/collect_from_unit.sh

# 2. Build iap2bt (static musl), libcpaac.so (glibc 2.25), and the deployment bundle
build/iap2-bridge/build_iap2bt.sh
scripts/build-socketonly-shim.sh
CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh

# 3. Assemble the release and arm a FAT/exFAT USB stick
scripts/make-release.sh
./install.sh /Volumes/<STICK>
```

### 2. Deploy in the car *(parked, no SSH required)*

1. Start accessory/ignition and wait until the head unit finishes booting.
2. Insert the USB stick. `payload.sh` runs [scripts/preflight.sh](scripts/preflight.sh) and verifies `SHA256SUMS`.
   - If anything mismatches, it stops without modifying the unit and writes `INSTALL.log`.
   - If checks pass, it installs the bundle + `om-iap2-boot.service`, enables autostart, and reboots.
3. Unplug the stick while the unit reboots.
4. Pair your iPhone once over Bluetooth and accept the CarPlay prompt.

### 3. Rollback & SSH Access

| Goal | Action |
|---|---|
| **Full uninstall** | Run `./install.sh --uninstall /Volumes/<STICK>` and insert in the car |
| **Temporary stock boot** *(home Wi-Fi + SSH)* | Place an empty `disable-ap` file on the stick root and insert |
| **Re-enable CarPlay AP** | Place an empty `enable-ap` file on the stick root and insert |

---

## USB Control Markers

Compiled defaults need **zero configuration files** (`frames=1`, `ema_ms=500`). Heavy diagnostics and UDP sniffing are **off by default** to minimize eMMC flash wear on `/rw_data`.

<details>
<summary><strong>View all stick markers (offline control & A/B tuning)</strong></summary>

| Marker | Reboot? | Effect |
|---|:---:|---|
| `disable-ap` / `enable-ap` | Yes | Toggle between stock boot (home Wi-Fi + SSH) and CarPlay AP |
| `collect` / `collect-keep` | No | Copy logs + system diagnostics to `collected/` and `diag/` |
| `diag-on` / `diag-off` | No | Toggle heavy diagnostics (DLT live collector, tmpfs channel monitor, shim WAV/biquad) |
| `sniff-on` / `sniff-off` | Yes | Toggle 15-minute UDP pcap capture on `wlan0` at boot |
| `frames-on` / `frames-off` | No | Live A/B toggle for exact-frame playout timeline |
| `delay-on` / `delay-off` | No | Live A/B toggle for `snd_pcm_delay` 500 ms EMA |
| `finalize` | No | Reset audio config to compiled defaults, re-arm autostart, dump state |
| `reboot` | Yes | Clean head-unit reboot without using the pinhole |

See [usb-control/README.md](usb-control/README.md) for full details.

</details>

---

## Repository Map

| Path | Role |
|---|---|
| [vendor/cpaac.c](vendor/cpaac.c) | `libcpaac.so` shim — AAC/Opus codecs, `/info` & Bonjour identity, iAP2 tunnel, playout fix |
| [templates/iap2_bridge.sh.in](templates/iap2_bridge.sh.in) | Head-unit orchestration (`boot`, `bootrun`, `on`, `status`, `off`) |
| [usb-control/payload.sh](usb-control/payload.sh) | Offline USB stick controller (preflight, deploy, rollback, live audio toggles) |
| [usb-control/probes.sh](usb-control/probes.sh) | Optional read-only UI/rootfs/D-Bus probes *(not required for CarPlay)* |
| [build/iap2-bridge/](build/iap2-bridge/) | Host build toolchain (`collect_from_unit.sh`, `mkpatch_mac.py`, `cave.s`, `build_cpaac_zig.sh`, `make_bundle.sh`) |
| [scripts/](scripts/) | `preflight.sh`, `make-release.sh`, `prepare-stick.sh`, `build-socketonly-shim.sh`, `capture-cluster.sh` |
| [install.sh](install.sh) | One-command USB stick installer / uninstaller |
| [third_party/ioniq5-mods/](third_party/ioniq5-mods/) | Vendored GPL-3.0 upstream base (`iap2bt` Rust daemon + `opus-1.6.1`) |

---

## Documentation

- **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** — Data path, boot sequence, and OEM integration
- **[docs/INSTALL.md](docs/INSTALL.md)** & **[docs/REPRODUCE.md](docs/REPRODUCE.md)** — Step-by-step build and USB activation
- **[docs/RUNBOOK.md](docs/RUNBOOK.md)** & **[docs/TESTING.md](docs/TESTING.md)** — Day-to-day operation, troubleshooting, and car checklists
- **[docs/fixAudio.md](docs/fixAudio.md)** — Root cause and verification of the wireless audio stutter fix
- **[docs/SUPPORTED.md](docs/SUPPORTED.md)** — Target hardware & firmware compatibility matrix
- **[CHANGELOG.md](CHANGELOG.md)** — Release history and technical changes

---

## Target Hardware & Credits

<details>
<summary><strong>Hardware specs</strong></summary>

| | |
|---|---|
| **Vehicles** | **Hyundai IONIQ 6** (verified), **Hyundai Inster** (verified), **Hyundai IONIQ 5** (potentially supported, untested) — Linux Gen5W_L (not ccNC) |
| **Firmware** | `S5W_L.001.001.260128` |
| **SoC / OS** | Intel Atom A3930 · Linux 4.1 · glibc 2.25 |
| **Wi-Fi / BT** | Broadcom BCM4359 (`bcmdhd` PCIe/SDIO) · `vbtd-51` |

</details>

Built on `ioniq5-mods` and [LIVI](https://github.com/f-io/LIVI) (**GPL-3.0-or-later**); Hyundai Inster `2D` cluster CAN layout informed by [cohaolain/ndg](https://github.com/cohaolain/ndg). See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).
Proprietary Hyundai/LG binaries, secrets (`AP.txt`), and unit logs are strictly excluded and never committed.
