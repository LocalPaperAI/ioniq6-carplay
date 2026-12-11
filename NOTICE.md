# Notices and attribution

- **LIVI** — https://github.com/f-io/LIVI (GPL-3.0-or-later): the iAP2 stack used by `iap2bt`
  (`livi-helper-stack`, `iap2-link`, `iap2-csm`, `iap2-mfi`, `livi-wifi`).
- **ioniq5-mods iap2-bridge share** — upstream base for the orchestration script, the patched `vbtd`
  approach, the `cpaac` shim concept and the Owner-menu deploy; `templates/iap2_bridge.sh.in` and
  `vendor/cpaac.c` are modified copies from it. The cleaned source copy (2026-12-01,
  GPL-3.0-or-later) is vendored at `third_party/ioniq5-mods/` with its `SHARE-NOTES.md`.
  The car firmware inputs it expects (`firmware-inputs/`) are Hyundai/LG files and are **not**
  included; collect them from your own unit (`build/iap2-bridge/collect_from_unit.sh`).
- **cohaolain/ndg** — https://github.com/cohaolain/ndg: Hyundai Inster (`2D` classic) cluster CAN
  frame documentation (`0x115`, `0x123`, `0x1E7`, ISO-TP `0x49B`) used as reference for the `2d`
  profile in `third_party/ioniq5-mods/iap2-bridge/src/hud.rs`.
- **Apple CarPlay / AirPlay frameworks** referenced in the documentation are the car's own vendor
  files; they are not redistributed in this repository.

Files that are deliberately **not** committed: `AP.txt`/WPA passphrase, `iap2bt`, `libcpaac.so`,
patched `vbtd`, the unit's framework libraries and firmware, `unit-bin/`, `logs/`, build outputs.
