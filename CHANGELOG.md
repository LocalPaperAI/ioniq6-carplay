# Changelog

## 2026-12-02

- **Wireless CarPlay works end to end** on the IONIQ 6 (Gen5W 260128): BT iAP2 bootstrap, 5 GHz AP,
  IPv6 link-local, `CarPlayStartSession`, AirPlay to the car's receiver.
- **Media audio**: `libcpaac` bound before `AppProjection` at boot (AAC-LC 102 + GStreamer decode).
- **Start at boot**: `om-iap2-boot.service` + autostart flag; trial counter reset fixed.
- Fixed three latent blockers from the shared tooling: `restart_vbtd` deleted by a regex,
  missing link-local, `vbtd_patched` false negative (autostart died after 2 boots).
- Added the USB control payload (AP↔stock toggle, deploy, collect, display overrides) so the unit is
  manageable offline.
- Diagnostics: screen descriptor log/override, playout stats, iAP2Service socket logging, ALSA
  write/period/buffer/resample hooks and runtime knobs.
- Measurements: wired descriptor `1920x720 @60, 292x110 mm` vs wireless `243x91 mm`; playout margin
  healthy, glitches are output-side sample-time jumps; AppProjection's cluster path is CAN/IL, not
  video.

## 2026-12-01

- Rooted unit (SINON), Wi-Fi + SSH bring-up, first AP and `iap2bt` experiments; vendor receiver found
  wired-only.
