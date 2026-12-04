# TODO — EV routing over CarPlay (charging stops, battery on arrival)

**Status: TODO, not implemented.** This is a consumer of the vehicle map
(`docs/TODO-VEHICLE-MAPPING.md`), not a prerequisite for the wireless-CarPlay activation.

## What the reference does (Android Gen5W / NEMESIS, Ultimate Wireless Projection)

- **CarPlay + Apple Maps** (`egmp-carplay-ev-routing`, GPL-3.0-or-later; vehicle identity from
  HMG-API's Wireless mod): the iPhone sees the car as an EV, Apple Maps → Vehicles can add it,
  and routing plans charging stops with battery % on arrival. Live battery %, range,
  consumption and charging data are sent every 10 s while Maps asks; the EV6 profile (77.4 kWh)
  supplies the charging/consumption dictionaries and the battery % curve. Setup: re-pair the
  phone, then add the car in Apple Maps. 77.4 kWh packs only.
- **Android Auto + Google Maps**: EV routing, battery preconditioning and EV logging
  (`egmp-aa-ev-feat`, permission; `egmp-aa-ev-hmg-api`, AGPL-3.0, for the energy model and
  charge learning). Preconditioning is AA-only; there is no Apple Maps signal for it yet
  (their feature table, 2026-12).

## Our path (Linux Gen5W_L, 260128)

1. **EV data** from the vehicle map (read-only first): SOC, remaining range, consumption,
   charging state/power, pack size; the dash % as the reference. Sources: `com.lge.car.micom`
   D-Bus + the OEM apps' DLT logs; OBD/opendbc for the powertrain/EV signals.
2. **iAP2 EV provider**: the vehicle identity + the 10 s EV-data subscription + the
   charging/consumption dictionaries + the battery % curve.
   - Wireless CarPlay: our `iap2bt` owns the BT iAP2 session — the natural injection point.
   - Wired CarPlay: the stock `iAP2Service` path (relevant for units with no Wi-Fi).
3. **Test**: re-pair the iPhone, add the car in Apple Maps → Vehicles, route with a charging
   stop, and compare the reported battery % with the dash over several drives.
4. **Pack profiles**: 77.4 kWh first (the reference profile); other packs need their own
   capacity/curve. The IONIQ 6 and EV6 share the E-GMP platform but not necessarily the numbers.

## Preconditioning

Not automatic from CarPlay (no Apple Maps signal; confirmed by the reference project). The
car-side preconditioning is a separate feature: the EV6 status work confirmed the
`/dev/ttyS1` + battery-conditioning page path; the `gen5w-preconditioning` reference documents
the command. It belongs with the vehicle-map write path (OEM-identical frames, allowlist),
not with the CarPlay bridge.

## Licence boundaries

- `egmp-carplay-ev-routing`: GPL-3.0-or-later → adaptable with attribution (NOTICE), compatible
  with this repo.
- HMG-API identity/`iap2.json`, `egmp-aa-ev-hmg-api` (AGPL-3.0), NEMESIS packages: **do not
  copy**. Implement the iAP2 EV messages independently from the documented protocol and the
  public iAP2/CarPlay behaviour; treat the AGPL sources as behavioural references only.
- UWP itself: GPL-3.0, with AGPL-3.0 parts (see its `NOTICE.md`); the EV energy-model files are
  AGPL. Its `src/carplay-ar` and the Java app layer do not apply to our Linux unit anyway.

## No-Wi-Fi units

The EV routing is an iAP2/app feature; it does not need the head unit's AP. On a unit without a
Wi-Fi radio (the EV6 case) the feature is still meaningful **over wired CarPlay**, provided the
identity/EV messages can be injected into the stock wired iAP2 path. This differs from the
Android CarPlay-app patch in the reference; verification is needed before claiming support.

## Priority

After the wireless audio stutter and the vehicle-map read-only inventory. The vehicle map is
the shared unlock: it also feeds CarPlay Ultra/LIVI climate/radio and cluster metadata.
