#!/bin/sh
# Unit test of DEVICE_POWER_SAVING: optimize.sh gbos_device_power against a fake /sys. No root, nothing on this machine is touched.
#   sh tools/test_device_power.sh        (also: busybox sh tools/test_device_power.sh)
set -u
U=$(cd "$(dirname "$0")/.." && pwd)/usb
T=$(mktemp -d "${TMPDIR:-/tmp}/devpower.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else fails=$((fails+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
sed -n '/^# --- device power saving/,/^# --- end device power saving ---/p' "$U/optimize.sh" > "$T/b.sh"; [ -s "$T/b.sh" ] || { echo "FAIL no block"; exit 1; }
. "$T/b.sh"
DEVSYS=$T/sys; KMSG=$T/kmsg
pci() {
  d=$DEVSYS/bus/pci/devices/$1; mkdir -p "$d/power" "$DEVSYS/drv/$3"
  echo "$2" > "$d/class"; echo "${4:-on}" > "$d/power/control"
  [ -n "${5:-}" ] && echo "$5" > "$d/vendor"
  [ -n "${6:-}" ] && echo "$6" > "$d/device"
  [ "$3" = - ] || ln -s "../../../../drv/$3" "$d/driver"
}
usb() {
  d=$DEVSYS/bus/usb/devices/$1; mkdir -p "$d/power"
  echo "$2" > "$d/removable"; echo "$3" > "$d/bDeviceClass"; echo on > "$d/power/control"
  [ -n "${4:-}" ] && echo "$4" > "$d/idVendor"
  [ -n "${5:-}" ] && echo "$5" > "$d/idProduct"
  shift 5
  n=0; for c in "$@"; do mkdir -p "$d/x:1.$n"; echo "$c" > "$d/x:1.$n/bInterfaceClass"; n=$((n+1)); done
}
p() { cat "$DEVSYS/bus/$1/devices/$2/power/control"; }
mkdir -p "$DEVSYS/module/pcie_aspm/parameters"; echo "default performance powersave [powersupersave] " > "$T/after"
pci nvme 0x010802 nvme on 0x15b7 0x5017
pci wifi 0x028000 iwlwifi on 0x8086 0x2725
pci ath 0x028000 ath11k_pci on 0x17cb 0x1103
pci mt7921_drv 0x028000 mt7921e on 0x14c3 0x0608
pci mt7921_id 0x028000 other_wifi on 0x14C3 0x7961
pci gpu 0x030000 i915
pci xhci 0x0c0330 xhci_hcd
pci bridge 0x060400 pcieport
pci nodriver 0x118000 -
pci asleep 0x040100 snd auto
usb bt fixed e0 8087 0029 e0 e0
usb fp fixed ff 27c6 6384 ff
usb camera_uvc_id fixed ef 13D3 5463 0e 0e
usb camera_uvc_cls fixed ef 04f2 b729 0e 0e
usb mt7921_bt fixed e0 13d3 3563 e0 e0
usb mt7921_usb fixed ff 14c3 7961 ff
usb touch fixed 00 04f3 2c1b 03
usb keyscam fixed 00 0bda 5500 0e 03
usb disk fixed 00 0781 5583 08
usb hub fixed 09 1d6b 0003 09
usb mouse removable 00 046d c52b 03
usb stick removable 00 0951 1666 08
usb webcam removable ef 046d 0825 0e
usb dock_hid removable 09 0bda 5411 09 03
usb unsure unknown ff 1234 5678 ff
# Nested USB child behind a removable dock hub must stay awake even if marked fixed
mkdir -p "$DEVSYS/usb_real/usb1/1-2/1-2.3/power"
echo removable > "$DEVSYS/usb_real/usb1/1-2/removable"
echo fixed > "$DEVSYS/usb_real/usb1/1-2/1-2.3/removable"
echo ff > "$DEVSYS/usb_real/usb1/1-2/1-2.3/bDeviceClass"
echo on > "$DEVSYS/usb_real/usb1/1-2/1-2.3/power/control"
ln -s "../../../usb_real/usb1/1-2/1-2.3" "$DEVSYS/bus/usb/devices/1-2.3"

gbos_device_power
is "disk and Intel Wi-Fi may sleep" "$(p pci nvme) $(p pci wifi)" "auto auto"
is "ath11k and MT7921 Wi-Fi stay awake" "$(p pci ath) $(p pci mt7921_drv) $(p pci mt7921_id)" "on on on"
is "graphics, USB controller, bridge, no driver: untouched" "$(p pci gpu) $(p pci xhci) $(p pci bridge) $(p pci nodriver)" "on on on on"
is "built-in Intel BT and fingerprint may sleep" "$(p usb bt) $(p usb fp)" "auto auto"
is "UVC webcam (13d3:5463 and class 0e) stay awake" "$(p usb camera_uvc_id) $(p usb camera_uvc_cls)" "on on"
is "MT7921 BT/Wi-Fi USB (13d3:3563, 14c3:7961) stay awake" "$(p usb mt7921_bt) $(p usb mt7921_usb)" "on on"
is "touchscreen, HID combo, disk, hub stay awake" "$(p usb touch) $(p usb keyscam) $(p usb disk) $(p usb hub)" "on on on on"
is "removable dock/HID/stick/webcam/unsure and child of removable dock stay awake" "$(p usb mouse) $(p usb stick) $(p usb webcam) $(p usb dock_hid) $(p usb unsure) $(p usb 1-2.3)" "on on on on on on"
is "the links' policy is asked for" "$(cat "$DEVSYS/module/pcie_aspm/parameters/policy")" powersupersave
is "one line in the kernel log" "$(cat "$KMSG")" "gbos-device-power: PCI Express links: powersupersave; may sleep now: 2 PCI and 2 built-in USB devices"
# as the kernel shows it: every policy, the active one in brackets; and a computer without the switch
is "the active policy is read out of the brackets" "$(sed 's/.*\[\(.*\)\].*/\1/' "$T/after")" powersupersave
rm -r "$DEVSYS/module"; out=$(gbos_device_power 2>&1)
is "no switch for the links: said, no error" "$out/$(cat "$KMSG")" "/gbos-device-power: PCI Express links: no switch; may sleep now: 0 PCI and 0 built-in USB devices"
grep -q '^\[ "$(getprop ro.gbos.device_power_saving)" != 1 \] || gbos_device_power$' "$U/optimize.sh"
is "optimize.sh gates gbos_device_power behind ro.gbos.device_power_saving=1" $? 0
grep -q 'DEVICE_POWER_SAVING:-0}" = 1 \] && echo "ro.gbos.device_power_saving=1"' "$U/hook.sh"
is "hook.sh sets ro.gbos.device_power_saving=1 from DEVICE_POWER_SAVING=1" $? 0
grep -q '^#@option DEVICE_POWER_SAVING$' "$U/gbos.cfg"
is "gbos.cfg declares #@option DEVICE_POWER_SAVING" $? 0
[ "$fails" = 0 ] && echo DEVICE_POWER_TEST_PASS || { echo "$fails failed"; exit 1; }
