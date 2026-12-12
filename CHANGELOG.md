# Changelog

## 2026-12-12 (Hotfix: disable `libhudshim.so` by default)

- **Boot hotfix (`templates/iap2_bridge.sh.in`):**
  - Made `hudshim_up()` opt-in (`hudshim_on` / `iap2_hudshim_on`) instead of running by default.
  - On real units (reported on Hyundai Inster), restarting `dbus-com.lge.car.micom.service` during `bootrun` cascades systemd `Requires=` stops to `ApplicationLauncher.service`, `AudioManager.service`, `carplay_mdnsd.service`, and `usb-automount.service`, causing white UI flashes on boot and stopping `mdnsd` (breaking CarPlay).
  - Kept the long-route `hud.rs` maneuver-cache fix active by default; `libhudshim.so` will be re-enabled only after moving it to a zero-restart early-boot bind before `micommanager` starts.

## 2026-12-11 (Cluster TBT stability: `libhudshim.so` + long-route fix)

- **Built-in `AppNavi` compass filter (`libhudshim.so`, VM-verified — pending real-car test):**
  - Cross-compiled `third_party/ioniq5-mods/iap2-bridge/hudshim/hudshim.c` (`build/iap2-bridge/build_hudshim_zig.sh`, glibc 2.25) with both **3Gen** (`0x4CC/0x4E8/0x63E/0x640/0x641/0x642`, TP `0x6E7/0x680/0x681`) and **2D/Inster** (`0x115/0x123/0x1E7/0x1E8`, TP `0x49B/0x4E1/0x4CF`) nav IDs, tmpfs logging (`/run/iap2bt/hud-shim.log`, 256 KB cap), and `/run/iap2bt/hudshim.off` runtime kill switch.
  - Integrated into `make_bundle.sh`, `gen_iap2_bridge.py`, `templates/iap2_bridge.sh.in` (`hudshim_up()`/`hudshim_down()`, brief bind-mount over `/usr/lib/libdlt.so.2.17.0` during `dbus-com.lge.car.micom.service` restart then immediately unmounted, opt-out via `iap2_nohudshim`/`nohudshim`), `make-release.sh`, and `usb-control/payload.sh`.
  - **Live Gen5W_L VM verified:** 0 Smack denials; `0x4CC` and `0x115` dropped while `/run/om_hud_own` is active while non-nav `0x4AE` passes through; instant restore when `/run/om_hud_own` is removed.
- **Long-route TBT fix (`third_party/ioniq5-mods/iap2-bridge/src/hud.rs`):**
  - Fixed an upstream bug where `maneuvers` and `lanes` were capped at 60 entries using `pop_first()`: on long trips (> 60 maneuvers, e.g. 160+ km), incoming higher-indexed `0x5202` maneuvers evicted the active early maneuvers (`#0..#N`), causing `frames()` to return `None` and freezing the cluster at the start of the route.
  - Raised the cap to 2048 with current-index-safe eviction (never evicting the active maneuver), cleared stale maneuver/lane tables on route end (`state == 0` / `end()`), and skipped redundant `render()` passes on out-of-window `0x5202`/`0x5204` updates.

## 2026-12-10 / 2026-12-11 (Hyundai Inster / 2D Classic cluster TBT & AP SSID — car-verified)

- **Multi-cluster TBT profile (`src/hud.rs`, `src/conf.rs`, `src/main.rs`):**
  - Added `hud_profile` (`auto` default, or explicit `2d` / `3gen`) with automatic detection of 2D/Classic clusters (Hyundai Inster: `VBTConfig.json` name, `CANService ... 4`, or `-vv:85`) vs 3rd-gen E-GMP clusters (IONIQ 5/6, EV6).
  - Implemented the road-verified 2D/Inster CAN layout (informed by `cohaolain/ndg`): `0x115` (`HU_CLU_PE_02`, big-endian distances), `0x123` (`HU_CLU_PE_07`, approach bar with `FF FF FF` no-lane-distance idle), `0x1E7` (`HU_CLU_PE_13`, big-endian destination/ETA), and ISO-TP `0x49B` (UTF-16LE street/destination text), never touching `0x4E8` on 2D units.
  - **Car-verified on Hyundai Inster** (2026-12-11): wireless CarPlay, NowPlaying, cluster TBT, and `Inster-CarPlay` AP all working.
- **Per-model AP SSID (`templates/iap2_bridge.sh.in`) & build fix (`build/iap2-bridge/make_bundle.sh`):**
  - Auto-selects `Inster-CarPlay` (and migrates cached `boot.conf` / `boot-ap.conf`) when `VBTConfig.json` reports an Inster head unit, while keeping `IONIQ6-CarPlay` unchanged on IONIQ 6.
  - Fixed `make_bundle.sh` to automatically rebuild `iap2bt` whenever Rust sources are newer than the cached release binary.

## 2026-12-09 (NowPlaying + Artwork bridge — car-verified)

- **Preflight & Wi-Fi probe (`scripts/preflight.sh`, `scripts/probe-wifi.sh`, `usb-control/payload.sh`):**
  - Fixed `preflight.sh` falsely rejecting supported Gen5W_L units without `owner-access.service` loaded: Gen5W_L's Broadcom Wi-Fi chip (`14e4:43ef`) is PCIe (`class 0x028000`) and `bcmdhd` is blacklisted from autoload until `iap2_bridge.sh`'s `load_wifi()` loads it. `preflight.sh` now checks `wlan0`, Broadcom PCIe (`0x14e4:0x0280*`), and Broadcom SDIO (`0x02d0`).
  - Added read-only `scripts/probe-wifi.sh` (and USB marker `probe-wifi`) to inspect all network/PCIe/SDIO/USB/driver state into `WIFI-PROBE.log`.
- **Wireless NowPlaying & Album Artwork (`iap2bt` + `vendor/cpaac.c` + `templates/iap2_bridge.sh.in`):**
  - Added `third_party/ioniq5-mods/iap2-bridge/src/nowplaying.rs` to decode iAP2 `NowPlayingUpdate` (`0x5001`) and album artwork (`art_rx`) into OEM `libiAP2AppFramework-2.0.so` `/tmp/iAp2Socket` transactions (`0x55FB` NowPlayingUpdate + `0x5687` FileTransferUpdate artwork) over `/run/iap2bt/cpnp.down`.
  - Added a transparent `/tmp/iAp2Socket` `socketpair` proxy in `vendor/cpaac.c` that preserves stock wired `iAP2Service-2.0` traffic, captures `AppProjection`'s `app_handle` from `0x2AFD`, and injects wireless NowPlaying/Artwork frames with the live `app_handle`.
  - Updated `templates/iap2_bridge.sh.in` to create `/run/iap2bt/cpnp.down` (`chsmack -a '*'`, opt-out via `iap2_nonp`) and ensure `/app/data/AppProjection/CP-AlbumArt` exists with `App::projection` Smack label.
  - Verified end-to-end in the live Gen5W_L `260128` QEMU VM (`setNowplayingInfo`, cluster CAN-TP, `/app/data/AppProjection/CP-AlbumArt/artwork_0.jpg`, **0 Smack denials**) and **car-verified** on 2026-12-09.

## 2026-12-08

- **Shim (`vendor/cpaac.c`) hardening & bug fixes:**
  - Fixed 8 MB memory/thread/socket leak in `ds_thread` on reconnects (`poll()` shutdown check).
  - Fixed `g_session` use-after-free race between `tun_down_thread` and `AirPlayReceiverSessionPlatformFinalize` (recursive mutex).
  - Made `snd_pcm_delay` EMA state per-handle (`DlySlot[8]`) to prevent main/alt/mic cross-talk.
  - Preserved `P.rate` / `P.bpf` after first-read `memset` so exact-frame mode activates immediately.
  - Cached hot-path flags/configs (1 s refresh) to remove ~200+ file opens/sec from audio callbacks.
  - Replaced `strtok` with `strtok_r`, fixed 1000× `gap` unit bug in jump logs, hardened `/tmp/iAp2Socket` tracking, capped `cpaac.log` at 4 MB, and gated WAV/biquad diagnostics behind `cpaac.diag`.
  - Added `#if CPAAC_ALSA_WRITE_HOOKS` and `CPAAC_IAP2_LOG_MAX` compile-time flags, removing the fragile `awk`/`sed` source-stripping hack in `scripts/build-socketonly-shim.sh`.
- **Bridge & USB control (`templates/iap2_bridge.sh.in`, `usb-control/payload.sh`):**
  - Folded `/tmp/vbtd` real-file install directly into `templates/iap2_bridge.sh.in`, simplifying `gen_iap2_bridge.py`.
  - Fixed `lane_send()` regex wrapping the CAN byte in literal parentheses, 5 GHz second-candidate fallback, and `collected-prev` overwrite bug.
  - Reduced eMMC flash wear: UDP sniffing (`sniff-on`) and heavy diagnostics (`diag-on`) are now opt-in instead of running on every boot.
  - Hardened `deploy` to fail closed if `scripts/preflight.sh` is missing and to verify `SHA256SUMS` on the stick; split optional UI/rootfs probes into `usb-control/probes.sh`.
- **Build portability:** Fixed unquoted backticks in `make_bundle.sh`, portable LLVM tool discovery in `build_cpaac_zig.sh` / `mkpatch_mac.py`, and temp dir leak in `mkpatch_mac.py`.

## 2026-12-06

- **Audio stutter solved (`docs/fixAudio.md`):** Root-caused to 1 ms-quantised `snd_pcm_delay` swinging 18 ms under bursty writes. Shipped compiled defaults `frames=1` (exact-frame timeline) + `ema_ms=500` (smoothed delay), verified on the car at 0 AirPlay glitches and 0 sample-time jumps.
- **Google Maps & Apple Maps TBT** verified on cluster + HUD.

## 2026-12-02

- **Wireless CarPlay works end to end** on the IONIQ 6 (Gen5W 260128): BT iAP2 bootstrap, 5 GHz AP, IPv6 link-local, `CarPlayStartSession`, AirPlay to the car's receiver.
- **Media audio:** `libcpaac` bound before `AppProjection` at boot (AAC-LC 102 + GStreamer decode).
- **Start at boot:** `om-iap2-boot.service` + autostart flag; trial counter reset fixed.
- Added offline USB control payload (`usb-control/payload.sh`).

## 2026-12-01

- Rooted unit (SINON), Wi-Fi + SSH bring-up, first AP and `iap2bt` experiments.
