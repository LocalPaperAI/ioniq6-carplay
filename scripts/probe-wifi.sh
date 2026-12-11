#!/bin/sh
# probe-wifi.sh - Read-only Wi-Fi hardware & driver probe for Hyundai/Kia Linux Gen5W_L.
#
# Safe, non-destructive, makes ZERO changes and does NOT reboot.
# Can be used in two ways:
#   1. Standalone: copy onto a USB stick as `payload.sh` and insert in the car.
#   2. With addioCable-HyundaiCarplay USB stick: create an empty file `probe-wifi` at the stick root.
#
# Output: WIFI-PROBE.log at the USB stick root (or stdout if run manually without a stick).
set -u

usb_root=${1:-}
if [ -z "$usb_root" ] || [ ! -d "$usb_root" ] || [ ! -f "$usb_root/payload.sh" ]; then
	case "$0" in */*) [ -f "${0%/*}/payload.sh" ] && usb_root=${0%/*} ;; esac
fi
if [ -z "$usb_root" ] || [ ! -f "$usb_root/payload.sh" ]; then
	for d in /media/usb/*/* /media/usb/* /mnt/*; do
		[ -f "$d/payload.sh" ] && { usb_root=$d; break; }
	done
fi
if [ -z "$usb_root" ] || [ ! -w "$usb_root" ]; then
	for d in /media/usb/*/* /media/usb/* /mnt/*; do
		[ -d "$d" ] && [ -w "$d" ] && { usb_root=$d; break; }
	done
fi
[ -n "$usb_root" ] && [ -w "$usb_root" ] || usb_root=/tmp

OUT="$usb_root/WIFI-PROBE.log"

sec() { printf '\n=== %s ===\n' "$*"; }

{
	echo "== addioCable-HyundaiCarplay Wi-Fi hardware probe (read-only) =="
	echo "date: $(date 2>/dev/null)"
	echo "uname: $(uname -a 2>/dev/null)"
	echo "version: $(cat /etc/version.txt 2>/dev/null || echo none)"
	echo "cmdline: $(cat /proc/cmdline 2>/dev/null || echo none)"

	sec "Network interfaces (/sys/class/net & ip link)"
	ls -la /sys/class/net 2>/dev/null
	ip -o link show 2>/dev/null || ifconfig -a 2>/dev/null

	sec "Wireless (iw / rfkill)"
	iw dev 2>&1 || true
	iw phy 2>&1 | head -40 || true
	rfkill list 2>&1 || ls -la /sys/class/rfkill 2>/dev/null || true
	for r in /sys/class/rfkill/rfkill*; do
		[ -d "$r" ] || continue
		echo "$r: name=$(cat "$r/name" 2>/dev/null) type=$(cat "$r/type" 2>/dev/null) soft=$(cat "$r/soft" 2>/dev/null) hard=$(cat "$r/hard" 2>/dev/null)"
	done

	sec "SDIO devices (/sys/bus/sdio/devices)"
	found_sdio=0
	for d in /sys/bus/sdio/devices/*; do
		[ -e "$d" ] || continue
		found_sdio=1
		echo "--- $d ---"
		echo "vendor=$(cat "$d/vendor" 2>/dev/null) device=$(cat "$d/device" 2>/dev/null) class=$(cat "$d/class" 2>/dev/null)"
		cat "$d/uevent" 2>/dev/null
	done
	[ "$found_sdio" = "0" ] && echo "(none)"

	sec "MMC hosts & devices"
	ls -la /sys/class/mmc_host /sys/bus/mmc/devices 2>/dev/null || true
	for d in /sys/bus/mmc/devices/*; do
		[ -e "$d" ] || continue
		echo "--- $d ---"
		echo "type=$(cat "$d/type" 2>/dev/null) name=$(cat "$d/name" 2>/dev/null) manfid=$(cat "$d/manfid" 2>/dev/null) oemid=$(cat "$d/oemid" 2>/dev/null)"
	done

	sec "PCI / PCIe devices (/sys/bus/pci/devices)"
	found_pci_wifi=0
	for d in /sys/bus/pci/devices/*; do
		[ -e "$d" ] || continue
		v=$(cat "$d/vendor" 2>/dev/null)
		dev=$(cat "$d/device" 2>/dev/null)
		cls=$(cat "$d/class" 2>/dev/null)
		drv=$(basename "$(readlink "$d/driver" 2>/dev/null)" 2>/dev/null)
		echo "$(basename "$d") vendor=$v device=$dev class=$cls driver=${drv:-none}"
		case "$cls" in 0x0280*|0x0200*) found_pci_wifi=1 ;; esac
	done

	sec "USB devices (/sys/bus/usb/devices)"
	for d in /sys/bus/usb/devices/*; do
		[ -r "$d/idVendor" ] || continue
		echo "$(basename "$d") $(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null) mfg='$(cat "$d/manufacturer" 2>/dev/null)' prod='$(cat "$d/product" 2>/dev/null)'"
	done

	sec "Bluetooth / HCI (combo chip hint)"
	ls -la /sys/class/bluetooth 2>/dev/null || true
	hciconfig -a 2>&1 || true

	sec "Platform / GPIO Wi-Fi hints"
	ls /sys/bus/platform/devices 2>/dev/null | grep -iE 'wifi|wlan|dhd|bcm|sdio|mmc|rfkill|bt|net' || echo "(none)"
	ls /sys/class/gpio 2>/dev/null || true

	sec "Loaded kernel modules (lsmod)"
	lsmod 2>/dev/null || cat /proc/modules 2>/dev/null

	sec "Wi-Fi kernel modules on rootfs"
	find /lib/modules /usr/lib/modules /app/lib/modules -type f \
		\( -iname '*wifi*' -o -iname '*wlan*' -o -iname '*dhd*' -o -iname '*bcm*' \
		   -o -iname '*brcm*' -o -iname '*cfg80211*' -o -iname '*mac80211*' \
		   -o -iname '*iwl*' -o -iname '*ath*' -o -iname '*rtl*' -o -iname '*qca*' \
		   -o -iname '*mwifiex*' -o -iname '*mt76*' \) 2>/dev/null || true

	sec "Wi-Fi firmware & config files"
	ls -la /lib/firmware /lib/firmware/brcm /etc/wifi /etc/wpa_supplicant /rw_data/wifi /etc/owner 2>/dev/null || true

	sec "Wi-Fi services & processes"
	systemctl status supplicantmanager.service supplicantmanager.path connman.service owner-access.service 2>&1 | head -60 || true
	ps -ef 2>/dev/null | grep -iE 'wpa|wifi|wlan|connman|supplicant|dhd|hostapd' | grep -v grep || true

	sec "dmesg (Wi-Fi / SDIO / MMC / PCI / BT)"
	dmesg 2>/dev/null | grep -iE 'sdio|mmc|bcmdhd|dhd|brcm|bcm|wlan|wifi|wireless|cfg80211|80211|rfkill|ath|rtl|iwl|qca|marvell|btusb' | tail -120 || true

	sec "SUMMARY"
	has_wlan=0
	for n in /sys/class/net/wlan* /sys/class/net/wl* /sys/class/net/p2p*; do
		[ -e "$n" ] && has_wlan=1
	done
	echo "wlan_iface_present=$has_wlan"
	echo "sdio_devices_present=$found_sdio"
	echo "pci_net_present=$found_pci_wifi"
	echo "probe_complete=1"
} > "$OUT" 2>&1

sync 2>/dev/null || true
exit 0
