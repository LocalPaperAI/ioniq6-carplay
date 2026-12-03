# System load / CPU / thermal diag (2026-12-03)

From the no-sniff boot (wireless CarPlay playing, no pcap sniff). Full raw in
`raw/system-2026-12-03.txt`; display/DRM in `raw/display-2026-12-03.txt`.

## Snapshot

- uptime 17 min.
- load average: **5.57 / 5.57 / 3.75**.
- `%Cpu(s)`: 39.1 us, 24.8 sy, 0.0 ni, **29.9 id**, 3.5 wa, 0.0 hi, 2.7 si, 0.0 st.
- Tasks: 193 total, **4 running**, 189 sleeping, 650 threads.
- Mem: 3,921,128 KiB total; 814,024 free; 1,124,572 used; 1,982,532 buff/cache; 2,399,400
  available. Swap: 0 used.
- Thermal: TM1 enabled; `lge-fan` present; NMI watchdog; **no throttle/thermal errors**.
- Display: `card0-HDMI-A-1: connected`, modes `1920x720_multi/1920x720`; DP-1/2 and HDMI-A-2
  disconnected → single display; the cluster is a separate ECU.

## Top processes

| PID | %CPU | %MEM | COMMAND |
|---|---:|---:|---|
| 3369 | 27.8 | 3.9 | AppProjection (the CarPlay receiver) |
| 1107 | 11.1 | 0.4 | AppEarlyCare |
| 3617 | 11.1 | 10.0 | AppNavi |
| 2345 | 5.6 | 0.1 | dlt-daemon |
| 2547 | 5.6 | 0.0 | irq/25-snd |
| 3241 | 5.6 | 2.2 | AppCamera |

## Interpretation

- The CPU is **not saturated** (30% idle): "CPU-bound" is too strong. The high load average with
  idle CPU suggests scheduling/I-O pressure (4 runnable, 3.5% iowait, 650 threads).
- The receiver (AppProjection) plus the OEM apps (AppNavi/AppEarlyCare/AppCamera) and the dlt/irq
  threads compete with the audio path; the audio thread's read cadence occasionally stretches.
- Memory and thermal are fine; the display is the single 1920x720 HDMI (cluster not driven).
- This is consistent with — but not proof of — the audio stalls seen in the playout logs.

## Next

- Reduce the load: stop/suspend the OEM apps that are not needed and the dlt/playout logging;
  re-read `top`/loadavg during playback.
- If the glitches persist at low load, focus on the Wi-Fi (channel/RSSI) and the audio buffer.
