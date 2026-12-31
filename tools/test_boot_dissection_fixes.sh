#!/bin/sh
# Host unit tests for boot-23 dissection fixes (Q1-Q11, M1, M2):
# - gbos_usb_fp_quiesce (unbound 2808:a658 deauthorization)
# - gbos_has_sdw_or_intel_audio / gbos_load_soundwire_codecs gating
# - gbos_hwdetect duplicate coldplug skip
# - gbos_camera_legacy_wrapper_gate MIPI/IPU gating
# - gbos_amd_powertool perf.pid immediate cancellation
# - usb/hook.sh static wiring for TRUSTYSTART, CPURC, zygote_next property trigger,
#   on shutdown virtmgr kill, gbos_skip_setup exit 0, and gbos_powerdiag WAKEUP SOURCES.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "ok   $*"; }

HOOK="$ROOT/usb/hook.sh"
HWD="$ROOT/usb/hwdetect.sh"
OPT="$ROOT/usb/optimize.sh"

# 1. gbos_usb_fp_quiesce
sed -n '/^gbos_usb_fp_quiesce() {/,/^}/p' "$HOOK" > "$T/fp.sh"
[ -s "$T/fp.sh" ] || fail "gbos_usb_fp_quiesce missing"
. "$T/fp.sh"
log() { printf '%s\n' "$*" >> "$T/fp.log"; }
USBD="$T/usb"
mkdir -p "$USBD/3-2" "$USBD/3-3/3-3:1.0/driver" "$USBD/3-4"
printf '2808\n' > "$USBD/3-2/idVendor"; printf 'a658\n' > "$USBD/3-2/idProduct"; printf '1\n' > "$USBD/3-2/authorized"
printf '2808\n' > "$USBD/3-3/idVendor"; printf 'a658\n' > "$USBD/3-3/idProduct"; printf '1\n' > "$USBD/3-3/authorized"
printf '13d3\n' > "$USBD/3-4/idVendor"; printf '3563\n' > "$USBD/3-4/idProduct"; printf '1\n' > "$USBD/3-4/authorized"
GBOS_SYS_USB="$USBD" gbos_usb_fp_quiesce
[ "$(cat "$USBD/3-2/authorized")" = "0" ] || fail "unbound 2808:a658 not deauthorized"
[ "$(cat "$USBD/3-3/authorized")" = "1" ] || fail "bound 2808:a658 should stay authorized"
[ "$(cat "$USBD/3-4/authorized")" = "1" ] || fail "other USB device should stay authorized"
printf '1\n' > "$USBD/3-2/authorized"
USB_FP_QUIESCE=0 GBOS_SYS_USB="$USBD" gbos_usb_fp_quiesce
[ "$(cat "$USBD/3-2/authorized")" = "1" ] || fail "USB_FP_QUIESCE=0 opt-out ignored"
ok "gbos_usb_fp_quiesce"

# 2. gbos_has_sdw_or_intel_audio & gbos_load_soundwire_codecs
sed -n '/^gbos_has_sdw_or_intel_audio() {/,/^}/p; /^gbos_load_soundwire_codecs() {/,/^}/p' "$HWD" > "$T/sdw.sh"
[ -s "$T/sdw.sh" ] || fail "SoundWire gating functions missing"
. "$T/sdw.sh"
: > "$T/modprobe.calls"
modprobe() { echo "$*" >> "$T/modprobe.calls"; return 0; }
log() { printf '%s\n' "$*" >> "$T/sdw.log"; }
# AMD-only sysfs
SYS_AMD="$T/sys_amd"
mkdir -p "$SYS_AMD/bus/pci/devices/0000:03:00.6" "$SYS_AMD/bus/acpi/devices/AMDI0010:03"
printf '0x1022\n' > "$SYS_AMD/bus/pci/devices/0000:03:00.6/vendor"
printf '0x040300\n' > "$SYS_AMD/bus/pci/devices/0000:03:00.6/class"
GBOS_SDW_REQ=; GBOS_SYSFS_ROOT="$SYS_AMD" gbos_load_soundwire_codecs "test"
[ ! -s "$T/modprobe.calls" ] || fail "AMD-only should skip SoundWire preload"
# Intel audio PCI
SYS_INT="$T/sys_int"
mkdir -p "$SYS_INT/bus/pci/devices/0000:00:1f.3" "$SYS_INT/bus/acpi/devices"
printf '0x8086\n' > "$SYS_INT/bus/pci/devices/0000:00:1f.3/vendor"
printf '0x040100\n' > "$SYS_INT/bus/pci/devices/0000:00:1f.3/class"
GBOS_SDW_REQ=; GBOS_SYSFS_ROOT="$SYS_INT" gbos_load_soundwire_codecs "test"
[ -s "$T/modprobe.calls" ] || fail "Intel audio PCI should trigger SoundWire preload"
# Cirrus ACPI on AMD
: > "$T/modprobe.calls"
SYS_CS="$T/sys_cs"
mkdir -p "$SYS_CS/bus/pci/devices" "$SYS_CS/bus/acpi/devices/CSC3551:00"
GBOS_SDW_REQ=; GBOS_SYSFS_ROOT="$SYS_CS" gbos_load_soundwire_codecs "test"
[ -s "$T/modprobe.calls" ] || fail "CSC3551 ACPI should trigger SoundWire preload"
ok "SoundWire/Intel preload gating"

# 3. gbos_hwdetect duplicate coldplug skip
sed -n '/^gbos_hwdetect() {/,/^}/p' "$HWD" > "$T/hwd.sh"
. "$T/hwd.sh"
HWDETECT=1; G="$T/nog"; GBOS_FWPATH="$T/fwpath"; mkdir -p "$G"
CP_CALLS=0
gbos_modules_mount() { return 0; }
gbos_modopts() { return 0; }
gbos_load_soundwire_codecs() { :; }
gbos_synaptics_intertouch() { :; }
gbos_coldplug() { CP_CALLS=$((CP_CALLS + 1)); return 0; }
gbos_preload_usb_net() { :; }
gbos_wait_devices() { :; }
gbos_modcache_save() { :; }
gbos_hda_pins() { :; }
gbos_hw_report() { :; }
printf 'amdgpu 1 0 - Live\n' > "$T/mods"
export GBOS_PROC_MODULES="$T/mods"
GBOS_HW_REPORTED=; GBOS_HWDETECT_COLDPLUG_DONE=0
gbos_hwdetect 5
gbos_hwdetect 15
[ "$CP_CALLS" = "1" ] || fail "expected 1 coldplug call across 2 gbos_hwdetect runs, got $CP_CALLS"
ok "gbos_hwdetect duplicate coldplug skip"

# 4. gbos_camera_legacy_wrapper_gate
sed -n '/^gbos_camera_legacy_wrapper_gate() {/,/^}/p' "$HOOK" > "$T/clw.sh"
. "$T/clw.sh"
mount() { echo "$*" >> "$T/clw.mounts"; }
log() { :; }
NR="$T/clw_nr"; mkdir -p "$NR/vendor/etc/init"
: > "$NR/vendor/etc/init/android.hardware.camera.provider@2.7-service-legacy-wrapper.rc"
SYS_NO_MIPI="$T/sys_nomipi"; mkdir -p "$SYS_NO_MIPI/class/video4linux" "$SYS_NO_MIPI/bus/pci/drivers"
: > "$T/clw.mounts"
NEWROOT="$NR" GBOS_SYSFS_ROOT="$SYS_NO_MIPI" GBOS_TMP="$T" gbos_camera_legacy_wrapper_gate
[ -s "$T/clw.mounts" ] || fail "legacy-wrapper should be masked without MIPI/IPU"
: > "$T/clw.mounts"
SYS_MIPI="$T/sys_mipi"; mkdir -p "$SYS_MIPI/class/video4linux/v4l-subdev0" "$SYS_MIPI/bus/pci/drivers"
NEWROOT="$NR" GBOS_SYSFS_ROOT="$SYS_MIPI" GBOS_TMP="$T" gbos_camera_legacy_wrapper_gate
[ ! -s "$T/clw.mounts" ] || fail "legacy-wrapper should stay enabled with v4l-subdev0"
CAMERA_LEGACY_WRAPPER=1 NEWROOT="$NR" GBOS_SYSFS_ROOT="$SYS_NO_MIPI" GBOS_TMP="$T" gbos_camera_legacy_wrapper_gate
[ ! -s "$T/clw.mounts" ] || fail "CAMERA_LEGACY_WRAPPER=1 should keep legacy-wrapper"
ok "gbos_camera_legacy_wrapper_gate"

# 5. gbos_amd_powertool perf.pid immediate cancellation
mkdir -p "$T/pt_state" "$T/pt_cpu/policy0" "$T/pt_pp/platform-profile-0" "$T/pt_psy" "$T/pt_bin"
printf 'powersave\n' > "$T/pt_cpu/policy0/scaling_governor"
printf 'balance_power\n' > "$T/pt_cpu/policy0/energy_performance_preference"
printf 'balanced\n' > "$T/pt_pp/platform-profile-0/profile"
printf 'quiet balanced performance\n' > "$T/pt_pp/platform-profile-0/choices"
printf '#!/bin/sh\necho performance\n' > "$T/pt_bin/getprop"
chmod +x "$T/pt_bin/getprop"
PATH="$T/pt_bin:$PATH" POWERTOOL_STATE_DIR="$T/pt_state" CPUFREQ="$T/pt_cpu" \
  PLATFORM_PROFILE_CLASS="$T/pt_pp" PLATFORM_PROFILE_ACPI="$T/pt_acpi" PSY_ROOT="$T/pt_psy" \
  PERF_DEBOUNCE_S=10 sh "$OPT" powertool set-soc-slider performance &
PERF_BG=$!
_w=0
while [ ! -s "$T/pt_state/perf.pid" ] && [ "$_w" -lt 40 ]; do sleep 0.05; _w=$((_w + 1)); done
[ -s "$T/pt_state/perf.pid" ] || { kill "$PERF_BG" 2>/dev/null || true; fail "perf.pid not created"; }
PATH="$T/pt_bin:$PATH" POWERTOOL_STATE_DIR="$T/pt_state" CPUFREQ="$T/pt_cpu" \
  PLATFORM_PROFILE_CLASS="$T/pt_pp" PLATFORM_PROFILE_ACPI="$T/pt_acpi" PSY_ROOT="$T/pt_psy" \
  PERF_DEBOUNCE_S=10 sh "$OPT" powertool set-soc-slider balanced 1 4
sleep 0.2
if kill -0 "$PERF_BG" 2>/dev/null; then
  kill "$PERF_BG" 2>/dev/null || true
  fail "superseded performance sleeper was not killed"
fi
[ ! -e "$T/pt_state/perf.pid" ] || fail "perf.pid not removed"
[ "$(cat "$T/pt_pp/platform-profile-0/profile")" = "balanced" ] || fail "profile not balanced"
ok "gbos_amd_powertool perf.pid cancellation"

# 6. Static hook.sh wiring checks
grep -qx '    TRUSTYSTART="    # gbos: Trusty VM skipped (TRUSTY_VM=0; software KeyMint/Gatekeeper active)"' "$HOOK" || fail "TRUSTYSTART skip missing"
grep -qx '\$TRUSTYSTART' "$HOOK" || fail "on early-fs missing \$TRUSTYSTART"
grep -qx '  elif \[ "${GBOS_AMD_POWERTOOL_ACTIVE:-0}" = 1 \]; then CPURC="# gbos: AMD powertool sets balanced CPU/EPP at boot_completed"' "$HOOK" || fail "CPURC AMD skip missing"
grep -qx 'on property:persist.zygote.zygote_next.start_on_boot=true' "$HOOK" || fail "zygote_next property trigger missing"
grep -qx 'on shutdown' "$HOOK" || fail "on shutdown section missing"
grep -q 'pkill -9 -x virtmgr' "$HOOK" || fail "virtmgr shutdown kill missing"
grep -q 'am start --user 10 -n com.google.android.apps.nexuslauncher/.NexusLauncherActivity.*|| true' "$HOOK" || fail "gbos_skip_setup trailing am start fix missing"
grep -q 'echo === WAKEUP SOURCES ===' "$HOOK" || fail "gbos_powerdiag WAKEUP SOURCES missing"
grep -q '^  gbos_usb_fp_quiesce$' "$HOOK" || fail "gbos_usb_fp_quiesce not called"
grep -q '^gbos_camera_legacy_wrapper_gate$' "$HOOK" || fail "gbos_camera_legacy_wrapper_gate not called"
ok "hook.sh static wiring"

# 7. gbos_hw_report survives missing and unwritable GBOS_TMP under BusyBox ash
sed -n '/^gbos_hw_report() {/,/^}/p' "$HWD" > "$T/hwr.sh"
[ -s "$T/hwr.sh" ] || fail "gbos_hw_report missing"
BB="$ROOT/kernel/out/busybox"
[ -x "$BB" ] && ASH="$BB sh" || ASH="sh"
mkdir -p "$T/hwr_log1" "$T/hwr_log2"
# Case A: missing nested directory gets created
$ASH -c '
  . "$1"
  L="$2"
  GBOS_TMP="$3/no-such-tmp/sub"
  log() { :; }
  gbos_report_camera_bus_devices() { :; }
  gbos_report_camera_probe_state() { :; }
  gbos_report_thermal() { :; }
  gbos_report_input() { :; }
  dmesg() { echo "amdgpu: test"; }
  gbos_hw_report
  echo SURVIVED
' _ "$T/hwr.sh" "$T/hwr_log1" "$T" > "$T/hwr1.out" 2>&1 || fail "gbos_hw_report crashed on missing GBOS_TMP"
grep -q '^SURVIVED$' "$T/hwr1.out" || fail "gbos_hw_report exited early on missing GBOS_TMP"
[ -s "$T/hwr_log1/hwdetect.txt" ] || fail "hwdetect.txt not written on missing GBOS_TMP"
grep -q 'amdgpu: test' "$T/hwr_log1/hwdetect.txt" || fail "cached dmesg missing from hwdetect.txt"
# Case B: unwritable/invalid directory falls back to /dev/null without exiting shell
$ASH -c '
  . "$1"
  L="$2"
  GBOS_TMP="/dev/null/cannot-mkdir"
  log() { :; }
  gbos_report_camera_bus_devices() { :; }
  gbos_report_camera_probe_state() { :; }
  gbos_report_thermal() { :; }
  gbos_report_input() { :; }
  dmesg() { echo "amdgpu: test"; }
  gbos_hw_report
  echo SURVIVED
' _ "$T/hwr.sh" "$T/hwr_log2" > "$T/hwr2.out" 2>&1 || fail "gbos_hw_report crashed on unwritable GBOS_TMP"
grep -q '^SURVIVED$' "$T/hwr2.out" || fail "gbos_hw_report exited early on unwritable GBOS_TMP"
[ -s "$T/hwr_log2/hwdetect.txt" ] || fail "hwdetect.txt not written on unwritable GBOS_TMP"
ok "gbos_hw_report missing/unwritable GBOS_TMP (BusyBox ash)"

echo "BOOT_DISSECTION_FIXES_TEST_PASS"
