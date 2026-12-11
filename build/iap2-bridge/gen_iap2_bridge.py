#!/usr/bin/env python3
"""Generate iap2_bridge.sh from templates/iap2_bridge.sh.in with build-time values.

Usage: gen_iap2_bridge.py TEMPLATE PATCH_INC CPAAC_INC OUT SSID PSK [HUDSHIM_INC]
Every substitution is asserted so a template edit cannot silently produce a broken script.
"""
import sys


def main():
    if len(sys.argv) not in (7, 8):
        sys.exit(f"usage: {sys.argv[0]} TEMPLATE PATCH_INC CPAAC_INC OUT SSID PSK [HUDSHIM_INC]")

    tpl, patch_inc, cpaac_inc, out, ssid, psk = sys.argv[1:7]
    hudshim_inc = sys.argv[7] if len(sys.argv) == 8 else None
    with open(tpl, "r", encoding="utf-8") as f:
        s = f.read()
    with open(patch_inc, "r", encoding="utf-8") as f:
        p = f.read().rstrip("\n")
    with open(cpaac_inc, "r", encoding="utf-8") as f:
        c = f.read().rstrip("\n")
    if hudshim_inc:
        with open(hudshim_inc, "r", encoding="utf-8") as f:
            h = f.read().rstrip("\n")
    else:
        h = 'HUDSHIM_SHA=""\nHUDSHIM_DLT_SHA=""\nHUDSHIM_REAL=/rw_data/om/mm/libdlt.real.so'

    def sub(old, new, why):
        nonlocal s
        n = s.count(old)
        if n != 1:
            sys.exit(f"substitution '{why}': found {n} occurrences (expected 1)")
        s = s.replace(old, new)

    sub("@@PATCH_INC@@", p, "patch blobs")
    sub("@@CPAAC_INC@@", c, "cpaac inc")
    sub("@@HUDSHIM_INC@@", h, "hudshim inc")
    sub("SSID=Ioniq5-CarPlay; PSK=change-me-carplay", f"SSID={ssid}; PSK={psk}", "top SSID/PSK")
    sub("AP_PSK=ChangeMe-OwnerPSK", f"AP_PSK={psk}", "AP_PSK default")
    sub("AP_SSID=IONIQ5-OWNER", f"AP_SSID={ssid}", "AP_SSID default")

    with open(out, "w", encoding="utf-8") as f:
        f.write(s)
    print(f"wrote {out} ({len(s)} bytes)")


if __name__ == "__main__":
    main()
