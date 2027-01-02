#!/bin/sh
# Build (or, with --check, verify) gbOS86 static framework-res overlays (ported from Stark869/project-dessert-x86):
#   usb/display/gbos-user-types.apk      <- framework-overlay/user-types    (Private Space + app cloning, priority 201)
#   usb/display/gbos-monitor-sound.apk   <- framework-overlay/monitor-sound (HDMI/DP auto audio switching, priority 105)
#   usb/display/gbos-hide-remote-apps.apk <- framework-overlay/hide-remote-apps (hide taskbar Phone/App Cast button, priority 201)
# Uses the Android SDK's aapt2, zipalign, and apksigner (ANDROID_HOME or ANDROID_SDK, default ~/Android/Sdk;
# build-tools 36.0.0 with fallback 35.0.0; platform android-36 with fallback android-35). Signed with a throwaway
# RSA-2048 key so no private key is ever kept or committed (matching tools/build_settings_updater_overlay.sh; Android
# only requires a valid v2 signature on a preinstalled static overlay).
#
#   tools/build_framework_overlays.sh                           build all three APKs
#   tools/build_framework_overlays.sh --check                   verify all three APKs match sources and pass apksigner
#   tools/build_framework_overlays.sh <user-types|monitor-sound|hide-remote-apps> [OUT.apk]
#   tools/build_framework_overlays.sh --check <user-types|monitor-sound|hide-remote-apps> [APK]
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
JAR=${ANDROID_PLATFORM_JAR:-}
if [ -z "$JAR" ]; then
  for p in android-36 android-35; do
    [ -f "$SDK/platforms/$p/android.jar" ] && { JAR=$SDK/platforms/$p/android.jar; break; }
  done
fi

for t in "$BT/aapt2" "$BT/zipalign" "$BT/apksigner" "$JAR"; do
  [ -e "$t" ] || { echo "missing $t (set ANDROID_HOME / ANDROID_SDK)" >&2; exit 1; }
done
command -v openssl >/dev/null 2>&1 || { echo "missing openssl" >&2; exit 1; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

dump_apk() {
  _d_apk=$1
  _d_src=$2
  "$BT/aapt2" dump xmltree --file AndroidManifest.xml "$_d_apk"
  for _d_xml in "$_d_src"/res/xml/*.xml; do
    [ -f "$_d_xml" ] || continue
    "$BT/aapt2" dump xmltree --file "res/xml/${_d_xml##*/}" "$_d_apk"
  done
  "$BT/aapt2" dump resources "$_d_apk"
}

run_one() {
  _mode=$1
  _name=$2
  _out_arg=${3:-}
  case "$_name" in
    user-types)
      _src=$ROOT/framework-overlay/user-types
      _default_apk=$ROOT/usb/display/gbos-user-types.apk
      _tag=USER_TYPES_OVERLAY
      ;;
    monitor-sound)
      _src=$ROOT/framework-overlay/monitor-sound
      _default_apk=$ROOT/usb/display/gbos-monitor-sound.apk
      _tag=MONITOR_SOUND_OVERLAY
      ;;
    hide-remote-apps)
      _src=$ROOT/framework-overlay/hide-remote-apps
      _default_apk=$ROOT/usb/display/gbos-hide-remote-apps.apk
      _tag=HIDE_REMOTE_APPS_OVERLAY
      ;;
    *)
      echo "unknown overlay: $_name (expected user-types, monitor-sound, or hide-remote-apps)" >&2
      exit 2
      ;;
  esac
  _apk=${_out_arg:-$_default_apk}
  _w=$T/$_name
  mkdir -p "$_w"

  "$BT/aapt2" compile -o "$_w/res.zip" --dir "$_src/res"
  "$BT/aapt2" link -o "$_w/unsigned.apk" -I "$JAR" --manifest "$_src/AndroidManifest.xml" --no-auto-version "$_w/res.zip"

  if [ "$_mode" = check ]; then
    [ -s "$_apk" ] || { echo "$_tag VERIFY FAILED: missing $_apk" >&2; exit 1; }
    "$BT/apksigner" verify --min-sdk-version 30 "$_apk" || { echo "$_tag VERIFY FAILED: signature" >&2; exit 1; }
    dump_apk "$_w/unsigned.apk" "$_src" > "$_w/want"
    dump_apk "$_apk" "$_src" > "$_w/got"
    if ! cmp -s "$_w/want" "$_w/got"; then
      diff -u "$_w/want" "$_w/got" | head -n 40 >&2
      echo "$_tag VERIFY FAILED: differs from sources" >&2
      exit 1
    fi
    echo "$_tag OK $_apk"
    return 0
  fi

  mkdir -p "$(dirname -- "$_apk")"
  "$BT/zipalign" -f -p 4 "$_w/unsigned.apk" "$_w/aligned.apk"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$_w/k.pem" -out "$_w/c.pem" -days 36500 \
    -subj "/CN=gbOS86 overlay" 2>/dev/null
  openssl pkcs8 -topk8 -nocrypt -inform PEM -outform DER -in "$_w/k.pem" -out "$_w/k.pk8"
  "$BT/apksigner" sign --key "$_w/k.pk8" --cert "$_w/c.pem" --min-sdk-version 30 \
    --v1-signing-enabled false --v2-signing-enabled true --out "$_apk" "$_w/aligned.apk"
  rm -f "$_apk.idsig"
  "$BT/apksigner" verify --min-sdk-version 30 "$_apk"
  echo "built $_apk ($(wc -c < "$_apk") bytes)"
}

MODE=build
if [ "${1:-}" = --check ]; then
  MODE=check
  shift
fi

if [ $# -eq 0 ]; then
  run_one "$MODE" user-types
  run_one "$MODE" monitor-sound
  run_one "$MODE" hide-remote-apps
elif [ $# -le 2 ]; then
  run_one "$MODE" "$1" "${2:-}"
else
  echo "usage: build_framework_overlays.sh [--check] [user-types|monitor-sound|hide-remote-apps [OUT.apk]]" >&2
  exit 2
fi
