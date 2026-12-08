# USB control: switch the bridge between AP and stock (offline)

The head unit is rooted and runs a USB payload listener (SINON or any other jailbreak), which
executes `payload.sh` from the stick **as root** at boot/insertion. This gives a way to disable
the wireless-CarPlay AP without joining it: at home the unit boots stock, joins the home Wi-Fi
and SSH works normally.

No network is configured or changed by this payload; it only toggles the bridge's autostart flag
and reboots the head unit.

## Stick layout

```
/ (USB root)
├── payload.sh          this directory's payload.sh
├── probes.sh           optional read-only UI/rootfs/D-Bus probes (not required for CarPlay)
├── SHA256SUMS          verified by deploy before overwriting binaries
├── busybox             optional static busybox (on the SINON stick it is `sinon-busybox`)
├── deploy              preflight-gated install + boot unit + autostart -> reboot
├── uninstall           remove boot unit, autostart and bundle -> reboot to stock
├── disable-ap          empty marker: next boot = stock (home Wi-Fi, SSH)
├── enable-ap           empty marker: next boot = AP + CarPlay
├── collect             copy logs + diagnostics to collected/ and diag/ (no reboot)
├── diag-on / diag-off  toggle heavy DLT/channel/shim diagnostics (off by default)
├── sniff-on / sniff-off toggle 15-min UDP pcap capture at boot (off by default)
└── iap2/               bundle files for deploy
```

The marker is renamed to `<name>.done` before the reboot, so leaving the stick in the car
cannot cause a boot loop. `CONTROL.log` on the stick records each step (synced).

## Marker `probe-live` (read-only diagnostics, no reboot)

Requires optional `usb-control/probes.sh` placed alongside `payload.sh` on the stick.
Insert with an empty `probe-live` at the stick root. It writes `live/` on the stick:

| file | content |
|---|---|
| `system.txt` | `ps`, every `/proc/<pid>/cmdline`, `/proc/bus/input/devices`, `/dev/input`, `/proc/net/unix`, `/proc/net/tcp`, `ListNames` from the system bus |
| `app.txt` | for the running `AppHomeScreen`: `status`, **`environ`**, `limits`, every `fd` with its target, `maps` |
| `threads.txt` | three snapshots (2 s apart) of every thread: name, `wchan`, state |
| `display.txt` | `weston-info`/`wayland-info`, weston processes, `/etc/xdg/weston`, `/usr/lib/ias` |

The marker is renamed `probe-live.done`; nothing on the unit is modified.

## Workflow

**Get SSH at home (no AP):**
1. Create an empty file `disable-ap` at the stick root.
2. Insert the stick and boot the head unit (car in accessory/on, parked), or insert it while
   the unit is running.
3. The payload removes `/rw_data/om/iap2/autostart` and reboots. The unit comes up stock,
   joins the home Wi-Fi; SSH at the usual address (`192.168.68.150:2222`).
4. `disable-ap` is now `disable-ap.done`. Remove/rename the `.done` files before the next use.

**Back to AP/CarPlay:**
1. Create `enable-ap` at the stick root.
2. Insert/boot: the payload creates the autostart flag, resets `boot.trial` and reboots.
3. CarPlay starts by itself on the next boot.

## Notes / pitfalls

- **Do this parked.** The payload reboots the head unit; never while driving.
- If the stick's current `payload.sh` is the Wi-Fi/SSH bring-up script, back it up first, e.g.
  `mv payload.sh payload.wifi.sh`, then put this one in place. To use the Wi-Fi payload again,
  swap the names back.
- The listener is single-slot (its log, e.g. `SINON.log`, says `Running.` while a payload is
  alive); wait for `Finished successfully.` before pulling the stick. The skill in
  `docs/RUNBOOK.md` covers the details.
- exFAT has no execute bit; the payload copies the static busybox (`sinon-busybox`/`busybox`) to
  `/tmp` and `chmod 755`s it.
- `enable-ap` also resets `boot.trial` to 0; this is the same counter the boot service uses to
  fall back to stock after two failed boots.
- **Stock-mode SSH:** when there is no marker **and** `/rw_data/om/iap2/autostart` is absent,
  the control payload hands over to `payload.wifi.sh` (the jailbreak's original Wi-Fi/SSH
  bring-up; SINON in our setup).
  That is how SSH comes up on the home network in stock mode; with the AP active the handover
  is skipped (the two would fight over `wlan0`).
