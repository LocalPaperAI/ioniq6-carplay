# Audio stutter — diagnosis (2026-12-03)

**Status: cause not proven; the evidence points to a mix of Wi-Fi/stack jitter and car-side stalls.**

## Symptom

Intermittent creak/stutter in wireless CarPlay media audio (music), from time to time; present with
the known-good shim and with the audio-safe socket-only shim.

## Tests and measurements

### 1. margin 40 ms (socket-only shim, no ALSA)

- Applied: `playout (102): margin override +40 ms (1920 samples), latency 48000 -> 49920`.
- Glitches persisted: **399 in the first 10 s**, then 12–45 per 10 s (888 session); 716
  sample-time jumps; a **30.5 s read stall** at 75.5 s; the latency **reverted to 48000** at
  73.987 s (the override is one-shot).
- Read cadence 10 ms (0.4–20.2 ms); margin 625–1068 ms; decode 420–469 packets/10 s, 0.3–0.4 ms
  average.

### 2. no-sniff boot

- The 15-min `iap2bt sniff` at boot disabled (`nosniff`): an initial improvement, then **197
  glitches** (0/28/55/45/14/32/14/9/0 per 10 s). The sniff is not the main cause.
- The boot log: `UDP capture: off (nosniff)`.

### 3. UDP pcap (IPv6)

- Audio RTP **PT96** (port 51830→6000): **12,528 packets / 267.3 s, zero sequence gaps/loss**,
  mean inter-arrival **21.3 ms**, **max gap 473.2 ms**.
- Second audio stream PT96 (55871→6000): 846 packets / 18.1 s, 0 loss, max gap 437.4 ms.
- Event channel PT82/83 (6020/53743): 124 packets / 314.2 s, mean 2554.8 ms, **max gap 27.3 s**.
- mDNS/SSDP only on IPv4. **=> delay/jitter, not packet loss.**

### 4. System diag (full values in `system-diag-2026-12-03.md`)

- load 5.57 / 5.57 / 3.75; `%Cpu` 39 us / 25 sy / **29.9 idle** / 3.5 wa; 4 running / 650 threads.
- AppProjection 27.8%, AppEarlyCare 11.1, AppNavi 11.1, AppCamera 5.6, dlt-daemon 5.6,
  irq/25-snd 5.6.
- Mem 3.9 GB (2.4 GB available); swap 0; thermal fine (no throttle).

## Interpretation (uncertainty)

- Not a single proven cause. The CPU is **not saturated** (30% idle), so "CPU-bound" is too strong.
- The pcap 473 ms gap is a **delay** (Wi-Fi/AP/phone/stack); the 27–30 s gaps are **car-side
  stalls** (load/IO/apps).
- The sniff is not the main cause; the margin 40 is insufficient; the sample-time jumps persist.
- Most likely: **Wi-Fi/stack jitter + car-side scheduling/IO** (OEM apps, dlt logging).

## Next tests

1. **Clean Wi-Fi**: channel 36/44/100, 20/40 MHz, phone close/RSSI; if the 473 ms gap disappears →
   Wi-Fi.
2. **Load**: stop AppNavi/AppCamera/AppEarlyCare and the dlt/playout logging; if the glitches drop →
   system/IO.
3. **Audio buffer/priority**: ALSA period/buffer or audio-thread priority (isolated; the full ALSA
   diag hooks previously killed CarPlay — do not deploy them with the audio fix active).

## Artifacts / configs

- socket-only shim `96e999ab…`; known-good `164981b9…`; margin `extra_ms=40`; `nosniff`; iap2bt
  `5fb8e4ea…`.
- Raw: `raw/pcap-analysis-2026-12-03.txt`, `raw/system-2026-12-03.txt`.
