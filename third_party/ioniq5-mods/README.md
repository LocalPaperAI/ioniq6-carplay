# ioniq5-mods — personal customizations for my own Ioniq 5 head unit

Owner personalization of my own car's infotainment head unit (Gen5W_L, build
`5W.XXX.S5W_L.001.001.260128`). Everything here is applied at runtime by **bind-mount** — the
firmware partitions are never written, so a reboot restores the stock unit. It installs through the
head unit's own owner menu ("Run from USB"), which runs USB scripts as root.

## What's in here

- **`iap2-bridge/`** — wireless Apple CarPlay. A small Rust daemon (`iap2bt`) plus a runtime patch to
  the stock Bluetooth daemon that bridges the iAP2-over-Bluetooth bootstrap, brings up a 5 GHz Wi-Fi
  access point, and lets the car's own CarPlay receiver run the session. Built on
  [LIVI](https://github.com/f-io/LIVI) (GPL-3.0). See `iap2-bridge/README.md`.
  Paused 2026-11-28 at a working build (media audio, Siri, calls, start at boot): frozen in
  `owner-menu/trip-2026-11-28/` and `iap2-bridge/baseline-2026-11-28/`; see "Where we left off"
  in `iap2-bridge/README.md`.
- **`owner-menu/`** — a custom "Owner" page added to the home menu (`mod.py` edits three stock QML
  files), a small localhost helper service (`om_svc.sh`) the menu's buttons call, and the owner
  features:
  - **Wireless CarPlay** — start / status / stop, and a "start at boot" toggle.
  - **Battery pre-conditioning** — start/stop from the screen.
  - **360 / RVC camera** — record a short clip to USB.
  - **Startup Confirm** — make the startup caution screen's Confirm pressable instantly.
  - **Favorite button** — map the dash ★ button to toggle pre-conditioning.
  - **Wi-Fi AP + SSH** — bring up an access point with a root SSH login for my own diagnostics.
  - **Run from USB / Logs** — run a file from a stick and read the aggregated logs.
  - On/off controls are sliding switches that reflect the real current state.
- **`firmware-inputs/`** — the few stock firmware files the build reads (three menu QML files + the
  stock Bluetooth daemon). Self-contained so the build never reaches outside this project.

## Build

```
# wireless CarPlay bridge (Rust, static musl) + its runtime patch
cd iap2-bridge && ./make_trip.sh            # stages ../owner-menu/trip/{iap2bt, iap2_bridge*.sh}

# the USB payload for the menu + all features (embeds the bridge from trip/)
cd ../owner-menu && python3 -I build_deploy.py   # -> deploy_menu.sh
```

`owner-menu/` and `iap2-bridge/` must stay siblings (the bridge stages into `../owner-menu/trip/`).
Override the firmware source with `$ROOTFS` (build_deploy) / `$VBTD_STOCK` (make_trip) if needed.

Rebuilding the bridge's media-audio shim (`libcpaac.so`, baked into the bridge by `make_trip.sh`)
additionally needs the full stock rootfs at `~/ioniq5-fw/rootfs` — it links against the unit's own
glibc/GStreamer and desk-tests there; point `$ROOTFS` elsewhere to relocate it. The menu payload
build (`build_deploy.py`) has no such dependency: it only reads the already-staged `trip/`.

## Install on the car (already rooted)

Copy `deploy_menu.sh` to a USB stick and run it from the owner menu's **Run from USB** (it runs as
root). It stages files to `/rw_data/om`, bind-mounts the menu QML, installs and starts the helper
service, and restarts the home screen. The menu is session-only: a reboot restores the stock menu,
re-run the installer to reapply. For wireless CarPlay specifically, the Owner page's
**Start wireless CarPlay** button runs the bridge; `owner-menu/trip/*` can also be run directly from
a stick.

## Test

- **Desk test (no car):** `iap2-bridge/test/e2e.sh <workdir>` — 23 checks of the bridge plumbing.
  `iap2-bridge/test/replay_patch.sh` replays the runtime patch under busybox/dash.
- **In the stock-firmware VM (optional):** a symlink exposes `owner-menu/` to the VM's mod loader, so
  `MODS=owner-menu ./start.sh` in the VM repo renders the menu for screenshots. See
  `owner-menu/RUNBOOK.md`.

## Reversibility

Nothing is written to the firmware. `deploy_menu.sh uninstall` removes the helper service and the
bind-mounts; a reboot does the same. The CarPlay bridge's `off` mode restores the stock Bluetooth
daemon and tears down the access point.
