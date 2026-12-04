#!/usr/bin/env python3
"""Assemble the USB deploy payload for the owner menu from mod.py's output.

Reproducible generator: runs mod.py against the firmware rootfs, then swaps the three QML files
and the icon into the proven deploy wrapper (bootstrap/detach, stage, apply in-place-or-bind,
persist, restart, verify). It also:
  - retargets the icon URL from the VM bind path to the car's persistent /rw_data/om,
  - drops the old Rooted-page proof baking (no @RL@ markers any more),
  - labels /rw_data/om world-readable (chsmack '*') so the GUI app (App::home) can read the icon
    and the Logs page can read the logs under enforced Smack.

Usage:  python3 -I build_deploy.py            # writes deploy_menu.sh
"""
import re, os, sys, base64, hashlib, subprocess, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
# Self-contained: the few stock firmware files this build reads live in the project itself
# (firmware-inputs/), so the build never reaches outside ~/ioniq5-mods. Override with $ROOTFS.
ROOTFS = os.environ.get("ROOTFS", os.path.join(HERE, "..", "firmware-inputs"))
TEMPLATE = os.path.join(HERE, "install_menu.sh.in")   # plain "run as root to install" wrapper
OUT = os.path.join(HERE, "deploy_menu.sh")
Q = "app/share/AppHomeScreen/qml_eco3.0"


def swap_heredoc(text, marker, body):
    pat = re.compile(r"(<<'" + re.escape(marker) + r"'\n).*?(\n" + re.escape(marker) + r"\n)", re.DOTALL)
    assert pat.search(text), "heredoc marker not found: " + marker
    return pat.sub(lambda m: m.group(1) + body.rstrip("\n") + m.group(2), text, count=1)


def main():
    tmp = tempfile.mkdtemp(prefix="ownermenu-")
    subprocess.run([sys.executable, "-I", os.path.join(HERE, "mod.py"), ROOTFS, tmp], check=True)
    qdir = os.path.join(tmp, "root", Q)
    page = open(os.path.join(qdir, "component/QMenuPageNoDrag.qml")).read()
    item = open(os.path.join(qdir, "component/QMenuItemNoDragComp.qml")).read()
    home = open(os.path.join(qdir, "HomeScreen/QHMI_HomeScreenMain_Advanced.qml")).read()
    icons = {n: open(os.path.join(tmp, "assets", n), "rb").read() for n in ("owner_99.png", "logs_99.png")}

    # the staged icons live at /rw_data/om on the car, not the VM's /usr/src/mods bind path
    for n in icons:
        home = home.replace("file:///usr/src/mods/owner-menu/assets/" + n, "file:///rw_data/om/" + n)
    assert "/usr/src/mods/owner-menu" not in home, "icon path not fully retargeted"
    assert "rootedPanel" not in home and "@RL" not in home, "stale Rooted/proof content in QML"

    t = open(TEMPLATE).read()
    t = swap_heredoc(t, "Q_QMenuPageNoDrag_qml", page)
    t = swap_heredoc(t, "Q_QMenuItemNoDragComp_qml", item)
    t = swap_heredoc(t, "Q_QHMI_HomeScreenMain_Advanced_qml", home)
    for n, marker in (("owner_99.png", "ICON_B64"), ("logs_99.png", "LOGS_B64")):
        b64 = base64.b64encode(icons[n]).decode()
        t = swap_heredoc(t, marker, "\n".join(b64[i:i + 76] for i in range(0, len(b64), 76)))

    # no Rooted page -> no proof to bake
    t = t.replace('bake_proof "$STAGE/QHMI_HomeScreenMain_Advanced.qml"; logf "OK   staged+baked"; return 0; }',
                  'logf "OK   staged"; return 0; }')
    assert "bake_proof \"$STAGE" not in t, "bake_proof call not removed"
    # strip the now-unused san()/bake_proof() definitions (dead code without a Rooted page)
    dead = re.compile(r"^san\(\)\{.*?\n(?:.*\n)*?  i=1; for v in .*?@RL\$i@.*?done; \}\n", re.MULTILINE)
    assert dead.search(t), "san/bake_proof block not matched"
    t = dead.sub("", t)
    assert "@RL" not in t and "bake_proof" not in t, "stale proof helpers remain"

    # make /rw_data/om readable by App::home (icon + Logs page) under enforced Smack
    old = 'stage_files(){ mkdir -p "$STAGE" "${ROOT}/rw_data/om" 2>/dev/null'
    new = (old + '\n  [ -z "$ROOT" ] && chsmack -a \'*\' "${ROOT}/rw_data/om" 2>/dev/null   '
                 '# App::home must read the icon and logs here')
    assert t.count(old) == 1
    t = t.replace(old, new)
    # label the icons themselves readable right after they are written
    t = t.replace('ICON_B64\n', 'ICON_B64\n  [ -z "$ROOT" ] && chsmack -a \'*\' "$ICONP" 2>/dev/null\n', 1)
    t = t.replace('LOGS_B64\n', 'LOGS_B64\n  [ -z "$ROOT" ] && chsmack -a \'*\' "$LOGSP" 2>/dev/null\n', 1)

    # ---- wire in the localhost helper service (om_svc), which the menu buttons call ----
    svc = open(os.path.join(HERE, "om_svc.sh")).read()
    assert "OM_SVC_EOF" not in svc, "delimiter collision in om_svc.sh"
    svc_block = ("  cat > \"${ROOT}/rw_data/om/om_svc.sh\" <<'OM_SVC_EOF'\n"
                 + svc.rstrip("\n") + "\nOM_SVC_EOF\n"
                 "  chmod +x \"${ROOT}/rw_data/om/om_svc.sh\" 2>/dev/null\n"
                 "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_svc.sh\" 2>/dev/null\n")
    anchor = '  logf "OK   staged"; return 0; }'
    assert t.count(anchor) == 1
    t = t.replace(anchor, svc_block + anchor)

    # ---- wire in om_ssh.sh + the static dropbear binary (Connectivity / SSH-AP button) ----
    ssh_sh = open(os.path.join(HERE, "om_ssh.sh")).read()
    assert "OM_SSH_EOF" not in ssh_sh, "delimiter collision in om_ssh.sh"
    assert "AUTHKEY='@PUBKEY@'" not in ssh_sh, "om_ssh.sh still has the public-key placeholder — bake the key first"
    dbbin = open(os.path.join(HERE, "dropbearmulti"), "rb").read()
    db_b64 = base64.b64encode(dbbin).decode()
    db_wrapped = "\n".join(db_b64[i:i + 76] for i in range(0, len(db_b64), 76))
    ssh_block = ("  cat > \"${ROOT}/rw_data/om/om_ssh.sh\" <<'OM_SSH_EOF'\n"
                 + ssh_sh.rstrip("\n") + "\nOM_SSH_EOF\n"
                 "  chmod +x \"${ROOT}/rw_data/om/om_ssh.sh\" 2>/dev/null\n"
                 "  base64 -d > \"${ROOT}/rw_data/om/dropbearmulti\" <<'DBMULTI_EOF'\n"
                 + db_wrapped + "\nDBMULTI_EOF\n"
                 "  chmod +x \"${ROOT}/rw_data/om/dropbearmulti\" 2>/dev/null\n"
                 "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_ssh.sh\" \"${ROOT}/rw_data/om/dropbearmulti\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, ssh_block + anchor)

    # ---- wire in the wireless CarPlay bridge (iap2-bridge baseline staged in trip/) ----
    # /rw_data/om/iap2/{iap2_bridge.sh,iap2bt,libcpaac.so}; the WIRELESS CARPLAY card calls it via
    # /carplay. libcpaac.so is the media-audio shim: the bridge finds it beside the script
    # ($(dirname $0)/libcpaac.so) and binds it over the framework so music/Siri/calls get audio.
    # (Replaces om_carplay.sh, the native-path experiment that cannot work on this SKU.)
    br_sh = open(os.path.join(HERE, "trip", "iap2_bridge.sh")).read()
    br_bin = open(os.path.join(HERE, "trip", "iap2bt"), "rb").read()
    cp_bin = open(os.path.join(HERE, "trip", "libcpaac.so"), "rb").read()
    assert "OM_IAP2_EOF" not in br_sh, "delimiter collision in iap2_bridge.sh"
    assert br_bin[:4] == b"\x7fELF", "trip/iap2bt is not an ELF"
    assert cp_bin[:4] == b"\x7fELF", "trip/libcpaac.so is not an ELF"
    br_sha = hashlib.sha256(br_bin).hexdigest()
    cp_sha = hashlib.sha256(cp_bin).hexdigest()
    assert ("CPAAC_SHA=" + cp_sha) in br_sh, \
        "trip/libcpaac.so does not match the CPAAC_SHA baked into trip/iap2_bridge.sh (re-run make_trip)"
    br_b64 = base64.b64encode(br_bin).decode()
    br_wrapped = "\n".join(br_b64[i:i + 76] for i in range(0, len(br_b64), 76))
    cp_b64 = base64.b64encode(cp_bin).decode()
    cp_wrapped = "\n".join(cp_b64[i:i + 76] for i in range(0, len(cp_b64), 76))
    br_block = ("  mkdir -p \"${ROOT}/rw_data/om/iap2\" 2>/dev/null\n"
                "  cat > \"${ROOT}/rw_data/om/iap2/iap2_bridge.sh\" <<'OM_IAP2_EOF'\n"
                + br_sh.rstrip("\n") + "\nOM_IAP2_EOF\n"
                "  base64 -d > \"${ROOT}/rw_data/om/iap2/iap2bt\" <<'IAP2BT_EOF'\n"
                + br_wrapped + "\nIAP2BT_EOF\n"
                "  base64 -d > \"${ROOT}/rw_data/om/iap2/libcpaac.so\" <<'CPAAC_SO_EOF'\n"
                + cp_wrapped + "\nCPAAC_SO_EOF\n"
                "  chmod 755 \"${ROOT}/rw_data/om/iap2/iap2_bridge.sh\" \"${ROOT}/rw_data/om/iap2/iap2bt\" \"${ROOT}/rw_data/om/iap2/libcpaac.so\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/iap2\" \"${ROOT}/rw_data/om/iap2/iap2_bridge.sh\" \"${ROOT}/rw_data/om/iap2/iap2bt\" \"${ROOT}/rw_data/om/iap2/libcpaac.so\" 2>/dev/null\n"
                "  if [ \"$(sha256sum \"${ROOT}/rw_data/om/iap2/iap2bt\" 2>/dev/null | cut -c1-64)\" = \"" + br_sha + "\" ]; "
                "then logf \"OK   wireless CarPlay bridge installed (iap2bt " + br_sha[:16] + ")\"; "
                "else logf \"WARN wireless CarPlay bridge: iap2bt sha mismatch\"; fi\n"
                "  if [ \"$(sha256sum \"${ROOT}/rw_data/om/iap2/libcpaac.so\" 2>/dev/null | cut -c1-64)\" = \"" + cp_sha + "\" ]; "
                "then logf \"OK   wireless media-audio shim installed (libcpaac.so " + cp_sha[:16] + ")\"; "
                "else logf \"WARN wireless media-audio shim: libcpaac.so sha mismatch\"; fi\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, br_block + anchor)

    # ---- wire in om_popup.sh (on-screen system pop-ups; om_svc /popup) ----
    pp_sh = open(os.path.join(HERE, "om_popup.sh")).read()
    assert "OM_PP_EOF" not in pp_sh, "delimiter collision in om_popup.sh"
    pp_block = ("  cat > \"${ROOT}/rw_data/om/om_popup.sh\" <<'OM_PP_EOF'\n"
                + pp_sh.rstrip("\n") + "\nOM_PP_EOF\n"
                "  chmod +x \"${ROOT}/rw_data/om/om_popup.sh\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_popup.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, pp_block + anchor)

    # ---- wire in om_starkey.sh (the star button: Owner page or pre-conditioning; om_svc /starkey) ----
    sk_sh = open(os.path.join(HERE, "om_starkey.sh")).read()
    assert "OM_SK_EOF" not in sk_sh, "delimiter collision in om_starkey.sh"
    sk_block = ("  cat > \"${ROOT}/rw_data/om/om_starkey.sh\" <<'OM_SK_EOF'\n"
                + sk_sh.rstrip("\n") + "\nOM_SK_EOF\n"
                "  chmod +x \"${ROOT}/rw_data/om/om_starkey.sh\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_starkey.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, sk_block + anchor)

    # ---- wire in om_precond.sh (Start / Stop: manual pre-conditioning, the nav-to-charger request) ----
    pc_sh = open(os.path.join(HERE, "om_precond.sh")).read()
    assert "OM_PC_EOF" not in pc_sh, "delimiter collision in om_precond.sh"
    pc_block = ("  cat > \"${ROOT}/rw_data/om/om_precond.sh.new\" <<'OM_PC_EOF'\n"
                + pc_sh.rstrip("\n") + "\nOM_PC_EOF\n"
                "  mv -f \"${ROOT}/rw_data/om/om_precond.sh.new\" \"${ROOT}/rw_data/om/om_precond.sh\"\n"
                "  chmod +x \"${ROOT}/rw_data/om/om_precond.sh\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_precond.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, pc_block + anchor)

    # ---- wire in om_canlog.sh (Diagnostics card: CAN logging switch, from the DLT offline trace) ----
    cl_sh = open(os.path.join(HERE, "om_canlog.sh")).read()
    assert "OM_CL_EOF" not in cl_sh, "delimiter collision in om_canlog.sh"
    # written beside and renamed over, so a logging session running the old copy keeps its own file
    cl_block = ("  cat > \"${ROOT}/rw_data/om/om_canlog.sh.new\" <<'OM_CL_EOF'\n"
                + cl_sh.rstrip("\n") + "\nOM_CL_EOF\n"
                "  mv -f \"${ROOT}/rw_data/om/om_canlog.sh.new\" \"${ROOT}/rw_data/om/om_canlog.sh\"\n"
                "  chmod +x \"${ROOT}/rw_data/om/om_canlog.sh\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_canlog.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, cl_block + anchor)

    # ---- wire in om_camrec.sh (360/RVC camera discovery + H.264 record) ----
    cam_sh = open(os.path.join(HERE, "om_camrec.sh")).read()
    assert "OM_CAM_EOF" not in cam_sh, "delimiter collision in om_camrec.sh"
    cam_block = ("  cat > \"${ROOT}/rw_data/om/om_camrec.sh\" <<'OM_CAM_EOF'\n"
                 + cam_sh.rstrip("\n") + "\nOM_CAM_EOF\n"
                 "  chmod +x \"${ROOT}/rw_data/om/om_camrec.sh\" 2>/dev/null\n"
                 "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_camrec.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, cam_block + anchor)

    # ---- wire in om_fastconfirm.sh (toggle the startup Confirm screen instant <-> stock 10s) ----
    fc_sh = open(os.path.join(HERE, "om_fastconfirm.sh")).read()
    assert "OM_FC_EOF" not in fc_sh, "delimiter collision in om_fastconfirm.sh"
    fc_block = ("  cat > \"${ROOT}/rw_data/om/om_fastconfirm.sh\" <<'OM_FC_EOF'\n"
                + fc_sh.rstrip("\n") + "\nOM_FC_EOF\n"
                "  chmod +x \"${ROOT}/rw_data/om/om_fastconfirm.sh\" 2>/dev/null\n"
                "  [ -z \"$ROOT\" ] && chsmack -a '*' \"${ROOT}/rw_data/om/om_fastconfirm.sh\" 2>/dev/null\n")
    assert t.count(anchor) == 1
    t = t.replace(anchor, fc_block + anchor)

    # start the service this session (works even when the rootfs is only bind-mounted)
    startsvc = ("start_svc(){ [ -n \"$ROOT\" ] && return 0\n"
                "  if grep -qi '0100007F:2243' /proc/net/tcp 2>/dev/null; then\n"
                "    sh /rw_data/om/om_svc.sh helpers >/dev/null 2>&1   # the running listener serves the new endpoints\n"
                "    logf \"om_svc already listening - helpers refreshed\"; return 0; fi\n"
                "  SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid\n"
                "  \"$SS\" sh /rw_data/om/om_svc.sh </dev/null >/dev/null 2>&1 &\n"
                "  logf \"OK   om_svc started (127.0.0.1:8771)\"; }\n")
    assert t.count("do_common(){ stage_files") == 1
    t = t.replace("do_common(){ stage_files", startsvc + "do_common(){ stage_files")
    assert t.count("apply_menu; install_persistence; v=$(verify);") == 1
    t = t.replace("apply_menu; install_persistence; v=$(verify);",
                  "apply_menu; install_persistence; start_svc; v=$(verify);")

    # the small localhost helper service, made a persistent systemd unit (the menu itself stays
    # session-only via bind-mount). Injected at the installer's @OM_SVC_UNIT@ marker.
    svc_unit = ('  printf "%s\\n" "[Unit]" "Description=owner-menu helper service" "After=multi-user.target" '
                '"[Service]" "ExecStart=/bin/sh /rw_data/om/om_svc.sh" "Restart=always" "[Install]" '
                '"WantedBy=multi-user.target" > "${ROOT}/etc/systemd/system/om-svc.service"\n'
                '  ln -sf ../om-svc.service "${ROOT}/etc/systemd/system/multi-user.target.wants/om-svc.service"\n')
    # wireless CarPlay "start at boot": a oneshot ordered BEFORE the launcher (AppProjection) and
    # vbtd, so both start with the bridge's shim / patched vbtd already bound and the phone is never
    # dropped by a restart. It does nothing unless the menu's Start at boot flag is set
    # (/rw_data/om/iap2/autostart); it backgrounds the rest (`bootrun`), RemainAfterExit keeps that
    # alive. Only enabled here - it runs at the next boot, never mid-session. After smack-setup: that
    # sets onlycap / permissive mode / relabels while it runs, and started alongside this unit (VM,
    # 2026-11-28: a file create allowed at 7.4 s was refused 0.7 s later, so the early vbtd step
    # failed). The unit inherits systemd's label `_`, the one every proven start runs under; no
    # SmackProcessLabel= (refused once onlycap is set: status 237/SMACK_PROCESS_LABEL).
    svc_unit += ('  printf "%s\\n" "[Unit]" "Description=owner-menu: wireless CarPlay start at boot" '
                 '"RequiresMountsFor=/rw_data" "After=smack-setup.service smack.service" '
                 '"Before=ApplicationLauncher.service vbtd.service" '
                 '"[Service]" "Type=oneshot" "RemainAfterExit=yes" "TimeoutStartSec=20" '
                 '"ExecStart=/bin/sh /rw_data/om/iap2/iap2_bridge.sh boot" "[Install]" '
                 '"WantedBy=multi-user.target" > "${ROOT}/etc/systemd/system/om-iap2-boot.service"\n'
                 '  ln -sf ../om-iap2-boot.service "${ROOT}/etc/systemd/system/multi-user.target.wants/om-iap2-boot.service"\n')
    assert t.count("  # @OM_SVC_UNIT@\n") == 1
    t = t.replace("  # @OM_SVC_UNIT@\n", svc_unit)
    old_rm = 'rm -f "${ROOT}/etc/systemd/system/om-svc.service" "${ROOT}/etc/systemd/system/multi-user.target.wants/om-svc.service"'
    assert t.count(old_rm) == 1
    t = t.replace(old_rm, old_rm + ' "${ROOT}/etc/systemd/system/om-iap2-boot.service" '
                  '"${ROOT}/etc/systemd/system/multi-user.target.wants/om-iap2-boot.service"')

    open(OUT, "w").write(t)
    os.chmod(OUT, 0o755)
    print("wrote", OUT, "(%d bytes)" % len(t))


if __name__ == "__main__":
    main()
