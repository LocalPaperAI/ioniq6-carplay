# About this copy

This is a cleaned copy of the working tree (`~/ioniq5-mods`, 2026-12-01), made for sharing. The
sources, build scripts, tests, notes and screenshots are as they were, except for what is listed
below.

## Replaced

| What | In the original | Here |
|---|---|---|
| The head unit's Bluetooth / Wi-Fi addresses (defaults, tests, comments) | the car's own | `02:00:00:00:00:7F` / `02:00:00:00:00:80` |
| The CarPlay hotspot password (bridge defaults, tests) | the one in use | `change-me-carplay` |
| The SSH public key baked into `owner-menu/om_ssh.sh` | the owner's key | `@PUBKEY@` |
| Hardcoded home paths in old `make_trip.sh` copies | an absolute home path | `$HOME/` |

To build the Owner menu deploy, put your own public key in `om_ssh.sh`:
`AUTHKEY='ssh-ed25519 AAAA... comment'`. `build_deploy.py` refuses to build while the placeholder
is there. Set your own hotspot password the same way, in `iap2-bridge/src/conf.rs` and
`iap2-bridge/car/iap2_bridge.sh.in`, or in the bridge config at run time (`passphrase=`).

## Left out (rebuild them)

- `target/` (Cargo build output) and every compiled or generated file:
  - `iap2-bridge/out/`, `cpr/out/` and `cpr/native/cpr_{wm,mdns,surf}`;
  - the `owner-menu/trip*/` bundles (the cpr run sheet is kept: `owner-menu/trip-cpr/RUN-SHEET.md`);
  - `owner-menu/deploy_menu.sh`.
- `owner-menu/dropbearmulti`: a static x86-64 Dropbear SSH multi-call binary (MIT licensed;
  sha256 `cb807bab54fa365f8534ddf667987b96f6e66b38593fe214b05003ddeff17f8c`). Build Dropbear
  statically for x86-64 and put it there before running `build_deploy.py`.
- `firmware-inputs/`: copies of files from the head unit's firmware (Hyundai/LG copyright). The
  builds need them, and the full firmware root filesystem at `$HOME/ioniq5-fw/rootfs` (or `ROOTFS=`)
  for its loader, glibc 2.25, GStreamer and libraries.

| `firmware-inputs/` file | sha256 |
|---|---|
| `app/bin/vbtd-51` | 55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0 |
| `app/share/AppHomeScreen/qml_eco3.0/component/QMenuItemNoDragComp.qml` | 58e126688597a00497e16b5118cb15a830964472b0d31284f1b085142e116bfa |
| `app/share/AppHomeScreen/qml_eco3.0/component/QMenuPageNoDrag.qml` | a2068d55e8e1b49c0aa4cd22e5d4cf8bc138d7746de09a7f5227b02ea3a3782c |
| `app/share/AppHomeScreen/qml_eco3.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml` | 6ae95ac5a8b0361e3eb22c8f4f147277efd8f79da21fa6cdf03750cb250e7b9a |

Firmware build `5W.XXX.S5W_L.001.001.260128` (Gen5W_L head unit). The media-audio shim checks the
car's `/app/lib/libCarPlayAppFramework.so` against sha256
`e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2`.

## Building

- Bridge: `iap2-bridge/make_trip.sh` (iap2bt, libcpaac.so, the bridge scripts -> `owner-menu/trip/`).
- Owner menu deploy: `owner-menu/build_deploy.py` (needs `firmware-inputs/`, `dropbearmulti`, a key).
- Standalone receiver: `cpr/build.sh` (-> `owner-menu/trip-cpr/`).

The build scripts embed the sha256 of each binary in the scripts they generate, so rebuilt bundles
get different hashes from those in the notes and run sheets.

`cpr` and the bridge build on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI),
GPL-3.0-or-later; `iap2-bridge/third_party/opus-1.6.1` is Opus (BSD).
