# Reproducing the wireless-CarPlay activation

This is the from-zero recipe: from a **rooted** Gen5W unit to wireless CarPlay with media audio and
autostart, using only this repository plus the external inputs listed below. The activation itself
(bundle + systemd boot unit + autostart) is done with a **USB stick, no SSH**.

Status: the reference car (IONIQ 6, `CE_E.EUR.S5W_L.001.001.260128`) runs the known-good bundle
`164981b9` + patched vbtd + iap2bt `5fb8e4ea`; wireless CarPlay starts at boot, turn-by-turn
Apple Maps draws on cluster+HUD (`hud_tty`), and the display scale matches wired. Open items:
now-playing/phone metadata, occasional pops — see `README.md` / `docs/FINDINGS-2026-12-02.md`.

## Requirements

| Input | Where to get it | Notes |
|---|---|---|
| Rooted unit + USB payload listener (any jailbreak; SINON is the reference) | the root procedure (separate) | `/rw_data` writable; the listener runs `payload.sh` from a FAT/exFAT stick |
| macOS build host | — | `zig` (0.13/0.14 tested), `llvm@22` (`llvm-nm`/`llvm-readelf`/`llvm-objdump`), `rustup` stable + `x86_64-unknown-linux-musl`, `python3` |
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
SHARE=/path/to/iap2-bridge-share ./build_iap2bt.sh
```

Static musl ET_EXEC (the script forces static relocation; the PIE default segfaulted on the unit).
Or use the share's prebuilt `target/x86_64-unknown-linux-musl/release/iap2bt` (reference sha
`5fb8e4ea…`).

## 3. Build the audio shim (`libcpaac.so`)

The car's **known-good** is `164981b9…` (built from the share's original `cpaac/cpaac.c`). The
reproducible, audio-safe build from this repo is the **socket-only** variant:

```sh
OPUS=/path/to/share/third_party/opus-1.6.1 \
  ../../scripts/build-socketonly-shim.sh
```

It compiles `vendor/cpaac.c` after removing the ALSA interposer section (those hooks killed
CarPlay when playback started) and keeps the audio fix + `/tmp/iAp2Socket` logging (cap 2000
messages). Output: `/tmp/cpaac-sock/libcpaac.so` + `cpaac.inc`.

The full vendor build (`build_cpaac_zig.sh`) includes the ALSA diagnostics: use it only in
log-only/wired mode, never with the audio fix active. The socket-only wireless audio is the next
car test; the known-good remains the fallback.

## 4. Build the bundle

```sh
CPINC=/tmp/cpaac-sock/cpaac.inc SHARE=/path/to/share ./make_bundle.sh
```

Inputs: the repo's `templates/iap2_bridge.sh.in`, the patched vbtd built from the stock
(`cave.s` + `mkpatch_mac.py`; reference patched sha `7be16555…`), `iap2bt`, `libcpaac.so`, and
`AP.txt` (SSID/PSK, generated if absent — keep it secret; it is gitignored). The script embeds the
vbtd sha and the SSID and runs `bash -n`; `bundle/DEPLOY.md` records the shas.

## 5. Activate via the stick (no SSH)

```sh
BUNDLE=/path/to/repo/build/iap2-bridge/bundle \
  scripts/prepare-stick.sh /Volumes/<stick> deploy
```

`prepare-stick.sh` copies `payload.sh`, `iap2/{iap2_bridge.sh,iap2bt,libcpaac.so,
om-iap2-boot.service}`, the cluster-capture script, and an empty `display.conf`. Insert the stick:
the jailbreak listener runs the payload; the `deploy` branch copies the files, installs
`/etc/systemd/system/om-iap2-boot.service` (+ `multi-user.target.wants` symlink), sets
`/rw_data/om/iap2/autostart` and `boot.trial=0`, then reboots.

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
