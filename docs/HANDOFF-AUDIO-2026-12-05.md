# HANDOFF — wireless-CarPlay audio stutter (2026-12-05)

Read this first; it is the entry point for a new session. Work repo:
`/Users/ianne/dev/ioniq6-carplay` (public on GitHub `LocalPaperAI/ioniq6-carplay`).

## Mission

Find and fix the intermittent audio pops/stutter in **wireless CarPlay** on this IONIQ 6
without regressing the working activation (boot, audio, TBT, DPI). The activation itself is
done; this is a timing/jitter bug.

## Unit and environment

- Hyundai IONIQ 6, EU, FW `CE_E.EUR.S5W_L.001.001.260128`, Linux Gen5W_L (not ccNC).
- Rooted with a jailbreak (any that runs `payload.sh` from the stick; the SSH account in this
  setup is `sinon`, port 2222 — override `HOST=`/argument for others). `/rw_data` writable.
- AP `IONIQ6-CarPlay`, 5 GHz ch149; the unit is reachable from an AP client at the address
  `wlan0` carries. The Mac is the host; the user inserts the stick and drives.
- The stick is the jailbreak's (optional static busybox; the marker files). The repo public;
  the vendored upstream is under `third_party/ioniq5-mods/`.

## What works — do not break

Wireless CarPlay starts at boot; media audio from the speakers; Apple Maps turn-by-turn on
cluster + HUD (`hud_tty=/dev/ttyS1`); display scale matches wired (DPI fixed); USB
install/uninstall with the preflight gate; `collect`/`sniff-*`/`hud-demo` markers.

Known limitations (not this task): **Waze** has no cluster/HUD TBT — it does not feed the iAP2
guidance channel; Apple Maps and Google Maps do (user-verified 2026-12-06). EV routing and CarPlay
Ultra are TODOs.

## Current audio setup (verify, do not assume)

- **2026-12-06**: the pops come from the receiver's millisecond-quantised play position
  (callback-arrival clock), and a post-call state alternates it by ±18 ms (audio "terrible", cleared
  by a reboot). The shim de-jitter is **off** (`SMOOTH_DEFAULT_MS 0`, `cpaac.smooth max_ms=0`) until
  the host-clock version is validated; `smooth-off`/`smooth-maxN`, `margin-off`/`margin-on` and
  `rt-on`/`rt-off` are live A/B markers. Details in `docs/FINDINGS-2026-12-06.md`.
- `libcpaac` **socket-only** shim, now `13c6f81a…` — the previous socket-only `10ea6bd6…` plus one
  `jump:` log line per sample-time discontinuity (the ALSA-hook shim killed CarPlay; never deploy it
  in the audio path). Rollback = `./install.sh --uninstall`.
- `margin.conf` with `extra_ms=40` (one-shot; it reverts at the first session latency change).
- `nosniff` on the unit for the last session. The current bundle is local in
  `build/iap2-bridge/bundle` (`iap2bt` `5fb8e4ea…`); `AP.txt` is local and gitignored.
- The audio-good fallback is the original cpaac `164981b9…`.

## Already excluded — don't redo

- **Buffer**: margin runs 600–800 ms with **0 underrun**; a bigger buffer absorbs the 473 ms gap
  but the pops persist. The buffer is not the cause.
- **CPU average**: 28–30 % idle (load ~3.3). Averages are not it; short stalls/RT are not excluded.
- **Loss**: pcap 12,528 RTP packets, **zero sequence loss**, mean 21.3 ms, **max gap 473.2 ms** →
  delay, not loss.
- **Stream restart on track change**: refuted — a single audio SETUP (#8), no new SETUPs at changes.
- **Sniff observer effect**: not the cause (no-sniff session still produced glitches).
- The glitches are **sample-time jumps, 2–5 per 10 s** (3,540 in a session), steady before and
  after changes; the user's "glitch at track change" is that same background.

## Working diagnosis

Timing/jitter (delay spikes + sample-time rebases), not buffer/CPU-average/loss. A stick that
buffers (Hurtigfyr) masks the **gap** but not the **jumps**; and a persistent latency is not the
40 ms one-shot. Fixing the jitter at the source remains the primary route; a larger persistent
latency is mitigation.

## Levers not yet tried (priority order)

1. **Channel/CIM** — instrumented and in progress: `chanim_apply` logs `chanspec/chanim_mode`
   and applies `chanim_mode 0` on the `chanim-off` marker; a 5 s `chanmon` writes
   `collected/chanmon.log`; `jump:` lines carry the monotonic time; run
   `scripts/correlate-jumps.py <collected>` (ratio ≫ 1 = channel lead). See
   `docs/FINDINGS-2026-12-05.md` and `docs/TESTING.md` C-bis.
2. **Sync / I-O** — `iap2bt`'s `L()` runs `sync` on every runtime line (`[ -n "$UP" ] || sync`;
   `UP` empty after bootrun) on eMMC with `wa` 3.5–4 %. Batch/tmpfs the runtime logs; `vm.dirty_*`.
3. **RT / page faults** — `chrt -f` on the AppProjection audio thread (`ps -T`, `top -H`),
   `mlockall(MCL_CURRENT|MCL_FUTURE)` in the shim constructor, `minflt/majflt`, `perf top`.
4. **C-state / SMI / clocksource** — boot `processor.max_cstate=1`/`idle=poll`; `cyclictest -p 80 -i 1000 -D 5m`;
   `ftrace irqsoff`; SMI (`mcelog`, `dmesg`); TSC/clocksource.
5. **ALSA/GStreamer params** — `alsa.conf` `period_us`/`buffer_us` A/B, `resample=0`, dmix/`plug:main_mixer`,
   `aplay -D` direct carrier, `snd_pcm_status` for real xruns.
6. **AirPlay version** — `iap2_oldsrcvers` marker (advertise the car's `320.17.6` instead of LIVI
   `950.7.1`), `srcv`, features, `latencyMin/Max`.
7. **Phone side** — Wi-Fi scanning while streaming, Wi-Fi Assist, BT coex, Low Power, RSSI/rate/MCS,
   `sysdiagnose` Wi-Fi logs.
8. **Attribution** — trace `ReadAudio` (`libAirPlay+0x183df`) and correlate the timing with the pcap
   RTP timestamps.
9. **Contour** — SMACK on `/tmp/iAp2Socket` (avc in dmesg), amp mute/pop, sample-rate mismatch, A/V sync.

## Test protocol (stick, non-destructive)

Markers: `sniff-on`/`sniff-off`, `collect`, `deploy`, `hud-demo`. The payload writes `CONTROL.log`
and `INSTALL.log` (preflight). `collect` copies `collected/` + `diag/system.txt`, which includes
`wl`/`iw`, `chanspec`/`chanim_mode`/`chanim_stats`, `dmesg ch_switch`, and the hostapd
`chanspec/obss/glitch/badplcp` tail. The pcap is IPv6 RTP PT96 (zero-loss is expected; measure
gaps and RTP timestamps, and the playout log's jumps/margins/underruns).

## Where to start (first actions)

1. Verify the unit state (bundle/shim/margin/`nosniff`); the stick is unmounted — re-arm
   `sniff-on` on it.
2. Drive: music, 2–3 track changes, an Apple Maps route; then `collect`.
3. Analyze: `ch_switch`/`chanim`/`obss` times vs the playout jumps and the RTP gaps/timestamps.
4. Correlated → pin the channel / `chanim_mode 0` and A/B. Not correlated → sync/IO, then RT/mlock,
   then C-states/SMI, then the params.

## Docs and skills

`docs/INSTALL.md`, `AGENTS.md`, `REPRODUCE.md`, `RUNBOOK.md`, `TESTING.md`,
`FINDINGS-2026-12-02.md`, `FINDINGS-2026-12-03.md`, `diagnostics/`; skills
`gen5w-carplay-audio-stutter-sniff`, `gen5w-carplay-cluster-hud-capture`,
`gen5w-carplay-usb-release-install`.

## Build / release (don't break)

Vendored share (defaults point there): `build/iap2-bridge/build_iap2bt.sh`,
`scripts/build-socketonly-shim.sh`, `make_bundle.sh` (fresh `AP.txt`), `scripts/make-release.sh`,
`./install.sh`, preflight. The verified `iap2bt` sha is `5fb8e4ea…`.

## Guardrails / secrets

- Only the socket-only shim in the audio path (the ALSA hooks killed CarPlay).
- Never commit the car firmware/framework/`vbtd`/glibc, `AP.txt`, logs; keep `NOTICE.md`.
  The MAC is redacted as `<redacted-mac>`; the home IP `192.168.68.150` is public.
- The repo is public: think before pushing. The car tests are low-risk; keep the pinhole; the
  user does the physical steps. First oracle non-destructive.

## Success criteria

Pops reduced/eliminated without regressing boot/audio/TBT/DPI, root cause identified, docs and
tests updated. If the mitigation is a persistent latency/buffer, prove it does not mask only the
gap while the jumps remain.
