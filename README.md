# debian wl autoconfiguration script

Shell script that automatically installs and configures [wl drivers](https://packages.debian.org/search?keywords=broadcom-sta-dkms) and [wpa_supplicant](https://packages.debian.org/search?keywords=wpasupplicant) as a systemd service on Debian Standard. Written for Debian 12 and newer. The original version was tested on Debian 12 Standard with the Broadcom BCM4352 chip.

**This version has not been tested on a real chip yet.** It is tested automatically in Debian 12, 13 and testing VMs, where the driver is built and loaded and the script connects to a simulated network. If you run it on real hardware, please open an issue with your PCI ID, Debian version and result.

## Do you need this?

Only if your chip has no working open source driver. The script checks this for you (`grep -il 0x14e4 /sys/bus/pci/devices/*/vendor` lists Broadcom devices).

| PCI ID (14e4:...) | Driver |
| --- | --- |
| 4313, 432a, 432d, 4358, 4359, 4360, 4365, 43a0, 43b1 (e.g. BCM43142, BCM4352, BCM4360) | wl, use this script |
| 4311, 4312, 4315, 4328, 4329, 432b, 432c, 4331 | [b43](https://wiki.debian.org/bcm43xx) |
| 0576, 4353, 4357, 4727 | [brcmsmac](https://wiki.debian.org/brcm80211) |

**Security:** wl is a closed source driver from 2015 without security updates. Known flaws in it, such as [CVE-2019-9501](https://security-tracker.debian.org/tracker/CVE-2019-9501) and [CVE-2019-9502](https://security-tracker.debian.org/tracker/CVE-2019-9502), may be unfixed, and no script can change that. If you can, replace the Wi-Fi card instead.

**Newer Intel CPUs:** wl is incompatible with a kernel protection (IBT) used on 11th generation and newer Intel CPUs. The script stops there instead of risking a crash at every boot.

## Requirements

- A [Broadcom wireless LAN chip](https://wiki.debian.org/wl) that needs wl, on amd64 or i386
- Debian 12 or newer with the `non-free` component enabled
- [git](https://packages.debian.org/search?keywords=git)
- An internet connection
- A WPA2 Personal network (wl has problems with WPA3, and WPA1/TKIP is refused)

## Usage

Clone this Repository:

```bash
git clone https://github.com/b-u-d/debian_wl_autoconfig.git
cd debian_wl_autoconfig
```

Run the script as root:

```bash
sudo ./debian_wl_autoconfig.sh
```

With Secure Boot, the script enrolls the key that signs the driver. It then asks you to reboot, confirm the key and run it again.

If NetworkManager is running or `/etc/network/interfaces` already configures the interface, the script only installs the driver.

Otherwise it installs systemd-resolved for DNS, which replaces `/etc/resolv.conf`. The previous file is kept as `/etc/.resolv.conf.systemd-resolved.bak`, and its servers as a fallback in `/etc/systemd/resolved.conf.d/30-wlan.conf`.

## Tests

```bash
./test.sh
```

`e2e.sh` changes the system it runs on. It is run in throwaway VMs by GitHub Actions.
