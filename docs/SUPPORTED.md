# Supported units

This release targets rooted **Linux-based Gen5W_L** head units on the **260128** build. The
fail-closed preflight enforces the exact stock hashes and a Broadcom Wi-Fi radio (PCIe `0x14e4` or
SDIO `0x02d0`); anything else is refused and nothing is changed.

| Vehicle / Unit | FW | Wi-Fi | Cluster TBT | Status |
|---|---|---|---|---|
| **Hyundai IONIQ 6** (EU) | `260128` | Broadcom (`bcmdhd`) | `3gen` (`0x4CC`/`0x4E8`/`0x6E7`) | **Verified** |
| **Hyundai Inster** (EU) | `260128` | Broadcom PCIe (`14e4:43ef`) | `2D` (`0x115`/`0x123`/`0x1E7`/`0x49B`, auto-detected) | **Verified** |
| **Hyundai IONIQ 5** | `260128` | Broadcom (`bcmdhd`) | `3gen` (`0x4CC`/`0x4E8`/`0x6E7`) | **Potentially supported (untested)** |
| Other Gen5W_L with matching stock binaries | `260128` | Broadcom PCIe/SDIO | auto (`3gen` default; `hud_profile=2d\|3gen` override) | Untested (allowed by preflight) |
| Any unit on another build | other | — | — | Refused: stock `vbtd`/framework differ; port per unit (`docs/REPRODUCE.md`) |
| Any Wi-Fi-less unit (e.g. some EV6 trims) | any | none | — | Refused: wireless CarPlay is impossible; wired CarPlay only |

Reference hashes (the preflight checks them):

- `/app/bin/vbtd-51`: `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0`
- `/app/lib/libCarPlayAppFramework.so`: `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2`

The Android-based Gen5W/NEMESIS path is out of scope for this installer.
