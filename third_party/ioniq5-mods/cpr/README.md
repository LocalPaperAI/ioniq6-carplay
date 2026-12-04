# cpr - a standalone wireless CarPlay receiver for the Ioniq 5 head unit (Gen5W_L)

Runs instead of the car's AppProjection, for testing; nothing is installed for good. The bundle is
`owner-menu/trip-cpr/` (Run from USB: `cpr_on.sh`, `cpr_status.sh`, `cpr_off.sh`); its RUN-SHEET.md has
the probe results, what is verified and the car steps.

Based on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI), GPL-3.0-or-later: the protocol is
LIVI's `livi-cp` (RTSP, pairing, MFi auth-setup, timing, keep-alive, SETUP, HID); the screen-stream and
audio packet formats follow LIVI's livi-screen-stream / livi-audio.

## How it fits the unit

| Piece | How |
|---|---|
| Stopping the stock receiver | launcher D-Bus `com.lge.avn.applauncher.request.terminate(110)` (no relaunch); `launch(110, …)` back |
| Phone -> us | port 7000 (where AppProjection listened); iap2bt is restarted and reads our `/info`, our Bonjour TXT (`cpr_mdns`, the unit's mdnsd) and `/run/iap2bt/cpaac.pk` |
| MFi auth-setup | the helper socket livi-cp expects, served in-process from `/dev/i2c-1` @0x10 (`mfi.rs` = the bridge's) |
| Screen | decrypt -> Annex-B -> `gst-launch-1.0 fdsrc ! <fixed caps> ! h264parse config-drain=1 ! mfxdecode ! mfxsink ivi-surface-id=4010 …` (the car's own CarPlay pipeline); `cpr_wm` asks the window manager for the front |
| Audio | decrypt -> our playout clock (RTP time vs. first packet + latency; late packets shift the timeline) -> one payload per datagram to `udpsrc ! avdec_aac/avdec_opus/raw ! … ! alsasink plug:main_mixer` |
| Touch | evdev (the direct-input device), normalised, -> HID to the phone while our screen is in front |
| Giving the screen back | the home screen's surface id, found by name in the DLT trace (ids change per boot) |

## Build and test

```
./build.sh                                   # receiver (static musl) + native helpers + scripts -> ../owner-menu/trip-cpr
cd receiver && cargo test --release          # unit tests
# end to end against the unit's own GStreamer (fwgst.sh runs the firmware gst-launch-1.0 through its ld-2.25):
CPR_TEST_H264=<annex-b> CPR_TEST_ADTS=<adts 48k stereo> CPR_TEST_GST=<fwgst.sh> CPR_TEST_OUT=<dir> \
  cargo test --release -- --include-ignored --test-threads=1
```
Test input used: the firmware's `/app/bin/hyundai.mp4` (`qtdemux ! h264parse ! byte-stream`) and an
`audiotestsrc ! avenc_aac` tone, both made with the firmware's GStreamer.

`native/cpr_surf.c` is the VM probe (a shared-memory IVI surface that logs Wayland touches); not shipped.
