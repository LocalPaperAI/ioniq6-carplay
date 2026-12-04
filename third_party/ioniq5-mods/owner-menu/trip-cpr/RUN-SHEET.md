# trip-cpr: standalone CarPlay receiver, first car test

`cpr` is a wireless CarPlay receiver of our own, built on LIVI's `livi-cp`. Based on LIVI by Lasse
Heitgres (https://github.com/f-io/LIVI), GPL-3.0-or-later.

For the test it runs instead of the car's AppProjection. Nothing is installed for good:
`cpr_off.sh` or a reboot gives the stock car back.

Built 2026-11-30, rebuilt 2026-12-01 after the first car run (source in `~/ioniq5-mods/cpr`, `cpr/build.sh`).

| File | sha256 (first 16) |
|---|---|
| cpr (static musl) | b3f0a15a29476260 |
| cpr_wm | 21f98234cdc6db0f |
| cpr_mdns | f1f226bb6667ffd7 |
| cpr_on.sh | 2265e93be8c9123d |
| cpr_status.sh | 0fc387c3e09680c4 |
| cpr_off.sh | 4f3e5971f0639f79 |
| cpr_audiocap.sh | f71b6f512c43ec8d |

## 000. Third car run (2026-12-01 09:53) and the next one

**What worked:**
- the tunnel, steady (500+ records);
- about 230 frames every 10 s;
- the decoder clean: no errors, no dropped buffers, `sync=false`;
- media audio: 2958 of 3000 packets played, 0 late, into `hw:0,2`.

**Still wrong:**
- the picture (green and smeared);
- no sound: AV mode 1 (the app manager reports audio 76).

`cpr_audiocap.sh` ran while cpr was running, so it couldn't show what stock CarPlay does.

**What this build adds:** cpr records the screen stream it feeds the decoder, up to 16 MB, in `cpr-screen-annexb.log` and `cpr-screen-frames.log`. They're named `.log` so the Logs page exports them. On the desk this tells which side is at fault: if the recording decodes cleanly, the car's decoder setup is the problem; if not, the stream is.

**Next run, in this order:**
1. Owner menu → Start, wait for the pop-up. **Stock** CarPlay comes up; leave cpr off.
2. Run from USB → `cpr_audiocap.sh`; play, pause and play music while it records (75 s).
3. Run from USB → `cpr_on.sh`. Leave the CarPlay screen up for about 30 s and tap around a little.
4. Run from USB → `cpr_off.sh`.
5. Export `cpr-audiocap*.log`, `cpr-screen-annexb.log`, `cpr-screen-frames.log` and the other `cpr-*.log` files.

## 00. Second car run (2026-12-01 09:18) and what changed

**What worked:**
- the iAP2 tunnel to iap2bt (identified, authenticated, records both ways);
- the hardware decoder (the profile fix);
- a picture on the screen, with 860 frames over two sessions;
- a media stream (AAC 48 kHz) reaching the car's mixer: `hw:0,2` was running.

The sessions ended because you ended them.

**The picture was garbled:** cpr guessed whether a frame was already Annex-B from its first bytes. A frame whose first NAL unit is 256–511 bytes long starts with `00 00 01`, so it went to the decoder unconverted.
- **Fix:** a frame now counts as Annex-B only when it doesn't parse as length-prefixed.
- **Tested:** the end-to-end test now puts a 301-byte SEI at the front of every frame. With the old guess it decodes 0 of 151 frames, with the fix 143 of 151.
- **Also changed:**
  - `sync=false` on `mfxsink` (it logged "A lot of buffers are being dropped");
  - an access-unit delimiter after every frame, so the newest frame shows at once rather than when the next one comes.

**No sound:** the car stayed on AV mode 1 / audio 0. Stock CarPlay plays media on 76 (this morning, after `cpr_off`: "AV mode 76, audio 76"). AppProjection asks the app manager for that, and cpr doesn't yet.
- **Next step:** run `cpr_audiocap.sh` with **stock** wireless CarPlay. It records the D-Bus while music starts and stops, which shows what stock asks for, so cpr can do the same.

**Before running `cpr_on.sh`:** run `cpr_audiocap.sh`:
1. Owner menu → Start, and wait for the pop-up. Stock CarPlay comes up; music paused.
2. Run from USB → `cpr_audiocap.sh`. When the pop-up says so, play music, pause it and play again, over about a minute.
3. A pop-up says when it's done (75 s). It changes nothing.
4. Export `cpr-audiocap.log`, `cpr-audiocap-session.log` and `cpr-audiocap-system.log`.

## 0. First car run (2026-12-01 08:49) and what changed

**What worked:** the phone found cpr, paired with it, and passed the car's MFi authentication; the screen and the vehicle-data streams were set up. Two sessions ran (08:50:20 and 08:51:12). `cpr_off` gave the stock car back. Every pop-up appeared.

**Why there was no CarPlay:**
1. **The iAP2 tunnel was refused.** Once the session runs, the phone moves iAP2 off Bluetooth into the session (`disableBluetooth`). cpr refused that tunnel, so the phone had no iAP2. The first session got the codec config but no picture, and the phone ended it after 27 s.
   - **Fix:** cpr now carries the tunnel to iap2bt through `/run/iap2bt/cptun.up` and `cptun.down`, the same FIFOs and record format the shim uses with the stock receiver. Tested both ways (unit test, and in the VM with cpr's real helper socket).
2. **The hardware decoder refused our caps:** "Output caps are unfixed: … profile={ constrained-baseline, baseline, main, high }" (`cpr-screen-gst.log`). The VM can't run `mfxdecode`, so this was one of the untested guesses. The decoder quit, and the phone sends a key frame only at the start, so the screen stayed black.
   - **Fix:** the caps now name the profile, read from the phone's codec config. The error reproduces on the desk with the firmware's GStreamer and a filter that takes only mfxdecode's four profiles, and the fix passes there; the end-to-end test now includes that filter.
   - **Also:** when the decoder has to start again, or no key frame arrives within 3 s of the codec config, cpr asks the phone for a key frame (LIVI's `forceKeyFrame`).

**New in the logs:**
- `cpr-receiver.log`:
  - `tunnel N: …` (start, the first records each way, and the end with the reason);
  - `screen: N frames (+M in 10 s)`;
  - `screen: asking the phone for a key frame`;
  - the profile in `screen: codec config …`.
- `iap2bt.log`: `tunnel: CarPlay session started - iAP2 session T1`, then `tunnel iAP2 <- …` lines.

## 1. Probe results (VM, Smack as on the car = PROFILE=car, everything run as root with label `_`)

**a) A full-screen surface on top of the HMI, with touches**

- **Foreground: works.** Any root process with label `_` can bring an IVI surface to the front.
  - It goes through the unit's own window manager library, `libivi-window-manager-api`: `iwm_request_fg(1, surface)`.
  - The window manager's DLT log confirmed the surface was put in front on display 1, and the HMI disappeared.
  - AppProjection does it differently: its video surface 4010 is a child of its Qt window. With no AppProjection, `cpr_wm` asks for 4010 itself.
- **Drawing: workaround.** A bare shared-memory surface stays black in the VM; the window manager gives it a 1×1 pixel destination rectangle.
  - Workaround: the video is shown by the car's own `mfxsink`, which sets its window itself. It's the exact pipeline stock CarPlay uses (taken from AppProjection):
    `h264parse config-drain=1 ! mfxdecode live-mode=true ! mfxsink display=2 ivi-surface-id=4010 window-*=0,0,1920,720 fullscreen=true …`
- **Touches: workaround.**
  - Wayland touch events for our surface arrived only as "cancel".
  - Reading the touchscreen's evdev device directly works for root.
  - `cpr` picks the first direct-input touch device, normalises the coordinates and forwards them to the phone. In the VM, taps arrived correctly normalised (e.g. 0.500, 0.501).
- **Found and handled: black screens.**
  - If the surface in front goes away, the screen stays black. Asking for the foreground for a wrong surface id also gives a black screen.
  - Surface ids change from boot to boot: the home screen was 1006 in one boot and 1007 or 1008 in others.
  - So `cpr_on.sh` and `cpr_off.sh` find the home screen surface by name (`AID(AppHomeScreen)` in the DLT trace) and hand the screen back to it. `cpr` does the same when the phone leaves the screen or the session ends.
  - VM: after on and off, the HMI is visible and usable.

**b) H.264 hardware decoding to that surface: not testable in the VM; tested on the build host instead.**

- The VM has no Intel GPU: `mfxdecode` crashes there (VA-API driver failure).
- On the car, `cpr` sets the environment the unit's apps run with: `LIBVA_DRIVER_NAME=iHD`, `LIBVA_DRIVERS_PATH=/usr/lib`, `XDG_RUNTIME_DIR=/var/run/user/root`.
- **Verified instead:** the receiver's whole screen path, run on the build host with the unit's own GStreamer (`h264parse ! avdec_h264`, software decoding):
  - input: the firmware's boot video, wrapped exactly as the phone sends it (avcC config plus ChaCha-sealed AVC frames over TCP);
  - result: 151 of 151 frames received and decrypted, decoding started at the first key frame, and the picture is correct (the Hyundai logo at 1920×720).
- This test found a real bug before the car did: GStreamer 1.8 needs fixed caps after `fdsrc`, otherwise the decoder never starts. It's fixed.

**c) PCM through the car's mixer, and what the audio manager needs: partly tested.**

- The VM has only a dummy sound card, with no `hw:0,2` behind `plug:main_mixer`, so playback into the mixer can't be checked there.
- **Verified instead (build host, the unit's GStreamer):**
  - AAC-LC 48 kHz stereo, delivered in the phone's bursts of 18 packets: exactly 4.29 s played, 440 Hz, no gaps, no clicks.
  - Big-endian PCM 48 kHz stereo: 1.99 s, 1000 Hz.
  - This found and fixed two bugs: output in float instead of 16-bit, and late packets being dropped instead of shifting playback later.
- **Audio manager: not done.**
  - AppProjection routes its audio through the GENIVI audio manager, `Connect(sourceID, sinkID)` on ApplicationManager (`com.lge.hyundai.avn.appmanager`).
  - I didn't find the CarPlay source and sink ids: AppProjection is stripped, and no car log contains a CarPlay audio connect.
  - So `cpr` plays into `plug:main_mixer` without telling the audio manager. It logs the AV mode before and after (`ask_current_micom_avmode`, `ask_appmanager_audio`; VM: 1 and 48).
- **Unknown until the car run:** whether the speakers play it, at what volume, and whether the radio plays along.

**Stopping and restarting AppProjection: works (VM).**
- The launcher's D-Bus call `com.lge.avn.applauncher.request.terminate(110)` stops AppProjection, and the launcher doesn't relaunch it (checked for 30 s, and in every gate run).
- `launch(110, "AppProjection", "/app/bin/AppProjection")` brings it back.

## 2. What was verified, and what wasn't

**Verified:**
- 7 unit tests and 3 end-to-end tests (screen, AAC, PCM) against the unit's GStreamer.
- The VM gate, run several times as label `_`:
  - the stock deploy installed, and the bridge started;
  - `cpr_on`: AppProjection stopped; cpr listening on port 7000 with its own identity; `_airplay._tcp` registered with the unit's mdnsd; iap2bt restarted; the touch device found;
  - `cpr_status`;
  - `cpr_off`: cpr and cpr_mdns stopped, the home screen back, AppProjection relaunched, iap2bt restarted, no mounts left behind.
- A reboot after testing: nothing of cpr running, `/run/cpr` gone, AppProjection stock.
- The failure path: when cpr doesn't come up, `cpr_on` restarts AppProjection by itself.
- iap2bt's receiver lookup (`/info`) finds cpr: device id, features, `sourceVersion`.
- `cpr_on` refuses to start when the bridge isn't running.
- 2026-12-01, the whole run again **through the Owner menu's Run from USB** (deploy 36cf56be), as in the car. That runner copies only the script to `/rw_data/om/run`, so the earlier `cpr_on.sh` failed there: "cpr is not next to this script". It now takes the binaries from the stick. Every script ends with a pop-up on the screen (screenshots in the VM).

**Not verified (needs the car and the iPhone):**
- the whole phone session: pairing, MFi auth-setup with the car's chip (protocol 2, SHA-1 digest, which LIVI supports), screen and audio SETUP;
- the picture on the car's screen (`mfxdecode`/`mfxsink` from our process);
- audio from the speakers;
- touches reaching the phone with the right orientation;
- the home screen coming back after a session.

## 2b. Where we guessed, and what the logs show for each guess

| Guess or approximation | What shows whether it held |
|---|---|
| Our audio is heard through `plug:main_mixer` without telling the car's audio manager | `cpr-receiver.log`, 1.5 s after each stream starts: `audio N playing - AV mode …, audio … - alsa: …`; then `audio check:` every 10 s while a stream plays. It lists every open ALSA playback device (state, hw_ptr, delay, avail, format/rate/period/buffer), so a running device with a moving hw_ptr means samples reach the hardware. The AV mode is logged every minute. `cpr_status.sh` dumps the same devices itself. |
| Playout clock: our anchor plus the phone's latency plus 60 ms, `alsasink sync=false` with a 200 ms buffer | `cpr-receiver.log`: `came … ms after its time - playout moved later`, `new anchor`, counters every 3000 packets (played/late/bad/queued). `cpr-audio-gst.log`: ALSA warnings (xruns) from `GST_DEBUG=alsa:4`. A delay that keeps growing or shrinking in the 10 s checks means clock drift. |
| Codecs the phone picks; avdec_aac/avdec_opus with fixed caps | `audio N: <codec> <rate> x<ch> pt … latency … (buffered/realtime)`; decoder errors in `cpr-audio-gst.log`. |
| The screen pipeline (`mfxdecode ! mfxsink`) started from our process; the phone's resolution and frame rate | `cpr-screen-gst.log` (`-v`): the caps each element settles on, and any VA-API/mfx errors. `cpr-receiver.log`: codec config, the first key frame, frames every 1800, and "the decoder went away". |
| Surface 4010 appears after the first picture; foreground requested at 0.4/1.5/4 s | `cpr-receiver.log` `wm: fg 1 4010 -> …`; the window manager's own answer (`wm_request_fg`, `Surface cant not found`, `send_FG_info`) in `iap2-dlt-live.log` (WINM/IVIS lines). |
| Giving the screen back to the home screen surface found by name | `cpr-run.log` (`screen in front now`, `screen back to the home screen (surface N)`); the window manager's lines in `iap2-dlt-live.log`. |
| The touchscreen is the first direct-input evdev device, with unmirrored axes | `cpr-receiver.log`: every candidate (`touch: eventN = name`), the chosen device, axis ranges, the first reports, and `report(s) sent to the phone` / `kept back - no phone session` / `kept back - the CarPlay screen is not in front` (the last one counts touches after HOME). Totals at the end (`cpr ends: …`). |
| MFi auth-setup with the car's chip (protocol 2) | `helper: certificate -> N bytes, protocol 2`, `helper: sign … in N ms` or the error. LIVI's debug log is on (`debug=1`): request bodies of the control and event channels. |
| iap2bt hands the phone cpr's key and address | `iap2bt.log`: `receiver /info:` or the mDNS line, and `receiver public key from libcpaac.so (/run/iap2bt/cpaac.pk)`, which cpr writes. |
| The launcher leaves AppProjection stopped | `cpr-run.log`: `AppProjection stopped, the launcher leaves it stopped` (checked 2 s later); `cpr_status.sh` shows the AppProjection pid. |

Not logged: the phone's own view (why it might refuse or end a session) beyond what LIVI's debug log shows from our side.

## 3. In the car

**Before you go:**
- Install the new deploy (36cf56be) first if you can: with it, every Run from USB script, the CarPlay Start/Stop buttons, SSH and the camera stills end with a pop-up. The cpr scripts show their own pop-up with the deploy you already have.
- The stick needs `cpr_on.sh`, `cpr_status.sh`, `cpr_off.sh`, `cpr`, `cpr_wm` and `cpr_mdns`, all in the stick's top folder.

**Steps:**
1. Car on, parked. Owner menu → Start (the bridge), as usual. **Wait for the pop-up "Wireless CarPlay on - done"** (about a minute) before step 2. On 12-01 `cpr_on` ran while Start was still busy: it worked, but it races the bridge. Stock wireless CarPlay may come up; that's fine.
2. Run from USB → `cpr_on.sh` → Run as root. After about 10 s a pop-up says `cpr_on - done` (or `FAILED` and why).
   - The CarPlay screen goes away, the phone drops CarPlay and reconnects by itself through the bridge, this time to cpr.
   - Wait up to a minute.
3. **Look for:**
   - New: `iap2bt.log` should show `tunnel: CarPlay session started`, and `cpr-receiver.log` `tunnel 1: …` with records going both ways.
   - Does CarPlay appear on the screen? Is the picture sharp and smooth?
   - Do taps land where you touch?
   - Play music: does it come from the speakers? Is the radio mixed in? Does the volume knob work? Any pops?
   - Start Apple Maps guidance: do you hear prompts?
4. Run from USB → `cpr_status.sh` **while music is still playing**: it records the audio devices and the AV mode at that moment. Its pop-up shows whether cpr runs, the phone sessions and the audio checks.
5. Run from USB → `cpr_off.sh`: back to stock CarPlay (about 15 s, then a pop-up).
6. Logs → Export:
   - `cpr-run.log`, `cpr-receiver.log`, `cpr-screen-gst.log`, `cpr-audio-gst.log`;
   - `iap2bt.log`, `iap2-dlt-live.log`.

**If it goes wrong:**
- **Black screen, or no way back:** run `cpr_off.sh`, or turn the car fully off and on. A reboot always gives the stock car.
- **The touchscreen isn't found, or taps are mirrored:** put a text file `cpr_extra.conf` on the stick with `touch_flip_x=1` and/or `touch_flip_y=1`, or `touch=/dev/input/eventN`. `cpr-receiver.log` lists the candidate devices (`touch: eventN = …`). Then run `cpr_off.sh` and `cpr_on.sh` again.
- **After pressing HOME on the car:** run `cpr_on.sh` again. While cpr runs it only brings the CarPlay screen back to the front.

**While cpr runs, don't:**
- tap **Apple CarPlay** in the car's own menus; that may make the launcher start AppProjection;
- take phone calls through the car. This build has no microphone, so the other person hears nothing. Siri can't hear you either.

## 4. Known limits of this build
- No microphone: no calls or Siri through the car.
- No instrument cluster screen, no URL video, and no iAP2 inside CarPlay. iAP2 stays on Bluetooth through iap2bt. The HUD directions have lately come through the CarPlay session's iAP2 tunnel, which cpr refuses; whether the phone sends them over Bluetooth instead is untested.
- Car volume steps and ducking requests from the phone are logged but not applied.
- The audio manager isn't told about our audio (see 1c).
- The HOME key isn't detected: after HOME, touches still go to the phone until `cpr_on.sh` brings CarPlay back to the front.
