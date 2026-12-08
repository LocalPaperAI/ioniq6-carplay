#!/usr/bin/env python3
"""Build the vbtd-51 SPP receive-tap patch and the octal blobs the car script writes.

Usage: python3 -I mkpatch.py <stock vbtd-51> <out patched file> <out blobs.sh>

Patches (vbtd-51 .text has VA == file offset, checked below):
  0x490ec0  VBTSppReceivedDataCfm -> `ret` (it is already a no-op for real events), cave follows
  0x490ec1  cave.s, linked at that address
  0x7864e0  BrcmSpp_uipc_cback: `push r15; push r14; push r13` -> `jmp cave; nop`
  0x7824ee  BrcmSppRxOpenEvt: `call UIPC_Open_Client` -> `call open_kick`
"""
import glob
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile


def find_tool(env_var, name):
    override = os.environ.get(env_var)
    if override:
        return override
    # Prefer Homebrew LLVM over macOS /usr/bin/clang (Apple clang cannot target x86_64-linux-gnu ELF).
    for pattern in (
        f"/opt/homebrew/opt/llvm/bin/{name}",
        f"/opt/homebrew/opt/llvm@*/bin/{name}",
        f"/usr/local/opt/llvm/bin/{name}",
        f"/usr/local/opt/llvm@*/bin/{name}",
    ):
        matches = sorted(glob.glob(pattern), reverse=True)
        if matches:
            return matches[0]
    found = shutil.which(name)
    if found:
        return found
    sys.exit(f"missing tool '{name}' (install llvm or set {env_var})")


CLANG = find_tool("CLANG", "clang")
OBJCOPY = find_tool("OBJCOPY", "llvm-objcopy")
NM = find_tool("NM", "llvm-nm")
ZIG = os.environ.get("ZIG", "zig")


STOCK_SHA = "55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0"
TEXT_VA, TEXT_OFF = 0x325F40, 0x325F40
RDCFM, CAVE, CAVE_ROOM = 0x490EC0, 0x490EC1, 853 - 1
HOOK, HOOK_ORIG = 0x7864E0, bytes.fromhex("415741564155")
RDCFM_ORIG0 = 0x41  # push r13 (first byte of the stub's prologue)
OPEN_CALL, UIPC_OPEN = 0x7824EE, 0x922880


def rel32(src, dst):
    return (dst - (src + 5)).to_bytes(4, "little", signed=True)


def build_cave(src):
    """macOS port: clang assembles, lld links; absolute call/jmp operands become
    5-byte placeholders whose rel32 is patched in afterwards."""
    text = open(src).read()
    sets = dict(re.findall(r'^\s*\.set\s+(\w+)\s*,\s*(0x[0-9a-fA-F]+|\d+)', text, re.M))
    rels = []
    out = []
    for line in text.splitlines():
        m = re.match(r'^(\s*)(call|jmp)\s+(\w+)\s*(?:#.*)?$', line)
        if m and m.group(3) in sets:
            op = 0xE8 if m.group(2) == "call" else 0xE9
            lab = "cprel%d" % len(rels)
            out.append("%s%s:" % (m.group(1), lab))
            out.append("%s.byte 0x%02X" % (m.group(1), op))
            out.append("%s.zero 4" % m.group(1))
            rels.append((lab, int(sets[m.group(3)], 0)))
        else:
            out.append(line)
    with tempfile.TemporaryDirectory() as d:
        src2 = os.path.join(d, "cave_mac.s")
        with open(src2, "w", encoding="utf-8") as f:
            f.write("\n".join(out) + "\n")
        obj, obj1, elf, binp = (os.path.join(d, n) for n in ("c.o", "c1.o", "c.elf", "c.bin"))
        subprocess.run([CLANG, "-target", "x86_64-linux-gnu", "-c", "-o", obj, src2], check=True)
        subprocess.run([OBJCOPY, "--set-section-alignment", ".text=1", obj, obj1], check=True)
        subprocess.run([ZIG, "ld.lld", "--section-start=.text=0x%x" % CAVE, "-e", "_start", "-o", elf, obj1], check=True)
        nm = subprocess.run([NM, elf], check=True, capture_output=True, text=True).stdout
        syms = {p[2]: int(p[0], 16) for p in (l.split() for l in nm.splitlines()) if len(p) == 3}
        subprocess.run([OBJCOPY, "-O", "binary", "-j", ".text", elf, binp], check=True)
        cave = bytearray(open(binp, "rb").read())
    for lab, tgt in rels:
        a = syms.pop(lab)
        off = a - CAVE
        cave[off + 1:off + 5] = ((tgt - (a + 5)) & 0xFFFFFFFF).to_bytes(4, "little")
    return bytes(cave), syms


def octal(b):
    return "".join(f"\\{x:03o}" for x in b)


def main():
    stock, out, blobs = sys.argv[1:4]
    data = bytearray(open(stock, "rb").read())
    sha = hashlib.sha256(data).hexdigest()
    if sha != STOCK_SHA:
        sys.exit(f"stock sha mismatch: {sha}")
    if TEXT_VA != TEXT_OFF:
        sys.exit("text VA != file offset")
    if data[HOOK:HOOK + 6] != HOOK_ORIG:
        sys.exit(f"hook site not stock: {data[HOOK:HOOK + 6].hex()}")
    if data[RDCFM] != RDCFM_ORIG0:
        sys.exit(f"stub site not stock: {data[RDCFM]:02x}")
    open_orig = b"\xe8" + rel32(OPEN_CALL, UIPC_OPEN)
    if data[OPEN_CALL:OPEN_CALL + 5] != open_orig:
        sys.exit(f"open call site not stock: {data[OPEN_CALL:OPEN_CALL + 5].hex()}")

    cave, syms = build_cave(os.path.join(os.path.dirname(os.path.abspath(__file__)), "cave.s"))
    if len(cave) > CAVE_ROOM:
        sys.exit(f"cave {len(cave)} > room {CAVE_ROOM}")
    if syms.get("_start") != CAVE:
        sys.exit(f"_start linked at {syms.get('_start')}, expected {CAVE:#x}")
    kick = syms["open_kick"]

    patches = [
        (RDCFM, b"\xc3" + cave),
        (HOOK, b"\xe9" + rel32(HOOK, CAVE) + b"\x90"),
        (OPEN_CALL, b"\xe8" + rel32(OPEN_CALL, kick)),
    ]
    for off, b in patches:
        data[off:off + len(b)] = b
    open(out, "wb").write(data)
    psha = hashlib.sha256(data).hexdigest()

    with open(blobs, "w") as f:
        f.write("# generated by patch/mkpatch.py - do not edit\n")
        f.write(f"VBTD_STOCK_SHA={STOCK_SHA}\nVBTD_PATCHED_SHA={psha}\nVBTD_NPATCH={len(patches)}\n")
        for i, (off, b) in enumerate(patches):
            f.write(f"VBTD_P{i}_OFF={off}\nVBTD_P{i}_LEN={len(b)}\nVBTD_P{i}_HEX='{octal(b)}'\n")
    print(f"cave {len(cave)} bytes at 0x{CAVE:x}, open_kick at 0x{kick:x}; patched sha {psha}")


main()
