# Supported units

This release targets the **Linux-based Gen5W_L** with the **260128** build (the reference:
IONIQ 6 EU `CE_E.EUR.S5W_L.001.001.260128`). The preflight enforces the exact stock hashes and
the Wi-Fi radio; anything else is refused and nothing is changed.

| Unit | FW | Wi-Fi | Result |
|---|---|---|---|
| IONIQ 6 EU (reference) | 260128 | BCM4359 SDIO | verified; the release target |
| other Gen5W_L with the same stock binaries | 260128 | Broadcom radio | enabled by the preflight |
| any unit | other build | — | refused: the stock `vbtd`/framework differ; build per unit (`docs/REPRODUCE.md`) |
| any unit | any | no Wi-Fi radio | refused: wireless CarPlay is impossible; wired CarPlay only |

Reference hashes (the preflight checks them):

- `/app/bin/vbtd-51`: `55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0`
- `/app/lib/libCarPlayAppFramework.so`: `e3603e6b0744cf07724cc5cc79ea01ea3d9207d7eaf37c544c7ce26536ecd7a2`

The Android-based Gen5W/NEMESIS path is out of scope for this installer.
