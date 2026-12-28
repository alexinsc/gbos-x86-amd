#!/bin/sh
# Build the open thermal HAL for the gbOS86 stick: usb/gbos_thermal_hal (x86_64 Android, NDK, no AOSP tree).
# Runs in the gbos-android-build Docker image (this Mac's own JVM crashes, and the NDK is a Linux build).
# Needs: the NDK (thermal/fetch_ndk.sh puts it in ~/Android/ndk) and the Linux Android SDK in ~/Android/Sdk-linux
# (only its build-tools/35.0.0/aidl compiler is used).
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(dirname "$HERE")
ANDROID=${GBOS_ANDROID_DIR:-$HOME/Android}
SDK=${ANDROID_SDK_ROOT:-$ANDROID/Sdk}
API=34

# Prefer native host SDK/NDK build when available (matches charge-control/build.sh).
HOST_AIDL=
if [ -x "$SDK/build-tools/35.0.0/aidl" ]; then
  HOST_AIDL=$SDK/build-tools/35.0.0/aidl
else
  HOST_AIDL=$(find "$SDK/build-tools" -maxdepth 2 -name aidl -type f -perm -u+x 2>/dev/null | sort -V | tail -n 1 || true)
fi
HOST_NDK=
if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -x "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android$API-clang++" ]; then
  HOST_NDK=$ANDROID_NDK_HOME
elif [ -x "$SDK/ndk/29.0.14206865/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android$API-clang++" ]; then
  HOST_NDK=$SDK/ndk/29.0.14206865
else
  HOST_NDK=$(find "$SDK/ndk" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n 1 || true)
fi
HOST_NDK_CPP=
if [ -d "$SDK/platforms/android-$API/optional/libbinder_ndk_cpp" ]; then
  HOST_NDK_CPP=$SDK/platforms/android-$API/optional/libbinder_ndk_cpp
else
  HOST_NDK_CPP=$(find "$SDK/platforms" -maxdepth 3 -type d -name libbinder_ndk_cpp 2>/dev/null | sort -V | tail -n 1 || true)
fi

EXTRA_INC=
if [ "${GBOS_THERMAL_IN_DOCKER:-0}" = 1 ]; then
  NDK=/android/ndk/android-ndk-r27d
  AIDL=/android/Sdk-linux/build-tools/35.0.0/aidl
  OUT=/work/thermal/out
  WORK=/work/thermal
  USB_DST=/work/usb/gbos_thermal_hal
elif [ -x "${HOST_AIDL:-}" ] && [ -x "${HOST_NDK:-}/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android$API-clang++" ] && [ -d "${HOST_NDK_CPP:-}" ]; then
  NDK=$HOST_NDK
  AIDL=$HOST_AIDL
  EXTRA_INC="-I$HOST_NDK_CPP"
  OUT=$HERE/out
  WORK=$HERE
  USB_DST=$ROOT/usb/gbos_thermal_hal
else
  [ -x "$ANDROID/ndk/android-ndk-r27d/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ] || { echo "NDK r27d missing: run thermal/fetch_ndk.sh" >&2; exit 1; }
  exec docker run --rm -e GBOS_THERMAL_IN_DOCKER=1 -v "$ANDROID:/android" -v "$ROOT:/work" gbos-android-build:latest sh /work/thermal/build.sh
fi

BIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
rm -rf "$OUT"; mkdir -p "$OUT/gen/src" "$OUT/gen/include" "$OUT/obj"
cd "$WORK"

# AIDL (frozen version 3, the one the image's VINTF manifest declares) -> NDK-backend C++.
"$AIDL" --lang=ndk --structured --stability=vintf --version 3 --hash "$(cat aidl/frozen-v3.hash)" \
  -I aidl -o "$OUT/gen/src" -h "$OUT/gen/include" aidl/android/hardware/thermal/*.aidl

CXX="$BIN/x86_64-linux-android$API-clang++ -std=c++20 -O2 -fPIE -fvisibility=hidden -fno-rtti $EXTRA_INC"
GEN_EXTRA=
if grep -rq "AIBinder_markVintfStability" "$OUT/gen"; then
  GEN_EXTRA="-include $WORK/binder_platform.h"
fi
for f in "$OUT"/gen/src/android/hardware/thermal/*.cpp; do
  $CXX $GEN_EXTRA -I"$OUT/gen/include" -c "$f" -o "$OUT/obj/gen_$(basename "$f" .cpp).o"
done
# Our own code gets the strict flags.
for f in zones thermal_hal; do
  $CXX -Wall -Wextra -Werror -I"$OUT/gen/include" -I. -c "$f.cpp" -o "$OUT/obj/$f.o"
done
$CXX -pie -static-libstdc++ -Wl,-z,now -Wl,--no-undefined -o "$OUT/gbos_thermal_hal" "$OUT"/obj/*.o -lbinder_ndk -llog
# Test client for qemu_test.sh (not shipped): calls the service over Binder and prints what it answers.
$CXX -Wall -Wextra -Werror -I"$OUT/gen/include" -I. -c test_client.cpp -o "$OUT/test_client.o"
$CXX -pie -static-libstdc++ -Wl,-z,now -o "$OUT/thermal_test_client" "$OUT/test_client.o" \
  $(ls "$OUT"/obj/gen_*.o) -lbinder_ndk -llog
"$BIN/x86_64-linux-android$API-clang" -O2 -fPIE -pie -Wall -Wextra -Werror test_props.c -o "$OUT/thermal_test_props"
"$BIN/llvm-strip" --strip-unneeded "$OUT/gbos_thermal_hal"
cp "$OUT/gbos_thermal_hal" "$USB_DST"
"$BIN/llvm-readelf" -d "$USB_DST" | grep -E 'NEEDED|FLAGS'
ls -l "$USB_DST"
