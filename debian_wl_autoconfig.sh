#!/bin/sh
set -eu

# A shell opened with plain `su` has no sbin directories in its PATH
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 022 # systemd-networkd and systemd-resolved don't run as root and have to read their configuration

WL_CONF="/etc/systemd/network/30-wlan.network"
MOK_CERT="/var/lib/dkms/mok.pub"
KERNEL=$(uname -r)
# 6.1.0-50-amd64, 6.12.117+deb13-amd64 and 6.12.117+deb13-rt-amd64 -> amd64, amd64, rt-amd64
FLAVOUR=$(echo "$KERNEL" | sed -E 's/^[^-]*-([0-9]+-)?//')

die() {
	echo "ERROR: $*" >&2
	exit 1
}

confirm_prompt() {
	printf '%s [y/N]: ' "$1"
	read -r choice
	case "$choice" in
	[Yy]*) return 0 ;;
	*) return 1 ;;
	esac
}

is_installed() {
	dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

check_system() {
	[ "$(id -u)" -eq 0 ] || die "Run this script as root."
	case "$(dpkg --print-architecture)" in
	amd64 | i386) ;;
	*) die "Broadcom only provides the wl driver for amd64 and i386." ;;
	esac
}

# wl can crash the kernel at every boot when Indirect Branch Tracking is active (Intel 11th gen and newer)
check_ibt() {
	if grep -qw ibt /proc/cpuinfo && grep -qs '^CONFIG_X86_KERNEL_IBT=y' "/boot/config-$KERNEL"; then
		die "wl is incompatible with the IBT protection of your CPU. It only works with the kernel option ibt=off, which makes kernel exploits easier. Using another Wi-Fi card is safer."
	fi
}

# Only use wl where it is needed: it is closed source and gets no security fixes
check_device() {
	needs_wl=""
	open_driver=""
	for dev in /sys/bus/pci/devices/*; do
		[ "$(cat "$dev/vendor" 2>/dev/null)" = 0x14e4 ] || continue
		case "$(cat "$dev/device")" in
		0x4313 | 0x432a | 0x432d | 0x4358 | 0x4359 | 0x4360 | 0x4365 | 0x43a0 | 0x43b1)
			needs_wl=yes ;;
		0x4311 | 0x4312 | 0x4315 | 0x4328 | 0x4329 | 0x432b | 0x432c | 0x4331)
			open_driver="b43 (package firmware-b43-installer, in contrib)" ;;
		0x0576 | 0x4353 | 0x4357 | 0x4727)
			open_driver="brcmsmac (package firmware-brcm80211, in non-free-firmware)" ;;
		esac
	done

	if [ -z "$needs_wl" ]; then
		[ -n "$open_driver" ] || die "No Broadcom chip that uses the wl driver was found."
		echo "Your chip is supported by the open source driver $open_driver."
		echo "Use that instead if you can. If broadcom-sta-dkms is installed, purge it first: it blocks the open drivers."
	fi

	echo "WARNING: wl is a closed source driver from 2015 without security updates."
	echo "Known flaws in it (CVE-2019-9501 and CVE-2019-9502, possible code execution over Wi-Fi) may be unfixed."
	echo "Replacing the Wi-Fi card with one that has an open source driver is the only full solution."
	confirm_prompt "Install wl anyway?" || exit 1

	for dev in /sys/bus/pci/drivers/b44/*:*; do
		[ -e "$dev" ] || continue
		echo "WARNING: this machine has a wired network card that uses b44, which stops working with wl."
		confirm_prompt "Continue?" || exit 1
	done
}

install_broadcom_wl() {
	echo "Updating list of available packages..."
	apt-get update || echo "Unable to update the package list, trying to continue without it."

	if ! apt-cache show broadcom-sta-dkms >/dev/null 2>&1; then
		die "broadcom-sta-dkms is not available. Add the non-free component to your APT sources (/etc/apt/sources.list or /etc/apt/sources.list.d/) and try again."
	fi

	# The unversioned package makes sure that wl is rebuilt after kernel upgrades.
	# Match the version of the installed kernel, which may come from backports.
	headers="linux-headers-$FLAVOUR"
	version=$(dpkg-query -W -f='${Version}' "linux-image-$FLAVOUR" 2>/dev/null || true)
	if [ -n "$version" ] && ! is_installed "$headers" && apt-cache madison "$headers" | grep -qF " $version "; then
		headers="$headers=$version"
	fi

	if ! is_installed "linux-headers-$KERNEL" && ! apt-cache show "linux-headers-$KERNEL" >/dev/null 2>&1; then
		apt-get -y install "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
		die "The headers for the running kernel ($KERNEL) are no longer available. Reboot into the current kernel and run this script again."
	fi

	# openssl has to be there before the driver is built, otherwise DKMS can't sign it
	apt-get -y install "linux-headers-$KERNEL" "$headers" openssl mokutil
	apt-get -y install broadcom-sta-dkms ||
		die "Unable to install broadcom-sta-dkms. With a backports kernel, install it from backports too."

	# Unloading the conflicting modules can cut the connection these are downloaded over
	apt-get -y --download-only install wpasupplicant systemd-resolved
}

secure_boot_enabled() {
	mokutil --sb-state 2>/dev/null | grep -q "SecureBoot enabled"
}

module_ready() {
	modinfo -k "$KERNEL" wl >/dev/null 2>&1 || return 1
	! secure_boot_enabled || [ -n "$(modinfo -k "$KERNEL" -F signer wl)" ]
}

check_module() {
	if ! module_ready; then
		echo "Rebuilding the wl module for $KERNEL..."
		dpkg-reconfigure broadcom-sta-dkms || true
		module_ready || die "The wl module was not built or signed for $KERNEL. See /var/lib/dkms/broadcom-sta/ for the build log."
	fi

	secure_boot_enabled || return 0
	[ -f "$MOK_CERT" ] || die "Secure Boot is enabled, but the DKMS signing certificate ($MOK_CERT) is missing."
	case "$(mokutil --test-key "$MOK_CERT" 2>&1 || true)" in
	*"enrollment request"*) ;;
	*"not enrolled"*)
		echo "Secure Boot is enabled. Choose a one-time password to enroll the key that signs the driver."
		mokutil --import "$MOK_CERT"
		;;
	*) return 0 ;; # Already trusted
	esac
	echo "Reboot, select \"Enroll MOK\", enter the one-time password and run this script again."
	exit 0
}

configure_modules() {
	echo "Unloading conflicting modules (b43 b43legacy b44 brcmsmac bcma ssb)..."
	for module in b43 b43legacy b44 brcmsmac bcma ssb; do
		modprobe -r "$module" 2>/dev/null || true # Not loaded or not available on this kernel
	done
	echo "Loading the wl module..."
	modprobe wl || die "Unable to load the wl module. Reboot and run this script again."
	udevadm settle
}

find_network_interface() {
	for dev in /sys/class/net/*; do
		if [ "$(basename "$(readlink "$dev/device/driver" || true)")" = wl ]; then
			INTERFACE=$(basename "$dev")
			WPA_CONF="/etc/wpa_supplicant/wpa_supplicant-$INTERFACE.conf"
			echo "Found wireless interface: $INTERFACE"
			return 0
		fi
	done
	die "wl is loaded but there is no wireless interface. Reboot and run this script again."
}

# Leave the interface alone if something else already manages it
check_network_manager() {
	if systemctl is-active --quiet NetworkManager; then
		echo "Driver installed. NetworkManager is running, use it to connect (e.g. nmtui)."
		exit 0
	fi
	if grep -rqsE "^[[:space:]]*iface[[:space:]]+${INTERFACE}[[:space:]]" /etc/network/interfaces /etc/network/interfaces.d; then
		echo "Driver installed. $INTERFACE is already configured in /etc/network/interfaces, use: ifup $INTERFACE"
		exit 0
	fi
}

install_network_services() {
	# Installing resolved replaces /etc/resolv.conf, keep its servers for existing connections
	if ! is_installed systemd-resolved; then
		servers=$(awk '$1 == "nameserver" { printf "%s ", $2 }' /etc/resolv.conf 2>/dev/null || true)
		if [ -n "$servers" ]; then
			mkdir -p /etc/systemd/resolved.conf.d
			printf '[Resolve]\nFallbackDNS=%s\n' "$servers" >/etc/systemd/resolved.conf.d/30-wlan.conf
		fi
	fi
	apt-get -y install wpasupplicant systemd-resolved
}

# Creates wireless interface configuration file
create_wl_conf() {
	echo "Creating wireless interface configuration file ($WL_CONF)"
	cat >"$WL_CONF" <<-END
		[Match]
		Name=$INTERFACE

		[Network]
		DHCP=ipv4
		LLMNR=no
	END
	chmod 644 "$WL_CONF" # An existing file keeps its old permissions
}

# Creates wpa_supplicant configuration file
create_wpa_conf() {
	if [ -e "$WPA_CONF" ]; then
		chmod 600 "$WPA_CONF" # Older versions of this script left it readable for everyone
		confirm_prompt "$WPA_CONF already exists. Replace it?" || return 0
	fi

	printf 'Enter SSID: '
	IFS= read -r SSID
	[ -n "$SSID" ] || die "The SSID is empty."
	printf 'Enter passphrase (8 to 63 characters, hidden): '
	if [ -t 0 ]; then
		trap 'stty echo' EXIT
		trap 'exit 1' INT TERM
		stty -echo
	fi
	# Reads the passphrase itself: arguments are visible to all users, and version 2.11 only accepts a terminal
	network=$(wpa_passphrase "$SSID") || die "Invalid SSID or passphrase."
	if [ -t 0 ]; then
		stty echo
		trap - EXIT INT TERM
	fi
	echo

	echo "Creating wpa_supplicant configuration file ($WPA_CONF)"
	tmp=$(mktemp "$WPA_CONF.XXXXXX") # Only readable by root
	{
		echo "ctrl_interface=/run/wpa_supplicant"
		# No update_config=1: when wpa_supplicant 2.10 saves this file, it makes it readable for everyone
		# Drop the plain text passphrase, refuse WPA1 and TKIP
		printf '%s\n' "$network" | sed -e '/^[[:space:]]*#/d' -e '/^}/i\
	key_mgmt=WPA-PSK\
	proto=RSN\
	pairwise=CCMP'
	} >"$tmp"
	mv "$tmp" "$WPA_CONF"
}

enable_services() {
	for service in systemd-resolved systemd-networkd "wpa_supplicant@$INTERFACE"; do
		echo "Enabling service: $service"
		systemctl enable "$service"
		systemctl restart "$service"
	done
}

check_connection() {
	echo "Waiting for an IP address..."
	/usr/lib/systemd/systemd-networkd-wait-online --interface="$INTERFACE:routable" --timeout=60 ||
		die "Not connected. Check the passphrase and see: journalctl -b -u wpa_supplicant@$INTERFACE -u systemd-networkd"
}

################################# MAIN #################################

check_system
check_device
check_ibt
install_broadcom_wl
check_module
configure_modules
find_network_interface
check_network_manager
install_network_services # networkd needs resolved to apply the DNS servers it gets from DHCP
create_wpa_conf
create_wl_conf
enable_services
check_connection

echo "Complete."
