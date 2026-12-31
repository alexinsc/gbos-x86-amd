#!/bin/sh
# Build usb/icon-tool.jar (classes.dex only, run with app_process by usb/icons.sh). No signing: app_process
# loads a plain dex jar from CLASSPATH.
#   icon-tool/build.sh
# Needs a JDK 17+ and the Android SDK (ANDROID_HOME, default ~/Android/Sdk) with platforms/android-$API and build-tools/d8.
set -eu
[ -n "${JAVA_HOME:-}" ] && PATH=$JAVA_HOME/bin:$PATH
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
API=${API:-36}
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
JAR=$SDK/platforms/android-$API/android.jar
BT=$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -n 1)
[ -f "$JAR" ] && [ -x "$BT/d8" ] || { echo "missing $JAR or build-tools/d8" >&2; exit 1; }
OUT=$ROOT/build/icon-tool
rm -rf "$OUT"; mkdir -p "$OUT/classes" "$OUT/dex"
javac --release 17 -nowarn -cp "$JAR" -d "$OUT/classes" $(find "$HERE/src" -name '*.java')
"$BT/d8" --min-api 34 --lib "$JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
# Fixed timestamps so the same sources give the same jar (the updater ships only changed files).
python3 -I -c 'import sys, zipfile
z = zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED)
i = zipfile.ZipInfo("classes.dex", (2026, 1, 1, 0, 0, 0)); i.compress_type = zipfile.ZIP_DEFLATED
z.writestr(i, open(sys.argv[1], "rb").read()); z.close()' "$OUT/dex/classes.dex" "$OUT/icon-tool.jar"
cp "$OUT/icon-tool.jar" "$ROOT/usb/icon-tool.jar"
ls -l "$ROOT/usb/icon-tool.jar"
