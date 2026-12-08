# Reproducing the wireless-CarPlay activation

This is the from-zero recipe: from a **rooted** Gen5W unit to wireless CarPlay with media audio and
autostart, using only this repository plus the external inputs listed below. The activation itself
(bundle + systemd boot unit + autostart) is done with a **USB stick, no SSH**.

Status: the reference car (IONIQ 6, `CE_E.EUR.S5W_L.001.001.260128`) runs wireless CarPlay at
boot with zero-glitch media audio ([docs/fixAudio.md](fixAudio.md)), Siri/phone calls, Apple Maps
and Google Maps cluster+HUD turn-by-turn (`hud_tty`), and native wired-equivalent display scale.
Open items: Waze cluster TBT and wireless cluster Now Playing metadata. Note: the 2026-12-08/09
refactor commits are locally build-verified and pending car verification.

## Requirements

| Input | Where to get it | Notes |
|---|---|---|
| Rooted unit + USB payload listener (any jailbreak; SINON is the reference) | the root procedure (separate) | `/rw_data` writable; the listener runs `payload.sh` from a FAT/exFAT stick |
| macOS build host | — | `zig` (0.13/0.14 tested), Homebrew `llvm` (`clang`/`llvm-nm`/`llvm-readelf`/`llvm-objdump`/`llvm-objcopy`), `rustup` stable + `x86_64-unknown-linux-musl`, `python3` |
| Unit framework | `build/iap2-bridge/unit/libCarPlayAppFramework.so` | must be this unit's file; the shim is ABI-bound (reference sha `e3603e6b…`) |
| Unit glibc 2.25 libs | `build/iap2-bridge/unitlibs/` | `libc.so.6 libdl.so.2 libpthread.so.0 libm.so.6 libgcc_s.so.1` |
| Unit stock vbtd-51 | `build/iap2-bridge/vbtd51-stock` | reference sha `55e21d07…`; the patch checks it |
| Upstream ioniq5-mods iap2-bridge share | vendored: `third_party/ioniq5-mods/iap2-bridge` | base for `iap2bt` source/Cargo and **opus 1.6.1** (GPL-3.0-or-later; `SHARE-NOTES.md`); the build scripts default to it; our modified template/source are in this repo |
| USB stick | — | exFAT; a static busybox is optional (any name; `sinon-busybox` in our runs) — the payload falls back to `/bin/busybox` |

The unit files are proprietary and **not** committed (see `.gitignore` / `NOTICE.md`). Pull them
once with `collect_from_unit.sh` (SSH) or copy them from the unit's rootfs image.

## 1. Collect the unit inputs

```sh
cd build/iap2-bridge
HOST=<ssh-user>@<unit> PORT=2222 ./collect_from_unit.sh   # your jailbreak account; sinon in the SINON setup
```

This writes `unit/libCarPlayAppFramework.so`, `unitlibs/*`, `vbtd51-stock` and prints the shas.
Check against the reference table at the bottom. A different framework breaks the audio; a
different stock vbtd aborts the patch.

## 2. Build `iap2bt`

```sh
build/iap2-bridge/build_iap2bt.sh
```

Defaults to the vendored `third_party/ioniq5-mods/iap2-bridge` (override with `SHARE=...`).
Produces a static musl `ET_EXEC` binary (the PIE default segfaulted on the unit; reference sha
`5fb8e4ea…`).

## 3. Build the audio shim (`libcpaac.so`)

```sh
scripts/build-socketonly-shim.sh
```

Compiles `vendor/cpaac.c` against the unit's glibc 2.25 libs and `libCarPlayAppFramework.so` with
`-DCPAAC_ALSA_WRITE_HOOKS=0 -DCPAAC_IAP2_LOG_MAX=2000` (exact-frame timeline + per-handle EMA
delay smoothing enabled by default, `/tmp/iAp2Socket` logging capped at 2000 frames, heavy WAV/PCM
diagnostics opt-in via `cpaac.diag`). Output: `/tmp/cpaac-sock/libcpaac.so` + `cpaac.inc`.

## 4. Build the bundle & USB release

```sh
CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh
scripts/make-release.sh
```

Inputs: `templates/iap2_bridge.sh.in`, the patched vbtd built from the stock (`cave.s` +
`mkpatch_mac.py`; reference patched sha `7be16555…`), `iap2bt`, `libcpaac.so`, and `AP.txt` (PSK,
generated if absent — gitignored, keep secret). `make-release.sh` generates verified `SHA256SUMS`
manifests at both the release root and `usb/SHA256SUMS`.

## 5. Activate via the stick (no SSH)

```sh
./install.sh /Volumes/<STICK>
```

`install.sh` copies the release (`payload.sh`, `iap2/*`, `scripts/preflight.sh`, `SHA256SUMS`),
clears stale markers, verifies `SHA256SUMS` on the stick, and arms `deploy`. Insert the stick in
the car (parked, head unit fully booted): `payload.sh` runs `scripts/preflight.sh`, verifies
`SHA256SUMS`, installs `/rw_data/om/iap2/*` + `om-iap2-boot.service`, enables autostart, and
reboots.

At boot the unit binds the shim **before** `AppProjection`, installs the patched vbtd as a real
file at `/tmp/vbtd`, brings up the 5 GHz AP with link-local IPv6, and starts `iap2bt`. Pair the
phone once over Bluetooth ("Ioniq 6"); it receives the AP credentials and starts CarPlay.

No Mac/SSH is needed after the deploy. The service install is idempotent (safe to re-deploy).

## 6. Verify

- AP `IONIQ6-CarPlay` (5 GHz ch149); `iap2bt.log` milestones: ListenSPP ~2.5 s, phone BT ~7 s,
  session ~11 s, tunnel CarPlay **~14 s**; bootrun done ~22 s (reference run).
- CarPlay on the screen and media audio from the car's speakers.
- `/rw_data/om/iap2-bridge-boot.log`: `boot unit` path, shim bound, patched vbtd reused.

## 7. Optional: turn-by-turn on cluster/HUD

Put `iap2/extra.conf` with `hud_tty=/dev/ttyS1` on the stick for the deploy (or copy it to
`/rw_data/om/iap2/extra.conf`); the boot appends it. With Apple Maps guidance the cluster and HUD
show the maneuvers (`hud: guidance started`, `hud: maneuver #`). A parked `hud-demo` marker tests
the CAN path without navigation.

## 8. Recovery

- `disable-ap` marker: remove autostart, reboot stock, home Wi-Fi + SSH; `enable-ap`: back to AP.
- `sh /rw_data/om/iap2/iap2_bridge.sh off`; remove `/rw_data/om/iap2/autostart`; reboot.
- The boot unit can be disabled with `systemctl disable om-iap2-boot.service` (needs a shell).

## Reference artifact shas

| Artifact | sha256 |
|---|---|
| `iap2bt` | `5fb8e4ea4f3b55a3e8ccfecc51a77e998708a563294b68a5c0de8e54e51bcf1b` |
| known-good `libcpaac.so` (share original) | `164981b9202e2b2951d8dd2b6467ebad3d38ba7dbe2c02f0324345f67c9a6446` |
| socket-only shim (this repo, toolchain-dependent) | `7d031e44…` |
| stock `vbtd-51` | `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0` |
| patched `vbtd-51` | `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc` |
| unit `libCarPlayAppFramework.so` | `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2` |

## Deliberately not committed

`iap2bt`, `libcpaac.so`, patched vbtd, the unit framework/libs/firmware, `unit-bin/`, `logs/`,
`AP.txt`/PSK, build outputs (`bundle/`, `cpaac-out/`, `cpaac-diag/`, `/tmp/cpaac-sock`). See
`NOTICE.md`; the modified template and shim source remain under the upstream GPL-3.0.
