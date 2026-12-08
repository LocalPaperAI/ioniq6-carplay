# Changes vs the upstream ioniq5-mods iap2-bridge share

The vendored `third_party/ioniq5-mods/iap2-bridge` share is the base (LIVI-based `iap2bt`,
patched `vbtd`, `cpaac` shim, `iap2_bridge.sh`, Owner menu). Everything below is our work on top.

## `vendor/cpaac.c`

- **Audio playout fix (`docs/fixAudio.md`, verified 2026-12-06):**
  - Exact-frame timeline (`frames=1` default) with ±2 frame/read slewing above 25 ms drift.
  - Per-handle EMA smoothing on `snd_pcm_delay` (`ema_ms=500` default, `DlySlot[8]`) to eliminate
    1 ms quantisation and 18 ms burst swings without cross-talk between main/alt/mic handles.
- **Display & margin controls:** `AirPlayInfoArrayAddScreenDisplay` logs and optionally overrides
  the AirPlay screen descriptor (`cpaac.display`), and `cpaac.margin` adds optional playout margin
  (re-armed across stream resets).
- **2026-12-08 hardening & performance refactor:**
  - Fixed 8 MB memory/thread/socket leak in `ds_thread` on reconnects (`poll()` shutdown check).
  - Guarded `g_session` against use-after-free on teardown with a recursive mutex.
  - Cached hot-path flags/configs (`hot_cfg_get`, 1 s refresh) to eliminate ~200+ file opens/sec
    from audio callbacks.
  - Replaced `strtok` with `strtok_r`, fixed 1000× `gap` unit bug in jump logs, hardened
    `/tmp/iAp2Socket` tracking, capped `cpaac.log` at 4 MB (`lseek`-based for glibc 2.25), and
    gated WAV recording + biquad PCM checks behind `/run/iap2bt/cpaac.diag`.
  - Added `#if CPAAC_ALSA_WRITE_HOOKS` (default `0`) and `CPAAC_IAP2_LOG_MAX` (default `2000`)
    compile-time flags, removing source-stripping scripts.

## `templates/iap2_bridge.sh.in` & `build/iap2-bridge/gen_iap2_bridge.py`

- **Real-file `/tmp/vbtd` install:** Folded directly into `templates/iap2_bridge.sh.in` (bind
  mounts are invisible to `vbtd`'s private mount namespace). `gen_iap2_bridge.py` now performs
  only asserted token substitutions (`@@PATCH_INC@@`, `@@CPAAC_INC@@`, SSID/PSK).
- **`ensure_ll6()`:** Adds the EUI-64 IPv6 link-local address on `wlan0` (the car's `bcmdhd` does
  not auto-generate one, and `iap2bt` requires it for `CarPlayStartSession`).
- **`vbtd_patched()`:** Compares `/proc/$p/exe` with `$VBTD` by inode (`-ef`) instead of grepping
  `/proc/mounts`; resets `boot.trial` as soon as `boot_check` passes.
- **Reduced eMMC flash wear:** Heavy diagnostics (`diag-on`: `dltkeeper`, tmpfs `chanmon`,
  `cpaac.diag`) and 15-minute UDP sniffing (`sniff-on`) are **off by default**.
- **Bug fixes:** Fixed `lane_send()` regex wrapping the CAN byte in literal parentheses, fixed
  5 GHz fallback to iterate over all channel candidates, and staged runtime configs (`display.conf`,
  `smooth.conf`, `delay.conf`, `margin.conf`, `alsa.conf`) into `/run/iap2bt/`.

## `usb-control/payload.sh`, `install.sh` & Host Build

- **Offline USB control & deployment:** Fail-closed `scripts/preflight.sh` gate, `SHA256SUMS`
  verification on the stick and on the car, full marker cleanup in `install.sh`, clean `--uninstall`
  even on an empty stick, and optional reverse-engineering probes split into `usb-control/probes.sh`.
- **Portable macOS build:** `build_cpaac_zig.sh` and `mkpatch_mac.py` resolve Homebrew LLVM
  automatically (preferring it over Apple `/usr/bin/clang`) and do not depend on `/usr/bin/make`.
