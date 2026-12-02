# TODO — CarPlay Ultra via LIVI (climate/radio, main display)

**Status: TODO, not implemented.** The working path in this repository is **classic wireless
CarPlay** on the stock `AppProjection` receiver (bridge + patched vbtd + shim). This document
records the CarPlay Ultra option as a separate project, with the facts we verified and the open
questions.

## What is established

- **LIVI** (https://github.com/f-io/LIVI) implements **Apple CarPlay Ultra natively** (README
  "Native Apple CarPlay Ultra"): main + instrument-cluster video, configurable cluster content,
  audio/calls/Siri, now-playing, turn-by-turn, input, GPS/clock, multi-session, and the Ultra-only
  features: **climate control in the CarPlay dock**, **Radio/Climate/Car apps**, extended vehicle
  data, car-maker themes.
- **The pipeline can run on this unit**: the `cpr` in the ioniq5-mods share (LIVI's `livi-cp`
  subset) already drives the Gen5W's GStreamer (`mfxdecode`/`mfxsink`, ivi surface 4010), audio
  and touch, and authenticates with the car's own **MFi chip** (`/dev/i2c-1` @0x10). No LIVI Link
  / extra coprocessor is needed.
- **Ultra's vehicle side is ours to bridge**: LIVI *describes* the car's climate to CarPlay and the
  **phone draws the controls** (dock, Climate app); LIVI exposes the state through its telemetry
  (`livi-core telemetry set climate.*`, `state/climate.json`, `climate.source` =
  carplay/external/…). Mapping the IONIQ 6 HVAC/radio (CAN / `com.lge.car.micom`) to/from that
  telemetry is the car-specific integration.
- **The physical cluster cannot be driven by the HU**: DRM shows a single `HDMI-A-1` 1920×720; the
  cluster is a separate ECU (verified). Ultra's instrument-cluster video cannot target it; the
  "cluster content" can live in the LIVI UI on the main display, while the real cluster keeps our
  CAN/HUD turn-by-turn path.
- **Single display**: LIVI targets embedded/OEM displays and small screens; the main-display Ultra
  UI + dock is possible. The instrument-cluster video needs a display path the Gen5W does not have.

## Why this is a TODO and not the working path

The current repository deliberately uses the **stock receiver** (classic CarPlay) because it is
proven, reversible and keeps the OEM integration. CarPlay Ultra requires **replacing the receiver
with LIVI** plus the **vehicle-data bridge**; it is a separate project, not a flag on the current
bridge.

## Assessment (estimates — engineering judgment, not measurements)

| Item | Risk / feasibility |
|---|---:|
| Brick of the HU (runtime LIVI tests, no flash) | **1–2%** (recoverable via stock/USB; nothing in bootloader) |
| Vehicle damage from CAN writes (climate/body) | **3–8%** (not an HU brick; the serious one) |
| Porting the LIVI app (Slint/Wayland/ivi, GStreamer, glibc 2.25, kernel 4.1, Atom A3930) | **65–75%** feasible |
| Ultra activation (phone + MFi via the car's chip) | **75–85%** feasible |
| Ultra on the main display (UI + telemetry) | **55–70%** feasible |
| Climate state read-only | **50–60%** feasible |
| Climate control end-to-end (phone UI → HVAC) | **30–40%** feasible |
| Radio / Car apps / extended vehicle data | **20–40%** feasible |
| Instrument-cluster video in Ultra | **0%** (no video path) |
| Cluster content on the main display | **~90%** |

Overall for "Ultra on the single main display with climate": **~40–55%** with real work; the
cluster video is out of reach.

## Plan / next experiments (in order, de-risked)

1. Run the **LIVI app from USB/tmp**, like `cpr`: no persistent autostart, stock receiver
   recoverable (`launcher request.terminate(110)` / relaunch, or reboot). Verify display, input and
   the Atom's performance.
2. Verify **MFi + Ultra activation** with the car's chip and the LIVI version.
3. **Climate read-only**: map the IONIQ 6 HVAC state to LIVI telemetry; no CAN writes.
4. Only then the **control path** (CAN writes), with verified HVAC frames and a rollback; keep the
   vehicle-side risk isolated.
5. Accept the cluster limitation (main-display UI/TBT; physical cluster remains OEM/CAN).

## Open questions

- LIVI app on the unit's glibc 2.25/kernel 4.1 and the car's Wayland/ivi-shell, window manager and
  input (the `cpr` is a subset and uses the car's GStreamer).
- Ultra availability on the iPhone with LIVI's accessory (iOS version/region) and Apple's terms.
- IONIQ 6 HVAC/radio/vehicle-data mapping over CAN/`com.lge.car.micom`; safety of writes.
- Performance of the full LIVI UI + CarPlay video on the Atom A3930.

## Not a commitment

No timeline. This is a recorded option; the working wireless-CarPlay activation remains the one in
`docs/REPRODUCE.md`.
