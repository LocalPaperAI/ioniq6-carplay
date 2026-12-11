# AGENTS.md — end-to-end install for the user

This repository installs **wireless CarPlay** on a rooted/jaibroken Hyundai/Kia **Gen5W_L**
(Linux, 260128). You (the agent) do the host-side work and the analysis; the user does the
physical steps (plug the stick, start the car, pair the phone, drive). Never claim a car step was
done unless the logs on the stick say so.

## Hard rules

- The proprietary Hyundai/LG files are **not** in this repo and must never be added or
  redistributed: `libCarPlayAppFramework.so`, `vbtd-51`, the glibc 2.25 libs, any firmware
  input. Collect them from the user's own unit with `build/iap2-bridge/collect_from_unit.sh`.
- Never commit/share `AP.txt` or the car's AP PSK, the user's logs/diagnostics, or the unit's
  firmware inputs. `third_party/ioniq5-mods/` is GPL-3.0-or-later (see its `SHARE-NOTES.md`);
  keep the attribution in `NOTICE.md`.
- Do not write to the user's USB stick, car, or head unit without the user's explicit approval.
  The first car test must be non-destructive; keep the pinhole/rollback at hand.

## Gates (stop if any fails)

1. Unit: Linux Gen5W_L, **260128** build; the preflight hashes `55e21d07…` (`vbtd-51`) and
   `e3603e6b…` (`libCarPlayAppFramework.so`), and a Broadcom Wi-Fi radio (SDIO).
   Android-based Gen5W variants and units with no Wi-Fi radio (some EV6; no `wlan0`, empty
   `/sys/bus/sdio/devices`) are **not supported**: wired CarPlay only.
2. The unit is rooted and `/rw_data` is writable; the user's jailbreak (SINON or any other) can run
   `payload.sh` from a FAT/exFAT stick. A static busybox on the stick is optional (any name; the
   payload falls back to the unit's `/bin/busybox`).
3. Host: macOS with `zig`, `llvm` and `rustup` (x86_64-unknown-linux-musl) plus `python3` for
   the build; `shasum`, `cmp`, `cp`. (Or a bundle already built from these sources.)

## Procedure

1. Read `docs/INSTALL.md`, `docs/REPRODUCE.md`, `docs/SUPPORTED.md`; confirm the gates above.
2. Collect the unit inputs over SSH (ask the user for access):
   `HOST=<ssh-user>@<unit> PORT=2222 build/iap2-bridge/collect_from_unit.sh` (the SSH account your
   jailbreak provides; the examples use `sinon`, the SINON account).
   Verify the shas against `docs/REPRODUCE.md`.
3. Build, using the vendored upstream (defaults point at `third_party/ioniq5-mods/`):
   `build/iap2-bridge/build_iap2bt.sh`; `scripts/build-socketonly-shim.sh`;
   `CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh` (fresh `AP.txt`).
4. Release: `scripts/make-release.sh`; `./install.sh /Volumes/<STICK>`; verify `SHA256SUMS`.
5. Car (user): engine/accessory on, head unit fully started; insert the stick. The payload runs
   `scripts/preflight.sh` first. If refused, read `INSTALL.log` and stop — nothing was changed.
   If OK, it deploys, sets autostart and reboots; remove the stick while it reboots.
6. Pair the iPhone once over Bluetooth; the AP is `IONIQ6-CarPlay`. Verify `INSTALL.log`,
   `CONTROL.log`, `collected/`, `/rw_data/om/iap2-bridge-boot.log`, `iap2bt.log`, and the
   screen/audio/Apple Maps TBT. The audio must show, in the boot log,
   `play-position mode: exact frames` and `delay smoothing: default`, and in
   `collected/cpaac-run.log` `glitches +0 (0 session)` with `frames: N reads exact` — nothing else
   to configure.
7. Known limits (do not promise these): **Waze** does not feed the iAP2 route guidance, so it has no
   cluster/HUD TBT (Apple Maps and **Google Maps** do work, user-verified 2026-12-06); no cluster
   now-playing in wireless; EV routing and CarPlay Ultra are TODOs.

   Audio (fixed since 2026-12-06, `docs/fixAudio.md`): the OEM receiver derives the play position as
   `samplesWritten - DeviceALSA::getDelay()`, `snd_pcm_delay` is quantised to whole milliseconds
   (1008..1872 frames) and the delay swings 18 ms because the phone writes in bursts. The shim ships
   two compiled defaults — `frames=1` (exact-frame timeline: the position advances by exactly what is
   read, so it never steps backwards) and `ema_ms=500` (smoothed delay) — measured as 0 AirPlay
   glitches and 0 sample-time jumps with unchanged margins. They are on with no configuration file.
   A stream reset after a call re-anchors the timeline once (one `frames: anchor at ...` line), which
   is expected. Revert per unit only to A/B: `frames=0` in `/rw_data/om/iap2/smooth.conf` or the live
   `frames-off` marker; `ema_ms=0` in `delay.conf` or `delay-off` for the raw delay.
8. Rollback: `./install.sh --uninstall /Volumes/<STICK>` and insert it; or the `disable-ap`
   marker; the pinhole as the last resort. Stock boot returns the home Wi-Fi + SSH.

## When it fails

Read `INSTALL.log`, `CONTROL.log`, `collected/` and the bridge logs before changing anything.
A preflight refusal means the unit's stock files differ: build/port per unit (`collect` +
`docs/REPRODUCE.md`); never bypass the gate. The reports go in `diagnostics/` (no personal data).

## Codebase conventions & state (2026-12-08)

- **Shim (`vendor/cpaac.c`):**
  - Compiled with `-DCPAAC_ALSA_WRITE_HOOKS=0 -DCPAAC_IAP2_LOG_MAX=2000` (no `awk`/`sed` source
    stripping). Never use `fstat()` directly — glibc 2.25 lacks a direct `fstat` symbol (use
    `lseek(fd, 0, SEEK_END)`).
  - Hot-path flags (`cpaac.off`, `frames`, `max_ms`, `ema_ms`) are cached with a 1 s refresh
    (`hot_cfg_get`), `snd_pcm_delay` EMA is per-handle (`DlySlot[8]`), `ds_thread` uses `poll()` to
    exit cleanly on reconnect, `g_session` is guarded by a recursive mutex, `cpaac.log` is capped at
    4 MB, and heavy diagnostics (WAV capture + biquad PCM check) are opt-in via `/run/iap2bt/cpaac.diag`.
- **Bridge & USB payload (`templates/iap2_bridge.sh.in`, `usb-control/payload.sh`):**
  - `/tmp/vbtd` real-file install lives directly in `templates/iap2_bridge.sh.in`;
    `build/iap2-bridge/gen_iap2_bridge.py` performs only asserted token substitutions.
  - Heavy diagnostics (`diag-on`: `dltkeeper`, `chanmon` in tmpfs, `cpaac.diag`) and UDP sniffing
    (`sniff-on`) are **off by default** to minimize eMMC flash wear on `/rw_data`.
  - `deploy` fails closed if `scripts/preflight.sh` is missing and verifies `usb/SHA256SUMS` before
    overwriting binaries. Optional UI/rootfs reverse-engineering probes live in `usb-control/probes.sh`.
- **Host build (`build/iap2-bridge/`):** `build_cpaac_zig.sh` and `mkpatch_mac.py` resolve Homebrew
  LLVM automatically (preferring it over Apple `/usr/bin/clang`) and do not depend on `/usr/bin/make`.
- **Verification state:** The 2026-12-08/09 refactor (including removing the empty 0-byte
  `display.conf` from `scripts/make-release.sh`, which caused exFAT `Input/output error` on
  kernel 4.1 `sha256sum`) is locally build-verified and **car-verified** (deploy, `SHA256SUMS`,
  reboot, wireless CarPlay session on 2026-12-09). The **wireless NowPlaying + Artwork bridge**
  (`src/nowplaying.rs`, `vendor/cpaac.c` `/tmp/iAp2Socket` proxy, `templates/iap2_bridge.sh.in`
  `/run/iap2bt/cpnp.down`) is locally build-verified, live-VM verified (0 Smack denials,
  `setNowplayingInfo`, cluster CAN-TP, `/app/data/AppProjection/CP-AlbumArt/artwork_0.jpg`),
  and **car-verified** on 2026-12-09. **Hyundai Inster (`2D` cluster)** support (`src/hud.rs`
  `0x115`/`0x123`/`0x1E7`/TP `0x49B`, `Inster-CarPlay` AP auto-naming, PCIe Broadcom preflight)
  is **car-verified** on 2026-12-11. Supported vehicles: **Hyundai IONIQ 6** (verified),
  **Hyundai Inster** (verified), **Hyundai IONIQ 5** (potentially supported, untested).
