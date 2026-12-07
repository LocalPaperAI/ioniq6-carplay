#!/bin/sh
# om_svc.sh - localhost helper service for the owner menu (runs as root via systemd).
# Owner-authorized testing of your OWN rooted Ioniq 5. The menu's QML runs as App::home and
# cannot touch /dev/ttyS1 or the system bus; it reaches this service over 127.0.0.1 (label-free)
# with XMLHttpRequest. This service does the privileged work and writes results to /rw_data/om,
# which the Logs page then shows. No USB needed after the menu is installed.
#
# Endpoints (GET):
#   /precond?on=1|0    manual battery pre-conditioning start / cancel (om_precond.sh: the request the
#                      navigation makes when it routes to a fast charger, no destination needed).
#   /canlog?on=1|0     CAN logging on/off (om_canlog.sh: DLT offline trace -> /rw_data/om/can/*.txt,
#                      summary in can-log.log); /canlog?mark=<word> stamps a menu action into it.
#   /ssh?on=1|0        root SSH over Wi-Fi (om_ssh.sh): on the wireless CarPlay network when it is up,
#                      else on its own AP; CarPlay on/off below hands the radio over (release/reclaim).
#   /status            write a status line.
#   /camrec[?shots=N]  find the camera input + N stills, one every 15 s (om_camrec.sh: camera.log, cam/).
#   /popup?b64=<base64 of "title\ntext">[&ms=6000]
#                      on-screen system pop-up (om_popup.sh: NotificationManager on the session bus).
#   /starkey?mode=owner|precond|off
#                      what the star button does too: open the Owner page, or start / stop battery
#                      pre-conditioning with a pop-up (om_starkey.sh: one watcher, one mode at a time);
#   /starkey?wait=N    the home screen's wait: replies "<press count> <s since the last press>" once the
#                      count is not N (else after ~24 s); N=-1 replies at once.
#   /carplay?on=1|0, ?status=1, ?autostart=1|0
#                      wireless CarPlay bridge (/rw_data/om/iap2): start / stop / status capture, and
#                      "start at boot" (flag file /rw_data/om/iap2/autostart, read at boot by the
#                      unit om-iap2-boot.service = iap2_bridge.sh boot, before AppProjection + vbtd).
# Everything is logged under /rw_data/om and labelled '*' so App::home can read it.
set -u
PORT="${OM_PORT:-8771}"
OM=/rw_data/om
mkdir -p "$OM" 2>/dev/null
chsmack -a '*' "$OM" 2>/dev/null
SOCAT=socat; [ -x /usr/bin/socat ] && SOCAT=/usr/bin/socat

# ---- retire the earlier CAN experiments: the pre-conditioning test + 2 s heartbeat (now om_precond.sh),
#      the dbus-monitor capture/self-test (micom never forwards raw CAN on dbus) and the Favorite-button
#      watcher. Stop what may still run and remove their files. ----
fk=$(cat "$OM/.favkey.pgid" 2>/dev/null)   # a stale id after a reboot may belong to anything: check it is ours
[ -n "$fk" ] && grep -q om_favkey "/proc/$fk/cmdline" 2>/dev/null && kill -TERM "-$fk" 2>/dev/null
EAVT=/etc/dbus-1/system.d/com.lge.car.micom.conf
if mountpoint -q "$EAVT" 2>/dev/null; then
  umount "$EAVT" 2>/dev/null || umount -l "$EAVT" 2>/dev/null
  dbus-send --system --type=method_call --dest=org.freedesktop.DBus / org.freedesktop.DBus.ReloadConfig >/dev/null 2>&1
fi
rm -f "$OM/.precond_on" "$OM/.favkey.pgid" "$OM/om_favkey.sh" "$OM/om_prectest.sh" "$OM/om_capture.sh" \
      "$OM/om_canselftest.sh" "$OM/om_eav.sh" "$OM/om_canfmt.awk" "$OM/micom-eav.conf" 2>/dev/null

# The helpers below are written beside and renamed over: a menu install that runs from om_runfile.sh
# refreshes them (`om_svc.sh helpers`) while that runner still reads its own copy.

# ---- helper: the pop-up when a script started from the menu has finished. It shows the script's
#      RESULT: line, else its last line of output; nothing when the script showed a pop-up of its own
#      while it ran (popup.log written since it started). ----
cat > "$OM/om_done.sh.new" <<'DONE'
#!/bin/sh
# om_done.sh <name> <exit code> <log> <start, epoch s>
set -u
OM=/rw_data/om
n=$1; rc=$2; log=$3; t0=$4
[ "$(stat -c %Y "$OM/popup.log" 2>/dev/null || echo 0)" -ge "$t0" ] && exit 0
s=$(grep -a "RESULT:" "$log" 2>/dev/null | tail -n 1 | sed 's/.*RESULT: *//')
[ -n "$s" ] || s=$(grep -a -v '^\[exit ' "$log" 2>/dev/null | grep -a '[^[:space:]]' | tail -n 1 | sed 's/^\[[^]]*\] *//')
if [ "$rc" = 0 ]; then t="$n - finished"; else t="$n - FAILED (exit $rc)"; fi
sleep 2   # a pop-up sent while the screen switches is never drawn
OM_POPUP_WAIT=10 sh "$OM/om_popup.sh" "$t" "${s:-no output} - Owner > Logs: $(basename "$log")" 12000
DONE
mv -f "$OM/om_done.sh.new" "$OM/om_done.sh"; chmod +x "$OM/om_done.sh" 2>/dev/null

# ---- helper: run a script from the USB stick as root, output to a log the Logs page shows ----
cat > "$OM/om_runusb.sh.new" <<RUNUSB
#!/bin/sh
set -u
OM=$OM
US=""
# the stick mounts under /media/usb; prefer owner-run.sh, else the first .sh found
for m in \$(awk '\$2 ~ "^/media/usb"{print \$2}' /proc/mounts 2>/dev/null); do
  [ -f "\$m/owner-run.sh" ] && { US="\$m/owner-run.sh"; break; }
  s=\$(ls "\$m"/*.sh 2>/dev/null | head -1); [ -n "\$s" ] && { US="\$s"; break; }
done
ts=\$(date +%Y%m%d-%H%M%S 2>/dev/null); L="\$OM/usbscript-\$ts.log"; t0=\$(date +%s); rc=0
if [ -n "\$US" ]; then
  echo "[\$(date 2>/dev/null)] run \$US as uid \$(id -u)" > "\$L"
  sh "\$US" >> "\$L" 2>&1; rc=\$?; echo "[exit \$rc]" >> "\$L"
else
  echo "[\$(date 2>/dev/null)] no .sh on /media/usb (drop owner-run.sh on the stick)" > "\$L"; US=USB; rc=2
fi
chsmack -a '*' "\$OM" "\$L" 2>/dev/null; sync 2>/dev/null
sh "\$OM/om_done.sh" "\$(basename "\$US")" "\$rc" "\$L" "\$t0"
RUNUSB
mv -f "$OM/om_runusb.sh.new" "$OM/om_runusb.sh"; chmod +x "$OM/om_runusb.sh" 2>/dev/null

# ---- helper: export logs to a USB stick (remount rw if the automounter left it read-only). Runs
#      synchronously from the handler so the menu shows the result. With a file argument (one path
#      per line, relative to /rw_data/om) only those files go; without, everything om_files lists.
#      Subfolders (can/, cam/) are kept as subfolders on the stick. ----
cat > "$OM/om_files.sh" <<FILES
#!/bin/sh
# the exportable files: "<path relative to $OM> <bytes>", one per line, sorted
cd "$OM" 2>/dev/null || exit 0
for f in *.log *.txt *.status *.pcap *.mp4 can/*.txt cam/*.mp4 cam/*.jpg cam/*.txt; do [ -f "\$f" ] && echo "\$f \$(stat -c %s "\$f" 2>/dev/null || echo 0)"; done | sort
FILES
chmod +x "$OM/om_files.sh" 2>/dev/null
cat > "$OM/om_export.sh" <<EXPORT
#!/bin/sh
set -u
OM=$OM
SEL="\${1:-}"
EL="\$OM/export.log"
echo "[\$(date 2>/dev/null)] export start uid=\$(id -u) \${SEL:+(selected files)}" > "\$EL"
dest=""
for m in \$(awk '\$2 ~ "^/media/usb" || \$2 ~ "^/run/media" || \$2 ~ "^/mnt/usb" {print \$2}' /proc/mounts 2>/dev/null); do
  mount -o remount,rw "\$m" 2>/dev/null
  if ( : > "\$m/.om_wtest" ) 2>/dev/null; then
    rm -f "\$m/.om_wtest" 2>/dev/null; dest="\$m"; echo "writable USB: \$m" >> "\$EL"; break
  fi
  echo "USB not writable: \$m" >> "\$EL"
done
if [ -z "\$dest" ]; then
  echo "no writable USB mount found" >> "\$EL"
  echo "no USB stick - the logs stay on the head unit; insert a FAT/exFAT stick and Export again"
  exit 0
fi
d="\$dest/ioniq5-logs-\$(date +%Y%m%d-%H%M%S 2>/dev/null)"
mkdir -p "\$d" 2>/dev/null
if [ -n "\$SEL" ]; then tr -d '\r' < "\$SEL"; else sh "\$OM/om_files.sh" | cut -d' ' -f1; fi > "\$OM/.export.list"
n=0; bad=0; kb=0
while read -r f; do
  [ -n "\$f" ] || continue
  # only plain names, or one level under can/ or cam/ (the request comes from the menu, but check anyway)
  if ! printf '%s\n' "\$f" | grep -qE '^((can|cam)/)?[A-Za-z0-9][A-Za-z0-9._-]*\$' || [ ! -f "\$OM/\$f" ]; then
    echo "skipped: \$f" >> "\$EL"; bad=\$((bad+1)); continue
  fi
  case "\$f" in */*) mkdir -p "\$d/\${f%/*}" 2>/dev/null;; esac
  if cp "\$OM/\$f" "\$d/\$f" 2>>"\$EL"; then n=\$((n+1)); kb=\$((kb + \$(stat -c %s "\$OM/\$f" 2>/dev/null || echo 0) / 1024))
  else echo "copy FAILED: \$f (stick full?)" >> "\$EL"; bad=\$((bad+1)); fi
done < "\$OM/.export.list"
rm -f "\$OM/.export.list" "\$SEL" 2>/dev/null
sync 2>/dev/null
echo "copied \$n files (\$kb KB) to \$d, \$bad skipped/failed" >> "\$EL"
cp "\$EL" "\$d/" 2>/dev/null; sync 2>/dev/null
m=""; [ \$bad -gt 0 ] && m=", \$bad failed - see export.log"
sz="\$kb KB"; [ \$kb -ge 10240 ] && sz="\$((kb / 1024)) MB"
echo "exported \$n file(s), \$sz to USB (\${d#\$dest/})\$m"
EXPORT
chmod +x "$OM/om_export.sh" 2>/dev/null
# ---- helper: delete the files ticked on the Logs page (one path per line in the argument file,
#      checked like the export; the CAN capture that is being written is kept) ----
cat > "$OM/om_delete.sh" <<DELETE
#!/bin/sh
set -u
OM=$OM
SEL="\${1:-}"
[ -f "\$SEL" ] || { echo "nothing to delete"; exit 0; }
cur=""; [ "\$(sh "\$OM/om_canlog.sh" state 2>/dev/null)" = on ] && cur=\$(cat "\$OM/.canlog.cur" 2>/dev/null)
n=0; kept=0
for f in \$(tr -d '\r' < "\$SEL"); do
  printf '%s\n' "\$f" | grep -qE '^((can|cam)/)?[A-Za-z0-9][A-Za-z0-9._-]*\$' && [ -f "\$OM/\$f" ] || { kept=\$((kept+1)); continue; }
  [ "\$OM/\$f" = "\$cur" ] && { kept=\$((kept+1)); continue; }
  rm -f "\$OM/\$f" && n=\$((n+1))
done
rm -f "\$SEL"; sync 2>/dev/null
echo "[\$(date 2>/dev/null)] deleted \$n file(s) from the Logs page" >> "\$OM/om_svc.log"
m=""; [ \$kept -gt 0 ] && m=" (\$kept skipped: being written, missing or not allowed)"
echo "deleted \$n file(s) from the head unit\$m"
DELETE
chmod +x "$OM/om_delete.sh" 2>/dev/null

# ---- helper: run ANY file the user picked off the USB stick, as root. The stick is usually
#      mounted noexec (FAT), so copy the file to /rw_data/om/run (exec-capable) first, then exec
#      it directly (honours a #! shebang and runs ELF binaries); fall back to sh for odd cases. ----
cat > "$OM/om_runfile.sh.new" <<RUNFILE
#!/bin/sh
set -u
OM=$OM
F="\${1:-}"
rm -f "\$OM"/usbscript-*.log 2>/dev/null       # drop old per-run logs (clutter)
L="\$OM/usb-run.log"; t0=\$(date +%s); rc=0; base=\$(basename "\${F:-USB}")
{
  echo "[\$(date 2>/dev/null)] run: \$F  (uid \$(id -u))"
  D="\$OM/run"; mkdir -p "\$D" 2>/dev/null
  if [ -z "\$F" ] || [ ! -f "\$F" ]; then echo "file not found: \$F"; rc=2
  elif ! cp "\$F" "\$D/\$base" 2>/dev/null; then echo "copy to \$D failed"; rc=2
  else
    chmod +x "\$D/\$base" 2>/dev/null
    echo "--- exec \$base ---"
    "\$D/\$base"; rc=\$?
    if [ \$rc -eq 126 ] || [ \$rc -eq 127 ]; then
      echo "(direct exec rc=\$rc; retrying via sh)"; sh "\$D/\$base"; rc=\$?
    fi
  fi
  echo "[exit \$rc]"
} > "\$L" 2>&1
chsmack -a '*' "\$OM" "\$L" 2>/dev/null; sync 2>/dev/null
sh "\$OM/om_done.sh" "\$base" "\$rc" "\$L" "\$t0"
RUNFILE
mv -f "$OM/om_runfile.sh.new" "$OM/om_runfile.sh"; chmod +x "$OM/om_runfile.sh" 2>/dev/null

# ---- helper: the HTTP request handler (one per connection, via socat SYSTEM) ----
cat > "$OM/om_handler.sh" <<HANDLER
#!/bin/sh
set -u
OM=$OM
read method url junk 2>/dev/null   # "GET" "/path?query" "HTTP/1.1"
reply(){ printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n%s\n' "\$1"; }
case "\$url" in
  /precond*on=1*) reply "\$(sh "\$OM/om_precond.sh" start 2>&1 | tail -n 1)";;
  /precond*on=0*) reply "\$(sh "\$OM/om_precond.sh" stop 2>&1 | tail -n 1)";;
  /canlog*mark=*) w=\$(printf '%s' "\${url#*mark=}" | tr -cd 'A-Za-z0-9_.-' | cut -c1-40)
                  sh "\$OM/om_canlog.sh" mark "\$w" >/dev/null 2>&1; reply "marked \$w";;
  /canlog*on=1*) reply "\$(sh "\$OM/om_canlog.sh" on 2>&1 | tail -n 1)";;
  /canlog*on=0*) reply "\$(sh "\$OM/om_canlog.sh" off 2>&1 | tail -n 1)";;
  /ssh*on=1*) set -- \$(sh "\$OM/om_ssh.sh" where 2>/dev/null)
              setsid sh "\$OM/om_ssh.sh" start </dev/null >/dev/null 2>&1 & reply "SSH starting - join Wi-Fi '\${1:-?}', then: ssh -i key root@\${2:-?} (detail: Logs > om_ssh.log)";;
  /ssh*on=0*) setsid sh "\$OM/om_ssh.sh" stop </dev/null >/dev/null 2>&1 & reply "SSH stopping (a CarPlay network stays up)";;
  /carplay*) bs=\$OM/iap2/iap2_bridge.sh
             if [ ! -f "\$bs" ] || [ ! -f "\$OM/iap2/iap2bt" ]; then reply "wireless CarPlay bridge not installed - re-run the Owner menu deploy"
             else at=off; [ -f "\$OM/iap2/autostart" ] && at=ON
             case "\$url" in
               *state*) run=off; p=\$(cat /run/iap2bt/pid 2>/dev/null); [ -n "\$p" ] && kill -0 "\$p" 2>/dev/null && run=on
                        reply "autostart=\$at running=\$run";;
               *autostart=1*) : > "\$OM/iap2/autostart"; chsmack -a '*' "\$OM/iap2/autostart" 2>/dev/null; echo 0 > "\$OM/iap2/boot.trial"
                              reply "start at boot: ON - from the next boot the bridge is in place before Bluetooth starts (log: iap2-bridge-boot.log)";;
               *autostart=0*) rm -f "\$OM/iap2/autostart"; reply "start at boot: OFF (a running bridge keeps running until Stop or reboot)";;
               *on=1*) setsid sh -c "sh \$OM/om_ssh.sh release; sh \$bs on; sh \$OM/om_ssh.sh reclaim" </dev/null >/dev/null 2>&1 & reply "wireless CarPlay starting (~1-2 min): Bluetooth bridge + Wi-Fi AP, then connect the iPhone. Progress: Logs > iap2-bridge-on.log";;
               *on=0*) setsid sh -c "sh \$bs off; sh \$OM/om_ssh.sh reclaim" </dev/null >/dev/null 2>&1 & reply "wireless CarPlay stopping - back to stock (start at boot: \$at)";;
               *status*|*collect*) setsid sh "\$bs" status </dev/null >/dev/null 2>&1 & reply "capturing wireless CarPlay status - Logs > iap2-bridge-status.log (start at boot: \$at)";;
               *reconnect*) setsid sh "\$bs" reconnect </dev/null >/dev/null 2>&1 & reply "reconnecting wireless CarPlay - AppProjection + bridge restart, the iPhone reconnects on its own";;
               *) reply "unknown CarPlay request";;
             esac; fi;;
  /camrec*) if [ "\$(sh "\$OM/om_camrec.sh" state 2>/dev/null)" = on ]; then reply "camera stills already running - see Logs > camera.log"
            else n=1; case "\$url" in *shots=[0-9]*) n=\${url#*shots=}; n=\${n%%[!0-9]*};; esac
              setsid sh "\$OM/om_camrec.sh" "\$n" 15 </dev/null >/dev/null 2>&1 &
              if [ "\$n" -gt 1 ]; then reply "taking \$n stills, one every 15 s - Logs > cam/ shows them, camera.log says what was found"
              else reply "looking for cameras + one still (~1 min) - then Logs > camera.log and cam/still-*.jpg"; fi; fi;;
  /starkey*wait=*) w=\${url#*wait=}; w=\${w%%[!0-9-]*}; i=0
                   while set -- \$(cat "\$OM/.starkey.n" 2>/dev/null) && [ "\${1:-0}" = "\$w" ] && [ \$i -lt 80 ]; do sleep 0.3; i=\$((i + 1)); done
                   set -- \$(cat "\$OM/.starkey.n" 2>/dev/null); reply "\${1:-0} \$((\$(date +%s) - \${2:-0}))";;
  /starkey*mode=owner*)   reply "\$(sh "\$OM/om_starkey.sh" owner 2>&1 | tail -n 1)";;
  /starkey*mode=precond*) reply "\$(sh "\$OM/om_starkey.sh" precond 2>&1 | tail -n 1)";;
  /starkey*mode=off*)     reply "\$(sh "\$OM/om_starkey.sh" off 2>&1 | tail -n 1)";;
  /fastconfirm*on=1*) setsid sh "\$OM/om_fastconfirm.sh" on </dev/null >/dev/null 2>&1 & reply "Startup Confirm -> INSTANT (takes effect at the next startup)";;
  /fastconfirm*on=0*) setsid sh "\$OM/om_fastconfirm.sh" off </dev/null >/dev/null 2>&1 & reply "Startup Confirm -> stock 10s wait (takes effect at the next startup)";;
  /runusb*) setsid sh "\$OM/om_runusb.sh" </dev/null >/dev/null 2>&1 & reply "running USB script (owner-run.sh) - a pop-up says when it has finished; output in Logs";;
  /usbpath*) reply "\$(awk '\$2 ~ "^/media/usb" || \$2 ~ "^/run/media" || \$2 ~ "^/mnt/usb" {print \$2; exit}' /proc/mounts 2>/dev/null)";;
  /runfile*) b=\${url#*b64=}; p=\$(printf '%s' "\$b" | base64 -d 2>/dev/null); p=\${p#file://}
             setsid sh "\$OM/om_runfile.sh" "\$p" </dev/null >/dev/null 2>&1 & reply "running \$(basename "\$p") - a pop-up says when it has finished; output in Logs > usb-run.log";;
  /popup*b64=*) b=\${url#*b64=}; t=\$(printf '%s' "\${b%%&*}" | base64 -d 2>/dev/null)
                ms=6000; case "\$url" in *ms=[0-9]*) ms=\${url#*ms=}; ms=\${ms%%&*};; esac
                setsid sh "\$OM/om_popup.sh" "\$(printf '%s\n' "\$t" | head -n 1)" "\$(printf '%s\n' "\$t" | tail -n +2)" "\$ms" </dev/null >/dev/null 2>&1 &
                reply "pop-up requested";;
  /files*) reply "\$(sh "\$OM/om_files.sh" 2>/dev/null)";;
  /exportlog*b64=*) b=\${url#*b64=}; printf '%s' "\${b%%&*}" | base64 -d > "\$OM/.export.sel" 2>/dev/null
                    reply "\$(sh "\$OM/om_export.sh" "\$OM/.export.sel" 2>/dev/null)";;
  /exportlog*) reply "\$(sh "\$OM/om_export.sh" 2>/dev/null)";;
  /deletelog*b64=*) b=\${url#*b64=}; printf '%s' "\${b%%&*}" | base64 -d > "\$OM/.delete.sel" 2>/dev/null
                    reply "\$(sh "\$OM/om_delete.sh" "\$OM/.delete.sel" 2>/dev/null)";;
  /clearlogs*) n=\$(ls "\$OM"/*.log "\$OM"/*-sample.txt "\$OM"/dlt-*.txt "\$OM"/*.dlt "\$OM"/*.pcap "\$OM"/*.mp4 "\$OM"/cam/*.mp4 "\$OM"/cam/*.jpg "\$OM"/cam/*.txt 2>/dev/null | wc -l); rm -f "\$OM"/*.log "\$OM"/*-sample.txt "\$OM"/dlt-*.txt "\$OM"/*.dlt "\$OM"/*.pcap "\$OM"/*.mp4 "\$OM"/cam/*.mp4 "\$OM"/cam/*.jpg "\$OM"/cam/*.txt "\$OM"/.dlt* "\$OM"/.rej* "\$OM"/.btt "\$OM"/.dltbefore 2>/dev/null; [ "\$(sh "\$OM/om_canlog.sh" state 2>/dev/null)" = on ] || { n=\$((n + \$(ls "\$OM"/can/*.txt 2>/dev/null | wc -l))); rm -f "\$OM"/can/*.txt "\$OM"/.canlog.* 2>/dev/null; }
              echo "[\$(date 2>/dev/null)] logs cleared" >> "\$OM/om_svc.log"; reply "cleared \${n} log file(s) from /rw_data/om";;
  /state*)    st_a=off; [ -f "\$OM/iap2/autostart" ] && st_a=on
              st_s=\$(sh "\$OM/om_ssh.sh" state 2>/dev/null | tail -1)
              st_l=\$(sh "\$OM/om_canlog.sh" state 2>/dev/null | tail -1)
              st_p=\$(sh "\$OM/om_precond.sh" state 2>/dev/null | tail -1)
              st_c=\$(sh "\$OM/om_fastconfirm.sh" state 2>/dev/null | tail -1)
              st_k=\$(sh "\$OM/om_starkey.sh" state 2>/dev/null | tail -1)
              st_n=\$(cat "\$OM/.ssh_net" 2>/dev/null | tr -d ' ')
              reply "autostart=\$st_a ssh=\${st_s:-off} canlog=\${st_l:-off} precond=\${st_p:-off} confirm=\${st_c:-off} starkey=\${st_k:-off} sshnet=\${st_n}";;
  /status*)   echo "[\$(date 2>/dev/null)] status ping" >> "\$OM/om_svc.log"; reply "service up";;
  *) reply "ok";;
esac
HANDLER
chmod +x "$OM/om_handler.sh" 2>/dev/null

# remote climate seat heating was dropped (2026-11-30: the seat units sleep during remote climate):
# stop a watcher an older install left running and remove its script + flags (remote-climate.log stays)
[ -f "$OM/om_rclimate.sh" ] && { sh "$OM/om_rclimate.sh" off >/dev/null 2>&1
                                 rm -f "$OM/om_rclimate.sh" "$OM/.rclimate_on" "$OM/.rclimate_seats" "$OM/.rclimate".* 2>/dev/null; }

# `om_svc.sh helpers` only rewrites the helper scripts above (the deploy uses it so a service that is
# already listening serves the new endpoints at once: socat runs om_handler.sh afresh per request)
[ "${1:-}" = helpers ] && { sh "$OM/om_starkey.sh" restart >/dev/null 2>&1
                             echo "[$(date 2>/dev/null)] helpers refreshed" >> "$OM/om_svc.log"; exit 0; }

echo "[$(date 2>/dev/null)] om_svc up on 127.0.0.1:$PORT uid=$(id -u)" >> "$OM/om_svc.log" 2>/dev/null
chsmack -a '*' "$OM" "$OM/om_svc.log" 2>/dev/null

# the star-button watcher, if it was left on (it ends with the service: same unit, same cgroup)
[ -f "$OM/.starkey_on" ] && [ -f "$OM/om_starkey.sh" ] && setsid sh "$OM/om_starkey.sh" watch </dev/null >/dev/null 2>&1 &

# (wireless CarPlay "start at boot" is not started from here: the unit om-iap2-boot.service runs it
#  early in the boot, before AppProjection and vbtd - see iap2_bridge.sh, "start at boot")

# listener in the background; the unit lives as long as it does (Restart=always brings both back)
"$SOCAT" TCP-LISTEN:"$PORT",bind=127.0.0.1,reuseaddr,fork "SYSTEM:sh $OM/om_handler.sh" 2>>"$OM/om_svc.log" &
wait
