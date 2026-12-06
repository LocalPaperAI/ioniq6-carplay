# Architecture

How the wireless CarPlay bridge fits into the head unit, and where the OEM pieces sit.

## 1. Wireless data path

```mermaid
flowchart LR
  subgraph Phone
    ios[iOS CarPlay]
  end
  subgraph HU ["Head unit (Linux)"]
    vbtd["vbtd (patched copy)<br/>SPP tap + open-kick"]
    iap2bt["iap2bt (LIVI)<br/>iAP2 accessory"]
    ap["wlan0 AP<br/>IONIQ6-CarPlay · 5 GHz ch149"]
    app["AppProjection<br/>(stock AirPlay receiver)"]
    alsa["DeviceALSA<br/>plug:main_mixer"]
  end
  ios -- "Bluetooth RFCOMM · iAP2" --> vbtd
  vbtd -- "RX FIFO / TX via D-Bus" --> iap2bt
  iap2bt -- "0x5703 Wi-Fi credentials" --> ios
  iap2bt -- "0x4301 CarPlayStartSession<br/>(fe80:: link-local, :7000)" --> ios
  ios -- "Wi-Fi WPA2 → DHCP" --> ap
  ios -- "AirPlay RTSP :7000 / events :5001" --> app
  app -- "PCM" --> alsa
  app -. "libcpaac shim<br/>(audio fix + diagnostics)" .-> app
```

The SKU shipped with the iAP2-over-Bluetooth bootstrap compiled out (`vbtd` SPP listen is a stub,
`iAP2Service` is USB-only). The bridge replaces it: patched `vbtd` records the SPP bytes, `iap2bt`
speaks the accessory side, and the phone gets the AP credentials so it can reach the car's own
receiver.

## 2. Boot sequence

```mermaid
sequenceDiagram
  participant sd as systemd
  participant boot as "iap2_bridge.sh boot"
  participant br as "bootrun"
  participant vbtd
  participant app as AppProjection
  participant ph as iPhone

  sd->>boot: om-iap2-boot.service (Before=ApplicationLauncher/vbtd)
  boot->>boot: check autostart/once
  boot->>boot: audio_bind (bind libcpaac over the framework)
  boot->>boot: patch_vbtd (real file /tmp/vbtd)
  boot->>br: spawn
  boot-->>sd: exit
  br->>vbtd: wait for pid + session bus
  br->>br: start iap2bt
  br->>br: AP up (5 GHz) + ensure_ll6
  br->>br: DHCP + self-check (boot_check)
  ph->>vbtd: Bluetooth pair + iAP2
  vbtd->>br: SPP bytes
  br->>ph: Wi-Fi creds + CarPlayStartSession
  ph->>app: AirPlay session
  app->>app: loads the log-only/audio shim at start
```

Key ordering rules:

1. `libcpaac` must be bound **before** `AppProjection` starts (launcher mount namespace; a mid-session
   bind does not reach the new process).
2. `vbtd` must already be the patched image (installed as a real file at `/tmp/vbtd`, service symlink
   chain `/app/bin/vbtd -> /tmp/vbtd -> /app/bin/vbtd-51`).
3. The IPv6 link-local must exist before `iap2bt` sends `CarPlayStartSession`.
4. `boot_check` must pass so `boot_cache_save` resets `boot.trial` (otherwise start-at-boot stops
   after two boots).

## 3. OEM integration paths

Wired CarPlay uses the car's own iAP2 stack; our wireless path bypasses it, which is why some OEM
features are missing:

```mermaid
flowchart TB
  subgraph Wired ["Wired CarPlay (OEM)"]
    w_usb["USB gadget /dev/mfd-iap2<br/>/dev/ttyIAP20"] --> w_svc["iAP2Service-2.0"]
    w_svc -- "/tmp/iAp2Socket" --> w_app["AppProjection · iAP2Client"]
    w_app -- "NowPlaying / DeviceInfo / DisplayInfo" --> w_ui["cluster + media UI"]
  end
  subgraph Wireless ["Wireless CarPlay (this bridge)"]
    x_bt["vbtd SPP"] --> x_bt2["iap2bt (LIVI)"]
    x_bt2 -- "tunnel iAP2" --> x_app["AppProjection (AirPlay only)"]
    x_app -. "socket silent" .-> x_svc["iAP2Service (idle)"]
  end
```

Consequences and candidate fixes:

- **Cluster/HU metadata**: `AppProjection` has the cluster data path (`E_CLUSTER_OP_STATE`,
  `sendClusterDataProgress`, `LgDBus_CANTPSendMsg`, `[Cluster] Sent IL msg for CP AV`) fed by its own
  iAP2. In wireless it receives nothing. Options: feed the tunnel iAP2 to the OEM stack, emulate the
  `/tmp/iAp2Socket` events, or replay the cluster CAN/IL frames from `iap2bt`.
- **Display/DPI**: the AirPlay display descriptor is built from the framework's display struct. Wired:
  `n5=292 n6=110` (real panel); wireless: `n5=243 n6=91` (default) — and the wired session also has
  the iAP2 DisplayInfo, so changing only the physical size gives a mismatched viewport. Fix needs the
  full display description, not just one field.
- **Audio**: `AppProjection`'s media framework (`libCarPlayMediaFramework`) has its own `DeviceALSA`:
  `snd_pcm_mmap_writei` (fallback `snd_pcm_writei`), hardware resampling enabled, period/buffer set
  per audio type. `libcpaac` adds the AAC-LC 102 format, decodes it with the car's GStreamer, and
  routes the stream as type 100 to `plug:main_mixer`. The framework derives the play position from
  a **millisecond-quantised callback-arrival clock**, so any scheduling jitter becomes a ±48-frame
  step in the timeline (the pops); the shim now passes a monotone position within 3 ms of the
  caller's (`cpaac.smooth`, `max_ms=0` disables). See `docs/FINDINGS-2026-12-06.md`.

## 4. USB control (offline, via the jailbreak's USB payload listener)

```mermaid
stateDiagram-v2
  [*] --> Idle
  Idle --> Collect: collect marker
  Idle --> Deploy: deploy + iap2/
  Idle --> DisableAP: disable-ap
  Idle --> EnableAP: enable-ap
  Idle --> ClearDisplay: clear-display
  Idle --> SetDisplay: set-display + iap2_display.conf
  Idle --> WifiHandover: no marker + autostart off
  Collect --> Idle: copies /rw_data logs
  Deploy --> Idle: installs bundle, reboot
  DisableAP --> Idle: rm autostart, reboot
  EnableAP --> Idle: set autostart, reboot
  ClearDisplay --> Idle: rm display.conf, reboot
  SetDisplay --> Idle: install display.conf, reboot
  WifiHandover --> Idle: payload.wifi.sh (Wi-Fi + SSH)
```

Markers are consumed to `*.done` before a reboot, so a stick left in the car cannot loop.

## 5. Artifacts

| Artifact | sha256 |
|---|---|
| `iap2bt` | `5fb8e4ea4f3b55a3e8ccfecc51a77e998708a563294b68a5c0de8e54e51bcf1b` |
| `libcpaac.so` known-good | `164981b9202e2b2951d8dd2b6467ebad3d38ba7dbe2c02f0324345f67c9a6446` |
| `libcpaac.so` diagnostics | `5265ab06dffb0f071d66a36e43f625693ffe469cfedb19d2f0932d5c2601d2f0` |
| patched `vbtd-51` | `7be165556713dcd7529638a597fc735c0e28d00e1d689c388d4b8a397c8a91dc` |
| stock `vbtd-51` | `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0` |
| AirPlay framework (unit) | `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2` |

Binaries, the unit's firmware files and `AP.txt` are deliberately not committed.
