#!/bin/sh
# Build Mesa's AMD Gallium VA-API driver (radeonsi_drv_video.so, x86_64) for Android with NDK r30,
# targeting Google's vendor libva.so (VA-API 1.22.0 -> __vaDriverInit_1_22) on AMD VCN 2.0+ GPUs.
#
#   tools/radv-android/build_vaapi.sh [OUT_DIR]   -> OUT_DIR/radeonsi_drv_video.so (default build/vaapi)
#
# Reuses the gbos-radvbuild image and gbos-swsr volume (NDK r30, AOSP headers, Mesa 26.3.3, libdrm 2.4.134).
# Uses its own sysroot (/w/sys-va for libva 2.22.0 headers) and build dir (/w/mesa-b-vaapi) so it never
# touches /w/mesa-b-amd or /w/sys. Zero LLVM: builds radeonsi video decode + ACO encode/VideoProc.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
JOBS=${JOBS:-$(nproc)}
CONTAINER=${CONTAINER:-$(command -v docker || command -v podman || true)}
[ -n "$CONTAINER" ] || { echo "neither docker nor podman is installed" >&2; exit 1; }
OUT=${1:-$HERE/../../build/vaapi}; mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)

"$CONTAINER" image inspect gbos-radvbuild >/dev/null 2>&1 || {
  echo "ERROR: gbos-radvbuild image missing (run tools/radv-android/build.sh once first)" >&2
  exit 1
}
"$CONTAINER" volume inspect gbos-swsr >/dev/null 2>&1 || "$CONTAINER" volume create gbos-swsr >/dev/null
IMG=gbos-radvbuild
"$CONTAINER" image inspect localhost/gbos-radvbuild >/dev/null 2>&1 && IMG=localhost/gbos-radvbuild

"$CONTAINER" run --rm --platform linux/amd64 -e KEEP_BUILD="${KEEP_BUILD:-1}" -e LTO="${LTO:-0}" -e JOBS="$JOBS" -v gbos-swsr:/w -v "$HERE":/h:ro,z -v "$OUT":/out:z "$IMG" sh -ec '
  set -e
  cd /w
  git config --global --add safe.directory "*"
  NDK=/w/android-ndk-r30
  [ -d "$NDK" ] || { echo "missing $NDK in gbos-swsr (run tools/radv-android/build.sh first)" >&2; exit 1; }
  [ -f /w/mesa/meson.build ] || { echo "missing /w/mesa in gbos-swsr (run tools/radv-android/build.sh first)" >&2; exit 1; }
  [ -f /w/sys/lib/libdrm_amdgpu.a ] || { echo "missing /w/sys/lib/libdrm_amdgpu.a in gbos-swsr" >&2; exit 1; }
  [ -f /w/cross.txt ] || { echo "missing /w/cross.txt in gbos-swsr" >&2; exit 1; }

  # 1. Fetch libva 2.22.0 (VA-API 1.22.0 -> __vaDriverInit_1_22) headers-only into /w/sys-va
  LIBVA_TAG=2.22.0
  LIBVA_DIR=/w/libva-$LIBVA_TAG
  if [ ! -f "$LIBVA_DIR/va/va.h" ]; then
    curl -fL --retry 5 -o /w/libva-$LIBVA_TAG.tar.gz \
      "https://github.com/intel/libva/archive/refs/tags/$LIBVA_TAG.tar.gz"
    tar -xzf /w/libva-$LIBVA_TAG.tar.gz -C /w
  fi
  rm -rf /w/sys-va
  mkdir -p /w/sys-va/include/va /w/sys-va/lib/pkgconfig
  cp "$LIBVA_DIR"/va/*.h /w/sys-va/include/va/
  sed -e "s/@VA_API_MAJOR_VERSION@/1/g" \
      -e "s/@VA_API_MINOR_VERSION@/22/g" \
      -e "s/@VA_API_MICRO_VERSION@/0/g" \
      -e "s/@VA_API_VERSION@/1.22.0/g" \
      "$LIBVA_DIR/va/va_version.h.in" > /w/sys-va/include/va/va_version.h
  cat > /w/sys-va/lib/pkgconfig/libva.pc <<EOF
prefix=/w/sys-va
includedir=\${prefix}/include

Name: libva
Description: Userspace Video Acceleration (VA) interface (headers only)
Version: 1.22.0
Cflags: -I\${includedir}
EOF

  # 1b. Build a minimal static read-only ELF64 libelf.a into /w/sys-va so Mesa radeonsi
  #     with -Dvideo-codecs=all (encode + VideoProc, ACO-only, zero LLVM) satisfies
  #     meson dep_elf without pulling any runtime libelf.so dependency into Android.
  TC=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
  SDK=34
  cat > /w/sys-va/include/libelf.h <<EOF
#ifndef _LIBELF_H
#define _LIBELF_H
#include <elf.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct Elf Elf;
typedef struct Elf_Scn Elf_Scn;
typedef enum {
  ELF_T_BYTE = 0, ELF_T_ADDR, ELF_T_DYN, ELF_T_EHDR, ELF_T_HALF, ELF_T_OFF,
  ELF_T_PHDR, ELF_T_RELA, ELF_T_REL, ELF_T_SHDR, ELF_T_SWORD, ELF_T_SYM,
  ELF_T_WORD, ELF_T_XWORD, ELF_T_SXWORD, ELF_T_NUM
} Elf_Type;
typedef struct {
  void *d_buf;
  Elf_Type d_type;
  unsigned int d_version;
  size_t d_size;
  int64_t d_off;
  size_t d_align;
} Elf_Data;
unsigned int elf_version(unsigned int version);
int elf_errno(void);
const char *elf_errmsg(int err);
Elf *elf_memory(char *image, size_t size);
int elf_end(Elf *elf);
Elf64_Ehdr *elf64_getehdr(Elf *elf);
Elf64_Shdr *elf64_getshdr(Elf_Scn *scn);
int elf_getshdrnum(Elf *elf, size_t *dst);
int elf_getshdrstrndx(Elf *elf, size_t *dst);
Elf_Scn *elf_nextscn(Elf *elf, Elf_Scn *scn);
size_t elf_ndxscn(Elf_Scn *scn);
Elf_Scn *elf_getscn(Elf *elf, size_t index);
Elf_Data *elf_getdata(Elf_Scn *scn, Elf_Data *data);
char *elf_strptr(Elf *elf, size_t index, size_t offset);
#ifdef __cplusplus
}
#endif
#endif
EOF
  cat > /w/sys-va/include/gelf.h <<EOF
#ifndef _GELF_H
#define _GELF_H
#include <libelf.h>
typedef Elf64_Ehdr GElf_Ehdr;
typedef Elf64_Shdr GElf_Shdr;
typedef Elf64_Sym GElf_Sym;
typedef Elf64_Rel GElf_Rel;
typedef Elf64_Rela GElf_Rela;
#endif
EOF
  cat > /w/sys-va/minilibelf.c <<EOF
#include "libelf.h"
#include <stdlib.h>
#include <string.h>

struct Elf_Scn {
  Elf *elf;
  size_t index;
  Elf64_Shdr *shdr;
  Elf_Data data;
};

struct Elf {
  char *buf;
  size_t size;
  Elf64_Ehdr *ehdr;
  size_t shnum;
  size_t shstrndx;
  Elf_Scn *scns;
};

static _Thread_local int g_elf_errno = 0;

unsigned int elf_version(unsigned int version) {
  if (version == EV_NONE) return EV_CURRENT;
  return version <= EV_CURRENT ? EV_CURRENT : EV_NONE;
}
int elf_errno(void) { int e = g_elf_errno; g_elf_errno = 0; return e; }
const char *elf_errmsg(int err) {
  if (err == 0) err = g_elf_errno;
  return err ? "libelf error" : "no error";
}

Elf *elf_memory(char *image, size_t size) {
  if (!image || size < sizeof(Elf64_Ehdr)) { g_elf_errno = 1; return NULL; }
  Elf64_Ehdr *ehdr = (Elf64_Ehdr *)image;
  if (memcmp(ehdr->e_ident, ELFMAG, SELFMAG) != 0 ||
      ehdr->e_ident[EI_CLASS] != ELFCLASS64) {
    g_elf_errno = 2;
    return NULL;
  }
  size_t shnum = ehdr->e_shnum;
  size_t shstrndx = ehdr->e_shstrndx;
  size_t entsz = ehdr->e_shentsize ? ehdr->e_shentsize : sizeof(Elf64_Shdr);
  if (ehdr->e_shoff > size || entsz < sizeof(Elf64_Shdr)) {
    g_elf_errno = 3;
    return NULL;
  }
  if (ehdr->e_shoff && (shnum == 0 || shstrndx == SHN_XINDEX)) {
    if (ehdr->e_shoff + sizeof(Elf64_Shdr) > size) { g_elf_errno = 3; return NULL; }
    Elf64_Shdr *s0 = (Elf64_Shdr *)(image + ehdr->e_shoff);
    if (shnum == 0) shnum = (size_t)s0->sh_size;
    if (shstrndx == SHN_XINDEX) shstrndx = (size_t)s0->sh_link;
  }
  if (shnum > 0 && (shnum > (size - ehdr->e_shoff) / entsz)) {
    g_elf_errno = 4;
    return NULL;
  }
  Elf *elf = (Elf *)calloc(1, sizeof(Elf));
  if (!elf) { g_elf_errno = 5; return NULL; }
  elf->buf = image;
  elf->size = size;
  elf->ehdr = ehdr;
  elf->shnum = shnum;
  elf->shstrndx = shstrndx;
  if (shnum > 0) {
    elf->scns = (Elf_Scn *)calloc(shnum, sizeof(Elf_Scn));
    if (!elf->scns) { free(elf); g_elf_errno = 5; return NULL; }
    for (size_t i = 0; i < shnum; i++) {
      Elf64_Shdr *sh = (Elf64_Shdr *)(image + ehdr->e_shoff + i * entsz);
      elf->scns[i].elf = elf;
      elf->scns[i].index = i;
      elf->scns[i].shdr = sh;
      elf->scns[i].data.d_type = ELF_T_BYTE;
      elf->scns[i].data.d_version = EV_CURRENT;
      elf->scns[i].data.d_size = (size_t)sh->sh_size;
      elf->scns[i].data.d_align = (size_t)sh->sh_addralign;
      elf->scns[i].data.d_off = 0;
      if (sh->sh_type != SHT_NOBITS && sh->sh_offset <= size &&
          sh->sh_size <= size - sh->sh_offset) {
        elf->scns[i].data.d_buf = image + sh->sh_offset;
      } else {
        elf->scns[i].data.d_buf = NULL;
      }
    }
  }
  return elf;
}

int elf_end(Elf *elf) {
  if (!elf) return 0;
  free(elf->scns);
  free(elf);
  return 0;
}

Elf64_Ehdr *elf64_getehdr(Elf *elf) { return elf ? elf->ehdr : NULL; }
Elf64_Shdr *elf64_getshdr(Elf_Scn *scn) { return scn ? scn->shdr : NULL; }

int elf_getshdrnum(Elf *elf, size_t *dst) {
  if (!elf || !dst) { g_elf_errno = 6; return -1; }
  *dst = elf->shnum;
  return 0;
}

int elf_getshdrstrndx(Elf *elf, size_t *dst) {
  if (!elf || !dst) { g_elf_errno = 6; return -1; }
  *dst = elf->shstrndx;
  return 0;
}

Elf_Scn *elf_getscn(Elf *elf, size_t index) {
  if (!elf || index >= elf->shnum) { g_elf_errno = 7; return NULL; }
  return &elf->scns[index];
}

Elf_Scn *elf_nextscn(Elf *elf, Elf_Scn *scn) {
  if (!elf) return NULL;
  size_t next = scn ? scn->index + 1 : 1;
  return next < elf->shnum ? &elf->scns[next] : NULL;
}

size_t elf_ndxscn(Elf_Scn *scn) { return scn ? scn->index : SHN_UNDEF; }

Elf_Data *elf_getdata(Elf_Scn *scn, Elf_Data *data) {
  if (!scn || data != NULL) return NULL;
  return &scn->data;
}

char *elf_strptr(Elf *elf, size_t index, size_t offset) {
  if (!elf || index >= elf->shnum) { g_elf_errno = 8; return NULL; }
  Elf_Data *d = &elf->scns[index].data;
  if (!d->d_buf || offset >= d->d_size) { g_elf_errno = 8; return NULL; }
  return (char *)d->d_buf + offset;
}
EOF
  "$TC/x86_64-linux-android$SDK-clang" -O2 -fPIC -I/w/sys-va/include \
    -c /w/sys-va/minilibelf.c -o /w/sys-va/minilibelf.o
  "$TC/llvm-ar" rcs /w/sys-va/lib/libelf.a /w/sys-va/minilibelf.o
  cat > /w/sys-va/lib/pkgconfig/libelf.pc <<EOF
prefix=/w/sys-va
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libelf
Description: Minimal static read-only ELF64 library (Android NDK cross-build)
Version: 0.191
Libs: -L\${libdir} -lelf
Cflags: -I\${includedir}
EOF

  # 1c. Copy static libdrm_amdgpu.a into /w/sys-va and rename its private handle_table_*
  #     symbols so they do not collide with Gallium util/u_handle_table.c when statically linked.
  #     Never modifies /w/sys/lib/libdrm_amdgpu.a.
  rm -rf /w/sys-va/drm_tmp && mkdir -p /w/sys-va/drm_tmp
  ( cd /w/sys-va/drm_tmp
    "$TC/llvm-ar" x /w/sys/lib/libdrm_amdgpu.a
    for obj in *.o; do
      "$TC/llvm-objcopy" \
        --redefine-sym handle_table_fini=drm_amdgpu_handle_table_fini \
        --redefine-sym handle_table_insert=drm_amdgpu_handle_table_insert \
        --redefine-sym handle_table_lookup=drm_amdgpu_handle_table_lookup \
        --redefine-sym handle_table_remove=drm_amdgpu_handle_table_remove \
        "$obj"
    done
    "$TC/llvm-ar" rcs /w/sys-va/lib/libdrm_amdgpu.a *.o
  )
  rm -rf /w/sys-va/drm_tmp
  cat > /w/sys-va/lib/pkgconfig/libdrm_amdgpu.pc <<EOF
prefix=/w/sys
includedir=\${prefix}/include
libdir=/w/sys-va/lib

Name: libdrm_amdgpu
Description: Userspace interface to kernel DRM services for amdgpu (static, handle_table isolated)
Version: 2.4.134
Requires: libdrm
Libs: -L\${libdir} -ldrm_amdgpu -pthread
Cflags: -I\${includedir} -I\${includedir}/libdrm -pthread
EOF

  A=/w/aosp
  INC="$A/libhardware/include:$A/libhardware/include_all:$A/core/libcutils/include:$A/core/libsync/include:$A/core/libsystem/include:$A/core/libutils/include:$A/core/liblog/include:$A/core/libvndksupport/include:$A/native/libs/nativewindow/include:$A/native/libs/arect/include:$A/native/vulkan/include"
  export CPLUS_INCLUDE_PATH="$INC" C_INCLUDE_PATH="$INC"
  export PKG_CONFIG_PATH="/w/sys-va/lib/pkgconfig:/w/sys/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="/w/sys-va/lib/pkgconfig:/w/sys/lib/pkgconfig"

  (cd /w/mesa && python3 /h/patch_mesa.py vaapi)

  MB=/w/mesa-b-vaapi
  MESA_REV=$(git -C /w/mesa rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
  CROSS_HASH=$(sha256sum /w/cross.txt | cut -c1-12)
  BUILD_KEY="vaapi-1.22.0-radeonsi-all-v2-$MESA_REV-$CROSS_HASH-lto${LTO:-0}"
  LTO_ARGS=
  if [ "${LTO:-0}" = 1 ]; then
    LTO_ARGS="-Db_lto=true -Db_lto_mode=thin"
  fi
  if [ ! -f "$MB.key" ] || [ "$(cat "$MB.key")" != "$BUILD_KEY" ]; then
    rm -rf "$MB"
  fi
  [ "${KEEP_BUILD:-1}" = 1 ] || rm -rf "$MB"

  [ -d "$MB" ] || meson setup "$MB" /w/mesa \
    --cross-file /w/cross.txt \
    --prefix=/w/mesa-vaapi-out \
    --buildtype=release -Db_ndebug=true -Dstrip=true $LTO_ARGS \
    -Dc_args="-I/w/sys-va/include -I/w/sys/include -I/w/sys/include/libdrm" \
    -Dcpp_args="-I/w/sys-va/include -I/w/sys/include -I/w/sys/include/libdrm" \
    -Dplatforms=android -Dandroid-stub=true -Dplatform-sdk-version=$SDK -Dandroid-libbacktrace=disabled -Dcpp_rtti=false \
    -Dexpat=disabled -Dxmlconfig=disabled \
    -Dvulkan-drivers= -Dgallium-drivers=radeonsi -Dgallium-va=enabled \
    -Dvideo-codecs=all -Dllvm=disabled -Damd-use-llvm=false \
    -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dgbm=disabled -Dglx=disabled \
    -Dglvnd=disabled -Dvalgrind=disabled -Dlibunwind=disabled -Dlmsensors=disabled \
    -Dshader-cache=enabled -Dbuild-tests=false -Dvulkan-layers= \
    -Dxlib-lease=disabled -Dzstd=disabled -Dperfetto=false -Dmicrosoft-clc=disabled \
    -Dintel-rt=disabled -Dteflon=false -Dgallium-rusticl=false -Dtools= \
    >/w/mesa-vaapi-setup.log 2>&1 || { tail -60 /w/mesa-vaapi-setup.log; exit 1; }
  echo "$BUILD_KEY" > "$MB.key"

  ninja -C "$MB" -j"$JOBS" >/w/mesa-vaapi-build.log 2>&1 || { tail -60 /w/mesa-vaapi-build.log; exit 1; }

  F=$(find "$MB/src/gallium/targets/va" -maxdepth 1 -type f -name "*gallium_drv_video.so" | head -n 1)
  [ -f "$F" ] || { echo "ERROR: gallium_drv_video.so not found in $MB/src/gallium/targets/va" >&2; ls -la "$MB/src/gallium/targets/va"; exit 1; }
  "$TC/llvm-strip" --strip-unneeded -o /out/radeonsi_drv_video.so "$F"
  chmod 755 /out/radeonsi_drv_video.so
  ls -l /out/radeonsi_drv_video.so
  sha256sum /out/radeonsi_drv_video.so
  "$TC/llvm-readelf" -d /out/radeonsi_drv_video.so | grep NEEDED
  "$TC/llvm-nm" -D /out/radeonsi_drv_video.so | grep __vaDriverInit
'
