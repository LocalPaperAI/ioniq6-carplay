# TODO — Vehicle CAN/DBus mapping toolkit (climate, radio, vehicle data)

**Status: TODO, not implemented.** This is separate from the CarPlay Ultra TODO
(`docs/TODO-CARPLAY-ULTRA-LIVI.md`): it is the shared, reusable mapping work that Ultra (and the
cluster metadata) needs. Nothing here touches the vehicle bus in write mode until the read-only
map is complete.

## Goal

A repeatable way to map what the head unit can see and do with the car's data: climate, radio,
body/EV signals, and the micom cluster protocol. The toolkit should make each new signal cheap to
capture, label, decode and replay.

```mermaid
flowchart LR
  d[OEM D-Bus<br/>com.lge.car.micom + apps] --> c[Labeled capture]
  o[CAN OBD-II<br/>SocketCAN] --> c
  m[Micom /Can<br/>AVN CAN] --> c
  c --> x[Diff state vs command]
  x --> k[DBC / signal catalog]
  k --> r[Replay allowlist]
  r --> b[Bridge: LIVI telemetry / cluster / HUD]
```

## Layers (in order of value/safety)

1. **OEM D-Bus (semantic, safest)** — `busctl tree`/`introspect` on `com.lge.car.micom`
   (`/Can`, `/Ihu`, `/Cem`, `/Audio`), AppClimate/AppRadio/AppSetup/AppVehicle, the launcher;
   `busctl monitor`/`dbus-monitor` with labeled actions; the OEM apps' DLT logs. This answers the
   key question: **can the AVN command the HVAC, or only display it?**
2. **Raw CAN** — OBD-II + USB-CAN adapter (CANable/gs_usb; check **CAN-FD** on the E-GMP buses) +
   `can-utils` on the Mac (`candump -L`, `cansniffer`, `canplot`); the **opendbc** DBCs
   (IONIQ 6/EV6) for powertrain/EV; body/HVAC signals discovered from the captures.
3. **AVN CAN via the micom** — `com.lge.car.micom /Can`; sending with `busctl` as `AppHomeScreen`
   (skill `gen5w-micom-can-inject-allowed-caller`); the OEM's own frames.
4. **Cluster protocol** — the micom cluster messages (`CANTPSendMsg`, `E_CLUSTER_OP_STATE`), which
   is a separate path from the vehicle CAN; the wired capture is `scripts/capture-cluster.sh`
   (needed for now-playing/phone).

## Method

- **Labeled capture**: a marker (file/timestamp/OSD) per OEM action (temperature, fan, AC, defrost,
  recirculation, seat heating, radio) + the D-Bus/CAN logs with timestamps.
- **Diff**: which properties/IDs/bytes change; separate **state** (broadcast) from **command**
  (the action).
- **Catalog**: a DBC/signal DB (bus, ID, DLC, bit, endianness, scaling, enum, direction,
  confidence), generated from `candump` logs via `canmatrix`.
- **Replay**: only OEM-identical frames, an allowlist, the counters/checksums; **read-only first**.

## Toolkit to add (`vehicle-map/`)

| Tool | Role |
|---|---|
| `dbus-inventory.sh` | `busctl tree`/`introspect` of the LGE services → YAML |
| `can-log.sh` | micom D-Bus + OBD SocketCAN capture, with labels |
| `catalog.py` | log → `canmatrix`/DBC, candidate signals |
| `replay.py` | allowlist + counters, dry-run by default |
| `bridge` | LIVI telemetry `climate.*`/radio ↔ D-Bus/CAN |

## Hardware / software

- OBD-II USB-CAN adapter (CANable 2.0/gs_usb; CAN-FD if the bus requires it) + Mac with
  `can-utils`, Wireshark/SavvyCAN.
- The unit's micom D-Bus over SSH or the USB stick; the existing `capture-cluster.sh`.
- The opendbc DBCs for the powertrain/EV; the body/HVAC map from the captures.

## Priorities

1. **D-Bus inventory + climate read-only capture** (no raw CAN writes).
2. OBD powertrain/EV DBCs; body/HVAC discovery.
3. Write path (OEM-identical frames, allowlist) and the LIVI bridge (`climate.*`, radio).
4. Cluster now-playing protocol (the wired capture), separate from the vehicle CAN.

## Risks / open questions

- The AVN may only **display** the HVAC (then the Ultra climate write is 0%); the D-Bus answers this.
- Body/HVAC access via OBD may be gateway-limited; the micom may expose it instead.
- CAN-FD vs classic CAN on the E-GMP buses; adapter support.
- Vehicle write risk (estimated 3–8%): read-only first, no arbitrary frames, a kill switch.

## Links

- `docs/TODO-CARPLAY-ULTRA-LIVI.md` (the Ultra consumer of this map)
- `scripts/capture-cluster.sh`, skills `gen5w-micom-vehicle-commands` /
  `gen5w-micom-can-inject-allowed-caller`
- `docs/REPRODUCE.md` (the working wireless-CarPlay activation)

## Not a commitment

No timeline. Read-only mapping is the safe first phase; the write path is gated on the map and the
HVAC command verification.
