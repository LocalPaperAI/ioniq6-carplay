# iap2-bridge — wireless CarPlay for the Gen5W_L head unit

Wireless Apple CarPlay on the owner's Ioniq 5 head unit (build 5W.XXX.S5W_L.001.001.260128),
whose firmware has the wireless bootstrap compiled out. Everything runs at runtime from
`/rw_data` (Owner menu) or a USB stick; nothing in `/app` is changed, and a reboot returns the
unit to stock. The only files outside `/rw_data` are the Owner menu's two systemd units in
`/etc/systemd/system` (its helper service, and the start-at-boot unit that does nothing while
Start at boot is off).

**Status (2026-11-28, car runs 30–33):** works end to end on a stock unit: Bluetooth bootstrap →
5 GHz Wi-Fi (channel 149) → CarPlay on the car's own receiver, with **media audio, Siri and
phone calls** (microphone encoded to Opus, echo cancelling working at 24 kHz). About 2 s from the
iPhone connecting over Bluetooth to the CarPlay start; the phone joins Wi-Fi about 3 s later.
Start at boot (2026-11-28) puts the bridge in place before Bluetooth and the receiver start.
Installed from the Owner menu deploy on 2026-11-28 and car-tested from a cold start: CarPlay
about 40 s after the head unit's kernel started (timeline under Open points). Open: Spotify sometimes sounds degraded after an outbound call (see Open points).
**Paused here — see [Where we left off](#where-we-left-off-2026-11-28).**

![Owner page card](../owner-menu/img/owner-carplay.png)

## How it works

```
 iPhone ──Bluetooth RFCOMM (iAP2, UUID ...CAFF)──► vbtd (patched copy, bind-mounted)
                                                    │ tap: RX → /run/iap2bt/rx  (FIFO)
                                                    │      TX ← /run/iap2bt/tx  (TX thread → BrcmSpp_send)
                                                    ▼
                                            iap2bt run  (Rust; LIVI iAP2 link + accessory)
                                              1. identification (BT + wireless-CarPlay components)
                                              2. MFi auth with the car's own chip (/dev/i2c-1 @0x10)
                                              3. 0x5703  Wi-Fi credentials (SSID / passphrase / channel)
                                              4. 0x4301  CarPlayStartSession (wlan0 link-local IPv6, port 7000)
 iPhone ──Wi-Fi (WPA2, 5 GHz ch149)──► wlan0 AP (wpa_supplicant mode=2) + DHCP (iap2bt dhcpd, 10.42.0.0/24)
 iPhone ◄──RTSP :7000 / events :5001──► AppProjection / libAirPlay  (the car's stock CarPlay receiver)
```

Why each piece exists:

- **vbtd patch** (`patch/cave.s`, `patch/mkpatch.py`): vbtd's SPP receive path is stubbed and its
  D-Bus `SendData` passes an empty address, so data never flows. Three patches on a copy of
  `/app/bin/vbtd-51`, sha-verified (stock `55e21d07…` → patched `7be16555…`), bind-mounted over the
  original:
  1. `BrcmSpp_uipc_cback` → tee every received buffer into the RX FIFO;
  2. the `UIPC_Open_Client` call in `BrcmSppRxOpenEvt` → also request RX-ready (`UIPC_Ioctl` 8),
     without which the BSA server never forwards RFCOMM data;
  3. a TX thread inside vbtd that writes our frames with `BrcmSpp_send`.
  `ListenSPP` (D-Bus) advertises the iAP2 and CarPlay SDP records.
- **iap2bt** (`src/`): the accessory side of the iAP2 session (LIVI crates, pinned), the MFi driver,
  the receiver lookup, a small DHCP server and a driver-command helper (`wlcmd`).
- **Wi-Fi**: the stock supplicantmanager is runtime-masked and its station-mode wpa_supplicant
  stopped. The country is set to DK in the Wi-Fi firmware (`iap2bt wlcmd wlan0 COUNTRY DK`), then a WPA2
  AP starts on 5745 MHz (2.4 GHz channel 6 as fallback). A keeper loop restarts the AP if it ever
  drops.
- **Receiver**: none of ours. Once the phone is on the Wi-Fi, the car's own AppProjection receiver
  (up from boot, bound to all interfaces) handles the CarPlay session.

## Media audio (libcpaac.so)

Over Wi-Fi the iPhone sends music on AirPlay stream type **102** ("MainHigh") as **AAC-LC**, and
only if the receiver lists that stream in its `/info` `audioFormats`. This SKU's receiver stack was
built wired-only (car runs 12–13, static RE): `libCarPlayAppFramework`'s getAudioFormats emits 8
fixed PCM entries (types 100/101, no 102), and `libCarPlayMediaFramework`'s AudioConverter is
`AudioConverterStub.c` (`'aac '` → `'lpcm'` accepted, `FillComplexBuffer` returns 1024 frames of
nothing). Symptom: the phone takes `mainAudio` but never sets up an audio stream and plays from its
own speaker. (LIVI's receiver, which works, lists `102/media AAC-LC`.)

`cpaac/cpaac.c` → `libcpaac.so` (~480 KB with libopus built in, linked against the unit's glibc 2.25, all GStreamer calls via
`dlsym`) fixes both inside AppProjection:
- wraps `AirPlayInfoArrayAddAudioFormat`/`AddAudioLatency`: after `100/media` it also adds
  `102/media` AAC-LC 44.1k|48k; the `100/media` and `100/default` latencies are mirrored to 102;
- wraps `AudioConverterNew/Dispose/Reset/SetProperty/FillComplexBuffer`: an AAC-LC → 16-bit PCM
  converter decodes for real with the unit's own **GStreamer `avdec_aac`** (libgstlibav), pushed
  synchronously from the caller's thread (own src pad → `avdec_aac` → `audioconvert` (no dither) →
  appsink callback), one packet per call, ~0.02 ms per packet; a packet that does not decode
  yields 1024 frames of silence. Every other converter goes to the original (`RTLD_NEXT`).

How it gets into AppProjection — each alternative was tried in the VM:
- AppProjection must stay the **genuine binary**: the launcher signature-checks it
  (`CheckSign : /app/bin/AppProjection /tmp/app_normal.key /tmp/AppProjection.sign`) and will not
  start a modified one (a refused start also costs one of its 10 relaunches).
- AppProjection runs **AT_SECURE=1** (Smack exec label `App::projection`), so `LD_PRELOAD` and
  non-trusted `LD_LIBRARY_PATH` entries are ignored; only `/lib/` and `/usr/lib/` are trusted.
- It finds the framework through the trusted symlink `/usr/lib/libCarPlayAppFramework.so →
  /app/lib/libCarPlayAppFramework.so`. So **the shim is bind-mounted over
  `/app/lib/libCarPlayAppFramework.so`**, and it NEEDs a copy of the genuine framework at
  `/rw_data/om/a/libCarPlayAppFramework.real.so` by absolute path (libraries are not
  signature-checked). The shim then comes before libAirPlay/libAirPlaySupport in symbol lookup.
- AppProjection is restarted by killing it (the launcher relaunches it). The proof is the shim's own
  `cpaac loaded into pid N` line in `/run/iap2bt/cpaac.log`; if it does not appear within 20 s, or
  the new AppProjection does not stay up for 5 s, the bind is removed and AppProjection restarted
  as stock.

Car runs 14–17 showed the 102 entry alone is not enough (the phone still kept the audio and listed
only "iPhone" as output), so the shim also brings the receiver closer to LIVI's:
- `/info` identity: AppProjection leaves `deviceID` as `00:00:00:00:00:00` and gives no
  `bluetoothIDs` (its framework config has neither); the script writes `/run/iap2bt/cpaac.ids`
  (wlan0 MAC = the deviceID iap2bt's CarPlayStartSession names, HU Bluetooth MAC from
  VBTConfig.json) and the shim fills both in (`AirPlayCopyServerInfo`; stick `iap2_noids` = off);
- feature bits 8, 20 (AAC-LC), 22 (unencrypted audio) and 30, i.e. LIVI's set, which this AAC-less
  libAirPlay leaves out (`AirPlayGetFeatures`);
- LIVI's audio list: 102/media is AAC-LC 48k only, and Opus (mono 16/24/48k) is added to 100
  default/alert/telephony/speechRecognition and 101 default - on both sides of the in/out entries.
  The iPhone's sysdiagnose (unified log, airplayd) shows that over Wi-Fi it fails the whole format
  table otherwise: "Error in creating formats for type 100 / telephony", kParamErr, "Buffered audio
  is not supported" - and then never sends an audio SETUP (runs 12-29). Seen with Opus out only
  (run 27) and with stock PCM both ways (run 29). With Opus both ways the table is accepted and the
  phone sends media as 102 AAC-LC (run 30). The converter decodes Opus with the unit's `avdec_opus` (gst-libav 1.8 has no Opus caps: its sink takes
  `unknown/unknown,rate=48000,channels=N`; output resampled to the device rate);
- **102 plays through the main-audio device**: libCarPlayMediaFramework picks the ALSA device by
  stream type - `GetAudioALSA` has pooled devices only for 100 (per audio type) and 101,
  `GetCurrentAudioOutputDevice` gives every type but 100 the alt-audio device. Run 30's music was
  decoded (1210 packets, no misses) into `plug:noti_mixer_low`, not routed while CAR_PLAY_AUDIO is
  the source: silent. The framework already reports 100 and 102 as the same platform stream
  (0x8502), so the shim's `_AudioStreamSetProperty` turns "streamType" 102 into 100 (libAirPlay sets
  it through `CFObjectSetInt64(stream, &_AudioStreamSetProperty, ...)`, a GLOB_DAT the shim wins);
- **Microphone (lpcm -> Opus)**: the stub `AudioConverterNew` returns 0 for lpcm -> 'opus'/'aace'
  without storing a converter, so the first Siri request in Opus killed AppProjection (SIGSEGV
  1.4 ms after the converter, run 30). The shim's encoder takes the PCM at the receiver's pace and
  encodes it with libopus 1.6.1, compiled into the shim from `third_party/opus-1.6.1` (the release
  tarball from downloads.xiph.org, sha256 checked against its SHA256SUMS; float, plain C, no DNN,
  symbols hidden; VOIP, 24 kbit/s per channel, complexity 5). The desk test decodes its packets
  with the unit's `avdec_opus` and gets the test tone back. For a format libopus can't take, it
  sends silent Opus packets (CELT, payload `ff fe` = silence flag) so nothing crashes;
- **Audio check** (diagnostic): every decoded stream logs, per 10 s and for the whole stream,
  `audio check (...): level -NN dBFS, stereo width NN dB, treble >11.0 kHz NN dB, rms frequency NNNN Hz`
  - side/mid energy, energy above ~11 kHz (2nd-order high-pass; lower cutoff at 16/24 kHz) over all,
  and the first-difference "RMS frequency" (a sine of f Hz reads f). Quiet parts (< -55 dBFS) are
  left out. For telling apart audio the phone sends degraded (Spotify after some calls, runs 31/33:
  same format and bitrate on the wire) from a car-side problem: voice-processed music shows up as
  near-mono and treble-less;
- **Echo cancelling needs 24 kHz or less**: calls and Siri go through LG's TseECNR
  (libtseFilter, mic + reference on `plughw:0,3`), whose tuning files are
  `/etc/ecnr/<variant>/.../CarPlay_{8000,16000,24000}hz.tsf`, `Siri_24000hz.tsf`. Offered Opus
  48 kHz, the phone took it for a call: `LGTSE_FilterInit Error`, "ECNR is off", and the far end
  heard itself (run 32). The entries with a microphone now list Opus 16/24 kHz only (stick
  `iap2_opus48` -> `/run/iap2bt/cpaac.opus48` brings 48 kHz back, without echo cancelling);
- **iAP2 inside the CarPlay session**: right after the session starts the phone asks the car to
  drop Bluetooth (`disableBluetooth`), and vbtd closes the bridge's SPP link within a second, so
  there is no iAP2 for the rest of the session. LIVI carries iAP2 inside the session instead (the
  phone's bytes arrive as `iAPSendMessage` session commands, the accessory's go back the same way).
  The car's framework rejects `iAPSendMessage` as unsupported, so the shim wraps
  `AirPlayReceiverSessionControl` / `…PlatformControl` / `…PlatformFinalize` and carries the bytes
  to and from iap2bt over two FIFOs (`/run/iap2bt/cptun.up|down`, format in `src/tunnel.rs`);
  outgoing ones go through the car's own `AirPlayReceiverSessionSendiAPMessage`. iap2bt runs a
  second LIVI accessory session over it, starting at `startSession`. Stick `iap2_notunnel` = off.
- **receiver version 950.7.1** (LIVI's) instead of this SDK's 320.17.6: the car's stack is Apple's
  CarPlay Communication Plug-in 320.17 (build path `AppleCarPlay_CommunicationPlugin/320.17`; the
  same SDK as github.com/45clouds/WirelessCarPlay, whose issue #21 reports exactly this symptom -
  screen over Wi-Fi, no audio stream of any kind, iPhone saying "Aux stream is not support by this
  HU"). The version reaches the phone in /info `sourceVersion` (shim, `fix_ids`), the RTSP
  `Server: AirTunes/…` header (shim: tail-jump trampoline on libCoreUtils' variadic
  `HTTPHeader_AddFieldF`, saving the argument and xmm registers) and iap2bt's CarPlayStartSession
  (`source_version=` in the bridge config). Stick `iap2_oldsrcvers` = the car's own version.
  Run 22: applied, changed nothing.
- **enabledFeatures [iAPChannel]** in the session SETUP reply. The phone offers `iAPChannel`;
  LIVI answers with `enabledFeatures` (iAPChannel, viewAreas, …), this SDK answers with ports only,
  so the phone is never told iAP2 inside the session was accepted. The wired baseline (run 23)
  showed this car's stock /info is enough for audio over USB (type 100 `media` PCM 44.1k on port
  6000, Siri as 100 `speechRecognition` input), and the receiver logs `[AirPlay] Setup` for every
  SETUP: over Wi-Fi the phone takes mainAudio and then sends none. The shim adds the features named
  by `enabledFeatures=` in `cpaac.ids` that the phone offered (session SETUP only, reply copied).
  Stick `iap2_noenabled` (or `iap2_notunnel`) = off.
- **iAP data stream (type 130).** Run 24: once told iAPChannel is enabled, the phone asks for a
  stream `{type 130, clientTypeUUID E9459FD0-BCAD-4C45-820F-1E72447EF2F2, seed, controlType 2,
  wantsDedicatedSocket}`; this SDK answers `{}` and the phone tears the session down. The shim
  serves it as LIVI does (`livi-cp/src/iap_tunnel.rs`): it keeps the pair-verify session from
  libAirPlay's `PairingSessionDeriveKey("Control-Salt", …)` call, derives
  HKDF-SHA512(`DataStream-Salt<seed as unsigned>`, `DataStream-Output-Encryption-Key`) through it,
  listens on a TCP port and answers `{streams: [{type 130, streamID 1, dataPort}]}`. The phone's
  frames (ChaCha20-Poly1305, `[len u16 LE][ct][tag]`, aad = length, 64-bit frame-counter nonce;
  opened with CoreUtils' `chacha20_poly1305_decrypt_all_64x64`) carry 32-byte-header packages;
  `comm` bodies are the phone's iAP2 bytes and go to iap2bt as tunnel data records. iap2bt's
  replies still go back as `iAPSendMessage`.
- **Receiver identity, LIVI parity (run 27 build).** Run 26's capture ruled timing out (every NTP
  request answered) and LIVI's feature bits equal ours, so the receiver was compared with LIVI field
  by field. LIVI's CarPlayStartSession always carries the receiver's Ed25519 public key; ours had
  `pk_len=0`: this SDK puts no `pk` in its Bonjour TXT (keys deviceid, features, fv, flags, model,
  pi, srcvers), the car's mDNS never answered the bridge, and /info answers 455. The shim hooks
  libAirPlay's `AirPlayCopyHomeKitPairingIdentity(outIdentifier, outPK)` (PLT; called at start for
  `pi`), asks it for the key and writes `pk=<hex>` to `/run/iap2bt/cpaac.pk`; iap2bt reads that
  (`shim_identity=`) into CarPlayStartSession. The shim also hooks `TXTRecordSetValue` so Bonjour
  matches /info: `deviceid` (was 00:00:00:00:00:00) from cpaac.ids, `srcvers` as /info, `pk` added
  after `pi`. And /info gets LIVI's `extendedFeatures` [vocoderInfo, enhancedRequestCarUI]
  (stick `iap2_noextfeat` = off). Other LIVI differences left alone: `keepAliveSendStatsAsBody`
  false, media HID device, `viewAreas` in enabledFeatures (the car's displays have no view areas).
- **UDP capture** (`iap2bt sniff wlan0 <file.pcap> <secs>`, `src/sniff.rs`): the head unit has no
  tcpdump. `on` captures every UDP datagram on wlan0 for 15 min (cut to 160 bytes, 30 MB cap) into
  `iap2-udp.pcap` on the stick. Run 25: the data stream works, but the receiver logs
  `Time negotiate receive error: -6722` over Wi-Fi (its timing requests to the phone's timingPort
  get no answer) and the phone still sets up no audio; the capture shows the timing traffic.
- diagnostics: libAirPlay's own verbose logs (timing set-up, streams) go to DLT (the shim lowers its
  Core and Stats log levels to 20, Server to 30), the 102 playout check (below, "Faint pops") writes
  one `playout (102, 10.0 s): ...` line per 10 s of media into `cpaac.log`, and `iap2-sockets.log` records AppProjection's sockets every 15 s. (A
  stand-in for the car's timing port was tried in run 21 and removed: the car's own timing socket
  works; per the SDK source it is opened when the session goes active and closed when it goes idle.)
  The first /info replies and SETUP requests/responses are logged as hex binary plists in
  `cpaac.log` (decode with Python `plistlib`).

`on` does this first (it restarts the receiver); at boot (Start at boot) the shim is bound before
AppProjection's first start, so nothing is restarted. `iap2_bridge.sh audio` / `audio_off` do only
this step. Off for a session: stick file `iap2_noaudio` (or `/rw_data/om/iap2/noaudio`); runtime kill
switch without a restart: `touch /run/iap2bt/cpaac.off` (no 102 entry for new sessions, no AAC
converter taken).

## Using it

### From the Owner menu (installed)

Owner → **WIRELESS CARPLAY** card:

| Button | Does |
|---|---|
| **Start wireless CarPlay** | `iap2_bridge.sh on` (~1–2 min). Then connect the iPhone. |
| **Status → Logs** | `iap2_bridge.sh status`: milestones, Wi-Fi clients, receiver sessions |
| **Stop / back to stock** | `iap2_bridge.sh off`: restores stock vbtd, stops the AP keeper + DHCP |
| **Start at boot** (slider) | toggle autostart; the switch reflects the flag via `/state` |

Installed by the Owner-menu deploy (`../owner-menu/deploy_menu.sh`, generated by
`../owner-menu/build_deploy.py`): `/rw_data/om/iap2/iap2_bridge.sh` + `/rw_data/om/iap2/iap2bt`
(sha-checked during the deploy; see `rooted-menu.log`). The card calls the menu's localhost
helper service (`/carplay?on=1`, `?status=1`, `?on=0`, `?autostart=1|0`). A session lasts until
Stop or a reboot.

**Start at boot** (off by default) sets the flag `/rw_data/om/iap2/autostart`. The deploy installs
a systemd unit, `om-iap2-boot.service`, that does nothing while the flag is absent. With the flag set,
the bridge is in place **before the phone can connect**:

1. **`iap2_bridge.sh boot`** (the unit; a oneshot ordered `After=smack-setup.service`,
   `Before=ApplicationLauncher.service vbtd.service`). It binds the shim over the framework and the
   patched vbtd over `/app/bin/vbtd-51`, and creates the FIFOs. No restarts: AppProjection and vbtd
   start with these the first time. The copies already in `/rw_data/om/a` and `b/` are reused when
   their sha is right, so this is quick: in the VM the unit ran at 7.98 → 8.86 s uptime, the
   launcher started at 8.87 s, vbtd appeared at 9.23 s already patched, and iap2bt started at
   9.37 s. The launcher waits for the unit, so it must stay that short.
   - **After smack-setup:** `smack_setup.sh` sets `onlycap`, can switch Smack to permissive and
     relabel `/rw_data` while it runs. Running alongside it, the unit saw a file create allowed and
     0.7 s later refused, and the early vbtd step failed.
   - **Smack label:** the unit inherits systemd's label `_`, the same as Run from USB and the menu.
     `SmackProcessLabel=` cannot be used: once `onlycap` is set it fails with status
     237/SMACK_PROCESS_LABEL.
   - **If the unit fails:** the launcher still starts normally (ordering only, no dependency), as
     seen in the VM.
2. **`bootrun`** (background, started by `boot`):
   - Starts iap2bt as soon as vbtd and the session bus exist, from the config of the last good
     start (`iap2/boot.conf`). iap2bt polls for vbtd's D-Bus objects every 0.25 s and calls
     ListenSPP before anything else, retrying every 0.25 s: the first call can come ~0.1 s before
     vbtd's SPP layer is enabled and get 7. vbtd only refuses a repeat while an earlier call is
     still in flight (its 5 s "InProgress" check), so quick retries are safe. vbtd auto-connects the
     paired phone soon after (vbt.log `SetBootup: start Auto Connect by Bootup`; 15 s after its
     D-Bus name on the 2026-11-28 cold start), so the iAP2 record has to be in by then.
   - Loads the Wi-Fi driver itself. It is blacklisted, and the OEM manager only loads it once
     `/tmp/no_unece` exists.
   - Brings up the AP from the config that last went on air (`iap2/boot-ap.conf`: COUNTRY, then
     wpa_supplicant), with no 5 GHz probing. If that fails it falls back to the full `on` AP setup.
   - Then DHCP, the DLT collector and the UDP capture, as in `on`.
   - Its pid is in `/run/iap2bt/bootrun.pid`: a Start or Stop pressed while it still runs stops it
     first, so the two never race (the VM showed an orphaned DLT collector before).
3. **The car connects iAP2.** On the cold start the phone connected Bluetooth and joined the Wi-Fi,
   but never opened iAP2 itself. iap2bt polls the phone's vbtd Device object (`getConnectedAttribute`,
   a bool) every 0.5 s, and 3 s after it turns true makes one car-side `ConnectSPP(...CAFE)` to
   that device, unless the phone has opened iAP2 by then (bridge config `connect_after_bt=3`). The
   backstop is one more ConnectSPP 30 s after ListenSPP (`connect_early=30`), never sooner than 15 s
   after the first. Both are boot only. At boot vbtd registers the Device object only after its
   adapter, so it is not there at ListenSPP: iap2bt looks it up again once a second (for 2 min)
   until it appears.
4. **Fallbacks.**
   - vbtd not on the patched image (the unit's ordering didn't hold): patch it and restart vbtd,
     *before* iap2bt listens.
   - AppProjection running without the shim: restart it once.
   - No saved config yet (no good `on` since the install): iap2bt starts after the AP, as in `on`.

**Safety.** `iap2/boot.trial` counts boots that did not come up. A boot comes up when the shim is
loaded in an AppProjection that stays alive and vbtd runs the patched image. After 2 such boots in a
row, `boot` skips everything and the unit starts stock. A crashing build therefore cannot use up the
launcher's 10 AppProjection relaunches on every boot. A good boot, a good `on`, or switching Start at
boot on again resets the count.

Every good `on` saves `boot.conf` / `boot-ap.conf` (without the stick's `iap2_extra.conf` lines), so
run Start once after installing before relying on Start at boot. Boot log: `iap2-bridge-boot.log`,
every line stamped with the uptime. Turning Start at boot off deletes the flag, and a reboot with it
off is a clean stock unit.

### From a USB stick (Run from USB)

Copy `../owner-menu/trip/*` to the stick: `iap2bt` and the same script under three names. The menu
passes no arguments, so the file name picks the mode:
`iap2_bridge.sh` (on), `iap2_bridge_status.sh`, `iap2_bridge_off.sh`. Each run writes
`<script>.RUNNING`, then `<script>.DONE` or `.FAILED` (time + one line) next to the scripts, and
copies its logs to the stick.

### On the iPhone

First time (or after changing SSID/passphrase): forget the car in Settings → General → CarPlay and
in Settings → Bluetooth, then pair again from the iPhone and accept the CarPlay prompt. After that,
Start on the car and connect over Bluetooth; the phone joins the car's Wi-Fi by itself.

## What it changes, and how to undo it

All runtime state, undone by **Stop** and by **a reboot**:

| Change | Undo |
|---|---|
| bind mount of the patched vbtd over `/app/bin/vbtd-51`, vbtd restarted | Stop: unmount + restart vbtd |
| supplicantmanager runtime-masked, its station wpa_supplicant stopped | Stop unmasks; the station stack stays off until reboot |
| AP wpa_supplicant on wlan0, 10.42.0.1/24, `iptables`/`ip6tables` INPUT accept on wlan0 | Stop removes the firewall rules; the AP stays up until reboot |
| Wi-Fi firmware country DK (driver `COUNTRY` command) | reboot |
| `/run/iap2bt` (FIFOs, state, configs), keeper + dhcpd + iap2bt + DLT collector processes | Stop |
| bind mount of `libcpaac.so` over `/app/lib/libCarPlayAppFramework.so`, AppProjection restarted | Stop: unmount + restart AppProjection |
| at boot (Start at boot on): the same two binds before AppProjection/vbtd start, the Wi-Fi driver loaded by us | Stop, or Start at boot off + reboot |

Files on `/rw_data/om` persist: the installed bridge (`iap2/`), copies in `b/` and `a/`, the logs,
the `iap2/autostart` flag (the boot toggle; delete it, or use **Start at boot: Off**, to stop
autostarting) and the boot state (`iap2/boot.conf`, `boot-ap.conf`, `boot.trial`). The Owner-menu
deploy adds `/etc/systemd/system/om-iap2-boot.service` (removed by `deploy_menu.sh uninstall`). A
reboot with autostart off returns a fully stock unit.

## Logs (`/rw_data/om`, Logs page / Export → USB)

| File | Content |
|---|---|
| `iap2-bridge-on.log` | the start: vbtd patch, Wi-Fi/5 GHz decisions, MFi self-test, summary |
| `iap2-bridge-status.log` | milestones, iAP2 key lines, Wi-Fi clients, DHCP, receiver TCP sessions |
| `iap2-bridge-off.log` | the stop |
| `iap2bt.log` | the bridge: every RX/TX frame, link states, bring-up events |
| `iap2-ap.log` | AP keeper (only writes when it had to restart the AP) |
| `iap2-dhcp.log` | DHCP leases |
| `iap2-wpa5.log` | wpa_supplicant debug output of the 5 GHz attempt |
| `iap2-ap-recipe.log` | Wi-Fi state before the start (processes, configs, `iw`, driver messages) |
| `iap2-bridge-boot.log` | start at boot, with uptimes: the early binds, when vbtd / the session bus / wlan0 appeared, the AP, the come-up check |
| `vbt-capture.log` | full Bluetooth log of the boot (status only) |
| `iap2-cpaac.log` | the media-audio shim: load, `audioFormats` entry, each AAC converter (decoder up, packet/silence counts) |
| `iap2-dlt-live.log` | DLT collected every 15 s while the bridge runs (AppProjection + audio/media apps, CAN spam removed) |
| `iap2-dlt.log` | DLT offline trace converted at status time (only the last ~80 s) |

Milestones in the state file, in order: `mfi_ok`, `adapter_found`, `listen_ok iAP2|CarPlay`,
`waiting_for_phone`, `spp_connected`, `session_start`, `tx_sent`, `identified`, `authenticated`,
`subscribed`, `wifi_config_sent`, `carplay_start_sent`.

## Stick overrides (no rebuild needed)

| File on the stick | Lines | Effect |
|---|---|---|
| `iap2_ap.txt` | `ssid=…`, `psk=…`, `band=2.4` | AP name/passphrase handed to the phone; stay on 2.4 GHz |
| `iap2_extra.conf` | any bridge `key=value` | appended to the bridge config, e.g. `link_max_packet=4096` |
| `iap2_noaudio` | (any) | leave AppProjection stock: no media audio fix |
| `iap2_noids` | (any) | shim leaves /info's deviceID / bluetoothIDs as the car has them |
| `iap2_notunnel` | (any) | no iAP2 inside the CarPlay session (no tunnel FIFOs) |
| `iap2_oldsrcvers` | (any) | tell the phone the car's own AirPlay version (320.17.6), not 950.7.1 |
| `iap2_noenabled` | (any) | session SETUP reply without our `enabledFeatures` [iAPChannel] |
| `iap2_nosniff` | (any) | no UDP capture (`iap2-udp.pcap`) on wlan0 |
| `iap2_noextfeat` | (any) | /info without our `extendedFeatures` [vocoderInfo, enhancedRequestCarUI] |
| `iap2_opus48` | (any) | Opus 48 kHz also on calls/Siri (no echo cancelling) |
| `iap2_alertpcm` | (any) | no Opus on 100/alert and 101/default: ringtone, alerts and prompts in the car's own 48 kHz PCM |

Ringtone garbled (user, 2026-11-30: "completely mangled, no melody"): the phone sends it in Opus
48 kHz mono on the output-only entries (run 31 log: `Opus 48000 Hz x1 (960 frames/packet)` just
before a call). The shim records the decoded PCM of every 48 kHz Opus stream (first 15 s,
`/run/iap2bt/cpaac-<1-4>.wav`; the DLT keeper copies them to `/rw_data/om/audio/` for the Logs
page): a clean recording means the car plays it wrong, a garbled one means the decode is wrong.
`iap2_alertpcm` is the A/B test of the fix.

Bridge config keys (defaults in `src/conf.rs`): `ssid`, `passphrase`, `channel`, `wifi_iface`,
`airplay_ports`, `link_max_packet` (1024), `link_rto_ms` (3000), `link_retries` (10), `device_id`,
`public_key`, `connect_out`, `mfi_dev`, `mfi_addr`, …

## Building and testing

```
./make_trip.sh                                   # iap2bt (static musl) + rendered script -> ../owner-menu/trip/
TRIP=$PWD/../owner-menu/trip-test ./make_trip.sh # an experiment, leaving the baseline alone
python3 -I ../owner-menu/build_deploy.py         # Owner-menu deploy incl. the bridge from trip/
test/e2e.sh <workdir>                            # desk test, 34 checks (below)
```

- `make_trip.sh`: cargo build, `mkpatch.py` (verifies the stock vbtd sha and the original bytes),
  renders `car/iap2_bridge.sh.in`, lints it under dash and busybox.
- `test/e2e.sh`: the real vbtd tap code (`harness.c` with vbtd's UIPC calls stubbed) + a mock vbtd
  on D-Bus + the real `iap2bt`: discovery, ListenSPP, RX via FIFO, TX via the tap's thread,
  link parameters on the wire, resync after a dead link, open-marker ordering, and the boot-time
  `connect_early` (one car-side ConnectSPP when the phone opens nothing), and the boot speed-up:
  ListenSPP retried quickly after 7s from the mock, `connect_after_bt` (the Device object appears
  only after ListenSPP, as on the car; nothing while the phone's Bluetooth is off, exactly one
  ConnectSPP after it connects).
- `test/replay_patch.sh`: replays the script's patch loop under busybox and dash.
- `cpaac/build.sh` + `cpaac/test/run.sh` (run by `make_trip.sh`; needs the firmware rootfs,
  `ROOTFS=`): builds the shim against the unit's glibc 2.25 and runs it on the host through the
  unit's own `ld-2.25.so` with the unit's GStreamer: format/latency entries, pass-through of other
  converters, AAC-LC 44.1k/48k stereo + mono decode of hand-built frames (bit-exact silence),
  corrupt packets, reset, the kill switch. Real music is car-only (no AAC encoder on host/unit).
- VM gate (`../owner-menu/RUNBOOK.md`): on/status/off in the stock-firmware VM. The VM has no
  Bluetooth controller, Wi-Fi chip or MFi chip, so pairing, Wi-Fi and CarPlay are car-only. Start at
  boot is checked there with a VM reboot: the unit's order (before the launcher and vbtd), both binds
  in place at vbtd's and AppProjection's first start, the trial counter.

Frozen builds: `../owner-menu/trip-run11-5g/` (the run-11 car build; source in
`baseline-run11/`) and `../owner-menu/trip-run5-good/` (2.4 GHz only; `baseline-run5/`).

## Platform facts learned the hard way

- The car's BusyBox 1.23.2 `awk` **crashes on `awk -v`**; pass values through `ENVIRON`.
  `/bin/sh` is bash. Test shell snippets with the firmware's own `/bin/sh` and `/usr/bin/awk` in
  the VM, not the VM helper shell's busybox.
- `iw dev wlan0 info` never prints a channel for an AP on this bcmdhd, and keeps a dead AP's SSID
  and `type AP`. Ask wpa_supplicant (`wpa_cli status`: `mode=AP`, `wpa_state=COMPLETED`).
- The driver ignores `iw reg set` (own regulatory table). The firmware country is set with the
  driver's private `COUNTRY xx` command (ioctl `SIOCDEVPRIVATE+1`, struct `{char *buf; int used;
  int total;}`; `src/wlcmd.rs`), only while wlan0 is **up**. Channels 36–48 are not offered even
  under DK; 149–165 are.
- `wpa_supplicant -B` closes stdout before the AP decision; run it in the foreground with `-dd`
  to see why an AP does not start.
- `/tmp/no_unece` starts supplicantmanager (`supplicantmanager.path`), which respawns the station
  wpa_supplicant and takes wlan0 back.
- iAP2 over this RFCOMM path moves ~3 KB/s: advertise small packets (1 KB) or one 64 KB album-art
  packet outlasts the retransmit budget and the link dies.
- The SPP connection object can appear just before vbtd's channel-open marker; do not treat that
  marker as "a new connection" for a session that has not carried data yet.

- The launcher signature-checks app binaries (`CheckSign`), relaunches a dead app at most 10
  times per boot, then gives up until reboot. Every failed start counts.
- Apps launched by it run AT_SECURE=1; libraries are found through `/usr/lib` symlinks into
  `/app/lib`. The VM's AppProjection crash-loops (~10 s) and exhausts the 10 relaunches about a
  minute after boot: test AppProjection changes right after a VM boot.
- The VM's DLT offline trace stops recording the launcher after boot.

## Open points

- **CarPlay directions on the cluster/HUD** (`src/hud.rs`). First car drive (iap2bt d15f5f29,
  2026-11-29 19:10): arrow, distance, destination and street drawn, but it cut out and the street
  was garbled ("Lanandlyst Væng"). Causes: the head unit's own nav still sends "no guidance"
  (`0x4CC 08 00 00 <heading>`) on every heading change, and text messages 3 ms apart garble the
  micom's ISO-TP. Fix in iap2bt 26227f98 (VM-checked): 0x4CC/0x4E8 every 200 ms, 300 ms between
  text messages on one id. Confirmed by the drive: exit angle +90 = right, -90 = left. The phone already sends Apple Maps guidance (0x5201/0x5202, lanes 0x5204); hud.rs
  turns it into the frames this car's built-in nav sends (0x4CC/0x63E/0x640/0x4E8, text F0/F2/F4 on
  0x6E7 and lanes F1 on 0x680/0x681 through the micom's ISO-TP command) and writes them to
  `/dev/ttyS1` (`hud_tty`; `hud_tty=` empty in the stick's `iap2_extra.conf` = decode + log only).
  Layouts from the built-in nav drive of 2026-11-29 17:11 (CAN log); the replay of that drive drew
  correctly on the cluster and the HUD. Never sends 0x0C7/0x4ED (pre-conditioning). To check on the
  first drive: iap2bt.log `hud: maneuver #i type ... exit angle ...` and `hud: lane set` lines - the
  angle sign (positive = right assumed) and lane order (leftmost first assumed), and the 63E
  "between" distances. Parked test: `../hudnav/hud_demo.sh` (`iap2bt hud-demo`, a made-up route).

- Spotify sometimes sounds degraded after an **outbound** call and is fine after an inbound one
  (runs 31/33). Force-quitting Spotify fixes it. Wire format, bitrate and the car-side path are the
  same as in good stretches, so it is probably the phone. The audio check lines are there to
  confirm that on the next run. Parked as good enough.
- Far-end echo with the 24 kHz cap: the car's echo canceller now initialises (run 33), but the
  other party has not confirmed yet.
- Start at boot works (cold start 2026-11-28, known-good build, uptimes in seconds): unit 4.5
  (both binds), vbtd and iap2bt 6.5, AP on air 11.2, shim confirmed 19.3, come-up check OK 20.2.
  - The first ListenSPP (9.0) failed with 7, 0.1 s before vbtd's SPP layer was enabled. The old
    6 s retry put the listen in at 15.0, still 8.7 s before vbtd's bootup auto-connect (23.7).
  - The phone connected Bluetooth (A2DP at 26.2) and joined the Wi-Fi (26.9), but never opened
    iAP2 itself. The old fixed `connect_early=20` fired at 36.8 and CarPlay started at about 40.
  - **Speed-up, car run 2026-11-28 17:23 (iap2bt e2dbb008):** the 0.25 s ListenSPP retry worked
    (Ok 9.0 instead of 15.0), and vbtd's bootup auto-connect came sooner too (SetBootup 2.3 s
    after its name, was 14.6 s). `connect_after_bt` never armed: iap2bt took its device list once,
    at ListenSPP, when vbtd had only the adapter objects ("0 device object(s)"). The phone's
    Device Connected turned true 8.1 s after ListenSPP (vbt.log, with A2DP), so the backstop
    `connect_early=30` fired instead (36.3 s) and CarPlay started at ~47 s uptime, later than ~40.
  - **Fix (iap2bt 63fb611465fc7fec, VM-checked, not car-tested):** the device list is looked up
    again until the Device object appears. Expected: ConnectSPP ~11 s after ListenSPP, CarPlay
    around 25 s uptime. To confirm: iap2bt.log `1 device object(s) N s after ListenSPP`, then
    `phone Bluetooth connected (...)`, then the ConnectSPP.
- **Pops, playout check** (car 2026-11-29 19:11, libcpaac 41d855b4): the newest audio stays 590-1000
  ms ahead of the output, never below zero - the 1 s latency is applied. Every glitch is a jump in
  the output's sample time (+88 glitches = 88 jumps), bunched in ~20 s. So the pops are on the
  output side (the ALSA device/output callback skipping), not late network audio. Next: what the
  output does at those moments.
- **Faint pops in media audio** (reported on the 2026-11-28 17:23 run; also in the 2026-11-27 21:47
  logs, so older than the boot speed-up). They are receiver underruns: AppProjection's DLT log
  (`[AirPlay] ### N glitches in the last minute`, 27-101 per minute, every minute) and
  `Discarding late packet`. In libAirPlay a glitch is counted in `AirPlayReceiverSessionReadAudio`
  when the output reads past the newest data and fills zeros. The shim side is clean (0 silent,
  0 decode misses). The phone sends type 102 media in bursts of 18 packets (~384 ms) every ~400 ms
  (iap2-udp.pcap, port 6000), rate within 20 ppm of the car clock; calls/Siri (type 100) come
  every ~25 ms. A late burst is discarded whole: playout runs at the edge of the received data,
  although the phone's SETUP asks `audioLatencyMs: 1000` for 102 and libAirPlay turns that into
  48000 samples (session +0x18f4, general-audio path). Not yet known why the margin is that
  small. Static reading of ReadAudio for 102: packet ts plays at ts + RTP offset (+0x394) +
  latency (+0x1a10 = +0x18f4 + a SetProperty offset of at most +-250, set at SETUP only on one
  branch), on a timeline that starts at the first read (+0xc90); `Applying RTP offset` never
  appears in the logs, so +0x394 is never re-anchored. The late discards are only 1-7 ms late.
  - **Diagnostic build (libcpaac 41d855b4d05bcb75, VM-checked, not car-run):** the shim wraps
    `AirPlayReceiverSessionReadAudio` (only if it sits at libAirPlay +0x183df, i.e. this build of the
    library) and logs, at the first 102 read, the session's latency/RTP offset/start, then per 10 s
    of audio: reads and their spacing, the margin between the newest received audio and the end of
    each read (min/avg/max ms, reads below zero), new glitches, sample-time jumps, and the AAC decode
    time per packet. AirPlayReceiverCore and Stats go to log level 20, which adds `Audio Latency
    Offset %u, Sender %d, Relative %d` at SETUP and the concealed-gap/dropped-late lines to DLT
    (Core's per-read level-10 lines stay off). What the margin line decides: a steady max of
    ~400 ms and min ~0 means the 1000 ms latency is not applied (look at the first-read latency);
    a large margin with glitches anyway points at the output side (read spacing, jumps).
- ~560 incoming call packets dropped as ~11 ms late in run 32. Watch item.
- Next track: reported not working in run 5. The source (screen vs. steering-wheel/HU keys) is
  unknown.

## Where we left off (2026-11-28)

Paused at "good enough": wireless CarPlay with media audio, Siri and calls, started from the
Owner menu, with Start at boot.

**Known-good build (frozen):**

| | sha256 (first 16) |
|---|---|
| `iap2bt` | `b1375d9b4efcc83f` |
| `libcpaac.so` | `bbe52feda2923533` |
| `iap2_bridge.sh` | `dfd8bf0c36481694` |
| `deploy_menu.sh` | `cb0abe69b3f64751` (3,691,147 bytes) |

- Bundle + deploy: `../owner-menu/trip-2026-11-28/` (the same files as `../owner-menu/trip/`
  and `../owner-menu/deploy_menu.sh` at the time).
- Source: `baseline-2026-11-28/` (`src`, `car`, `test`, `cpaac`, `patch`, `Cargo.*`,
  `make_trip.sh`; `third_party/opus-1.6.1` is unchanged and not copied).
- Older baselines: `baseline-run11/` + `trip-run11-5g/` (5 GHz, no audio), `baseline-run5/` +
  `trip-run5-good/` (2.4 GHz only).

**Installing it:** run `deploy_menu.sh` with Run from USB. `rooted-menu.log` must show
`OK   wireless CarPlay bridge installed (iap2bt b1375d9b4efcc83f)` and
`OK   wireless media-audio shim installed (libcpaac.so bbe52feda2923533)`. Then press Start once
(saves the boot config), and turn Start at boot on. If `iap2-bridge-on.log` shows
`iap2bt copied from /rw_data/om/iap2/iap2bt (sha d0dbd547...)` and no "media audio fix" lines, the
car still has the 2026-11-26 install (no audio): the deploy did not take, so run it again. That
happened once on 2026-11-28 with an older `deploy_menu.sh` on the stick.

**Newer, not car-tested:** `../owner-menu/trip/` and `../owner-menu/deploy_menu.sh` now hold the
start-at-boot speed-up with the device-lookup fix, the playout diagnostic and CarPlay directions on
the cluster/HUD (Open points), Apple Maps EV routing (`src/ev.rs`, below) and the flag for
libhudshim.so (below): `iap2bt cd0e7125600d2dc4`, `libcpaac.so 41d855b4d05bcb75`,
`iap2_bridge.sh 7de8ff83848e3b18`, `deploy_menu.sh cbde6832e0c63467` (3,892,457 bytes, built over the
other Owner-menu work of 2026-11-29 23:16, deploy 56cd36be; VM: install SUCCESS, on/status/off DONE,
binds=0). (EV without the flag: iap2bt 0ec58ebb / deploy 2718c9cb.) (HUD fix without EV: iap2bt
26227f98 / deploy 1deb1dff.) (First HUD build: iap2bt d15f5f29 / deploy 9f224ebe.) (Before the HUD: iap2bt 63fb6114 / deploy 710a0e2b.) (The same without the diagnostic was
libcpaac bbe52feda2923533 / deploy 20a0fee5eb9c96f9.) (`iap2bt e2dbb0089dcba716` was the first speed-up build, car-run once: works, but
connected late.) If it misbehaves on the car, redeploy `trip-2026-11-28/deploy_menu.sh` (the
frozen known-good).

**Apple Maps EV routing** (`src/ev.rs`; car run 2026-11-30 went out without a charge, so no routing yet):
the identification lists CCS2 235 kW + Type 2 10.9 kW, and the phone's 0xA100 is answered with
0xA101: battery 0-77,400 Wh plus charge, range (180 Wh/km) and full range. The charge is the car's
own: BMS_02 0x2FC xEV_SocDis, byte 7 in 0.5 % steps (0x6f -> 0x6d while the cluster went 55 -> 54 %).
The home app logs that frame now and then; the DLT keeper (`dltkeeper`) writes the last value to
`/rw_data/om/ev-soc` (kept across starts), and iap2bt reads it every 5 s and pushes each change
(LIVI sends a 0xA101 for it while the phone is subscribed). A fixed `ev_soc` (and `ev_range`) in
the stick's `iap2_extra.conf` replaces it. Every 0xA101 gets fields 26/27, the charging and
consumption JSON models of KSubedi/ultimate-wireless-projection's Ioniq 5 77.4 kWh profile (GPL-3,
from isaacwisdom/egmp-carplay-ev-routing + augard/evmaps). `ev=0` turns it all off.

**libhudshim.so - the built-in nav's frames kept off the UART** (`hudshim/`, WORKS on the car 2026-11-30: no blink). The
idle nav sends `4CC 08 .. <heading>` / `4E8 ff ff ff ..` through micommanager on every heading
change, which made the CarPlay arrow blink. micommanager_userspace imports write() and loads
libdlt.so.2 before libpthread, so the shim (SONAME libdlt.so.2, NEEDED a copy of the genuine libdlt
at /rw_data/om/mm/libdlt.real.so) interposes write(): in micommanager only, writes to /dev/ttyS1 are
split into micom frames (`AA cat op n .. xor`) and, while iap2bt keeps `/run/om_hud_own` fresh
(`hud_own`, touched every second while guiding, removed at the end; 3 s staleness), frames for
0x4CC/4E8/63E/640/641/642 and texts 0x6E7/680/681 are left out; anything unparseable goes through.
USB only, nothing persistent: `hud_shim.sh` (Run from USB, in trip-test/) bind-mounts it over
/usr/lib/libdlt.so.2.17.0 just while `systemctl restart dbus-com.lge.car.micom.service`, then
unmounts; `hud_shim_off.sh` or a reboot = stock. **That restart also restarts every unit with
`Requires = dbus-com.lge.car.micom.service`** (ApplicationLauncher = all apps, AudioManager,
mdnsd, watchdogd, Dbuslaunch, mof, remote, usb-automount, carplay_iAP2): a soft HMI restart,
~10 s in the VM; afterwards the bridge needs Start again. VM 2026-11-30: shim in micommanager
(App::micommanager), its UART writes all parse (`aa 02 9d 00 35`, `aa 04 00 0b ..`), flag readable as
App::micommanager, off and reboot give stock. The VM's nav sends no cluster frames, so the leaving
out itself is only desk-tested (`hudshim/test/run.sh`). Scripts: hud_shim.sh 74b5bc7f,
hud_shim_off.sh ae8d72fa, libhudshim.so 3f662464.

**To pick it back up:** start with the Open points above. Every
change: `cargo test`, `test/e2e.sh` (34 checks), `cpaac/test/run.sh`, `make_trip.sh`,
`build_deploy.py`, then the VM gate in `../owner-menu/RUNBOOK.md` before it goes to the car.

## Layout

```
src/main.rs      modes: run, mfi-test, info-test, dbus-test, dhcpd, wlcmd
src/conf.rs      config file + defaults          src/fifo.rs     RX FIFO record parser
src/vbtd.rs      vbtd D-Bus discovery / calls    src/mfi.rs      MFi coprocessor (i2c)
src/receiver.rs  receiver GET /info              src/mdns.rs     _airplay._tcp lookup
src/dhcpd.rs     DHCP server                     src/wlcmd.rs    bcmdhd private commands
car/iap2_bridge.sh.in   the car script (on / status / off / audio / audio_off / apkeeper / dltkeeper)
cpaac/                  libcpaac.so (media audio shim), build.sh, test/
patch/                  vbtd tap (cave.s) + patcher
test/                   e2e harness, mock vbtd, patch replay
```

License: GPL-3.0-or-later. Built on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI),
pinned at rev a8eba1d94744a70e6b3a9587a4735382a3824611.
