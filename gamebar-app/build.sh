#!/bin/sh
# Build gbOS86 Game Bar (gamebar-app) into usb/apps/gbos86-gamebar.apk, which apps_install.sh installs at boot.
#   gamebar-app/build.sh           release build, signed with the gbOS86 app key
#   gamebar-app/build.sh --test    host unit tests only
#
# Gradle: GRADLE= overrides; otherwise looks for Gradle 8.14 in ~/.gradle/wrapper/dists/ or `gradle` on PATH.
# Offline: pass --offline (or GRADLE_OFFLINE=--offline) to force offline mode; pass --online to allow network.
# Signing key: GBOS86_APP_KEYSTORE (default ~/.config/gbos86/updater-app.p12, alias updater), password in
# GBOS86_APP_KEYSTORE_PASS or the .pass file next to it. Never printed and never inside the repository.
set -eu
APP=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$APP/.." && pwd)
MAIN=$(cd "$ROOT" && cd "$(git rev-parse --git-common-dir)/.." && pwd)

if [ -z "${GRADLE:-}" ]; then
  GRADLE=$(ls -1 "$HOME"/.gradle/wrapper/dists/gradle-8.14-all/*/gradle-8.14/bin/gradle 2>/dev/null | head -n 1 || true)
  [ -n "$GRADLE" ] || GRADLE=$(ls -1 "$HOME"/.gradle/wrapper/dists/gradle-8.14-bin/*/gradle-8.14/bin/gradle 2>/dev/null | head -n 1 || true)
  [ -n "$GRADLE" ] || GRADLE=$(command -v gradle 2>/dev/null || true)
fi
[ -n "$GRADLE" ] && [ -x "$GRADLE" ] || { echo "no Gradle 8.14 found (set GRADLE=...)" >&2; exit 1; }

if [ -z "${JAVA_HOME:-}" ] && [ -d "$HOME/.jdk/jdk-21.0.12.1+1" ]; then
  export JAVA_HOME="$HOME/.jdk/jdk-21.0.12.1+1"
fi
export ANDROID_HOME=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
FLAGS=${GRADLE_FLAGS:---no-daemon}
OFFLINE_FLAG=${GRADLE_OFFLINE:-}
if [ "${1:-}" = --offline ]; then OFFLINE_FLAG=--offline; shift; fi
if [ "${1:-}" = --online ]; then OFFLINE_FLAG=; shift; fi

[ -f "$APP/local.properties" ] || printf 'sdk.dir=%s\n' "$ANDROID_HOME" > "$APP/local.properties"
cd "$APP"

if [ "${1:-}" = --test ]; then
  # shellcheck disable=SC2086
  "$GRADLE" $FLAGS $OFFLINE_FLAG testDebugUnitTest
  python3 -I - "$APP/build/test-results/testDebugUnitTest" <<'PY'
import glob, sys, xml.etree.ElementTree as E
r = [E.parse(f).getroot() for f in sorted(glob.glob(sys.argv[1] + "/*.xml"))]
n = sum(int(x.get("tests")) for x in r)
bad = sum(int(x.get("failures")) + int(x.get("errors")) for x in r)
print(f"{n} tests, {bad} failed")
sys.exit(bad != 0 or n == 0)
PY
  exit 0
fi

KS=${GBOS86_APP_KEYSTORE:-$HOME/.config/gbos86/updater-app.p12}
case "$KS" in "$ROOT"/*|"$MAIN"/*) echo "refusing: the keystore must not be inside the repository" >&2; exit 1 ;; esac
KSDIR=$(dirname "$KS")
if [ -d "$KSDIR" ] && git -C "$KSDIR" rev-parse --show-toplevel >/dev/null 2>&1; then
  echo "refusing: the keystore is inside a git work tree" >&2; exit 1
fi
[ -f "$KS" ] || { echo "no keystore $KS" >&2; exit 1; }

if [ -n "${GBOS86_APP_KEYSTORE_PASS:-}" ]; then
  PASS="$GBOS86_APP_KEYSTORE_PASS"
else
  PASS_FILE="${KS%.p12}.pass"
  [ -r "$PASS_FILE" ] || { echo "no keystore password (set GBOS86_APP_KEYSTORE_PASS or create $PASS_FILE)" >&2; exit 1; }
  PASS=$(tr -d '\r\n' < "$PASS_FILE")
fi
[ -n "$PASS" ] || { echo "empty keystore password" >&2; exit 1; }

VERSION_CODE=${VERSION_CODE:-$(( $(git -C "$ROOT" rev-list --count HEAD -- gamebar-app 2>/dev/null || echo 0) + 1 ))}
OUT=${APK_OUT:-$ROOT/usb/apps/gbos86-gamebar.apk}
mkdir -p "$(dirname "$OUT")"

# Pass credentials through environment only; never echo or put on command line.
export ORG_GRADLE_PROJECT_gbosKeystore="$KS"
export ORG_GRADLE_PROJECT_gbosKeystorePass="$PASS"
# shellcheck disable=SC2086
"$GRADLE" $FLAGS $OFFLINE_FLAG assembleRelease -PgbosVersionCode="$VERSION_CODE" -PgbosVersionName="1.$VERSION_CODE"
cp build/outputs/apk/release/gbos86-gamebar-release.apk "$OUT.part"
mv -f "$OUT.part" "$OUT"
echo "built $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes, version 1.$VERSION_CODE)"
