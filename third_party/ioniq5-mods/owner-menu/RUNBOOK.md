# Ioniq 5 mod research — pre-trip runbook

A gate checklist to run **before every car trip**. Owner-authorized research on our own
decommissioned/off-road unit. Nearly every wasted trip we've had traces to skipping one of these.
Work top to bottom; don't go to the car until every gate that *can* be cleared off-car is green.

---

## Phase 0 — Don't repeat yourself
- [ ] Grep prior research for the exact mechanism before touching it:
- [ ] Is it on the **red-herring list**? (e.g. `APP_BT_PP_WIRELESS_CONNECTION_ENABLE` — subscribed, never
      actuates transport.) If a prior doc already ruled it out, stop and read *why*.
- [ ] Is it already *tried*? Distinguish "looked promising" from "tested on car and failed."

## Phase 1 — Ground the mechanism in the binary (not in assumptions)
- [ ] The lever actually exists: confirm the key/string/symbol with `strings`/xref in the **real binary**,
      not from docs or guesswork. Record exact key name, file path, and any offsets.
- [ ] Trace what the lever *drives* (xref the config read → the branch it gates). A flag that parses but
      feeds nothing is a red herring.
- [ ] **Prove a consumer exists.** A key in a name/parse table is NOT evidence it's used — find a getter
      call site passing that exact enum/ID (check every getter + its ABI register: `getValueString`
      takes the type in `edx`, not `esi`). `ENABLE_WIRELESS_CARPLAY` parsed fine and was never read.
- [ ] **Cross-check enum mappings semantically**, not by struct-layout guesswork (e.g. which manager /
      opcode family each ID drives). An off-by-one here sent us down the wrong road.
- [ ] **Open the gating function's body.** A promising name can be an empty stub
      (`SetSppListen()` = canary + `ret`); features get `#ifdef`'d out per SKU.
- [ ] Big/stripped binary: use `objdump -d` (on these ELFs `.rodata` VA == file offset). Hopper/REA times
      out at 120s on the large ones — raise `hopper.startup_timeout_ms` first if you must use it.
- [ ] Offsets: compute hex→decimal **carefully** and write both (0x23a1e = 145950). This has bitten us.

## Phase 2 — Verify everything that CAN be verified off-car
**VM (`ioniq5-stock-vm`) — software plumbing only (no BT/WiFi/MFi radio, no iPhone):**
- [ ] `HEADLESS=1 ./start.sh` → `tools/guest.sh '<cmd>'` to exercise in-guest.
- [ ] Deploy path, menu pickup, **filename dispatch**, file writes, config **parse** by the real daemon,
      unit triggers (e.g. `touch /tmp/no_unece` → `supplicantmanager.path`), log plumbing + USB copy.
- [ ] Anything that runs at boot (e.g. `om-iap2-boot.service`): deploy it in the VM, reset its state,
      **restart the VM** (stop qemu, `start.sh` again; the eMMC overlay keeps the state), then read its
      log and `systemctl show <unit> -p ExecMainStartTimestampMonotonic` against the units it must
      precede. Early boot differs from a later shell: smack-setup changes the policy while it runs,
      and `SmackProcessLabel=` fails once `onlycap` is set. Labels on VM files made from the
      privileged shell (`Privileged`) are not what the car has; relabel them `_`/`*` first.
**Real captured car logs — validate the capture itself:**
- [ ] Do the capture greps match the **real log wording**? Run them against `~/newlogs`, `~/ioniq5-logs`.
- [ ] Is the capture reading the **right source**? (iAP2 detail is in `/log_data/log/.iAP2ServiceLog`,
      NOT DLT — a real wired DLT has zero IAPD lines. Pointing at the wrong file = empty log = wasted trip.)
- [ ] Have a **hardware-independent signal** too (e.g. iAP2Service CPU-tick delta = phone opened the link),
      so the trip is conclusive even if one log source is thin.

**What is genuinely car-only:** RF, BT pairing, the iAP2 handshake, the WiFi AP, CarPlay render, MFi auth,
anything needing the iPhone. Don't pretend the VM can prove these.

## Phase 3 — Script hygiene (every script, every edit)
- [ ] `dash -n` **and** `busybox sh -n` clean (the car is busybox/dash, not bash).
- [ ] Binary blobs use **octal** `\NNN` escapes, never `\xNN` (dash/busybox differ).
- [ ] `set -u` clean — no unbound vars (bit us: `WCP_PARAM`).
- [ ] Binary patches: **sha self-check gates the write**, and are **reversible** (`.orig` backup / bind-mount;
      reboot or an `off` mode restores). Note what persists across reboot (`/app`) vs tmpfs (`/tmp`).

## Phase 4 — One trip, everything on the USB
- [ ] `trip/` holds the **complete current** payload and nothing stale ("trip is everything on the USB").
- [ ] Modes via **filename dispatch** (menu "Run from USB" passes no args): `*_status.sh`, `*_off.sh`.
- [ ] Every script ends with a **DONE string** and auto-copies its log to the USB mount.
- [ ] Remember the deploy gotcha: a changed helper that's embedded in the menu needs **re-encrypt +
      VarUpgrade**, not just re-running the USB script (the old copy is still on the car otherwise).

## Phase 5 — Interpret the result
- [ ] Per-rung PASS / PENDING / BLOCKER verdicts, not a wall of grep output.
- [ ] Distinguish failure modes that look identical ("no CarPlay" = never-bonded vs bonded-but-no-SPP vs
      SPP-up-but-param-rejected — different fixes).
- [ ] Name the **single decision point** the log resolves before the next trip.
- [ ] **Re-read the raw log before explaining away a negative.** "The grep must have missed it" is a
      claim — check that the broad pattern really printed nothing before calling it a false negative.

## Phase 6 — After
- [ ] **Shut down idle VMs** (`ioniq5-stock-vm` qemu + helpers) when done.
- [ ] Update memory with the **result** (what the car/logs actually showed), not just the attempt.

---
*Keep this lean. If a gate stops catching real bugs, cut it; if a new class of bug costs a trip, add a gate.*
