#!/bin/sh
# Build the open desktop charge-control HAL: usb/gbos_charge_control_hal (x86_64 Android, NDK).
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(dirname "$HERE")

SDK=${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}
if [ -x "$SDK/build-tools/35.0.0/aidl" ]; then
  AIDL=$SDK/build-tools/35.0.0/aidl
else
  AIDL=$(find "$SDK/build-tools" -maxdepth 2 -name aidl -type f -perm -u+x 2>/dev/null | sort -V | tail -n 1 || true)
fi
[ -x "${AIDL:-}" ] || { echo "aidl not found under $SDK/build-tools" >&2; exit 1; }

if [ -n "${ANDROID_NDK_HOME:-}" ] && [ -d "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin" ]; then
  NDK=$ANDROID_NDK_HOME
elif [ -d "$SDK/ndk/29.0.14206865/toolchains/llvm/prebuilt/linux-x86_64/bin" ]; then
  NDK=$SDK/ndk/29.0.14206865
else
  NDK=$(find "$SDK/ndk" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n 1 || true)
fi
BIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
[ -x "$BIN/x86_64-linux-android34-clang++" ] || { echo "x86_64-linux-android34-clang++ not found under $NDK" >&2; exit 1; }

API=34
OUT=$HERE/out
rm -rf "$OUT"
mkdir -p "$OUT/gen/src" "$OUT/gen/include" "$OUT/obj"
cd "$HERE"

if [ -d "$SDK/platforms/android-$API/optional/libbinder_ndk_cpp" ]; then
  NDK_CPP_INC=$SDK/platforms/android-$API/optional/libbinder_ndk_cpp
else
  NDK_CPP_INC=$(find "$SDK/platforms" -maxdepth 3 -type d -name libbinder_ndk_cpp 2>/dev/null | sort -V | tail -n 1 || true)
fi
[ -d "${NDK_CPP_INC:-}" ] || { echo "libbinder_ndk_cpp headers not found under $SDK/platforms" >&2; exit 1; }

echo "Using AIDL:    $AIDL"
echo "Using NDK:     $NDK"
echo "Using NDK_CPP: $NDK_CPP_INC"

"$AIDL" --lang=ndk --structured --stability=vintf --version 1 --hash "$(cat aidl/frozen-v1.hash)" \
  -I aidl -o "$OUT/gen/src" -h "$OUT/gen/include" aidl/com/android/desktop/power/*.aidl

CXX="$BIN/x86_64-linux-android$API-clang++ -std=c++20 -O2 -fPIE -fvisibility=hidden -fno-rtti -I$NDK_CPP_INC"
GEN_EXTRA=""
if grep -rq "AIBinder_markVintfStability" "$OUT/gen"; then
  GEN_EXTRA="-include $HERE/binder_platform.h"
fi

for f in "$OUT"/gen/src/com/android/desktop/power/*.cpp; do
  $CXX $GEN_EXTRA -I"$OUT/gen/include" -c "$f" -o "$OUT/obj/gen_$(basename "$f" .cpp).o"
done

for f in sysfs_charge google_battery_hal charge_control_hal; do
  $CXX -Wall -Wextra -Werror -I"$OUT/gen/include" -I. -c "$f.cpp" -o "$OUT/obj/$f.o"
done

$CXX -pie -static-libstdc++ -Wl,-z,now -Wl,--no-undefined -o "$OUT/gbos_charge_control_hal" \
  "$OUT"/obj/*.o -lbinder_ndk -llog

"$BIN/llvm-strip" --strip-unneeded "$OUT/gbos_charge_control_hal"
cp "$OUT/gbos_charge_control_hal" "$ROOT/usb/gbos_charge_control_hal"
chmod 755 "$ROOT/usb/gbos_charge_control_hal"

"$BIN/llvm-readelf" -d "$ROOT/usb/gbos_charge_control_hal" | grep -E 'NEEDED|FLAGS'
"$BIN/llvm-nm" -D "$ROOT/usb/gbos_charge_control_hal" | grep -E 'AServiceManager_addService|ABinderProcess_|AIBinder_markVintfStability|AIBinder_Class_define|AIBinder_new|AIBinder_decStrong|AParcel_writeInt32|AParcel_writeString' || true
ls -l "$ROOT/usb/gbos_charge_control_hal"
