#!/bin/sh
# usb/optimize.sh appcast: the entries of App Cast and the app of Phone Hub, over several starts with other settings. "pm" here remembers what
# is switched off, as Android does, so the test looks at what is left in the end.   Prints APPCAST_HIDE_TEST_PASS.
set -u
cd "$(dirname "$0")/.."
export T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/off"
printf '#!/bin/sh\nsed -n "s/^$1=//p" "$T/props"\n' > "$T/bin/getprop"
printf '#!/bin/sh\necho "$*" >> "$T/am"\n' > "$T/bin/am"
cat > "$T/bin/pm" <<'PM'
#!/bin/sh
echo "$*" >> "$T/pm"
[ ! -f "$T/pm-fails" ] || exit 1
[ "$2" = --user ] || exit 1
name=$3:$(echo "$4" | sed 's,.*[./],,')
case $1 in disable | disable-user) : > "$T/off/$name";; enable) rm -f "$T/off/$name";; *) exit 1;; esac
PM
cat > "$T/bin/cmd" <<'CMD'
#!/bin/sh
echo "$*" >> "$T/cmd"
case "$*" in *LAUNCHER*) cat "$T/icons";; *SHOW_REMOTE_APPS_OVERLAY*) cat "$T/tb";; *ACTION_LAUNCH_APP_CAST*) cat "$T/tap";; esac 2>/dev/null
CMD
chmod +x "$T"/bin/*
bad=0
# TEXT PROPERTIES WHAT-IS-OFF [CALLS]: one start, then what must be off, and how often pm may have been called
start() {
  : > "$T/pm"; : > "$T/am"
  echo "$2" | tr ' ' '\n' | sed 's/^./ro.gbos.&/' > "$T/props"
  PATH="$T/bin:$PATH" APPCAST_MARKS="$T/marks" sh usb/optimize.sh appcast || { echo "FAIL $1: exit status"; bad=1; }
  off=$(ls "$T/off" | tr '\n' ' ')
  if [ "$off" = "${3:+$3 }" ] && [ "$(grep -c . "$T/pm")" = "${4:-$(grep -c . "$T/pm")}" ]; then echo "ok   $1"
  else echo "FAIL $1: off is '$off', pm was called $(grep -c . "$T/pm") times"; bad=1; fi
}
CAST="10:AppCastTrampolineActivity 10:RemoteAppListActivity 10:RemoteAppsLauncherActivity"
start "shown, on a fresh system: nothing to do" "hide_appcast=0" "" 0
start "without a setting the three entries go, the app stays" "" "$CAST" 3
start "shown again" "hide_appcast=0" "" 3
start "and then left alone" "hide_appcast=0" "" 0
start "hidden once more" "hide_appcast=1" "$CAST"
# who answers a tap on a phone's notification stays, but not when it shows an icon
R=com.google.ambient.streaming/com.google.ambient.streaming.multidevicesync.appcast.receiver
echo "$R.launcher.RemoteAppsLauncherActivity" > "$T/icons"; echo "  $R.launcher.AppCastTrampolineActivity" > "$T/tap"
start "the entry for a notification stays" "" "10:RemoteAppListActivity 10:RemoteAppsLauncherActivity" 3
grep -q -- '--query-flags 512 --user 10 -a com.google.ambient.streaming.multidevicesync.appcast.ACTION_LAUNCH_APP_CAST -p com.google.ambient.streaming$' "$T/cmd" || { echo "FAIL not asked for it"; bad=1; }
echo "$R.launcher.RemoteAppsLauncherActivity" > "$T/tap"
start "but not one with an icon" "" "$CAST" 3
: > "$T/icons"
echo "$R.launcher.RemoteAppsLauncherActivity" > "$T/tb"
start "nor the taskbar phone icon (SHOW_REMOTE_APPS_OVERLAY)" "" "$CAST" 3
grep -q -- '--query-flags 512 --user 10 -a android.launcher.action.SHOW_REMOTE_APPS_OVERLAY -p com.google.ambient.streaming$' "$T/cmd" || { echo "FAIL not asked for taskbar overlay"; bad=1; }
: > "$T/tb"
echo "No activities found" > "$T/tap"
start "nobody answers it: all three go" "" "$CAST" 3
start "Phone Hub off: the app is off for both users" "disable_phonehub=1" "0:streaming $(echo "$CAST" | sed 's/$/ 10:streaming/')"
grep -qx "force-stop com.google.ambient.streaming" "$T/am" && echo "ok   and it is stopped" || { echo "FAIL the app is not stopped"; bad=1; }
: > "$T/pm-fails"
start "Phone Hub on again, but Android refuses" "" "0:streaming $(echo "$CAST" | sed 's/$/ 10:streaming/')"
rm "$T/pm-fails"
start "so the next start tries it again" "" "$CAST"
start "and the one after does not" "" "$CAST" 3
start "everything on" "hide_appcast=0 disable_phonehub=0" ""
grep -q 'com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity$' "$T/pm" || { echo "FAIL not the full name of an entry"; bad=1; }
grep -qx gbos_appcast usb/optimize.sh || { echo 'FAIL optimize.sh does not do it at the start'; bad=1; }
grep -q 'HIDE_APPCAST:-1}" = 0 \] && echo "ro.gbos.hide_appcast=0"' usb/hook.sh || { echo 'FAIL hook.sh missing HIDE_APPCAST wiring'; bad=1; }
grep -q 'DISABLE_PHONEHUB:-0}" = 1 \] && echo "ro.gbos.disable_phonehub=1"' usb/hook.sh || { echo 'FAIL hook.sh missing DISABLE_PHONEHUB wiring'; bad=1; }
[ $bad = 0 ] && echo APPCAST_HIDE_TEST_PASS
exit $bad
