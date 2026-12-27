#!/bin/sh
# Runs the script against a fake system in a temporary directory. Needs neither root nor Debian.
set -eu
cd "$(dirname "$0")"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SECRET='pass "word" \1#x'

# setup <name> <pci device id>
setup() {
	name=$1
	R=$(mktemp -d "$TMP/XXXXXX")
	mkdir -p "$R/bin" "$R/sys/bus/pci/devices/0" "$R/sys/class/net/lo" "$R/sys/class/net/wlp3s0/device" \
		"$R/etc/wpa_supplicant" "$R/etc/systemd/network" "$R/etc/network" "$R/var/lib/dkms" "$R/usr/lib/systemd" "$R/proc" "$R/boot"
	echo "flags : fpu" >"$R/proc/cpuinfo"
	echo 0x14e4 >"$R/sys/bus/pci/devices/0/vendor"
	echo "$2" >"$R/sys/bus/pci/devices/0/device"
	ln -s ../../../bus/pci/drivers/wl "$R/sys/class/net/wlp3s0/device/driver"
	touch "$R/var/lib/dkms/mok.pub"

	for cmd in apt-get apt-cache modprobe udevadm dpkg-reconfigure; do stub "$cmd" ''; done
	stub id 'echo 0'
	stub uname 'echo 6.12.117+deb13-amd64'
	stub dpkg 'echo amd64'
	stub dpkg-query 'exit 1'
	stub modinfo 'echo "DKMS module signing key"'
	stub mokutil 'echo "SecureBoot disabled"'
	stub systemctl '[ "$1" != is-active ]'
	stub wpa_passphrase 'IFS= read -r p; [ "${#p}" -ge 8 ] || exit 1
printf "network={\n\tssid=\"%s\"\n\t#psk=\"%s\"\n\tpsk=abc123\n}\n" "$1" "$p"'
	stub systemd-networkd-wait-online ''
	mv "$R/bin/systemd-networkd-wait-online" "$R/usr/lib/systemd/"

	sed -e "s#^PATH=.*#PATH=$R/bin:/usr/bin:/bin#" \
		-e "s#/sys/#$R/sys/#g; s#/etc/#$R/etc/#g; s#/var/lib#$R/var/lib#g; s#/usr/lib/systemd#$R/usr/lib/systemd#g; s#/proc/#$R/proc/#g; s#/boot/#$R/boot/#g" \
		debian_wl_autoconfig.sh >"$R/script.sh"
	CONF="$R/etc/wpa_supplicant/wpa_supplicant-wlp3s0.conf"
}

# stub <command> <body>: every call is logged with its arguments
stub() {
	printf '#!/bin/sh\necho "%s $*" >>"%s/log"\n%s\n' "$1" "$R" "$2" >"$R/bin/$1"
	chmod +x "$R/bin/$1"
}

# run <expected exit status> <input>
run() {
	status=0
	printf '%s' "$2" | (umask 077 && sh "$R/script.sh") >"$R/out" 2>&1 || status=$?
	[ "$status" -eq "$1" ] || fail "exit status $status instead of $1"
}

fail() {
	echo "FAIL: $name: $*" >&2
	cat "$R/out" "$R/log" >&2
	exit 1
}
has() { grep -qF -- "$2" "$1" || fail "'$2' not in $1"; }
hasnt() { ! grep -qF -- "$2" "$1" || fail "'$2' in $1"; }
is_private() { [ "$(ls -l "$1" | cut -c1-10)" = "-rw-------" ] || fail "$1 is readable by others"; }
is_public() { [ "$(ls -l "$1" | cut -c1-10)" = "-rw-r--r--" ] || fail "$1 is not readable by services"; }

setup "connects without exposing the passphrase" 0x43b1
echo old >"$CONF"
chmod 644 "$CONF"
echo "nameserver 192.0.2.1" >"$R/etc/resolv.conf"
run 0 "y
y
my net
$SECRET
"
has "$CONF" 'ssid="my net"'
has "$CONF" 'proto=RSN'
hasnt "$CONF" "$SECRET"
hasnt "$R/log" "$SECRET"
hasnt "$R/out" "$SECRET"
is_private "$CONF"
hasnt "$CONF" update_config
has "$R/etc/systemd/network/30-wlan.network" "Name=wlp3s0"
is_public "$R/etc/systemd/network/30-wlan.network"
is_public "$R/etc/systemd/resolved.conf.d/30-wlan.conf"
has "$R/log" "apt-get -y install linux-headers-6.12.117+deb13-amd64 linux-headers-amd64 "
has "$R/log" "systemctl restart wpa_supplicant@wlp3s0"
has "$R/etc/systemd/resolved.conf.d/30-wlan.conf" "FallbackDNS=192.0.2.1"
grep -E 'download-only|modprobe' "$R/log" | head -n 1 | grep -q download-only || fail "drivers unloaded before the download"

setup "keeps an existing config but makes it private" 0x43a0
echo old >"$CONF"
chmod 644 "$CONF"
run 0 "y
n
"
has "$CONF" old
is_private "$CONF"

setup "does not write a config for an invalid passphrase" 0x43b1
run 1 "y
net
short
"
[ ! -e "$CONF" ] || fail "config was written"

setup "recommends the open source driver" 0x4727
run 1 "
"
has "$R/out" brcmsmac
hasnt "$R/log" apt-get

setup "does nothing without a matching chip" 0x43ba
run 1 ""
hasnt "$R/log" apt-get

setup "refuses CPUs where wl can crash the kernel" 0x43b1
echo "flags : fpu ibt" >"$R/proc/cpuinfo"
echo CONFIG_X86_KERNEL_IBT=y >"$R/boot/config-6.12.117+deb13-amd64"
run 1 "y
"
has "$R/out" ibt=off
hasnt "$R/log" apt-get

setup "enrolls the signing key before loading the driver" 0x43b1
stub mokutil 'case "$1" in --sb-state) echo "SecureBoot enabled" ;; --test-key) echo "mok.pub is not enrolled" ;; esac'
run 0 "y
"
has "$R/log" "mokutil --import"
hasnt "$R/log" modprobe

setup "stops when the module was not built" 0x43b1
stub modinfo 'exit 1'
run 1 "y
"
has "$R/log" dpkg-reconfigure
hasnt "$R/log" modprobe

setup "leaves the connection to NetworkManager" 0x43b1
stub systemctl ''
run 0 "y
"
has "$R/out" NetworkManager
hasnt "$R/log" "-y install wpasupplicant"

setup "leaves an interface configured by ifupdown alone" 0x43b1
echo "iface wlp3s0 inet dhcp" >"$R/etc/network/interfaces"
run 0 "y
"
hasnt "$R/log" "-y install wpasupplicant"

echo "All tests passed."
