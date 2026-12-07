# Bench: the unit's user-space tree on the Mac

Goal: iterate on the UI and on `veh-ctl` without the car. This is **not** an emulation of the head
unit: it runs the unit's own x86-64 binaries on the host CPU through Rosetta, with the unit's own
loader and libraries (glibc 2.25, Qt 5.4.1), on the unit's own weston 1.10 (headless, pixman
renderer), with a stand-in for the micom service.

What works: the launcher, the home screen, the OEM apps' UI paths, our `veh-ctl`, QML.
What does not, and should not be faked: CarPlay (`vbtd`/iap2bt), ALSA timing (the audio bug lives
there), CAN/vehicle, the cluster/HUD, anything that needs the Wi-Fi radio.

## Prerequisites

- An extracted unit root filesystem at `~/dev/ioniq6/hu-rootfs` (pulled with the `pull-rootfs`
  stick marker; it stays local and is never committed).
- An amd64 container runtime with Rosetta: `colima start --vm-type vz --vz-rosetta` (or Docker
  Desktop / OrbStack with Rosetta enabled).

## Use

```sh
cd harness
./up.sh                       # build + start the bench (weston, buses, micom stub)
./app.sh /app/bin/AppHomeScreen
docker exec hu-bench tail -f /tmp/weston.log /tmp/micom-stub.log
docker rm -f hu-bench         # stop
```

`app.sh` runs the unit's `ld-linux-x86-64.so.2` with `--library-path` pointing at the unit's
`/app/lib`, `/usr/lib`, `/lib`, so no host library is involved and the OEM binaries run unmodified.

## Env

| var | default | meaning |
|---|---|---|
| `HU` | `~/dev/ioniq6/hu-rootfs` | extracted root filesystem |
| `W`, `H` | `1280`, `480` | weston headless output size |

## Traps already solved (do not re-learn)

- **weston's helpers are separate binaries**: `desktop-shell.so` execs `/usr/libexec/weston-desktop-shell`,
  so the rootfs must be reachable at those absolute paths. They are wrapped with the unit's loader
  (`/hu/lib/ld-linux-x86-64.so.2 --library-path ... /hu/usr/libexec/<helper>`); exporting the unit's
  lib path globally instead poisons the container's own tools (a 2.25 `libc` against a 2.31 `ld.so`).
- **weston loads backends from `/usr/lib/weston`** (compiled-in path): symlink it to `/hu/usr/lib/weston`.
- **`libwebp.so.5` is missing from the unit image** (it never runs desktop-shell); the image fetches the
  last Ubuntu build into `/opt/unitlib` for the bench only.
- **`pgrep weston` lies**: weston is started through the loader, so the process name is `ld-linux-x86-64`.
  Use `pgrep -af ld-linux`.
- **XKB**: weston needs `/usr/share/X11/xkb`; symlink `/usr/share/X11` to the unit's tree.
- **Screenshots**: the unit ships `/usr/libexec/weston-screenshooter`; `shot.sh` uses it. A captured
  frame of the unit's weston 1.10 under Rosetta is the reference for "the bench works".

## Known gap

`AppHomeScreen` runs its model/persistence initialisation (`SETTINGS INIT DATABASE SUCCESS`) and then
segfaults entering the UI/traffic stage: it expects `AppLauncher`'s shared memory, TMS, the CAN port
and `/navi`. See `harness/triage/` for the analysis.
