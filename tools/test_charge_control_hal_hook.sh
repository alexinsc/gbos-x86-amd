#!/bin/sh
# CHARGE_CONTROL_HAL wiring in usb/hook.sh: off by default, needs executable binary, emits valid gbos.rc service block.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
bad() { echo "FAIL: $*"; fail=1; }

sed -n '/^# --- charge control HAL ---/,/^# --- end charge control HAL ---/p' "$ROOT/usb/hook.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || { echo "FAIL: marker block 'charge control HAL' not found in hook.sh"; exit 1; }
. "$T/fn.sh"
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
grep -q '^    interface aidl com.android.desktop.power.IDesktopPowerChargeControl/default$' "$T/rc" || bad "interface line"
! grep -q '\$' "$T/rc" || bad "unexpected \$ in rc block"
grep -q 'open gbos_charge_control_hal selected' "$T/log" || bad "no selection log line"

# 4. static wiring
grep -q '^  gbos_charge_control_hal_select$' "$ROOT/usb/hook.sh" || bad "hook.sh does not call gbos_charge_control_hal_select"
grep -Fq '$GBOS_CHARGE_CONTROL_HAL_RC' "$ROOT/usb/hook.sh" || bad "gbos.rc heredoc does not include GBOS_CHARGE_CONTROL_HAL_RC"
grep -q '^#CHARGE_CONTROL_HAL=1$' "$ROOT/usb/gbos.cfg" || bad "usb/gbos.cfg should keep CHARGE_CONTROL_HAL=1 commented (opt-in)"

[ $fail = 0 ] && echo "CHARGE_CONTROL_HAL_HOOK_TEST_PASS"
exit $fail
