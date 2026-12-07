#!/bin/sh
# om_ssh.sh - clean Wi-Fi AP + dropbear SSH for owner diagnostics on your OWN rooted Ioniq 5.
# Fresh build (static musl dropbear 2022.83, ed25519), not the vendor/old setup. Fixes the
# "joined Wi-Fi but key rejected" failure by (1) installing authorized_keys in root's REAL
# runtime home plus fallbacks, (2) forcing strict perms (dropbear rejects group/world-writable
# homes), (3) using ed25519 (no ssh-rsa/SHA-1 mismatch), and (4) logging dropbear's own auth
# output to /rw_data/om/dropbear.log so any remaining failure is visible on the Logs menu page.
#
# One Wi-Fi radio (wlan0). If another access point is already on air - the wireless CarPlay bridge's
# (Ioniq5-CarPlay, 10.42.0.1) - SSH just listens on it: join that network and ssh root@<its HU IP>.
# Only with no AP on air does this bring up its own (ioniq5-owner, 192.168.44.1), and stop only ever
# takes down an AP this script started. Around CarPlay on/off (om_svc /carplay) `release` hands the
# radio to the bridge (dropbear keeps running) and `reclaim` brings our AP back if SSH is still on.
# $NETF holds where SSH can be reached ("<ssid>|<ip>|own" or "...|shared") for the Owner page.
set -u

OM=/rw_data/om
BIN="$OM/dropbearmulti"
HOSTKEY="$OM/dropbear_ed25519_host_key"
LOG="$OM/om_ssh.log"
DBLOG="$OM/dropbear.log"
NETF="$OM/.ssh_net"
PWF="$OM/ssh_passwd"; SHF="$OM/ssh_shells"; PWORIG="$OM/.passwd.orig"

# ---- AP settings (change SSID/passphrase as you like; WPA2) ----
AP_IF="${AP_IF:-wlan0}"
AP_SSID="${AP_SSID:-ioniq5-owner}"
AP_PSK="${AP_PSK:-changeme-ioniq5}"      # >=8 chars; CHANGE THIS
AP_IP="${AP_IP:-192.168.44.1}"
AP_FREQ="${AP_FREQ:-2437}"               # 2437 MHz = channel 6
AP_COUNTRY="${AP_COUNTRY:-DK}"

# ---- the owner's authorized PUBLIC key (OpenSSH one-line: "ssh-ed25519 AAAA... comment") ----
AUTHKEY='@PUBKEY@'

# ---- the owner's SSH password (SHA-512 crypt; empty disables password login = key-only) ----
SSHPW_HASH=''

mkdir -p "$OM" 2>/dev/null; chsmack -a '*' "$OM" 2>/dev/null
log(){ echo "[$(date '+%H:%M:%S' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; sync 2>/dev/null; }

# --- install authorized_keys where dropbear will actually look, with strict perms ---
install_key(){
  case "$AUTHKEY" in *@PUBKEY@*|"") log "FATAL no public key baked in (AUTHKEY placeholder)"; return 1;; esac
  # dropbear uses getpwnam(login user)->home + /.ssh/authorized_keys. root's home comes from
  # /tmp/passwd at runtime (/etc/passwd is a symlink to it) and may be / or /home/root
  # (=/rw_data/home/root). Install to the real home AND both fallbacks.
  rh=$(awk -F: '$1=="root"{print $6}' /etc/passwd 2>/dev/null); [ -n "$rh" ] || rh=/home/root
  for h in "$rh" / /home/root /rw_data/home/root; do
    [ -n "$h" ] || continue
    mkdir -p "$h/.ssh" 2>/dev/null || continue
    printf '%s\n' "$AUTHKEY" > "$h/.ssh/authorized_keys" 2>/dev/null || continue
    chown -h root:root "$h" "$h/.ssh" "$h/.ssh/authorized_keys" 2>/dev/null
    chmod 700 "$h/.ssh" 2>/dev/null; chmod 600 "$h/.ssh/authorized_keys" 2>/dev/null
    chmod go-w "$h" 2>/dev/null
    log "authorized_keys -> $h/.ssh (home candidate)"
  done
  # dropbear walks the home path and rejects if any component is group/world-writable
  chmod go-w / /rw_data /rw_data/home 2>/dev/null
  log "root real home (from /tmp/passwd) = $rh"
}

gen_hostkey(){
  [ -x "$BIN" ] || { log "FATAL dropbear binary missing at $BIN"; return 1; }
  [ -f "$HOSTKEY" ] || "$BIN" dropbearkey -t ed25519 -f "$HOSTKEY" >>"$LOG" 2>&1
  [ -f "$HOSTKEY" ] && log "host key ready: $HOSTKEY" || { log "FATAL host key gen failed"; return 1; }
}

# set root's password so dropbear password auth works (dropbear reads /etc/shadow, which may be a
# symlink on this unit; the hash is baked in above and only written when it is non-empty)
set_password(){
  [ -n "$SSHPW_HASH" ] || return 0
  SH=/etc/shadow
  [ -L "$SH" ] && { t=$(readlink -f "$SH" 2>/dev/null || readlink "$SH" 2>/dev/null); [ -n "$t" ] && SH=$t; }
  if [ -f "$SH" ] && grep -q '^root:' "$SH" 2>/dev/null; then
    awk -F: -v h="$SSHPW_HASH" 'BEGIN{OFS=":"} $1=="root"{$2=h} {print}' "$SH" > "$SH.new" 2>/dev/null \
      && chmod 600 "$SH.new" 2>/dev/null && mv "$SH.new" "$SH" 2>/dev/null \
      && log "root password set (dropbear password auth enabled)"
  else
    printf 'root:%s:0:0:root:/root:/bin/sh\n' "$SSHPW_HASH" > "$SH" 2>/dev/null \
      && chmod 600 "$SH" 2>/dev/null \
      && log "root shadow entry created (dropbear password auth enabled)"
  fi
}

# an access point on air that this script did not start (the CarPlay bridge's, or the owner image's):
# wlan0 is in AP mode and a non-station wpa_supplicant other than ours runs. Prints "<ssid>|<ip>".
other_ap(){
  iw dev "$AP_IF" info 2>/dev/null | grep -q 'type AP' || return 1
  found=""
  for p in $(pidof wpa_supplicant 2>/dev/null); do
    case "$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)" in
      *" -u"*|*"-e /rw_data/wifi"*|*"$OM/ap.conf"*) ;;
      *) found=1;;
    esac
  done
  [ -n "$found" ] || return 1
  ssid=$(wpa_cli -p /var/run/wpa_supplicant -i "$AP_IF" status 2>/dev/null | sed -n 's/^ssid=//p' | head -1)
  [ -n "$ssid" ] || ssid=$(iw dev "$AP_IF" info 2>/dev/null | sed -n 's/^[[:space:]]*ssid //p' | head -1)
  ip=$(ip -4 -o addr show dev "$AP_IF" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}')
  echo "${ssid:-?}|${ip:-?}"
}
fw22(){ iptables -C INPUT -i "$AP_IF" -p tcp --dport 22 -j ACCEPT 2>/dev/null || iptables -I INPUT -i "$AP_IF" -p tcp --dport 22 -j ACCEPT 2>/dev/null; }
own_pids(){   # our AP supplicant and DHCP server only
  for p in $(pidof wpa_supplicant udhcpd dnsmasq 2>/dev/null); do
    case "$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)" in *"$OM/ap.conf"*|*"$OM/udhcpd.conf"*|*"dnsmasq --interface=$AP_IF"*) echo "$p";; esac
  done
}

start_ap(){
  # Broadcom bcmdhd supports AP mode (the car's own prior setup reached AP-ENABLED). No hostapd
  # on the unit, so use wpa_supplicant AP mode (mode=2). Free wlan0 from connman/HMI first.
  connmanctl disable wifi >/dev/null 2>&1
  rfkill unblock wifi 2>/dev/null; rfkill unblock all 2>/dev/null
  for p in $(pidof wpa_supplicant 2>/dev/null); do kill "$p" 2>/dev/null; done
  ip link set "$AP_IF" up 2>/dev/null
  cat > "$OM/ap.conf" <<EOF
ctrl_interface=/var/run/wpa_supplicant_ap
update_config=0
country=$AP_COUNTRY
network={
    ssid="$AP_SSID"
    mode=2
    frequency=$AP_FREQ
    key_mgmt=WPA-PSK
    proto=RSN
    pairwise=CCMP
    psk="$AP_PSK"
}
EOF
  /usr/sbin/wpa_supplicant -B -i "$AP_IF" -c "$OM/ap.conf" -Dnl80211 >>"$LOG" 2>&1
  sleep 2
  ip addr flush dev "$AP_IF" 2>/dev/null
  ip addr add "$AP_IP/24" dev "$AP_IF" 2>/dev/null
  log "AP up: ssid=$AP_SSID freq=$AP_FREQ ip=$AP_IP"
  # DHCP for the client, if a server exists; else the client uses a static IP
  if command -v udhcpd >/dev/null 2>&1; then
    net=${AP_IP%.*}
    cat > "$OM/udhcpd.conf" <<EOF
interface $AP_IF
start $net.50
end $net.150
option subnet 255.255.255.0
option router $AP_IP
option lease 86400
EOF
    : > "$OM/udhcpd.leases"
    for p in $(pidof udhcpd 2>/dev/null); do kill "$p" 2>/dev/null; done
    udhcpd -f "$OM/udhcpd.conf" >>"$LOG" 2>&1 &
    log "DHCP: udhcpd on $net.50-150"
  elif command -v dnsmasq >/dev/null 2>&1; then
    net=${AP_IP%.*}
    dnsmasq --interface="$AP_IF" --dhcp-range="$net.50,$net.150,12h" --bind-interfaces >>"$LOG" 2>&1
    log "DHCP: dnsmasq on $net.50-150"
  else
    log "DHCP: none found -> set client static: ${AP_IP%.*}.2/24 gw $AP_IP"
  fi
  iptables -I INPUT -i "$AP_IF" -p tcp --dport 22 -j ACCEPT 2>/dev/null
  iptables -I INPUT -i "$AP_IF" -p udp --dport 67 -j ACCEPT 2>/dev/null
  log "firewall: 22/tcp + 67/udp open on $AP_IF"
}

start_ssh(){
  install_key || return 1
  gen_hostkey || return 1
  set_password
  for p in $(pidof dropbearmulti 2>/dev/null); do kill "$p" 2>/dev/null; done
  SS=setsid; [ -x /usr/bin/setsid ] && SS=/usr/bin/setsid
  : > "$DBLOG"
  PWARG="-s"; [ -n "$SSHPW_HASH" ] && PWARG=""
  # -p 22 listen all ifaces (firewall limits to the AP), -r hostkey, -F no-fork, -s pubkey-only.
  # Built --disable-syslog, so dropbear logs to stderr by default (no -E flag) -> captured to
  # $DBLOG, where it names the exact auth result/reason ("pubkey", "bad ownership", etc.).
  # Secure-console boot (/lib/systemd/esinit) gives root /usr/sbin/nologin in /tmp/passwd and leaves
  # /tmp/shells empty -> dropbear: "user root has invalid shell". Copies with root on /bin/sh are
  # bind-mounted over /etc/passwd + /etc/shells in a private mount namespace, so only dropbear and its
  # sessions see them. Without one: /tmp/passwd + /tmp/shells are edited until SSH off (restore_pw).
  awk -F: 'BEGIN{OFS=":"} $1=="root"{$7="/bin/sh"} {print}' /etc/passwd > "$PWF"
  printf '/bin/sh\n/bin/bash\n' > "$SHF"
  chsmack -a '*' "$PWF" "$SHF" 2>/dev/null
  if /usr/bin/unshare -m true 2>/dev/null; then NS="/usr/bin/unshare -m"; MODE=ns; else NS=""; MODE=global; fi
  "$SS" $NS sh -c '
    if [ "$1" = ns ] && mount --bind "$2" /etc/passwd && mount --bind "$3" /etc/shells; then
      echo "om: root shell /bin/sh for dropbear only (private mount namespace)"
    else
      [ "$1" = ns ] && umount /etc/passwd 2>/dev/null
      [ -f "$4" ] || { cp /tmp/passwd "$4"; cp /tmp/shells "$4.shells"; }
      cat "$2" > /tmp/passwd; cat "$3" > /tmp/shells
      echo "om: no mount namespace - root shell /bin/sh in /tmp/passwd until SSH off"
    fi
    shift 4; exec "$@"' sh "$MODE" "$PWF" "$SHF" "$PWORIG" "$BIN" dropbear -p 22 -r "$HOSTKEY" -F $PWARG </dev/null >>"$DBLOG" 2>&1 &
  sleep 1
  chsmack -a '*' "$OM" "$DBLOG" "$LOG" "$HOSTKEY" 2>/dev/null
  log "$(grep -m1 '^om: ' "$DBLOG" 2>/dev/null)"
  if grep -qiE 'listening|Running' "$DBLOG" 2>/dev/null || pidof dropbearmulti >/dev/null 2>&1; then
    log "dropbear listening on :22 (key+password); connect: ssh root@$AP_IP"
  else
    log "WARN dropbear may not have started; see $DBLOG"; fi
}

# take down OUR AP + DHCP (never someone else's); dropbear is left alone
stop_own_ap(){
  case "$(cat "$NETF" 2>/dev/null)" in
    *"|own") ;;
    "") [ -n "$(own_pids)" ] || return 0;;   # started by an older om_ssh (no $NETF): ours if its processes run
    *) return 0;;
  esac
  for p in $(own_pids); do kill "$p" 2>/dev/null; done
  iptables -D INPUT -i "$AP_IF" -p tcp --dport 22 -j ACCEPT 2>/dev/null
  iptables -D INPUT -i "$AP_IF" -p udp --dport 67 -j ACCEPT 2>/dev/null
  ip addr del "$AP_IP/24" dev "$AP_IF" 2>/dev/null
  log "our AP + DHCP stopped"
  return 1   # = it was ours
}

# SSH on: on the AP that is on air, or on our own when there is none
up(){
  if net=$(other_ap); then
    log "AP already on air ($net) - SSH listens on it, no AP of our own"
    echo "$net|shared" > "$NETF"; fw22
  else
    start_ap; echo "$AP_SSID|$AP_IP|own" > "$NETF"
  fi
  chsmack -a '*' "$NETF" 2>/dev/null
}

# undo the global fallback of start_ssh (the namespace mounts go away with dropbear)
restore_pw(){
  [ -f "$PWORIG" ] || return 0
  cat "$PWORIG" > /tmp/passwd && cat "$PWORIG.shells" > /tmp/shells && rm -f "$PWORIG" "$PWORIG.shells" && log "restored the secure-console /tmp/passwd + /tmp/shells"
}

stop_all(){
  for p in $(pidof dropbearmulti 2>/dev/null); do kill "$p" 2>/dev/null; done
  restore_pw
  if ! stop_own_ap; then
    ip addr flush dev "$AP_IF" 2>/dev/null
    connmanctl enable wifi >/dev/null 2>&1
    log "stopped: dropbear + our AP + DHCP; wifi returned to connman"
  else
    iptables -D INPUT -i "$AP_IF" -p tcp --dport 22 -j ACCEPT 2>/dev/null
    log "stopped: dropbear (the AP on air is not ours - left running)"
  fi
  rm -f "$NETF"
}

sshon(){ pidof dropbearmulti >/dev/null 2>&1; }
case "${1:-start}" in
  start)     log "==== om_ssh start uid=$(id -u) ===="; up; start_ssh
             IFS='|' read -r n i m < "$NETF"; log "RESULT: Wi-Fi '$n' ($m) + ssh root@$i (key-only)"
             # the menu button starts this in the background: the result on the screen
             if ! sshon; then t="SSH did NOT start"; b="dropbear is not running"
             elif ip -4 -o addr show dev "$AP_IF" 2>/dev/null | grep -q " $i/"; then t="SSH ready"; b="join Wi-Fi '$n', then: ssh -i key root@$i"
             else t="SSH: no Wi-Fi"; b="dropbear runs, but $AP_IF does not have $i (Wi-Fi '$n' not up)"; fi
             [ -f "$OM/om_popup.sh" ] && OM_POPUP_WAIT=10 sh "$OM/om_popup.sh" "$t" "$b - Owner > Logs: om_ssh.log" 12000 >/dev/null 2>&1;;
  ssh-only)  log "==== om_ssh ssh-only ===="; start_ssh;;      # SSH on existing network, no AP
  stop)      stop_all;;
  # wireless CarPlay is about to start: hand it the radio, SSH keeps listening
  release)   sshon || exit 0
             if ! stop_own_ap; then ip addr flush dev "$AP_IF" 2>/dev/null; echo "-|-|shared" > "$NETF"; log "released wlan0 to wireless CarPlay"; fi;;
  # wireless CarPlay started or stopped: SSH follows whatever AP is on air, else ours again
  reclaim)   sshon || exit 0
             if net=$(other_ap); then echo "$net|shared" > "$NETF"; fw22; log "SSH now on the AP on air: $net"
             else log "no AP on air - bringing our own back"; start_ap; echo "$AP_SSID|$AP_IP|own" > "$NETF"; fi
             chsmack -a '*' "$NETF" 2>/dev/null;;
  # where a laptop reaches SSH right now: "<ssid> <ip>" (the AP on air, else ours once started)
  where)     if net=$(other_ap); then echo "$net" | tr '|' ' '; else echo "$AP_SSID $AP_IP"; fi;;
  state)     sshon && echo on || echo off;;
  *)         echo "usage: om_ssh.sh {start|ssh-only|stop|release|reclaim|where|state}";;
esac
chsmack -a '*' "$OM" "$LOG" 2>/dev/null; sync 2>/dev/null
