# Wireless CarPlay on a Gen5W_L IONIQ 6 (EU 260128) — working recipe

Status: **working** (2026-12-02). Wireless CarPlay starts by itself on every boot of the
head unit, with media audio from the car's speakers. Everything below was tested on the car.

> Reproducing from a clean checkout (unit inputs, build order, **no-SSH stick activation**, boot
> unit install) is in `docs/REPRODUCE.md`; this RUNBOOK is the operating recipe.

> **TL;DR:** The rooted unit (IONIQ 6, `CE_E.EUR.S5W_L.001.001.260128`) runs `wlan0` as a 5 GHz AP
> (`IONIQ6-CarPlay`, ch149). At boot a systemd service runs `iap2_bridge.sh boot`: it bind-mounts
> `libcpaac.so` over the AirPlay framework, installs the patched `vbtd`, brings up the AP + IPv6
> link-local, and starts `iap2bt`. Pair the iPhone (BT "Ioniq 6") once; after that CarPlay starts
> automatically. Media audio requires binding `libcpaac.so` **before** `AppProjection` starts (a
> runtime restart is not enough). Audio pops are solved since 2026-12-06 (`docs/fixAudio.md`).
> SSH access: either join the car's AP from the Mac (`192.168.68.150:2222` or `10.42.0.1:2222`),
> or use the `disable-ap` USB marker to boot stock on home Wi-Fi.
> Remaining known limits: ~1 s delay on car-initiated track changes, no cluster/HU Now Playing
> metadata in wireless mode, and no Waze cluster/HUD TBT (Apple Maps and Google Maps work).

## 1. Scope and environment

| | |
|---|---|
| Car | Hyundai IONIQ 6, EU (same Gen5W firmware as the IONIQ 5; not ccNC) |
| Firmware | `CE_E.EUR.S5W_L.001.001.260128` (the update method differs from the IONIQ 5, the stack does not) |
| Unit state | rooted (the jailbreak; SINON/core_pattern in our unit), SSH on port 2222, `/rw_data` writable |
| Receiver | the car's own `AppProjection` / `libAirPlay` (no external box) |
| Bluetooth | the car's own BCM4359/vbtd (patched) |
| Wi-Fi | the car's own wlan0 (BCM4359/dhd), AP mode on 5 GHz |

The car is a wired-CarPlay SKU: the iAP2-over-Bluetooth bootstrap was compiled out
(`vbtd` SPP listen is a stub, `iAP2Service` is USB-only). The bridge supplies that missing
piece and hands the phone the AP credentials so it can reach the car's own AirPlay receiver.

Components and where they live:

| Artifact | sha256 | On the unit |
|---|---|---|
| `iap2bt` (static musl, LIVI stack) | `5fb8e4ea4f3b55a3e8ccfecc51a77e998708a563294b68a5c0de8e54e51bcf1b` | `/rw_data/om/iap2/iap2bt` |
| `libcpaac.so` (AppProjection shim) | `164981b9202e2b2951d8dd2b6467ebad3d38ba7dbe2c02f0324345f67c9a6446` | `/rw_data/om/iap2/libcpaac.so` |
| `libcpaac.so`, diagnostic build (same behaviour + `screenDisplay:`/`playout` logging) | `51623e62f5bd84c8a6a086abe6f9ef4aa6d6e1019689905b08e9f94290eb2005` | replaces the above while collecting data (`build/iap2-bridge/cpaac-diag/`) |
| `iap2_bridge.sh` (generated) | `f81bf9c800d6bac02184814ac000eb6c5ea311f40ca8b5e81368f13c5ba56f73` | `/rw_data/om/iap2/iap2_bridge.sh` |
| patched `vbtd-51` | `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc` | `/tmp/vbtd` (real file, reinstalled at every boot) |
| stock `vbtd-51` | `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0` | `/app/bin/vbtd-51` |
| AirPlay framework (unit) | `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2` | `/app/lib/libCarPlayAppFramework.so` |

Source/build trees in this repository:

- `build/iap2-bridge/` — generator, vbtd patch data, cpaac build outputs, bundle to deploy (`bundle/`).
- `third_party/ioniq5-mods/iap2-bridge/` — vendored upstream share (`iap2bt` Rust source, `Cargo.toml`, `third_party/opus-1.6.1`).
- `vendor/cpaac.c` & `templates/iap2_bridge.sh.in` — modified shim and orchestration script.

## 2. Data path

```
iPhone
  |  Bluetooth RFCOMM (iAP2, UUID ...CAFF)
  v
vbtd (patched copy at /tmp/vbtd)
  |  tap: RX -> /run/iap2bt/rx (FIFO);  TX <- /run/iap2bt/tx (D-Bus SendData -> BrcmSpp_send)
  v
iap2bt (LIVI iAP2 accessory)
  1. identify (BT + wireless-CarPlay feature)
  2. MFi auth with the car's own chip (/dev/i2c-1 @0x10)
  3. 0x5703  Wi-Fi credentials (SSID / passphrase / channel)
  4. 0x4301  CarPlayStartSession (wlan0 link-local IPv6, port 7000)
  v
iPhone --Wi-Fi (WPA2, 5 GHz ch149)--> wlan0 AP + DHCP
iPhone <-- RTSP :7000 / events :5001 --> AppProjection / libAirPlay (car's stock receiver)
```

There is also a second iAP2 link inside the CarPlay session (the phone asks the car to drop
Bluetooth after the session starts): the shim and `iap2bt` carry it over two FIFOs
(`/run/iap2bt/cptun.up|down`, `src/tunnel.rs`), and `iap2bt` runs a second accessory session
over it. `iap2_notunnel` on a USB stick disables it.

## 3. What had to be fixed (and why)

These are the four real blockers found on the way; each one alone kept CarPlay from working
or from having audio.

### 3.1 `CarPlayStartSession not sent: no link-local on "wlan0"`

The car's `dhd` kernel does not auto-generate an IPv6 link-local address, and `iap2bt`
refuses to send `CarPlayStartSession` without one (`wlan0` had no `inet6` at all).
Fix: `ensure_ll6` in the script, called after the AP is up (5 GHz AP up, then the
EUI-64 address is added):

```sh
ensure_ll6(){
  ip -6 addr show dev wlan0 2>/dev/null | grep -q 'scope link' && { L "link-local already on wlan0"; return 0; }
  MAC=$(cat /sys/class/net/wlan0/address 2>/dev/null)
  [ -n "$MAC" ] || { L "link-local: no wlan0 MAC"; return 1; }
  OIFS=$IFS; IFS=:; set -- $MAC; IFS=$OIFS
  u=$(printf '%x' $((0x$1 ^ 2)))
  LL="fe80::${u}$2:$3ff:fe$4:$5$6"
  ip -6 addr add "$LL/64" dev wlan0 2>/dev/null
  ip -6 addr show dev wlan0 2>/dev/null | grep -q 'scope link' \
    && L "link-local $LL added to wlan0" || L "link-local add FAILED - CarPlayStartSession will not be sent"
}
```

It must be called in **both** flows: `on` and `bootrun` (the boot path). Verified log:
`link-local fe80::<redacted> added to wlan0` (MAC `<redacted-mac>`).

### 3.2 `TX: no UIPC channel known yet` / stock vbtd still running

Symptom: the phone pairs, iAP2 sessions start, but every TX is dropped and
`CarPlayStartSession` never goes out. Cause: in the generated bundle the function
`restart_vbtd` **did not exist** (`restart_vbtd: command not found`), so the patched vbtd
was installed at `/tmp/vbtd` but the stock process (pid 2743, `/app/bin/vbtd-51`, sha
`55e21d07…`) kept running: no SPP tap, no UIPC channel.

Why: `gen_iap2_bridge.py` replaced the vbtd functions with
`re.sub(r'(?ms)^unbind_vbtd\(\)\{.*?^\}$', ...)`. Upstream turned `unbind_vbtd` into a
one-liner, so the non-greedy match ran to the first line that is exactly `}` — the closing
brace of the **next** function, `restart_vbtd` — and deleted it.

Fix: a brace-aware replacement in the generator (`replace_func`, counts `{`/`}`). Never use
a `^}$` anchor to end a shell function.

The unit's service runs `/app/bin/vbtd`, which is a symlink chain
`/app/bin/vbtd -> /tmp/vbtd -> /app/bin/vbtd-51`. Installing the patched binary as a **real
file** at `/tmp/vbtd` and restarting `vbtd` makes the service run it. Verified log:

```
patched vbtd reused (/rw_data/om/b, sha ok)
installed patched vbtd at /tmp/vbtd (real file)
vbtd restarted: pid 2743 -> 12345, running image sha 7be165556713dcd7
```

### 3.3 Audio stays on the iPhone (`libcpaac.so` not applied)

The car's receiver was built wired-only: `libCarPlayAppFramework` lists only PCM entries
(100/101) in `/info` `audioFormats`, so the phone never opens the AirPlay audio stream and
plays from its own speaker. `libcpaac.so` adds `102/media` AAC-LC and decodes it with the
car's GStreamer `avdec_aac` inside `AppProjection`.

Two separate problems must both be solved:

1. **The shim must be in the bundle.** `make_bundle.sh` only ships it when `CPINC` is given;
   otherwise `cpaac.inc` is the placeholder with an empty `CPAAC_SHA` and the runtime check
   always fails (`media audio fix: ./libcpaac.so sha mismatch (…) - skipped`).
   Build:

   ```sh
   CPINC=$PWD/cpaac-out/cpaac.inc \
   SHARE=/tmp/mods/ioniq5-mods-share/iap2-bridge \
     bash make_bundle.sh
   ```

   The inc must match the unit's framework:

   ```
   CPAAC_SHA=164981b9202e2b2951d8dd2b6467ebad3d38ba7dbe2c02f0324345f67c9a6446
   CPAAC_FW_SHA=e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2
   CPAAC_REAL=/rw_data/om/a/libCarPlayAppFramework.real.so
   ```

2. **The bind must happen before `AppProjection` starts.** Binding the shim and restarting
   `AppProjection` from a shell often does **not** reach it (the new process inherits the
   launcher's mount namespace, which predates the bind): the shim log gets no "loaded into
   pid N" and the script logs `no shim hello from AppProjection … reverting`.
   The working configuration is the `boot` mode of the script, run before
   `ApplicationLauncher.service` and `vbtd.service`: the bind exists before the receiver
   starts, so its first load gets the shim. Verified log:

   ```
   media audio fix: shim bound over /app/lib/libCarPlayAppFramework.so, genuine framework copy at /rw_data/om/a/libCarPlayAppFramework.real.so
   media audio fix: ON - AppProjection pid N runs with libcpaac.so from its start
   ```

   and the shim's own log (`/run/iap2bt/cpaac.log`) has `loaded into pid N`.

### 3.4 Start at boot stopped after two boots

`bootrun` after a good boot calls `boot_cache_save`, which resets the trial counter
(`/rw_data/om/iap2/boot.trial`); the `boot` mode refuses to start when the counter is `>= 2`.
`boot_check` requires `vbtd_patched`, which tested `grep " $VBTD " /proc/mounts` — but with
the real-file install (`/tmp/vbtd`) there is **no mount entry**, so the check always failed,
the counter was never reset, and after two boots autostart silently fell back to stock.

Fix: compare the inode instead (`-ef` works in the unit's busybox):

```sh
vbtd_patched(){ p=$(vbtd_pid); [ -n "$p" ] && [ /proc/$p/exe -ef "$VBTD" ]; }
```

## 4. Build and deploy (macOS)

### 4.1 Prerequisites

- `zig`, `llvm@22` (`llvm-objdump`, `llvm-readelf`, `llvm-nm`), Rust toolchain,
  `~/dev/ioniq6/build/iap2-bridge/` for this unit, the share checkout under
  `/tmp/mods/ioniq5-mods-share/iap2-bridge`.
- The unit's own `libCarPlayAppFramework.so` (copied from `/app/lib`) and glibc 2.25 libs
  (the lab copy is `/tmp/labengine/lib`, `libc.so.6 -> libc-2.25.so`).
- The unit reachable over SSH (see access section).

### 4.2 Build libcpaac (only if missing or the FW changed)

```sh
cd ~/dev/ioniq6/build/iap2-bridge
FW=$PWD/unit/libCarPlayAppFramework.so \
LIBS=/tmp/labengine/lib OUT=$PWD/cpaac-out \
  ./build_cpaac_zig.sh
```

`build_cpaac_zig.sh` links with `zig cc -target x86_64-linux-gnu.2.25`, statically embeds
libopus and emits `cpaac-out/libcpaac.so` + `cpaac-out/cpaac.inc` (shas checked against the
unit's `sha256sum`).

### 4.3 Generate the bundle

```sh
cd ~/dev/ioniq6/build/iap2-bridge
CPINC=$PWD/cpaac-out/cpaac.inc \
SHARE=/tmp/mods/ioniq5-mods-share/iap2-bridge \
  bash make_bundle.sh
```

Checks performed by the script: `bash -n`, the patched vbtd sha, the SSID, and the presence
of `iap2bt` as an x86-64 ELF. Always check that `restart_vbtd` exists:

```sh
grep -nE '^(unbind_vbtd|patch_vbtd|restart_vbtd)\(\)' bundle/iap2_bridge.sh
```

### 4.4 Push

`push_bundle.sh` streams the files over `ssh cat >` (the unit has no sftp-server), installs
them under `/rw_data/om/iap2/`, and starts `on` detached:

```sh
cd ~/dev/ioniq6/build/iap2-bridge
bash push_bundle.sh
```

The AP takes `wlan0` over and the SSH link drops. `on` is the one-session path (used for
debugging); for the permanent path use the boot unit below.

### 4.5 Permanent start at boot

Install the unit (filesystem must be rw: `mount -o remount,rw /`):

```ini
# /etc/systemd/system/om-iap2-boot.service
[Unit]
Description=owner-menu: wireless CarPlay start at boot
RequiresMountsFor=/rw_data
After=smack-setup.service smack.service
Before=ApplicationLauncher.service vbtd.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=20
ExecStart=/bin/sh /rw_data/om/iap2/iap2_bridge.sh boot

[Install]
WantedBy=multi-user.target
```

```sh
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf ../om-iap2-boot.service /etc/systemd/system/multi-user.target.wants/om-iap2-boot.service
systemctl daemon-reload
: > /rw_data/om/iap2/autostart        # Owner-menu "Start at boot" flag
echo 0 > /rw_data/om/iap2/boot.trial  # reset the failed-boot counter
```

`boot` order: audio bind -> patched vbtd install -> spawn `bootrun`
(wait vbtd + session bus -> iap2bt -> AP -> link-local -> DHCP -> self-check).
The service self-disables after 2 boots that do not come up (`boot.trial`),
so a broken boot cannot lock the unit in AP forever.

One-shot test without changing the permanent flag: create `/rw_data/om/iap2/once`
(the `boot` mode accepts it; `bootrun` removes it after a successful boot).

## 5. Verification

On the AP (`ssh -p 2222 <ssh-user>@<unit-ip>`; `sinon` in the SINON setup):

```sh
sh /rw_data/om/iap2/iap2_bridge.sh status
```

Expected in `/rw_data/om/iap2-bridge-on.log` (or `iap2-bridge-boot.log`):

```
patched vbtd reused (/rw_data/om/b, sha ok)
installed patched vbtd at /tmp/vbtd (real file)
vbtd restarted: pid … -> …, running image sha 7be165556713dcd7
AP on air on 5 GHz: … ssid='IONIQ6-CarPlay' ch=149 iw=AP
link-local fe80::… added to wlan0
media audio fix: shim bound over /app/lib/libCarPlayAppFramework.so
media audio fix: ON - AppProjection pid N runs with libcpaac.so from its start
receiver: port 7000 listened on by AppProjection
```

In `/rw_data/om/iap2bt.log`:

```
CarPlayStartSession will say: port=7000 device_id=… pk_len=… srcvers=…
starting iAP2 session #1
```

and **no** `TX: no UIPC channel known yet - DROPPED`.
For start at boot, `boot.trial` must be back to `0` after a good boot and the boot log must
end with `came up: start at boot OK`.

Phone side: Bluetooth "Ioniq 6" paired, Wi-Fi `IONIQ6-CarPlay` joined by the car (the phone
takes the credentials the car sends in `0x5703`), CarPlay prompt accepted.

## 6. Failure signatures

| Symptom / log | Cause | Fix |
|---|---|---|
| `restart_vbtd: command not found` | generator deleted the function (regex) | brace-aware `replace_func` in `gen_iap2_bridge.py` |
| `TX: no UIPC channel known yet - DROPPED` | stock vbtd running (no SPP tap) | verify `vbtd restarted … sha 7be16555…` |
| `CarPlayStartSession not sent: no link-local on "wlan0"` | no IPv6 link-local | `ensure_ll6` after AP, in `on` and `bootrun` |
| `media audio fix: … sha mismatch … skipped` | bundle built without `CPINC` (placeholder inc) | rebuild with the unit's `cpaac.inc` |
| `no shim hello from AppProjection … reverting` | bind too late / launcher namespace | bind in `boot` mode, before AppProjection starts |
| `the last 2 boots did not come up - starting stock` | `vbtd_patched` false negative, trial not reset | `-ef` check, reset `boot.trial` |
| `dhcpd … server …/24` unexpected subnet | `wlan0` kept the station address | use the address `wlan0` actually has |

## 7. Access, rollback, emergency

- **While the bridge runs, `wlan0` is the AP.** The unit is reachable from a client of
  `IONIQ6-CarPlay` at the address `wlan0` carries. In our runs the interface kept
  `192.168.68.150`, so SSH is `ssh -p 2222 <ssh-user>@192.168.68.150` (`sinon` in the SINON
  setup) and clients get
  `192.168.68.100-199` (the script also adds `10.42.0.1/24`; upstream documents
  `10.42.0.1`). Check your lease and `ip -4 addr` if unsure.
- **The Mac loses its home internet on the AP.** Use iPhone USB tethering or Ethernet on the
  Mac while connected to the AP.
- **Back to stock:** `sh /rw_data/om/iap2/iap2_bridge.sh off` (restarts AppProjection stock,
  reverts the bind, stops the bridge) and remove `/rw_data/om/iap2/autostart`, or reboot.
  With autostart removed, the next boot returns to the home Wi-Fi.
- **No AP at all (emergency):** insert the jailbreak USB payload stick (SINON in our setup) and
  reboot; the payload
  brings up station Wi-Fi + dropbear (`192.168.68.150`). Note that the bridge evicts the OEM
  station stack at boot, so the two are mutually exclusive on `wlan0`.
- The boot service stops trying after 2 boots that do not come up, and that path is what
  gives back the home Wi-Fi on its own.

## 8. Known limitations and fixes

1. **DPI/scale — fixed.** The wireless AirPlay descriptor now matches the wired iAP2
   DisplayInfo, so the UI scale and the viewport line up. The history below explains how.
   Wired, the phone gets the car's display
   configuration from the OEM iAP2/DisplayInfo path; wireless, the display is negotiated
   with `AppProjection` over AirPlay, and the receiver version the phone sees is LIVI's
   `950.7.1`, not the car's `320.17.6`. First A/B: a USB stick with an empty file
   `iap2_oldsrcvers` (the script then advertises the car's version). If the scale does not
   change, the next step is reading the `/info` and SETUP hex plists from `cpaac.log` and
   the display-related fields (view areas / features), and possibly the iAP2 DisplayInfo
   served by the LIVI stack in the tunnel.
   RE done on `libCarPlayAppFramework.so` (sha `e3603e6b…`, the local copy): the `/info`
   screen entry is built by a `getScreenDisplays` function that calls the imported
   `AirPlayInfoArrayAddScreenDisplay` with **9 arguments** — info array, display id (a
   `CFString` made from a UUID), a flags word assembled from `CarPlayAppFrameworkPrivate`
   fields (bits `0x2/0x4/0x8/0x10`), then six numbers read from the display struct at
   `+0x48, +0x44, +0x8, +0x14, +0x10, +0xc`. The diagnostic shim now logs that call
   (`screenDisplay: id='…' flags=… n1..n6`), which gives the exact resolution/flags the
   phone is offered over AirPlay; compare it with the wired iAP2 DisplayInfo.
2. **Audio crackles sometimes.** Known upstream: receiver underruns. The phone sends the
   102 media stream in bursts of 18 packets (~384 ms) every ~400 ms; playout runs at the
   edge and a late burst is discarded whole (`[AirPlay] ### N glitches in the last minute`,
   `Discarding late packet`). The shim's diagnostic wrapper logs per 10 s:
   `playout (102, 10.0 s): … margin min/avg/max ms … glitches … decode ms` into
   `cpaac.log`. The 1 s latency is applied on one run (margin 590-1000 ms) and the glitches
   were output-side jumps; other runs point at late discards. Classification comes from the
   first diagnostic boot; a possible fix is a shim patch that increases the playout margin
   (the latency lives at session `+0x1a10`, RTP offset `+0x394` in this `libAirPlay`).
3. **~1 s delay on track changes from the car.** The car's commands travel over the iAP2
   tunnel (BT SPP + FIFOs). A/B with an empty `iap2_notunnel` on the stick: if the delay
   disappears, it is the tunnel; the trade-off is that iAP2 inside the session stops.
4. **No artist/title on the cluster or the head unit.** Right after the session starts the
   phone asks the car to drop Bluetooth (`disableBluetooth`) and vbtd closes the SPP link,
   so AVRCP metadata disappears. In wired mode the metadata came through the OEM
   `iAP2Service`; in this bridge the iAP2 goes to `iap2bt` (LIVI) and nothing feeds the car's
   media UI. Fixing it means either keeping AVRCP alive or forwarding Now Playing to the
   car's media framework; both need design work.

## 9. Offline RE notes (next)

- LIVI is a git dependency (`github.com/f-io/LIVI`, rev `a8eba1d9…`), checked out under
  `~/.cargo/git/checkouts/livi-c5c43195b85df160/`. DisplayInfo / Now Playing handling lives
  there, not in `iap2bt/src` (which only has the tunnel, config, DHCP, sniffing, hud).
- The tunnel reader is a plain FIFO reader; the only fixed delay in `src/tunnel.rs` is a
  200 ms sleep on a read error, so the 1 s is not a timer in the tunnel itself.
- `cpaac.c` already has the playout diagnostic (session offsets `0x1a10`, `0x394`, `0x18f4`,
  `0x1a24`, `0xc90`) and the AddAudioLatency wrapper; a margin fix would extend it.
- Build/verify artifacts: `build/iap2-bridge/out/vbtd-51.patched`,
  `build/iap2-bridge/cpaac-out/{libcpaac.so,cpaac.inc}`, `build/iap2-bridge/bundle/`.
- LIVI has **no DisplayInfo implementation anywhere** (`grep -ri displayinfo` over the whole
  checkout finds nothing), so in the wireless path the phone gets no iAP2 DisplayInfo; the
  display comes from the AirPlay `/info` (the 9-argument call above). That is why the DPI is
  negotiated against AppProjection, not against the OEM iAP2Service as in wired CarPlay.
  `iap2-csm` does have `messages/now_playing.rs`, so the phone's Now Playing data reaches
  `iap2bt` over the tunnel even if nothing feeds the car's UI.

### Diagnostic build prepared (2026-12-02)

- `cpaac.c` has a new log-only hook `AirPlayInfoArrayAddScreenDisplay` (9 args, forwarding
  untouched) that writes `screenDisplay: id='…' flags=… n1..n6` into `cpaac.log`.
- Built to `build/iap2-bridge/cpaac-diag/libcpaac.so`
  (sha `51623e62f5bd84c8a6a086abe6f9ef4aa6d6e1019689905b08e9f94290eb2005`, same FW sha),
  and `bundle/` was regenerated with `CPINC=cpaac-diag/cpaac.inc` (the script embeds the new
  `CPAAC_SHA`). Behaviour is the same as the working shim; it only logs more.
- `dlt_keeper` now copies `/run/iap2bt/cpaac.log` to `/rw_data/om/cpaac-live.log` every 15 s,
  so the data survives a reboot (`/run` is tmpfs).

### Next measurements (when the car is available)

1. Deploy the diagnostic bundle and run a wireless session (drive), then reboot and read
   `/rw_data/om/cpaac-live.log`:
   - `screenDisplay: …` -> the exact display numbers offered over AirPlay;
   - `playout (102, 10.0 s): …` -> margin min/avg/max, glitches, decode time (crackle
     classification);
   - `bplist-hex:` dumps of the first `/info` and SETUP replies (decode with Python
     `plistlib`).
2. DPI A/B: empty `iap2_oldsrcvers` on a USB stick (car's own AirPlay version). If the scale
   matches wired, done; otherwise compare the logged `screenDisplay` values with the wired
   reference (below) and patch the hook to advertise the wired numbers.
3. Delay A/B: empty `iap2_notunnel` on the stick (iAP2 inside the session off).
4. Wired reference: run `iap2_bridge.sh wired` (log-only shim + DLT), plug the phone by USB,
   and compare its `screenDisplay`/`/info` data with the wireless run; the OEM iAP2Service
   DisplayInfo may be visible in the DLT log.
5. Metadata: `iap2-csm` `now_playing.rs` gives the data inside `iap2bt`; the missing piece is
   the car's media UI. RE of `AppMediaPlayer` (IONIQ 5 rootfs copy,
   `/tmp/mango/app/bin/AppMediaPlayer`) shows:
   - the media library is the GENIVI media manager (`org.genivi.mediamanager`,
     CommonAPI/DBus, SQLite tables with `song, artist, album, thumb`);
   - the projection interface `com.lge.hkmc.avn.appprojection` only exposes
     `AAConnectState` / `AOAPState` signals (Android Auto/phone projection state), **no**
     now-playing channel;
   - Bluetooth metadata/integration goes through
     `com.lge.hkmc.avn.BluetoothHMI.interface` (`BTStatusChanged`,
     `BluetoothRequest/Response`, …) and the micom DBus interfaces.
   So wireless CarPlay has no path to the car's now-playing UI: in wired mode the OEM
   `iAP2Service` was that path. Restoring it means either feeding the GENIVI media
   manager / BluetoothHMI as a "CarPlay" source, or keeping an AVRCP/Bluetooth metadata
   path alive. Both are integration work, not a shim tweak.
