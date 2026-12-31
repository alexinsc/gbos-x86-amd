#!/system/bin/sh
# Start the gbOS86 Game Bar helper (gamebar-app, org.gbos86.gamebar.helper.HelperMain) at boot_completed.
# Ported from Stark869/project-dessert-x86 (usb/gamebar_prep.sh).
# hook.sh adds two init services when GAMEBAR is not 0 and gbos/apps/gbos86-gamebar.apk is on the disk:
#   gbos_gamebar_prep (root, oneshot): this script. It copies the APK to /data/gbos-gamebar/helper.apk (root-owned folder
#     0755, file 0644, replaced only when it changed), then starts the helper.
#   gbos_gamebar (user shell, restarted by init): app_process runs the helper's class from that copy. The code never comes from
#     the installed app's copy, which another app or an update could have replaced; the helper itself only serves the installed
#     app signed with the same key as this copy.
#   gamebar_prep.sh [G] [BOOTN]      G = gbos dir (Android's view, default /postinstall/gbos); BOOTN = boot number for the log
# chown takes numbers only: BusyBox on Android knows no user names.
# GBOS_GAMEBAR_DIR is only for tests.

G=${1:-/postinstall/gbos}
N=${2:-0}
SRC=$G/apps/gbos86-gamebar.apk
DIR=${GBOS_GAMEBAR_DIR:-/data/gbos-gamebar}
APK=$DIR/helper.apk
LOG=$G/logs/boot-$N/gamebar.txt
log() { echo "gamebar_prep: $*" >> "$LOG" 2>/dev/null; }

[ -f "$SRC" ] || { log "no $SRC: helper not started"; exit 0; }
mkdir -p "$DIR" && chown 0:0 "$DIR" && chmod 0755 "$DIR" || { log "cannot make $DIR: helper not started"; exit 1; }
if ! cmp -s "$SRC" "$APK"; then
  rm -f "$APK.new"
  if ! { cp "$SRC" "$APK.new" && chmod 0644 "$APK.new" && mv -f "$APK.new" "$APK"; }; then
    rm -f "$APK.new" 2>/dev/null
    log "cannot copy $SRC to $APK: helper not started"; exit 1
  fi
  log "helper.apk copied ($(wc -c < "$APK" | tr -d ' ') bytes)"
fi
chown 0:0 "$APK" && chmod 0644 "$APK" || { log "cannot set owner/mode of $APK: helper not started"; exit 1; }
setprop ctl.start gbos_gamebar && log "helper started (logcat -s GameBarHelper)"
