#!/bin/sh
# Runs the script on a real Debian system, as root. Only for disposable VMs, see .github/workflows/test.yml.
# Everything is real except the chip: its PCI ID is faked and mac80211_hwsim provides the wireless interface.
set -eu
# shellcheck disable=SC2089 # The quotes are part of the passphrase
SECRET='pass "word" \1#x'

modprobe mac80211_hwsim radios=2
udevadm settle

# The second radio is the access point, in its own network namespace
ap=$(basename "$(find /sys/class/net/ -name 'wl*' | sort | tail -n 1)")
ip netns add ap
iw phy "$(cat "/sys/class/net/$ap/phy80211/name")" set netns name ap
ip -n ap addr add 192.168.77.1/24 dev "$ap"
cat >hostapd.conf <<END
interface=$ap
ssid=my net
hw_mode=g
channel=1
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$SECRET
END
ip netns exec ap hostapd -B hostapd.conf
ip netns exec ap dnsmasq --port=0 --interface="$ap" --dhcp-range=192.168.77.10,192.168.77.20

mkdir -p pci/0
echo 0x14e4 >pci/0/vendor
echo 0x43b1 >pci/0/device
sed -e "s#/sys/bus/pci/devices#$PWD/pci#" -e 's/" = wl \]/" = mac80211_hwsim ]/' debian_wl_autoconfig.sh >script.sh

# expect provides the terminal that wpa_passphrase needs
# shellcheck disable=SC2090
export SECRET
expect -c 'set timeout 900
	spawn sh script.sh
	expect "Install wl anyway?" { send "y\r" }
	expect "Enter SSID:" { send "my net\r" }
	expect "Enter passphrase" { sleep 1; send -- "$env(SECRET)\r" }
	expect eof
	exit [lindex [wait] 3]' | tee output
grep '^Complete' output
if grep -F "$SECRET" output; then exit 1; fi

echo "Checking the result..."
lsmod | grep '^wl '
modinfo -F signer wl | grep .
client=$(basename "$(find /sys/class/net/ -name 'wl*')")
conf="/etc/wpa_supplicant/wpa_supplicant-$client.conf"
[ "$(stat -c '%a %U' "$conf")" = "600 root" ]
if grep -F "$SECRET" "$conf"; then exit 1; fi
iw dev "$client" link | grep 'SSID: my net'
ip -4 addr show "$client" | grep 'inet 192.168.77.'

echo "Running it again, keeping the configuration..."
printf 'y\nn\n' | sh script.sh
echo "All checks passed."
