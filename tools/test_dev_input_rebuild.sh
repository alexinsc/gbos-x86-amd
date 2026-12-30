#!/bin/sh
# Host test for usb/hook.sh gbos_rebuild_dev_input: rebuilding /dev/input from /sys/class/input/*/dev
# removes stale stage0 nodes left by HDMI audio unbind / USB disconnects so ueventd performs a fresh
# mknod() (firing IN_CREATE for Android EventHub) on first hotplug.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }

sed -n '/^gbos_rebuild_dev_input() {/,/^}/p' "$ROOT/usb/hook.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || fail "gbos_rebuild_dev_input missing from hook.sh"
grep -q '^gbos_rebuild_dev_input$' "$ROOT/usb/hook.sh" || fail "gbos_rebuild_dev_input not called in hook.sh"
. "$T/fn.sh"

log() { printf '%s\n' "$*" >> "$T/log"; }
mknod() {
  [ "$1" = -m ] && [ "$2" = 0660 ] && [ "$4" = c ] || { echo "unexpected mknod $*" >> "$T/errors"; return 1; }
  case "$5:$6" in *[!0-9:]*|:*) echo "bad major:minor $*" >> "$T/errors"; return 1 ;; esac
  echo "$3 $5:$6" >> "$T/mknods"
  : > "$3"
}

mkdev() {
  mkdir -p "$SYS/class/input/$1"
  printf '%s\n' "$2" > "$SYS/class/input/$1/dev"
}

# Case 1: ASUS VivoBook HDA reprobe scenario (event5, event6, event9 orphaned in /dev/input).
SYS=$T/c1-sys
DEV=$T/c1-dev
mkdir -p "$SYS/class/input" "$DEV/by-id"
for n in event0 event1 event2 event3 event4 event5 event6 event7 event8 event9 event10 event11 mice mouse0; do
  : > "$DEV/$n"
done
mkdev event0 13:64
mkdev event1 13:65
mkdev event2 13:66
mkdev event3 13:67
mkdev event4 13:68
mkdev event7 13:71
mkdev event8 13:72
mkdev event10 13:74
mkdev event11 13:75
mkdev mice 13:63
mkdev mouse0 13:32
mkdir -p "$SYS/class/input/input0" "$SYS/class/input/input1"

GBOS_SYSFS_ROOT=$SYS GBOS_DEV_INPUT=$DEV gbos_rebuild_dev_input

for gone in event5 event6 event9 input0 input1; do
  [ ! -e "$DEV/$gone" ] || fail "stale or non-dev node remained: $gone"
done
for pair in "event0 13:64" "event1 13:65" "event2 13:66" "event3 13:67" "event4 13:68" \
            "event7 13:71" "event8 13:72" "event10 13:74" "event11 13:75" "mice 13:63" "mouse0 13:32"; do
  name=${pair% *}
  [ -e "$DEV/$name" ] || fail "missing rebuilt node: $name"
  grep -qxF "$DEV/$name ${pair#* }" "$T/mknods" || fail "mknod missing or wrong for $pair"
done
[ -d "$DEV/by-id" ] || fail "by-id subdirectory was removed"
grep -qxF 'hook: rebuilt /dev/input from sysfs (removed 14, created 11)' "$T/log" || fail "unexpected log: $(cat "$T/log")"
! grep -q 'failed to recreate' "$T/log" || fail "unexpected failure log: $(cat "$T/log")"

# Case 2: Empty/missing sysfs dev guard must not wipe existing /dev/input nodes.
rm -f "$T/log" "$T/mknods"
SYS=$T/c2-sys
DEV=$T/c2-dev
mkdir -p "$SYS/class/input/input0" "$DEV"
: > "$DEV/event0"
GBOS_SYSFS_ROOT=$SYS GBOS_DEV_INPUT=$DEV gbos_rebuild_dev_input
[ -e "$DEV/event0" ] || fail "event0 wiped when sysfs had no dev files"
[ ! -e "$T/mknods" ] || fail "mknod called when sysfs had no dev files"

# Case 3: Malformed dev files are skipped while valid entries succeed and failure is logged.
rm -f "$T/log" "$T/mknods"
SYS=$T/c3-sys
DEV=$T/c3-dev
mkdir -p "$SYS/class/input" "$DEV"
: > "$DEV/event0"
mkdev event0 13:64
mkdev event_bad badval
mkdev event_empty_minor 13:
GBOS_SYSFS_ROOT=$SYS GBOS_DEV_INPUT=$DEV gbos_rebuild_dev_input
[ -e "$DEV/event0" ] || fail "valid event0 not created in case 3"
[ ! -e "$DEV/event_bad" ] || fail "event_bad should have been skipped"
[ ! -e "$DEV/event_empty_minor" ] || fail "event_empty_minor should have been skipped"
grep -qxF 'hook: failed to recreate some /dev/input nodes from sysfs' "$T/log" || fail "missing failure log: $(cat "$T/log")"
grep -qxF 'hook: rebuilt /dev/input from sysfs (removed 1, created 1)' "$T/log" || fail "unexpected summary log: $(cat "$T/log")"

[ ! -e "$T/errors" ] || fail "$(cat "$T/errors")"
sh -n "$ROOT/usb/hook.sh"
echo "DEV_INPUT_REBUILD_TEST_PASS"
