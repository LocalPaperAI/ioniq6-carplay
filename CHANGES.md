# Changes vs the upstream ioniq5-mods iap2-bridge share

The share is the base (LIVI-based `iap2bt`, patched vbtd, `cpaac` shim, `iap2_bridge.sh`,
Owner menu). Everything below is ours unless stated otherwise.

## `build/iap2-bridge/gen_iap2_bridge.py`

- `replace_func()`: brace-aware replacement of shell function definitions. The upstream code
  used `re.sub(r'(?ms)^unbind_vbtd\(\)\{.*?^\}$', …)`; once `unbind_vbtd` became a one-liner,
  the match ran to the next `}` line and **deleted `restart_vbtd`**. The generated script then
  failed with `restart_vbtd: command not found`, the stock vbtd kept running and iap2bt logged
  `TX: no UIPC channel known yet - DROPPED`.
- Earlier session changes kept here: dynamic vbtd target (`/app/bin/vbtd-51` vs `/tmp/vbtd`),
  real-file install at `/tmp/vbtd`, sha gates.

## `templates/iap2_bridge.sh.in`

- `ensure_ll6()`: adds the EUI-64 IPv6 link-local to `wlan0` after the AP is up. The car's
  `dhd` does not auto-generate one and `iap2bt` refuses to send `CarPlayStartSession` without
  it (`no link-local on "wlan0"`). Called in **both** `on` and `bootrun`.
- `boot`: accepts `$OM/iap2/once` in addition to `$OM/iap2/autostart` (one-shot test path).
- `bootrun`: after a successful `boot_check`, consumes the `once` flag.
- `vbtd_patched()`: compares `/proc/$p/exe` with `$VBTD` by inode (`-ef`) instead of grepping
  `/proc/mounts`. The patched vbtd is a real file at `/tmp/vbtd` (no mount entry), so the old
  check always failed, `boot_check` failed, the trial counter never reset and start-at-boot
  silently stopped after two boots.
- `dlt_keeper`: copies `/run/iap2bt/cpaac.log` to `/rw_data/om/cpaac-live.log` every 15 s
  (`/run` is tmpfs; this keeps the diagnostic lines across a reboot).
- `audio_bind`: stages the runtime fix configs from `/rw_data/om/iap2/display.conf` and
  `margin.conf` (or `iap2_display.conf` / `iap2_margin.conf` on the USB stick) into
  `/run/iap2bt/cpaac.display` / `cpaac.margin` before the bind.

## `vendor/cpaac.c`

- `conf_get()`: small `key=value` parser for the run-dir config files.
- `AirPlayInfoArrayAddScreenDisplay` hook: logs the 9 arguments (`id`, `flags`, `n1..n6`) and
  overrides `n1..n6` from `/run/iap2bt/cpaac.display` when present. The DPI/scale of CarPlay
  is negotiated only in the AirPlay `displayInfo`/`viewAreas` descriptor
  (`widthPixels`, `heightPixels`, `maxFPS`, `widthPhysical`, `heightPhysical`, `features`),
  not over iAP2.
- Playout margin: at the first `102` read, `extra_ms=N` from `/run/iap2bt/cpaac.margin` adds
  N ms to the session latency field (`0x1a10`) and logs the change. Candidate mitigation for
  the receiver underruns (late bursts discarded whole).
- The playout diagnostics, the audio-format/latency hooks, the iAP2 tunnel and everything else
  in `cpaac.c` come from the share and are unchanged by us.

## Operational requirements (not code, see RUNBOOK)

- `libcpaac.so` must be built against the unit's own framework
  (`CPAAC_FW_SHA=e3603e6b…`) and included in the bundle with `CPINC`; the default inc is a
  placeholder, which makes the runtime check skip the audio fix.
- The shim must be bound in the `boot` mode, **before** `AppProjection` starts. Binding and
  restarting AppProjection from a shell does not reach the new process (launcher mount
  namespace): the log shows `no shim hello from AppProjection … reverting`.
- The patched vbtd must be installed as a real file at `/tmp/vbtd` because the service runs
  `/app/bin/vbtd -> /tmp/vbtd -> /app/bin/vbtd-51`.
- Start at boot needs `/etc/systemd/system/om-iap2-boot.service`,
  `multi-user.target.wants` symlink, `/rw_data/om/iap2/autostart`, and `boot.trial` reset to 0.
