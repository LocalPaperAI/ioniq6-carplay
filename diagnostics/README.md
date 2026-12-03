# Diagnostics — wireless CarPlay (Gen5W 260128)

Consolidated diagnoses from the car work. The unit is rooted; the repo's working state is wireless
CarPlay + media audio + cluster/HUD turn-by-turn (see `../docs/REPRODUCE.md`). This folder is the
index; the detailed narratives live in `../docs/FINDINGS-*.md`.

## Index (all diagnoses)

| Date | Diagnosis | Where |
|---|---|---|
| 2026-12-02 | Wireless CarPlay + audio + TBT/HUD working; startup 14.1 s; display descriptors; audio path | `../docs/FINDINGS-2026-12-02.md` |
| 2026-12-02 | CarPlay Ultra via LIVI (feasibility, risks, plan) | `../docs/TODO-CARPLAY-ULTRA-LIVI.md` |
| 2026-12-03 | Wired iAP2Service capture: 2000 frames, NowPlaying/artwork/GPS, display 292×110, session-bus issue | `../docs/FINDINGS-2026-12-03.md` |
| 2026-12-03 | Audio stutter: pcap + playout + system diag; no single proven cause | `audio-stutter-2026-12-03.md` |
| 2026-12-03 | System load / CPU / thermal diag | `system-diag-2026-12-03.md` |
| 2026-12-03 | Next stick session plan | `../docs/SESSION-2026-12-03-STICK.md` |
| 2026-12-03 | Vehicle CAN/DBus mapping toolkit | `../docs/TODO-VEHICLE-MAPPING.md` |

Operational: `../docs/RUNBOOK.md`, `../docs/TESTING.md`, `../docs/ARCHITECTURE.md`, `../README.md`.

## Current audio diagnosis (short)

- **pcap (IPv6)**: audio RTP PT96 (51830→6000) 12,528 packets / 267 s, **zero loss**, mean 21.3 ms,
  **max gap 473 ms**; event channel PT82/83 **27.3 s gap**. Delay/jitter, not packet loss.
- **playout**: with margin 40 ms the glitches persisted (399 first 10 s, then 12–45/10 s; 30.5 s
  read stall); with nosniff 197 glitches (0/28/55/45/14/32/14/9/0). The sniff is not the main cause.
- **system**: load 5.57, CPU 30% idle, AppProjection 27.8% + OEM apps + dlt; mem/thermal fine.
- **Verdict**: *not proven*; most likely a mix of **Wi‑Fi/stack jitter** (473 ms) and **car-side
  stalls** (load/IO/OEM apps). The margin alone cannot cover 473 ms.
- **Next**: clean Wi‑Fi (channel/RSSI) → load reduction (OEM apps/dlt) → ALSA buffer/priority
  (isolated; the ALSA hooks previously killed CarPlay).

## Artifacts / reference shas

| Artifact | sha256 (16) |
|---|---|
| `iap2bt` | `5fb8e4ea4f3b55a3` |
| known-good `libcpaac.so` | `164981b9202e2b29` |
| audio-safe socket-only shim | `96e999abee16540a` |
| patched `vbtd-51` | `7be165556713dcd7` |
| stock `vbtd-51` | `55e21d077082e97f5` |
| unit `libCarPlayAppFramework.so` | `e3603e6b0744cf07` |
| wireless display descriptor | `n3=1920 n4=720 n5=243 n6=91` |
| wired display descriptor | `n3=1920 n4=720 n5=292 n6=110` |

## Raw data

- `raw/system-2026-12-03.txt` — `top`, `ps`, `free`, loadavg, thermal/errors from the no-sniff boot.
- `raw/display-2026-12-03.txt` — DRM/connectors (single `HDMI-A-1` 1920×720; cluster is an ECU).
- `raw/pcap-analysis-2026-12-03.txt` — the IPv6 UDP/RTP parse of the audio and event channels.

## Notes

- The wired capture logs contain personal media metadata (NowPlaying/artwork/GPS); they are local
  only and **not** committed. The analyses here contain no personal values.
- The current car bundle is the known-good `164981b9`; the socket-only shim is the audio-safe
  diagnostic variant (no ALSA hooks).
