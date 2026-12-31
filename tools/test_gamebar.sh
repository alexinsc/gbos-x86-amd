#!/bin/sh
# Test gbOS86 Game Bar: usb/gamebar_prep.sh (syntax + fake root /data/gbos-gamebar), optional hook.sh integration
# when present, and built APK verification (apksigner verify + aapt2 dump badging package/label check).
# Prints GAMEBAR_TEST_PASS on success.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
U=$ROOT/usb
T=$(mktemp -d "${TMPDIR:-/tmp}/gbos-gamebar.XXXXXX")
trap 'rm -rf "$T"' EXIT
n=0; fails=0
ok()   { n=$((n+1)); echo "ok   $1"; }
bad()  { n=$((n+1)); fails=$((fails+1)); echo "FAIL $1"; }
skip() { echo "SKIP $1"; }

# 1. Syntax check
sh -n "$U/gamebar_prep.sh" && ok "gamebar_prep.sh syntax" || bad "gamebar_prep.sh syntax"

# 2. Fake /data/gbos-gamebar tests for usb/gamebar_prep.sh
G=$T/g; mkdir -p "$G/apps" "$G/logs/boot-7"
echo apk > "$G/apps/gbos86-gamebar.apk"
B=$T/bin; mkdir -p "$B"
# BusyBox on Android accepts numeric uid:gid only (no /etc/passwd).
printf '#!/bin/sh\ncase "$1" in *[!0-9:]*) echo "chown: unknown user/group $1" >&2; exit 1;; esac\necho "chown $*" >> %s/calls\n' "$T" > "$B/chown"
printf '#!/bin/sh\necho "setprop $*" >> %s/calls\n' "$T" > "$B/setprop"
chmod +x "$B/chown" "$B/setprop"
prep() { : > "$T/calls"; PATH=$B:$PATH GBOS_GAMEBAR_DIR=$T/data/gbos-gamebar sh "$U/gamebar_prep.sh" "$G" 7; }
D=$T/data/gbos-gamebar; mkdir -p "$T/data"
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

prep; r=$?
[ $r = 0 ] && cmp -s "$G/apps/gbos86-gamebar.apk" "$D/helper.apk" && ok "prep copies APK to helper.apk" || bad "copy: $r"
[ "$(mode "$D/helper.apk")" = 644 ] && [ "$(mode "$D")" = 755 ] && ok "helper.apk 0644 in 0755 dir" || bad "modes: $(mode "$D/helper.apk") $(mode "$D")"
grep -q "^chown 0:0 $D$" "$T/calls" && grep -q "^chown 0:0 $D/helper.apk$" "$T/calls" && ok "dir and APK chowned 0:0" || bad "chown: $(cat "$T/calls")"
grep -q '^setprop ctl.start gbos_gamebar$' "$T/calls" && ok "prep starts gbos_gamebar" || bad "setprop: $(cat "$T/calls")"
[ ! -e "$D/helper.apk.new" ] && ok "no temporary helper.apk.new left" || bad "helper.apk.new left"

echo apk2 > "$G/apps/gbos86-gamebar.apk"; chmod 0666 "$D/helper.apk"; prep
cmp -s "$G/apps/gbos86-gamebar.apk" "$D/helper.apk" && [ "$(mode "$D/helper.apk")" = 644 ] && ok "changed APK replaces helper.apk and resets mode" || bad "replace"

rm "$G/apps/gbos86-gamebar.apk"; prep; r=$?
[ $r = 0 ] && ! grep -q setprop "$T/calls" && grep -q 'not started' "$G/logs/boot-7/gamebar.txt" && ok "missing APK: helper not started, logged" || bad "missing apk: $r"

echo apk3 > "$G/apps/gbos86-gamebar.apk"; chmod 0000 "$G/apps/gbos86-gamebar.apk"
prep 2>/dev/null; r=$?; chmod 0644 "$G/apps/gbos86-gamebar.apk"
[ $r != 0 ] && ! grep -q setprop "$T/calls" && ok "unreadable APK: helper not started, non-zero exit" || bad "unreadable apk: $r"

# 3. Optional hook.sh / gbos.cfg integration checks (once wired by integrator)
if grep -q '^# --- gamebar service' "$U/hook.sh"; then
  sed -n '/^# --- gamebar service/,/^# --- end gamebar service ---/p' "$U/hook.sh" > "$T/f.sh"
  . "$T/f.sh"
  log() { echo "$*" >> "$T/log"; }
  N=5
  HG=$T/hg; mkdir -p "$HG/apps"; : > "$HG/gamebar_prep.sh"
  G=$HG; unset GAMEBAR; : > "$T/log"; gbos_gamebar_rc
  [ -z "$GBOS_GAMEBAR_RC" ] && [ -z "$GBOS_GAMEBAR_START" ] && ok "hook: no APK -> no service" || bad "hook: no APK"
  echo apk > "$HG/apps/gbos86-gamebar.apk"; GAMEBAR=0; : > "$T/log"; gbos_gamebar_rc
  [ -z "$GBOS_GAMEBAR_RC" ] && grep -q 'GAMEBAR=0' "$T/log" && ok "hook: GAMEBAR=0 -> no service" || bad "hook: GAMEBAR=0"
  unset GAMEBAR; : > "$T/log"; gbos_gamebar_rc
  printf '%s\n' "$GBOS_GAMEBAR_RC" > "$T/rc"
  grep -q '^service gbos_gamebar_prep ' "$T/rc" && grep -q '^service gbos_gamebar ' "$T/rc" && ok "hook: two services queued" || bad "hook: rc"
  grep -q '\$' "$T/rc" && bad "hook: stray $ in rc" || ok "hook: no $ in rc"
  [ "$GBOS_GAMEBAR_START" = "    start gbos_gamebar_prep" ] && ok "hook: boot_completed starts prep" || bad "hook: start"
  grep -q '^#GAMEBAR=1' "$U/gbos.cfg" && ok "gbos.cfg documents GAMEBAR" || bad "gbos.cfg GAMEBAR"
else
  skip "hook.sh does not yet have '# --- gamebar service' block (pending integrator)"
fi

# 4. APK verification (apksigner + aapt2 dump badging)
APK=${APK:-$U/apps/gbos86-gamebar.apk}
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
BT=$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -n 1 || true)
if [ -f "$APK" ]; then
  if [ -n "$BT" ] && [ -x "$BT/apksigner" ]; then
    "$BT/apksigner" verify --print-certs "$APK" > "$T/sig" 2>&1 \
      && ok "apksigner verify passed" || bad "apksigner verify failed: $(cat "$T/sig")"
  else
    skip "apksigner not found in $SDK/build-tools"
  fi
  if [ -n "$BT" ] && [ -x "$BT/aapt2" ]; then
    "$BT/aapt2" dump badging "$APK" > "$T/badging" 2>&1 || bad "aapt2 dump badging failed"
    grep -q "^package: name='org.gbos86.gamebar'" "$T/badging" && ok "APK package is org.gbos86.gamebar" || bad "bad package: $(head -n 1 "$T/badging")"
    grep -q "^application-label:'gbOS86 Game Bar'$" "$T/badging" && ok "APK label is 'gbOS86 Game Bar'" || bad "bad label: $(grep '^application-label' "$T/badging")"
    grep -qi "dessert" "$T/badging" && bad "stray 'dessert' in APK badging" || ok "no stray 'dessert' in APK badging"
  else
    skip "aapt2 not found in $SDK/build-tools"
  fi
else
  bad "APK missing at $APK"
fi

echo "$n checks, $fails failed"
[ $fails = 0 ] && echo GAMEBAR_TEST_PASS || exit 1
