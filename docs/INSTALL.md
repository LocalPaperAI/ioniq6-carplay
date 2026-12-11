# Install (USB-only)

For the **Linux-based Gen5W_L** unit with the **260128** build. Android-based Gen5W variants are a
different platform and are not this installer.

## What you need

- a rooted head unit with a jailbreak that runs `payload.sh` from a FAT/exFAT stick (SINON or any
  other USB payload mechanism);
- that stick; optionally a static busybox on it (e.g. `sinon-busybox` or `busybox`) if the unit's
  busybox lacks `sync`/`date` — the payload falls back to `/bin/busybox`;
- the release (`dist/addioCable-HyundaiCarplay-<ver>/`) or this repository;
- macOS (the host scripts use `shasum`, `cmp`, `cp`).

## From the repo (developer/agent)

The upstream `iap2bt`/Opus source is vendored in `third_party/ioniq5-mods/`; the car's proprietary
files are not. Build and release:

1. Collect the user's unit inputs over SSH: `HOST=<ssh-user>@<unit> PORT=2222
   build/iap2-bridge/collect_from_unit.sh` (the account your jailbreak provides; `sinon` is the
   SINON example) — framework, glibc 2.25 libs, stock `vbtd-51`.
2. `build/iap2-bridge/build_iap2bt.sh`, `scripts/build-socketonly-shim.sh`,
   `CPINC=/tmp/cpaac-sock/cpaac.inc build/iap2-bridge/make_bundle.sh` (fresh `AP.txt`).
3. `scripts/make-release.sh`; then the USB steps below.

The end-to-end runbook for an agent is `AGENTS.md`; the from-zero recipe `docs/REPRODUCE.md`.
The proprietary unit files and the AP PSK are never committed or redistributed.

## Install

1. Plug the stick into the Mac: `./install.sh /Volumes/<STICK>`.
   It copies the bundle, backs up the existing `payload.sh`, and arms the `deploy` marker.
2. Engine/accessory on, head unit fully started. Insert the stick.
   The payload runs `scripts/preflight.sh` first: root, the stock `vbtd-51` and
   `libCarPlayAppFramework.so` hashes (260128), and the Broadcom Wi-Fi radio. If anything differs
   it writes `INSTALL.log` on the stick and **changes nothing**.
3. Supported unit: the deploy installs `/rw_data/om/iap2/*`, the boot unit and `autostart`, then
   reboots. Remove the stick while it reboots.
4. Pair the iPhone once over Bluetooth ("Ioniq 6"); it receives the AP credentials and starts
   CarPlay. The AP is `IONIQ6-CarPlay`; its PSK is in `iap2/iap2_bridge.sh` (keep it secret).
5. Verify: `INSTALL.log` ends with `OK: supported`; `collected/` and
   `/rw_data/om/iap2-bridge-boot.log` show the milestones (shim, patched vbtd, AP, `iap2bt`).

## Logs

- `INSTALL.log` — the preflight verdict (kept on the stick).
- `CONTROL.log` — every payload action.
- `collected/` — the `collect` marker; `diag/system.txt` has load, OEM apps, `wl`/`iw`,
  channel/`chanim` stats (used for the audio-stutter work).

## Uninstall

`./install.sh --uninstall /Volumes/<STICK>`, then insert it with the engine on. It removes the
boot unit, `autostart` and the bundle, then reboots to stock. The vendor rootfs is untouched.

## Notes

- The car's Wi-Fi client and the AP share the radio: leave the stock Wi-Fi client off.
- Keep the car in READY while installing/testing; the 12 V battery drains otherwise.
- A re-deploy is idempotent.
- Community mod on a rooted unit: no warranty, at your own risk.
