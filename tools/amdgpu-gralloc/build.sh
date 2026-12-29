#!/bin/sh
# Build the AMD GFX9 64K_S_X GPU-tiled minigbm backend plugin (libminigbm_amdgpu_backend.so,
# SONAME libigdgmm_android.so) for gbOS86 using NDK r30 and Mesa's already-built static
# libaddrlib.a + libamd_common.a + libdrm_amdgpu.a inside the gbos-swsr container volume.
#
#   tools/amdgpu-gralloc/build.sh [OUT_DIR]
#
# Prerequisites: tools/radv-android/build.sh (with KEEP_BUILD=1) has populated gbos-swsr:/w/mesa-b-amd
# and /w/sys/lib/libdrm_amdgpu.a.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/../../build/amdgpu-gralloc}
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

DOCKER=${DOCKER:-$(command -v docker 2>/dev/null || command -v podman)}
OUT_VOL="$OUT:/out"
IMAGE=${IMAGE:-gbos-radvbuild}
if [ "$(basename "$DOCKER")" = "podman" ]; then
  OUT_VOL="$OUT:/out:Z"
  IMAGE="localhost/gbos-radvbuild"
fi

"$DOCKER" run --rm --platform linux/amd64 -v gbos-swsr:/w:ro -v "$HERE":/src:ro -v "$OUT_VOL" "$IMAGE" sh -ec '
  NDK=/w/android-ndk-r30
  TC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
  CC="$TC/x86_64-linux-android34-clang"
  CXX="$TC/x86_64-linux-android34-clang++"
  STRIP="$TC/llvm-strip"
  READELF="$TC/llvm-readelf"

  [ -f /w/mesa-b-amd/src/amd/addrlib/libaddrlib.a ] || { echo "Missing /w/mesa-b-amd/src/amd/addrlib/libaddrlib.a (run KEEP_BUILD=1 tools/radv-android/build.sh first)"; exit 1; }
  [ -f /w/mesa-b-amd/src/amd/common/libamd_common.a ] || { echo "Missing /w/mesa-b-amd/src/amd/common/libamd_common.a"; exit 1; }
  [ -f /w/sys/lib/libdrm_amdgpu.a ] || { echo "Missing /w/sys/lib/libdrm_amdgpu.a"; exit 1; }

  WORK=/tmp/amdgpu-gralloc-build
  rm -rf "$WORK" && mkdir -p "$WORK"

  # 1. Build tiny link-time stub for libminigbm_gralloc.so so Bionic resolves backend_komeda & drv_* directly.
  cat > "$WORK/stub_gralloc.c" <<EOF
char backend_komeda[0xa8];
void drv_add_combination(void) {}
void drv_add_combinations(void) {}
void drv_modify_combination(void) {}
void drv_modify_linear_combinations(void) {}
void drv_dumb_bo_create_ex(void) {}
void drv_dumb_bo_destroy(void) {}
void drv_gem_bo_destroy(void) {}
void drv_prime_bo_import(void) {}
void drv_prime_bo_export(void) {}
void drv_dumb_bo_map(void) {}
void drv_bo_munmap(void) {}
void drv_resolve_format_and_use_flags_helper(void) {}
void drv_bo_from_format(void) {}
void drv_stride_from_format(void) {}
EOF
  $CC -shared -fPIC -Wl,-soname,libminigbm_gralloc.so "$WORK/stub_gralloc.c" -o "$WORK/libminigbm_gralloc.so"

  # 2. Build tiny link-time stub for vendor libdrm.so (only drmIoctl is needed dynamically; libdrm_amdgpu.a
  #    also calls drmIoctl / drmCommandWriteRead / drmGetDevice2 / etc. — link libdrm.a statically?
  #    NO: link libdrm_amdgpu.a + libdrm.a statically so we never mismatch vendor libdrm.so ABI!).
  INC="-I/w/sys/include -I/w/sys/include/libdrm \
       -I/w/mesa/include -I/w/mesa/src -I/w/mesa/src/amd/common -I/w/mesa/src/amd/addrlib/inc \
       -I/w/mesa-b-amd/src -I/w/mesa-b-amd/src/amd/common -I/w/mesa-b-amd/src/util/format"

  $CC -O2 -fPIC -Wall -Wextra -Werror -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables \
      $INC -c /src/amdgpu_backend.c -o "$WORK/amdgpu_backend.o"

  # Find Mesa utility static libraries built in /w/mesa-b-amd
  UTIL_LIBS=$(find /w/mesa-b-amd/src/util -maxdepth 3 -name "*.a" | sort)
  echo "Linking with Mesa static libs:"
  echo "  /w/mesa-b-amd/src/amd/common/libamd_common.a"
  echo "  /w/mesa-b-amd/src/amd/addrlib/libaddrlib.a"
  echo "  $UTIL_LIBS"

  $CXX -shared -fPIC -fuse-ld=lld -static-libstdc++ -Wl,-soname,libigdgmm_android.so \
       -Wl,--gc-sections -Wl,--exclude-libs,ALL \
       "$WORK/amdgpu_backend.o" \
       -Wl,--start-group \
       /w/mesa-b-amd/src/amd/common/libamd_common.a \
       /w/mesa-b-amd/src/amd/addrlib/libaddrlib.a \
       $UTIL_LIBS \
       /w/sys/lib/libdrm_amdgpu.a \
       /w/sys/lib/libdrm.a \
       -Wl,--end-group \
       -L"$WORK" -lminigbm_gralloc -llog -lz -lm -ldl \
       -o "$WORK/libminigbm_amdgpu_backend.so"

  $STRIP --strip-unneeded -o /out/libminigbm_amdgpu_backend.so "$WORK/libminigbm_amdgpu_backend.so"
  ls -la /out/libminigbm_amdgpu_backend.so
  sha256sum /out/libminigbm_amdgpu_backend.so
  $READELF -d /out/libminigbm_amdgpu_backend.so | grep -E "NEEDED|SONAME"
'
