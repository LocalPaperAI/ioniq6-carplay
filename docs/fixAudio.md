# Audio fix — state as of 2026-12-06

How the wireless-CarPlay pops were diagnosed, what is deployed **now**, what was tried and rejected,
and what the definitive fix still needs. Read with `docs/FINDINGS-2026-12-06.md` (raw evidence) and
`docs/HANDOFF-AUDIO-2026-12-05.md` (session entry point).

## TL;DR

- The pops come from the **caller**, not the network, the buffer or the radio: the receiver derives
  the play position passed to `AirPlayReceiverSessionReadAudio` from a **clock quantised to whole
  milliseconds**, fed by the callback's arrival time. Every scheduling jitter becomes a step in the
  playback timeline: ±1 ms (48 frames) continuously, ±18 ms (864 frames) in pairs when the thread is
  late.
- **Deployed now:** the shim injects a monotone position advanced by the read length, clamped at
  **3 ms**, and only in the regime where the caller's step equals the read length (regime guard).
  Shim `05adbf2f…`: **exact-frame timeline on by default** (`cpaac.smooth frames=1`, `frames=0` reverts), delay smoothing 500 ms. Measured: AirPlay glitches 0/session, sample-time jumps 0, margins unchanged. Root cause and mechanics below. The user rates the result "nearly
  perfect with minimal glitches" (6.5 jumps/10 s, against 45 at baseline).
- **Not the definitive fix.** A second failure state exists (±18 ms alternation after a phone call,
  cleared by a reboot), and the residual 8–17 ms reads are not smoothed. The definitive route is to
  patch the position arithmetic in the receiver (see *Next*).

## Symptom and what it is not

Intermittent creaks/pops in wireless CarPlay media audio, worst at the start of a session and after
a call. Excluded with measurements:

| hypothesis | evidence |
|---|---|
| packet loss / reordering | 12,528 RTP packets: 0 loss, 0 out-of-order, ts +1024 exact, 18-packet bursts |
| buffer underrun | margin 600–1000 ms, **0 reads below zero**, glitches are not underruns |
| Wi-Fi channel / CIM | no `ch_switch`, chanspec 149 fixed, `chanim OK` for whole sessions with hundreds of jumps |
| sniff / mean CPU | no-sniff sessions show the same jumps; 28–30 % idle |
| stream restart at track change | one audio SETUP per session; track changes do not recreate the stream |
| output-loop jitter (first reading) | corr −0.03 was an artefact of two outlier windows; over the other 155 it is **+0.68** |

## Root cause (measured)

- Every jump size is an **integer number of milliseconds** (48 frames) while the measured read
  intervals are fractional; `Δ ≈ round(gap − prev)` within 1 ms for 88 % (corr +0.99 / −0.99).
- The receiver's own glitch counter (`0x1a68`) increments with the jumps, so it treats them as
  glitches too.
- `SCHED_FIFO 30` on the audio thread removes the large excursions (45 → 30 jumps/10 s, max read gap
  67 → 13 ms) but leaves ±1 ms: the quantisation is arithmetic, not scheduling.

## What is deployed

`libcpaac.so` wraps `AirPlayReceiverSessionReadAudio` (type 102 only):

1. learn nothing about the cadence; advance our own position by the **read length**
   (`len / bytes_per_frame`), clamped to **3 ms** around the caller's request;
2. **regime guard**: smooth only when the caller's step equals the read length — the regime where it
   was measured working. Otherwise log `smooth: regime mismatch (step N, window M) - not smoothing`
   and pass the caller's value through;
3. `cpaac.smooth` `max_ms=N` sets the clamp, `0` disables, default 3.

Measured effect (same car, music): **6.5 jumps/10 s, 3 of 8 windows at zero**, residuals exactly the
8–17 ms reads the guard refuses (39 resyncs in 77 s).

## Tried and rejected (do not repeat)

| variant | what happened |
|---|---|
| margin `+40 ms` alone | applied, then **silently lost at every stream reset** (call/Siri). The re-arm was added; it does not remove the pops |
| de-jitter `max_ms=8` | the counter (frame-based) drifts **9 ms per read** when the caller switches to 480-frame steps with 912-frame windows → 7,515 resyncs, audio destroyed |
| de-jitter from `host_time`, learned cadence, `max_ms=20` | the read step is **bimodal** (480 and 912 frame steps inside one session): deviation 28–57 ms, 3,138 resyncs in 82 s, audio destroyed |
| host-clock position (unvalidated) | written, off by default, never validated on the car |

## Operating it

Stick markers (no SSH, no reboot unless stated):

| marker | effect |
|---|---|
| `smooth-off` / `smooth-max3` / `smooth-max6` / `smooth-max15` | live: writes `/run/iap2bt/cpaac.smooth`, applied at the next callback |
| `margin-off` / `margin-on` | live: `extra_ms=0` / `40` (the re-arm A/B) |
| `rt-on` / `rt-off` | live: `SCHED_FIFO 30` / normal on the audio thread found in `cpaac.log` |
| `reboot` | restart the head unit (no pinhole) |
| `collect-keep` | copy the logs on every insert, previous set kept in `collected-prev/` |
| `pull-libs` | copy the receiver binaries to `libtake/` for offline RE |
| `deploy` | install a bundle and reboot (re-arms `collect`) |

**Recovery:** if the audio becomes terrible after a call, insert `reboot` — it is the ±18 ms
alternating state, not the de-jitter. If a de-jitter change is suspected, `smooth-off` reverts live.

## Open problems

1. **Residual glitches** (8–17 ms reads refused by the guard): small, continuous. Cannot be fixed by
   widening the clamp — that is the `max_ms=8`/`20` trap above.
2. **Post-call storm**: after a call the caller alternates two positions ±18 ms apart ~50×/s
   (63,143 jumps / 19 min). A clean reboot clears it. Pending: `margin-off` A/B to see whether the
   margin re-arm (the only thing the shim does at that exact point) is involved.

## Next: the definitive fix

Patch the position arithmetic where it is computed — in `libAirPlay.so` (the caller of
`AirPlayReceiverSessionReadAudio` at `+0x183df`), not in the shim:

1. `libtake/` already holds `libAirPlay.so`, `libCarPlayMediaFramework.so`, `libCarPlayAppFramework.so`
   and `AppProjection` (pulled with the `pull-libs` marker; `SHA256SUMS` included);
2. find the call site of `AirPlayReceiverSessionReadAudio` and the ms→frames conversion feeding arg 3
   (SysV x86-64: `edx`), plus the host-time source (`clock_gettime`/`gettimeofday`);
3. if the position is incremental, the minimal safe patch is to raise the clock resolution below 1 ms
   rather than replacing the counter;
4. distribute with the same bind mount used for the framework shim, keep the original for rollback,
   A/B with `smooth-off`, and verify `jump:` goes to zero without any smoothing;
5. per-build (260128): document it as such.

Also worth making permanent: `SCHED_FIFO` for the audio thread (it removed the ±18 ms pairs on its
own). It is not compensation, it removes a real scheduling defect.

## Artifacts

| item | value |
|---|---|
| shim shipped | `05adbf2f926eeaaaeab3fdb49750bef0f4c353022085cf1abe7393107506f40b` |
| play position | `cpaac.smooth frames=1` default (exact frames); `frames=0` = the caller's value |
| delay smoothing | `cpaac.delay ema_ms=500` default; `0` = raw `snd_pcm_delay` |
| commit | `f7b8a3c` (frame-counted de-jitter + regime guard, `SMOOTH_DEFAULT_MS 3`) |
| rejected | `13c6f81a…` (default-on, broke after reset), `2044f7b6…` (learned cadence, bimodal steps) |
| evidence | `docs/FINDINGS-2026-12-06.md`, `diagnostics/`, stick sets `collected-*` |

### 2026-12-06 — delay smoothing is the fix (the position was never the problem)

RE result: the caller computes the play position as `samplesWritten - DeviceALSA::getDelay()`
(single call site `libAirPlay 0xaa4d`, `getDelay 0x1adb2` = `snd_pcm_status` + `snd_pcm_delay`).
Measured: `snd_pcm_delay` returns **only multiples of 48 frames** (18,002/18,002 calls, 1008..1872
frames = 21..39 ms, an 18 ms swing because the phone writes in bursts) — so the position steps by
1 ms and by up to 18 ms, and the AirPlay glitch counter counts every step.

Fix: return a smoothed delay (`cpaac.delay ema_ms=500`, now the default; `0` = raw). The shim's own
position de-jitter is then unnecessary and stays **off** (`cpaac.smooth max_ms=0`): with a 3 ms clamp
it resynced on every callback in the swinging regime (6,955 resyncs / 90 s = the heavy crackle).

Measured after the fix: 116 position jumps / 80 s, all 0.0 ms (5 at 0.1 ms), margins 625/830/1048 ms,
0 underruns; 112 glitch-counter increments — one per sub-0.1 ms adjustment, i.e. the counter counts
corrections, not audible defects. User: "now it seems perfect".

#### The exact-frame timeline (shipped)

Smoothing the delay removed the 1 ms / 18 ms steps but left the *rounding*: the returned delay is an
integer frame count, so it flips by +-1 frame, and the caller's position (`samplesWritten - delay`)
then steps **backwards** by 1 frame ~73 times a second. The AirPlay glitch counter counts every one
(measured 728 / 10 s), and it is audible as fine crackle.

`cpaac.smooth frames=1` (default since `05adbf2f`) ignores the caller's step and hands the receiver a
position that advances by exactly the frames delivered (`used = exact; exact += frames`). It anchors
on the caller's value at the first read and on any stream reset, and slews +-2 frames/read (~4 ms/s)
if it drifts more than 20 ms, so it cannot run away.

Measured on the car: **glitches +0 (0 session), 0 sample-time jumps**, per-read deviation ~2 ms,
0 slews, 1-2 anchors, margins 628/838/1068 ms, 0 underruns. User: "no defects".
