#!/usr/bin/env python3
"""Generate iap2_bridge.sh from the share's template with the local build's values.

Usage: gen_iap2_bridge.py TEMPLATE PATCH_INC CPAAC_INC OUT SSID PSK
Every substitution is asserted, so a template change cannot silently produce a broken script.
"""
import sys
import re

tpl, patch_inc, cpaac_inc, out, ssid, psk = sys.argv[1:7]
s = open(tpl).read()
p = open(patch_inc).read().rstrip("\n")
c = open(cpaac_inc).read().rstrip("\n")


def sub(old, new, why):
    global s
    n = s.count(old)
    if n != 1:
        sys.exit(f"substitution '{why}': found {n} occurrences (expected 1)")
    s = s.replace(old, new)


sub("@@PATCH_INC@@", p, "patch blobs")
sub("@@CPAAC_INC@@", c, "cpaac inc")

# --- vbtd target: /tmp/vbtd is a copy on some builds and a symlink to /app/bin/vbtd-51 on others.
sub(
    "VBTD=/app/bin/vbtd-51\n",
    "VBTD=/app/bin/vbtd-51\n"
    "if [ -L /tmp/vbtd ]; then _t=$(readlink -f /tmp/vbtd 2>/dev/null || readlink /tmp/vbtd); [ -n \"$_t\" ] && VBTD=$_t\n"
    "elif [ -f /tmp/vbtd ]; then VBTD=/tmp/vbtd; fi\n",
    "vbtd dynamic target",
)
sub(
    '  tgt=$(readlink /tmp/vbtd 2>/dev/null)\n'
    '  if [ "$tgt" != "$VBTD" ]; then L "vbtd runs $tgt, this build only knows $VBTD - ABORT"; return 1; fi\n',
    '  tgt=$(readlink -f /tmp/vbtd 2>/dev/null || echo /tmp/vbtd)\n'
    '  [ "$tgt" = "$VBTD" ] || L "vbtd image is $tgt (expected $VBTD) - continuing to the sha gate"\n',
    "vbtd target check",
)


# --- vbtd install: the bind mount is invisible to the service on this unit (private mount ns);
#     install the patched binary as a real file at /tmp/vbtd instead.
NEW_UNBIND = r"""unbind_vbtd(){
  n=0; while umount -l /app/bin/vbtd-51 2>/dev/null; do n=$((n+1)); [ "$n" -ge 12 ] && break; done
  [ "$n" -gt 0 ] && L "unbound $n legacy vbtd mount(s)"
  if [ -L /tmp/vbtd ]; then :; else
    rm -f /tmp/vbtd && ln -s /app/bin/vbtd-51 /tmp/vbtd 2>/dev/null && L "restored /tmp/vbtd -> /app/bin/vbtd-51" || L "restore of /tmp/vbtd symlink FAILED"
  fi
}"""

NEW_PATCH = r"""patch_vbtd(){
  stock=/app/bin/vbtd-51
  if [ -L /tmp/vbtd ]; then t=$(readlink -f /tmp/vbtd 2>/dev/null); [ -n "$t" ] && stock=$t; fi
  s=$(sha "$stock"); [ "$s" = "$VBTD_STOCK_SHA" ] || { L "stock vbtd not stock ($stock sha $s) - ABORT"; return 1; }
  how=reused
  if [ "$(sha "$B/vbtd-51.patched")" != "$VBTD_PATCHED_SHA" ]; then
    how=built
    cp "$stock" "$B/vbtd-51.patched" || { L "copy vbtd failed"; return 1; }
    i=0
    while [ "$i" -lt "$VBTD_NPATCH" ]; do
      eval "off=\$VBTD_P${i}_OFF; len=\$VBTD_P${i}_LEN; hex=\$VBTD_P${i}_HEX"
      printf "$hex" | dd of="$B/vbtd-51.patched" bs=1 seek="$off" count="$len" conv=notrunc 2>/dev/null
      i=$((i+1))
    done
    s=$(sha "$B/vbtd-51.patched"); [ "$s" = "$VBTD_PATCHED_SHA" ] || { L "patched vbtd sha mismatch ($s) - ABORT"; return 1; }
  fi
  L "patched vbtd $how ($B, sha ok)"
  # install as a real file: a bind mount is not visible to the service (private mount namespace)
  if [ -L /tmp/vbtd ] || [ ! -f /tmp/vbtd ] || [ "$(sha /tmp/vbtd)" != "$VBTD_PATCHED_SHA" ]; then
    cp "$B/vbtd-51.patched" /tmp/vbtd.new && chmod 755 /tmp/vbtd.new || { L "copy to /tmp/vbtd failed"; return 1; }
    chsmack -e App::bluetooth /tmp/vbtd.new 2>/dev/null; chsmack -a '_' /tmp/vbtd.new 2>/dev/null
    mv -f /tmp/vbtd.new /tmp/vbtd || { L "mv /tmp/vbtd failed"; return 1; }
    L "installed patched vbtd at /tmp/vbtd (real file)"
  fi
  return 0
}"""
def replace_func(src, name, repl):
    """Replace one function definition by matching its braces (a one-line body must not
    swallow the next function)."""
    m = re.search(r'(?m)^' + re.escape(name) + r'\(\)\{', src)
    if not m:
        sys.exit(f'function {name} not found')
    i = src.index('{', m.start())
    depth = 0
    j = i
    while j < len(src):
        if src[j] == '{':
            depth += 1
        elif src[j] == '}':
            depth -= 1
            if depth == 0:
                break
        j += 1
    if depth != 0:
        sys.exit(f'function {name}: unbalanced braces')
    return src[:m.start()] + repl + src[j+1:]

s = replace_func(s, 'unbind_vbtd', NEW_UNBIND)
s = replace_func(s, 'patch_vbtd', NEW_PATCH)
if 'installed patched vbtd at /tmp/vbtd' not in s or 'restored /tmp/vbtd' not in s:
    sys.exit('vbtd function replacement failed')

# --- AP identity defaults (used when no running AP / /etc/owner is present)
sub("SSID=Ioniq5-CarPlay; PSK=change-me-carplay", f"SSID={ssid}; PSK={psk}", "top SSID/PSK")
sub("AP_PSK=ChangeMe-OwnerPSK", f"AP_PSK={psk}", "AP_PSK default")
sub("AP_SSID=IONIQ5-OWNER", f"AP_SSID={ssid}", "AP_SSID default")

open(out, "w").write(s)
print(f"wrote {out} ({len(s)} bytes)")
