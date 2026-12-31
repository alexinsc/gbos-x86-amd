#!/bin/sh
# Test gbOS86 UX polish slice:
#   1. usb/system_flags.sh: all 5 flags (UI_BLUR, WINDOW_CORNERS, WINDOW_SHADOWS, WINDOW_LIMIT, DESK_LIMIT),
#      defaults & marker-guarded clearing, invalid values, manual root-shell override preservation, early vs late.
#   2. usb/display/gbos-user-types.apk and usb/display/gbos-monitor-sound.apk: exist, pass apksigner verify,
#      match framework-overlay/ sources via build_framework_overlays.sh --check, and contain expected XML resources.
#   3. Branding cleanliness: no stray "Dessert" / "dessert.cfg" / "DESSERTSYS" strings in owned files
#      (upstream credit "Stark869/project-dessert-x86" in comments is allowed).
# Prints UX_POLISH_TEST_PASS on success.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SDK=${ANDROID_HOME:-${ANDROID_SDK:-$HOME/Android/Sdk}}
if [ -n "${JAVA_HOME:-}" ] && [ -d "$JAVA_HOME/bin" ]; then
  PATH="$JAVA_HOME/bin:$PATH"
  export PATH
fi

BT=${ANDROID_BUILD_TOOLS:-}
if [ -z "$BT" ]; then
  for v in 36.0.0 35.0.0; do
    [ -d "$SDK/build-tools/$v" ] && { BT=$SDK/build-tools/$v; break; }
  done
fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "ok - $1"; }
bad() { echo "FAIL: $1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---- Fake getprop/setprop backed by a flat directory ----
PROPS=$T/props
BIN=$T/bin
mkdir -p "$PROPS" "$BIN"
cat > "$BIN/getprop" <<'EOF'
#!/bin/sh
f="$TEST_PROPS/$1"
[ -f "$f" ] && cat "$f"
exit 0
EOF
cat > "$BIN/setprop" <<'EOF'
#!/bin/sh
k=$1; v=$2
printf '%s\n' "$k=$v" >> "$TEST_SETLOG"
if [ -z "$v" ]; then
  rm -f "$TEST_PROPS/$k"
else
  printf '%s' "$v" > "$TEST_PROPS/$k"
fi
EOF
chmod +x "$BIN/getprop" "$BIN/setprop"

SF=$ROOT/usb/system_flags.sh
LOG=$T/flags.log
SETLOG=$T/set.log
reset_state() { rm -rf "$PROPS"; mkdir -p "$PROPS"; : > "$LOG"; : > "$SETLOG"; }
run_sf() {
  PATH="$BIN:$PATH" TEST_PROPS="$PROPS" TEST_SETLOG="$SETLOG" sh "$SF" "$@"
}
prop() { [ -f "$PROPS/$1" ] && cat "$PROPS/$1" || echo ""; }

# 1. Script existence and executable bit
check "usb/system_flags.sh exists and is executable" "[ -x '$SF' ]"

# 2. All 5 flags set to non-default values (early)
reset_state
run_sf early "$LOG" UI_BLUR=0 WINDOW_CORNERS=0 WINDOW_SHADOWS=0 WINDOW_LIMIT=8 DESK_LIMIT=6
check "early sets UI_BLUR=0 -> persist.sysui.disableBlur=true + marker" \
  "[ \"\$(prop persist.sysui.disableBlur)\" = true ] && [ \"\$(prop persist.gbos.flag.blur)\" = 1 ]"
check "early sets WINDOW_CORNERS=0 -> desktop_use_rounded_corners=false + marker" \
  "[ \"\$(prop persist.wm.debug.desktop_use_rounded_corners)\" = false ] && [ \"\$(prop persist.gbos.flag.corners)\" = 1 ]"
check "early sets WINDOW_SHADOWS=0 -> desktop_use_window_shadows=false + marker" \
  "[ \"\$(prop persist.wm.debug.desktop_use_window_shadows)\" = false ] && [ \"\$(prop persist.gbos.flag.shadows)\" = 1 ]"
check "early sets WINDOW_LIMIT=8 -> desktop_max_task_limit=8 + marker" \
  "[ \"\$(prop persist.wm.debug.desktop_max_task_limit)\" = 8 ] && [ \"\$(prop persist.gbos.flag.windows)\" = 1 ]"
check "early sets DESK_LIMIT=6 -> desktop_max_desk_limit=6 + marker" \
  "[ \"\$(prop persist.wm.debug.desktop_max_desk_limit)\" = 6 ] && [ \"\$(prop persist.gbos.flag.desks)\" = 1 ]"

# 3. Every valid numeric choice for WINDOW_LIMIT (4 6 8 12) and DESK_LIMIT (2 6 8)
for n in 4 6 8 12; do
  reset_state
  run_sf early "$LOG" WINDOW_LIMIT=$n
  check "WINDOW_LIMIT=$n accepted" "[ \"\$(prop persist.wm.debug.desktop_max_task_limit)\" = $n ]"
done
for n in 2 6 8; do
  reset_state
  run_sf early "$LOG" DESK_LIMIT=$n
  check "DESK_LIMIT=$n accepted" "[ \"\$(prop persist.wm.debug.desktop_max_desk_limit)\" = $n ]"
done

# 4. Defaults clear previously marked properties and remove markers
reset_state
run_sf early "$LOG" UI_BLUR=0 WINDOW_CORNERS=0 WINDOW_SHADOWS=0 WINDOW_LIMIT=12 DESK_LIMIT=2
run_sf early "$LOG" UI_BLUR=1 WINDOW_CORNERS= WINDOW_SHADOWS=1 WINDOW_LIMIT=auto DESK_LIMIT=
check "defaults clear all 5 marked properties and markers" \
  "[ -z \"\$(prop persist.sysui.disableBlur)\" ] && [ -z \"\$(prop persist.gbos.flag.blur)\" ] && \
   [ -z \"\$(prop persist.wm.debug.desktop_use_rounded_corners)\" ] && [ -z \"\$(prop persist.gbos.flag.corners)\" ] && \
   [ -z \"\$(prop persist.wm.debug.desktop_use_window_shadows)\" ] && [ -z \"\$(prop persist.gbos.flag.shadows)\" ] && \
   [ -z \"\$(prop persist.wm.debug.desktop_max_task_limit)\" ] && [ -z \"\$(prop persist.gbos.flag.windows)\" ] && \
   [ -z \"\$(prop persist.wm.debug.desktop_max_desk_limit)\" ] && [ -z \"\$(prop persist.gbos.flag.desks)\" ]"

# 5. Unmarked (manually set) properties are left untouched on default
reset_state
printf '%s' true > "$PROPS/persist.sysui.disableBlur"
printf '%s' false > "$PROPS/persist.wm.debug.desktop_use_rounded_corners"
printf '%s' 9 > "$PROPS/persist.wm.debug.desktop_max_task_limit"
run_sf early "$LOG" UI_BLUR=1 WINDOW_CORNERS= WINDOW_SHADOWS=1 WINDOW_LIMIT=auto DESK_LIMIT=auto
check "unmarked manual properties are preserved on default" \
  "[ \"\$(prop persist.sysui.disableBlur)\" = true ] && \
   [ \"\$(prop persist.wm.debug.desktop_use_rounded_corners)\" = false ] && \
   [ \"\$(prop persist.wm.debug.desktop_max_task_limit)\" = 9 ] && \
   [ ! -s '$SETLOG' ]"

# 6. Invalid values are ignored and logged without altering existing properties
reset_state
run_sf early "$LOG" UI_BLUR=0 WINDOW_CORNERS=0 WINDOW_SHADOWS=0 WINDOW_LIMIT=4 DESK_LIMIT=2
: > "$LOG"; : > "$SETLOG"
run_sf early "$LOG" UI_BLUR=2 WINDOW_CORNERS=yes WINDOW_SHADOWS=off WINDOW_LIMIT=5 DESK_LIMIT=3
check "invalid values keep existing marked properties intact" \
  "[ \"\$(prop persist.sysui.disableBlur)\" = true ] && \
   [ \"\$(prop persist.wm.debug.desktop_use_rounded_corners)\" = false ] && \
   [ \"\$(prop persist.wm.debug.desktop_use_window_shadows)\" = false ] && \
   [ \"\$(prop persist.wm.debug.desktop_max_task_limit)\" = 4 ] && \
   [ \"\$(prop persist.wm.debug.desktop_max_desk_limit)\" = 2 ] && \
   [ ! -s '$SETLOG' ]"
check "invalid values are logged as ignored" \
  "grep -q \"UI_BLUR='2' ignored\" '$LOG' && \
   grep -q \"WINDOW_CORNERS='yes' ignored\" '$LOG' && \
   grep -q \"WINDOW_SHADOWS='off' ignored\" '$LOG' && \
   grep -q \"WINDOW_LIMIT='5' ignored\" '$LOG' && \
   grep -q \"DESK_LIMIT='3' ignored\" '$LOG'"

# 7. Early vs late modes and bad mode exit code
reset_state
run_sf late "$LOG" UI_BLUR=0 WINDOW_CORNERS=0 WINDOW_SHADOWS=0 WINDOW_LIMIT=8 DESK_LIMIT=8
check "late mode does not touch early properties" "[ ! -s '$SETLOG' ] && grep -q 'late:' '$LOG'"
if run_sf bogus "$LOG" >/dev/null 2>&1; then
  bad "bogus mode exits non-zero"
else
  rc=$?
  check "bogus mode exits 2" "[ $rc -eq 2 ]"
fi

# 8. Overlay APKs exist, pass apksigner verify, match sources, and contain expected XML resources
UT_APK=$ROOT/usb/display/gbos-user-types.apk
MS_APK=$ROOT/usb/display/gbos-monitor-sound.apk
check "gbos-user-types.apk exists" "[ -s '$UT_APK' ]"
check "gbos-monitor-sound.apk exists" "[ -s '$MS_APK' ]"
check "gbos-user-types.apk passes apksigner verify" "\"$BT/apksigner\" verify --min-sdk-version 30 '$UT_APK'"
check "gbos-monitor-sound.apk passes apksigner verify" "\"$BT/apksigner\" verify --min-sdk-version 30 '$MS_APK'"
check "build_framework_overlays.sh --check passes" "sh '$ROOT/tools/build_framework_overlays.sh' --check >/dev/null"

"$BT/aapt2" dump xmltree --file AndroidManifest.xml "$UT_APK" > "$T/ut_manifest.txt"
"$BT/aapt2" dump xmltree --file res/xml/config_user_types.xml "$UT_APK" > "$T/ut_xml.txt"
check "user-types manifest targets android, static, priority 201, org.gbos86.overlay.usertypes" \
  "grep -q 'package=\"org.gbos86.overlay.usertypes\"' '$T/ut_manifest.txt' && \
   grep -q 'targetPackage.*=\"android\"' '$T/ut_manifest.txt' && \
   grep -q 'isStatic.*=true' '$T/ut_manifest.txt' && \
   grep -q 'priority.*=201' '$T/ut_manifest.txt'"
check "user-types XML enables PRIVATE and CLONE and keeps SECONDARY max-allowed=249" \
  "grep -B1 'android.os.usertype.profile.PRIVATE' '$T/ut_xml.txt' | grep -q 'enabled=1' && \
   grep -B1 'android.os.usertype.profile.CLONE' '$T/ut_xml.txt' | grep -q 'enabled=1' && \
   grep -B1 'android.os.usertype.full.SECONDARY' '$T/ut_xml.txt' | grep -q 'max-allowed=249'"

"$BT/aapt2" dump xmltree --file AndroidManifest.xml "$MS_APK" > "$T/ms_manifest.txt"
"$BT/aapt2" dump resources "$MS_APK" > "$T/ms_res.txt"
check "monitor-sound manifest targets android, static, priority 105, org.gbos86.overlay.monitor.sound" \
  "grep -q 'package=\"org.gbos86.overlay.monitor.sound\"' '$T/ms_manifest.txt' && \
   grep -q 'targetPackage.*=\"android\"' '$T/ms_manifest.txt' && \
   grep -q 'isStatic.*=true' '$T/ms_manifest.txt' && \
   grep -q 'priority.*=105' '$T/ms_manifest.txt'"
check "monitor-sound resources set bool/config_deprioritizeHdmiAudioDefault=false" \
  "grep -A1 'bool/config_deprioritizeHdmiAudioDefault' '$T/ms_res.txt' | grep -q 'false'"

# 9. No stray upstream branding strings in owned runtime/overlay files (Stark869/project-dessert-x86 credit allowed)
STRAY=$(grep -rnI -i 'dessert' \
  "$ROOT/framework-overlay/user-types" \
  "$ROOT/framework-overlay/monitor-sound" \
  "$ROOT/tools/build_framework_overlays.sh" \
  "$ROOT/usb/system_flags.sh" \
  | grep -v 'Stark869/project-dessert-x86' \
  || true)
if [ -z "$STRAY" ]; then
  ok "no stray upstream branding in owned overlay/flag files"
else
  bad "no stray upstream branding in owned overlay/flag files"
  printf '%s\n' "$STRAY"
fi

if [ "$FAILS" -eq 0 ]; then
  echo "UX_POLISH_TEST_PASS"
  exit 0
fi
echo "$FAILS FAILED"
exit 1
