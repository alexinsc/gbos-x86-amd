#!/bin/sh
# CHARGE_CONTROL_HAL, IGoogleBattery VINTF, and GBOS_SEPOLICY wiring in usb/hook.sh.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "FAIL: $*"; fail=1; }

sed -n '/^# --- charge control HAL ---/,/^# --- end charge control HAL ---/p' "$ROOT/usb/hook.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || { echo "FAIL: marker block 'charge control HAL' not found in hook.sh"; exit 1; }
. "$T/fn.sh"

sed -n '/^# --- sepolicy ---/,/^# --- end sepolicy ---/p' "$ROOT/usb/hook.sh" > "$T/sep.sh"
[ -s "$T/sep.sh" ] || { echo "FAIL: marker block 'sepolicy' not found in hook.sh"; exit 1; }
. "$T/sep.sh"

log() { printf '%s\n' "$*" >> "$T/log"; }

reset() { rm -f "$T/log"; : > "$T/log"; GBOS_CHARGE_CONTROL_HAL_RC=stale; }
G=$T/gbos; mkdir -p "$G"

# 1. CHARGE_CONTROL_HAL unset or 0: nothing selected
reset; unset CHARGE_CONTROL_HAL; gbos_charge_control_hal_select
[ -z "$GBOS_CHARGE_CONTROL_HAL_RC" ] || bad "selected without CHARGE_CONTROL_HAL=1"
reset; CHARGE_CONTROL_HAL=0; gbos_charge_control_hal_select
[ -z "$GBOS_CHARGE_CONTROL_HAL_RC" ] || bad "selected with CHARGE_CONTROL_HAL=0"

# 2. CHARGE_CONTROL_HAL=1 with missing or non-executable binary: not selected, logged
reset; CHARGE_CONTROL_HAL=1; gbos_charge_control_hal_select
[ -z "$GBOS_CHARGE_CONTROL_HAL_RC" ] || bad "selected with missing binary"
grep -q 'CHARGE_CONTROL_HAL=1 but gbos/gbos_charge_control_hal is missing' "$T/log" || bad "no log line for missing binary"
: > "$G/gbos_charge_control_hal"; chmod 644 "$G/gbos_charge_control_hal"
reset; gbos_charge_control_hal_select
[ -z "$GBOS_CHARGE_CONTROL_HAL_RC" ] || bad "selected non-executable binary"

# 3. CHARGE_CONTROL_HAL=1 with executable binary: service block emitted
chmod 755 "$G/gbos_charge_control_hal"
reset; gbos_charge_control_hal_select
printf '%s\n' "$GBOS_CHARGE_CONTROL_HAL_RC" > "$T/rc"
grep -q '^service gbos_charge_control_hal /postinstall/gbos/gbos_charge_control_hal$' "$T/rc" || bad "service line"
grep -q '^    user root$' "$T/rc" || bad "user root"
grep -q '^    group root$' "$T/rc" || bad "group root"
grep -q '^    seclabel u:r:hal_desktop_charge_control_default:s0$' "$T/rc" || bad "seclabel"
grep -q '^    interface aidl com.android.desktop.power.IDesktopPowerChargeControl/default$' "$T/rc" || bad "IDesktopPowerChargeControl interface line"
grep -q '^    interface aidl vendor.google.google_battery.IGoogleBattery/default$' "$T/rc" || bad "IGoogleBattery interface line"
! grep -q '\$' "$T/rc" || bad "unexpected \$ in rc block"
grep -q 'open gbos_charge_control_hal selected' "$T/log" || bad "no selection log line"

# 4. gbos_charge_control_vintf (mock root with GBOS_VINTF_NO_MOUNT=1)
MOCK_ROOT=$T/mock_root
VINTF_DIR=$MOCK_ROOT/vendor/etc/vintf/manifest
mkdir -p "$VINTF_DIR"
printf '<manifest version="9.0" type="device"/>\n' > "$VINTF_DIR/existing.xml"
GBOS_TMP=$T/tmp
export GBOS_TMP

# 4a. Skipped when CHARGE_CONTROL_HAL=0 / GBOS_CHARGE_CONTROL_HAL_RC empty
GBOS_CHARGE_CONTROL_HAL_RC= GBOS_VINTF_NO_MOUNT=1 gbos_charge_control_vintf "$MOCK_ROOT"
[ ! -e "$VINTF_DIR/vendor.google.google_battery.xml" ] || bad "vintf XML written when CHARGE_CONTROL_HAL disabled"

# 4b. Written with exact content, mode 0644, existing XMLs preserved when enabled
CHARGE_CONTROL_HAL=1; reset; gbos_charge_control_hal_select
GBOS_VINTF_NO_MOUNT=1 gbos_charge_control_vintf "$MOCK_ROOT"
GB_XML=$VINTF_DIR/vendor.google.google_battery.xml
[ -f "$GB_XML" ] || bad "vendor.google.google_battery.xml not written"
[ -f "$VINTF_DIR/existing.xml" ] || bad "existing.xml not preserved"
grep -q '^<manifest version="9.0" type="device">$' "$GB_XML" || bad "xml manifest header"
grep -q '^    <hal format="aidl">$' "$GB_XML" || bad "xml hal header"
grep -q '^        <name>vendor.google.google_battery</name>$' "$GB_XML" || bad "xml name"
grep -q '^        <fqname>IGoogleBattery/default</fqname>$' "$GB_XML" || bad "xml fqname"
grep -q '^    </hal>$' "$GB_XML" || bad "xml hal close"
grep -q '^</manifest>$' "$GB_XML" || bad "xml manifest close"
XML_MODE=$(stat -c '%a' "$GB_XML" 2>/dev/null || stat -f '%Lp' "$GB_XML")
[ "$XML_MODE" = 644 ] || bad "vendor.google.google_battery.xml mode is $XML_MODE, expected 644"
[ ! -e "$GBOS_TMP/vintf_manifest" ] || bad "staging dir vintf_manifest not cleaned up"

# 5. GBOS_SEPOLICY behavior
mkdir -p "$G/ksu"
: > "$G/ksu/sepolicy.rule"
rm -f "$T/log"; : > "$T/log"
unset GBOS_SEPOLICY; GBOS_SEPOLICY_EXEC=stale; gbos_sepolicy_rc
[ "$GBOS_SEPOLICY_EXEC" = "    exec u:r:ksu:s0 root root -- /data/adb/ksud sepolicy apply /postinstall/gbos/ksu/sepolicy.rule" ] || bad "GBOS_SEPOLICY default exec mismatch: [$GBOS_SEPOLICY_EXEC]"
rm -f "$T/log"; : > "$T/log"
GBOS_SEPOLICY=0; GBOS_SEPOLICY_EXEC=stale; gbos_sepolicy_rc
[ -z "$GBOS_SEPOLICY_EXEC" ] || bad "GBOS_SEPOLICY=0 should leave GBOS_SEPOLICY_EXEC empty"
rm -f "$G/ksu/sepolicy.rule"
unset GBOS_SEPOLICY; GBOS_SEPOLICY_EXEC=stale; gbos_sepolicy_rc
[ -z "$GBOS_SEPOLICY_EXEC" ] || bad "missing sepolicy.rule should leave GBOS_SEPOLICY_EXEC empty"

# 6. static wiring & critical ordering
grep -q '^  gbos_charge_control_hal_select$' "$ROOT/usb/hook.sh" || bad "hook.sh does not call gbos_charge_control_hal_select"
grep -Fq '$GBOS_CHARGE_CONTROL_HAL_RC' "$ROOT/usb/hook.sh" || bad "gbos.rc heredoc does not include GBOS_CHARGE_CONTROL_HAL_RC"
grep -q '^#CHARGE_CONTROL_HAL=1$' "$ROOT/usb/gbos.cfg" || bad "usb/gbos.cfg should keep CHARGE_CONTROL_HAL=1 commented (opt-in)"

VINTF_LINE=$(grep -n '^gbos_charge_control_vintf /new$' "$ROOT/usb/hook.sh" | head -n1 | cut -d: -f1)
WEAVER_LINE=$(grep -n '^W=/new/vendor/etc/vintf/manifest/android.hardware.weaver-service.android-desktop.xml$' "$ROOT/usb/hook.sh" | head -n1 | cut -d: -f1)
[ -n "$VINTF_LINE" ] || bad "hook.sh does not call gbos_charge_control_vintf /new"
[ -n "$WEAVER_LINE" ] || bad "weaver.xml line not found in hook.sh"
if [ -n "$VINTF_LINE" ] && [ -n "$WEAVER_LINE" ]; then
  [ "$VINTF_LINE" -lt "$WEAVER_LINE" ] || bad "gbos_charge_control_vintf /new (line $VINTF_LINE) must be strictly before weaver.xml (line $WEAVER_LINE)"
fi

grep -q '^  gbos_sepolicy_rc$' "$ROOT/usb/hook.sh" || bad "hook.sh does not call gbos_sepolicy_rc"
grep -q '^service gbos_ksu /system/bin/sh /postinstall/gbos/ksu/install.sh \$N \${KSU_MANAGER:-1} \${GBOS_SEPOLICY:-1}$' "$ROOT/usb/hook.sh" || bad "service gbos_ksu missing 3rd arg \${GBOS_SEPOLICY:-1}"
[ "$(grep -cF 'start gbos_ksu' "$ROOT/usb/hook.sh")" = 2 ] || bad "expected exactly 2 occurrences of start gbos_ksu in hook.sh"
awk '
  /^on post-fs-data$/ { in_pfd=1; saw_sep=0; next }
  in_pfd && /^[a-z]/ { in_pfd=0 }
  in_pfd && /^\$GBOS_SEPOLICY_EXEC$/ { saw_sep=1; next }
  in_pfd && /^    start gbos_ksu$/ { if (saw_sep) found=1 }
  END { exit (found ? 0 : 1) }
' "$ROOT/usb/hook.sh" || bad "\$GBOS_SEPOLICY_EXEC not placed inside on post-fs-data before start gbos_ksu"
grep -q '^#GBOS_SEPOLICY=1$' "$ROOT/usb/gbos.cfg" || bad "usb/gbos.cfg missing plain comment #GBOS_SEPOLICY=1"
! grep -q '^#@option GBOS_SEPOLICY$' "$ROOT/usb/gbos.cfg" || bad "GBOS_SEPOLICY must not be an #@option"

[ $fail = 0 ] && echo "CHARGE_CONTROL_HAL_HOOK_TEST_PASS"
exit $fail
