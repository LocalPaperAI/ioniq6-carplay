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
