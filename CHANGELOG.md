# Changelog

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
