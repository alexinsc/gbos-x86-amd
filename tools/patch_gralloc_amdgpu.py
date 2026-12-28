#!/usr/bin/env python3
"""Let Google's vendor gralloc (libminigbm_gralloc.so, minigbm statically linked) allocate buffers on an AMD GPU.

  patch_gralloc_amdgpu.py [--keep-ab24] [--tiled-plugin] IN OUT

Modes:
  (default)        Linear dumb-buffer amdgpu backend + SwiftShader pastel->intel CPU-lock + YV12 512px + XB24 (Intel Gen<=8) + HDR formats.
  --keep-ab24      Same as default, but keeps native AB24 (DRM_FORMAT_ABGR8888) for HAL_PIXEL_FORMAT_RGBA_8888 so AMD DCN 2.1
                   hardware overlay planes retain per-pixel alpha blending.
  --tiled-plugin   Native AB24 + skips SwiftShader pastel->intel CPU-lock override + injects DT_NEEDED libigdgmm_android.so
                   (in-place over unused libgralloctypes.so/libnativewindow.so dynstr/dynamic slots) so libminigbm_amdgpu_backend.so
                   hooks backend_komeda for real GFX9 64K_S_X GPU-tiled allocations on AMD Cezanne.

THIS is the library that matters for graphics (gralloc.minigbm.so, mapper.minigbm.so and the allocator service all link it; the
separate /vendor/lib64/libgbm.so is only used by the camera and video-codec HALs, see patch_libgbm_amdgpu.py).

minigbm picks a backend by comparing the DRM driver name (drmGetVersion) with a chain of string literals (inlined drv_get_backend,
.text 0xc4c0..0xc710); each branch loads the matching `struct backend`. Google's build has no amdgpu backend, so gralloc fails on a
Ryzen laptop. Eight backends (komeda, radeon, nouveau, vkms, ...) are the *same* generic linear dumb-buffer one (identical init
0xef30 / bo_create_with_modifiers 0xf040: every render/texture format linear, drv_dumb_bo_create_ex). The "komeda" one (ARM Mali
display processor, never on x86) has a 7-byte string literal "komeda\\0": it is rewritten to "amdgpu\\0", so the comparison chain and
that backend's name both say "amdgpu". Dumb buffers are allowed on render nodes (DRM_RENDER_ALLOW in kernel 6.18's drm_ioctl.c), so
cros_gralloc's render-node-first search (renderD128..) works.

Second edit: cros_gralloc_driver::init sets a "software renderer" flag when the property ro.hardware.vulkan contains "lvp" or "pastel"
(drv_get_os_option + strstr, .text 0x17326..0x1737d; Google's own hook for SwiftShader/lavapipe, whose vulkan.pastel.so the image
does not ship). cros_gralloc_driver::lock (0x19140) refuses CPU access to a buffer that was not allocated with CPU usage unless that
flag is set, but a CPU Vulkan driver must lock every buffer ANGLE/Skia/SurfaceFlinger hand it (AHardwareBuffer_lockPlanes). Setting
ro.hardware.vulkan=pastel would also need a vulkan.pastel.so in /vendor/lib64/hw (read-only erofs: a tmpfs overlay of that directory),
so instead the literal "pastel\\0" is rewritten to "intel\\0\\0": the flag is set for ro.hardware.vulkan=intel, which hook.sh keeps.

Third edit (YV12 on RADV): drv_dumb_bo_create_ex sizes a DRM_FORMAT_YVU420_ANDROID dumb buffer from the width aligned to 32 and
lets amdgpu pick the pitch (256-byte multiples); drv_bo_from_format_and_padding then makes the chroma stride pitch/2. RADV can only import
a linear plane whose pitch is a multiple of 256 (GFX9+), so e.g. 1280 wide gives a 640 chroma pitch and the import fails (SurfaceFlinger
then aborts on "Failed to create a valid texture ... format:842094169"). The width is now aligned to 512 instead, so pitch/2 is a
multiple of 256. The 8 bytes at 0xe4a7 (add r12d,0x1f; and r12d,-32) become `call cave` + nop; the cave is 14 int3 bytes of padding
at 0xe422: add r12d,0x1ff; and r12w,0xfe00; ret.

Fourth edit (KMS scanout on Intel Gen <= 8 & universal displays): cros_gralloc_convert_format maps HAL_PIXEL_FORMAT_RGBA_8888 (1) to
DRM_FORMAT_ABGR8888 ('AB24' = 0x34324241) at 0x1a303. SurfaceFlinger allocates FramebufferSurface with format 1 (RGBA_8888).
On older Intel GPUs (Broadwell, Haswell, Ivy Bridge, Sandy Bridge), the primary display plane hardware does not support AB24 scanout
(only Gen 9+ Skylake introduced universal planes with AB24 support). When drm_hwcomposer imports the framebuffer via
drmModeAddFB2WithModifiers, the i915 driver rejects it with -EINVAL (-22 "unsupported pixel format AB24"), leaving the screen black
and freezing presentation. We rewrite the returned FourCC from 'AB24' (0x34324241) to 'XB24' (0x34324258 = DRM_FORMAT_XBGR8888, the
exact FourCC already returned for RGBX_8888 at 0x1a35d). Because DRM_FORMAT_XBGR8888 shares the identical 32bpp RGBA byte-order memory
layout, CPU/SwiftShader rendering is completely unaffected, while DRM/KMS scanout succeeds on all Intel display generations and AMD.

Fifth edit (10-bit / FP16 / P010 HDR formats on AMD): generic_linear_init (0xef30) only registers 6 RGB formats at .rodata 0x6480
(AR24/XR24/AB24/XB24/BG24/RG16) and 5 YUV/R8 formats at 0x64a0 (R8/NV12/NV21/YV12/9997), omitting AB30 (RGBA_1010102), XB30, AR30,
XR30, AB4H (RGBA_FP16), and P010 (YCBCR_P010). Because cros_gralloc_convert_format, drv_get_format_info, drv_dumb_bo_create_ex,
amdgpu_mode_dumb_create (256B/512B linear pitches), and amdgpu DCN 2.1 primary/overlay planes all natively support these formats,
generic_linear_init's 5 redundant stack initializations of linear_meta = {1, 0} (0xef49..0xf01c, 211 bytes) are folded into a single
-0x20(%rbp) struct so we can register .rodata 0x6800 (10 formats: AB30/AB24/AR30/AR24/RG16/XB30/XB24/XR30/XR24/AB4H, flags 0x31e35),
preserve BG24 (0x31e35) and 0x64a0 (R8/NV12/NV21/YV12/9997, 0x31e30), add P010 (0x31e31), and preserve all modify calls in-place.

Only applied to the exact original (sha256 pinned): the offset is into one specific build.
"""
import argparse, hashlib, struct, sys

ORIG_SHA = 'd48536951fd0e9643e71a5c8843e90833ce3e212e182782185470e2fbbfad673'
KOMEDA = 0x50b7   # .rodata literal compared at 0xc549 and pointed to by backend_komeda.name (file 0x1c238)
ALIGN_SITE = 0xe4a7   # drv_dumb_bo_create_ex, YVU420_ANDROID: add r12d,0x1f; and r12d,-32 (width in r12)
CAVE = 0xe422         # int3 padding before drv_dumb_bo_create_ex
PASTEL = 0x51af   # .rodata literal strstr()'d against ro.hardware.vulkan at 0x17364 (its only reference)
RGBA8888_SITE = 0x1a304  # cros_gralloc_convert_format: mov $0x34324241, %eax (b'AB24' -> b'XB24')

# In-place DT_NEEDED injection for --tiled-plugin (zero section/offset/RELRO shifts):
# .dynstr (file 0x21a0) + 0x1d7e holds two contiguous unused NEEDED names (38 bytes total):
#   0x1d7e: "libgralloctypes.so\0" (19 B, 0 imported symbols, not in VERNEED)
#   0x1d91: "libnativewindow.so\0" (19 B, 0 imported symbols, not in VERNEED)
# We overwrite 0x1d7e with "libigdgmm_android.so\0" (21 B, bind-mounted to libminigbm_amdgpu_backend.so)
# and compact .dynamic (file 0x1ccd0, 38 entries) by removing the now-unused [6] DT_NEEDED(0x1d91).
DYNSTR_OFF = 0x21a0
UNUSED_NEEDED_STR_IDX = 0x1d7e
UNUSED_NEEDED_PAIR = b'libgralloctypes.so\0libnativewindow.so\0'
PLUGIN_SONAME = b'libigdgmm_android.so\0'
DYNAMIC_OFF = 0x1ccd0
DYNAMIC_ENTRIES = 38

# generic_linear_init (0xef30) in-place format registration block (0xef49..0xf01c, 211 bytes)
GENERIC_INIT_START = 0xef49
GENERIC_INIT_END = 0xf01c
RODATA_HDR_RGB = 0x6800   # 10 entries: AB30, AB24, AR30, AR24, RG16, XB30, XB24, XR30, XR24, AB4H
RODATA_GEN_YUV = 0x64a0   # 5 entries: R8  , NV12, NV21, YV12, 9997
PLT_ADD_COMBINATIONS = 0x1a6c0
PLT_ADD_COMBINATION = 0x1aab0
PLT_MODIFY_COMBINATION = 0x1aac0
PLT_MODIFY_LINEAR = 0x1aad0
ORIG_GENERIC_INIT = bytes.fromhex(
    '48c745e00100000048c745e800000000488d352075ffff488d4de041b8351e03'
    '00ba06000000e84cb7000048c745d00100000048c745d800000000488d351575'
    'ffff488d4dd041b8301e03004889dfba05000000e81eb7000048c745c0010000'
    '0048c745c800000000488d55c0b9c0600c004889dfbe52382020e8f8ba000048'
    'c745b00100000048c745b800000000488d55b0b9c06000004889dfbe4e563132'
    'e8d2ba000048c745a00100000048c745a800000000488d55a0b9004000004889'
    'dfbe4e563231e8acba00004889dfe8b4ba0000'
)


def build_generic_linear_init_body():
    """Assemble replacement for 0xef49..0xf01c reusing -0x20(%rbp) = {1, 0}."""
    code = bytearray()

    def pc():
        return GENERIC_INIT_START + len(code)

    def emit_call(target):
        rel = (target - (pc() + 5)) & 0xffffffff
        code.extend(b'\xe8' + struct.pack('<I', rel))

    def emit_add_combinations(table_addr, count, use_flags, set_rdi=True):
        if set_rdi:
            code.extend(b'\x48\x89\xdf')  # mov %rbx, %rdi
        rel = (table_addr - (pc() + 7)) & 0xffffffff
        code.extend(b'\x48\x8d\x35' + struct.pack('<I', rel))  # lea table(%rip), %rsi
        code.extend(b'\xba' + struct.pack('<I', count))        # mov $count, %edx
        code.extend(b'\x48\x8d\x4d\xe0')                       # lea -0x20(%rbp), %rcx
        code.extend(b'\x41\xb8' + struct.pack('<I', use_flags))  # mov $use_flags, %r8d
        emit_call(PLT_ADD_COMBINATIONS)

    def emit_one_combo(plt_target, fourcc, use_flags):
        code.extend(b'\x48\x89\xdf')                           # mov %rbx, %rdi
        code.extend(b'\xbe' + fourcc)                          # mov $fourcc, %esi
        code.extend(b'\x48\x8d\x55\xe0')                       # lea -0x20(%rbp), %rdx
        code.extend(b'\xb9' + struct.pack('<I', use_flags))    # mov $use_flags, %ecx
        emit_call(plt_target)

    # struct kms_item_metadata linear_meta = { .priority = 1, .tiling = 0, .modifier = 0 } at -0x20(%rbp)
    code.extend(b'\x48\xc7\x45\xe0\x01\x00\x00\x00')  # movq $0x1, -0x20(%rbp)
    code.extend(b'\x48\xc7\x45\xe8\x00\x00\x00\x00')  # movq $0x0, -0x18(%rbp)

    # 1. 10 RGB + 10-bit/FP16 HDR formats (rdi is already drv == rbx at 0xef49)
    emit_add_combinations(RODATA_HDR_RGB, 10, 0x31e35, set_rdi=False)
    # 2. Preserve BG24 (HAL_PIXEL_FORMAT_RGB_888)
    emit_one_combo(PLT_ADD_COMBINATION, b'BG24', 0x31e35)
    # 3. Preserve R8, NV12, NV21, YV12, 9997 (YVU420_ANDROID)
    emit_add_combinations(RODATA_GEN_YUV, 5, 0x31e30)
    # 4. Add P010 (HAL_PIXEL_FORMAT_YCBCR_P010, linear + scanout + texture/SW)
    emit_one_combo(PLT_ADD_COMBINATION, b'P010', 0x31e31)
    # 5. Preserve original drv_modify_combination calls
    emit_one_combo(PLT_MODIFY_COMBINATION, b'R8  ', 0xc60c0)
    emit_one_combo(PLT_MODIFY_COMBINATION, b'NV12', 0x60c0)
    emit_one_combo(PLT_MODIFY_COMBINATION, b'NV21', 0x4000)
    # 6. Preserve drv_modify_linear_combinations(drv) (returns 0 in %eax)
    code.extend(b'\x48\x89\xdf')  # mov %rbx, %rdi
    emit_call(PLT_MODIFY_LINEAR)

    avail = GENERIC_INIT_END - GENERIC_INIT_START
    assert len(code) <= avail, f'generic_linear_init patch overflow: {len(code)} > {avail}'
    code.extend(b'\x90' * (avail - len(code)))
    return bytes(code)


def inject_tiled_plugin_needed(d):
    """Replace unused DT_NEEDED (libgralloctypes.so + libnativewindow.so) with libigdgmm_android.so in-place."""
    str_off = DYNSTR_OFF + UNUSED_NEEDED_STR_IDX
    assert bytes(d[str_off:str_off + len(UNUSED_NEEDED_PAIR)]) == UNUSED_NEEDED_PAIR
    assert len(PLUGIN_SONAME) <= len(UNUSED_NEEDED_PAIR)
    d[str_off:str_off + len(UNUSED_NEEDED_PAIR)] = PLUGIN_SONAME + b'\0' * (len(UNUSED_NEEDED_PAIR) - len(PLUGIN_SONAME))

    entries = [struct.unpack_from('<QQ', d, DYNAMIC_OFF + i * 16) for i in range(DYNAMIC_ENTRIES)]
    assert entries[4] == (1, UNUSED_NEEDED_STR_IDX), f'unexpected .dynamic[4]: {entries[4]}'
    assert entries[6] == (1, UNUSED_NEEDED_STR_IDX + len(b'libgralloctypes.so\0')), f'unexpected .dynamic[6]: {entries[6]}'
    assert entries[-1] == (0, 0), f'expected DT_NULL at .dynamic[-1]: {entries[-1]}'
    # Keep [4] (DT_NEEDED -> libigdgmm_android.so), drop [6] (libnativewindow.so), append extra DT_NULL.
    new_entries = entries[:6] + entries[7:] + [(0, 0)]
    for i, (tag, val) in enumerate(new_entries):
        struct.pack_into('<QQ', d, DYNAMIC_OFF + i * 16, tag, val)


def main():
    ap = argparse.ArgumentParser(description='Patch vendor libminigbm_gralloc.so for AMD GPUs.')
    ap.add_argument('--keep-ab24', action='store_true',
                    help='Keep native DRM_FORMAT_ABGR8888 (AB24) for RGBA_8888 (required for AMD DCN 2.1 overlays)')
    ap.add_argument('--tiled-plugin', action='store_true',
                    help='Implies --keep-ab24, keeps SwiftShader pastel check unmodified (no raw CPU lock on tiled BOs), '
                         'and injects DT_NEEDED libigdgmm_android.so for libminigbm_amdgpu_backend.so')
    ap.add_argument('src', help='Original vendor libminigbm_gralloc.so')
    ap.add_argument('dst', help='Output patched .so')
    args = ap.parse_args()

    keep_ab24 = args.keep_ab24 or args.tiled_plugin
    d = bytearray(open(args.src, 'rb').read())
    if hashlib.sha256(d).hexdigest() != ORIG_SHA:
        sys.exit('unexpected libminigbm_gralloc.so (sha256 differs from the build this patch was made for)')

    assert d[KOMEDA:KOMEDA + 7] == b'komeda\0' and d[KOMEDA - 1] == 0
    assert b'amdgpu' not in d
    d[KOMEDA:KOMEDA + 7] = b'amdgpu\0'

    assert d[PASTEL:PASTEL + 7] == b'pastel\0' and d[PASTEL - 1] == 0 and d.count(b'pastel') == 1
    if not args.tiled_plugin:
        d[PASTEL:PASTEL + 7] = b'intel\0\0'

    assert d[ALIGN_SITE:ALIGN_SITE + 8] == bytes.fromhex('4183c41f4183e4e0')
    assert d[CAVE:CAVE + 14] == b'\xcc' * 14
    rel = (CAVE - (ALIGN_SITE + 5)) & 0xffffffff
    d[ALIGN_SITE:ALIGN_SITE + 8] = b'\xe8' + rel.to_bytes(4, 'little') + b'\x0f\x1f\x00'
    d[CAVE:CAVE + 14] = bytes.fromhex('4181c4ff010000' '664181e400fe' 'c3')

    assert d[RGBA8888_SITE:RGBA8888_SITE + 4] == b'AB24'
    assert d[RGBA8888_SITE - 1] == 0xb8
    if not keep_ab24:
        d[RGBA8888_SITE:RGBA8888_SITE + 4] = b'XB24'

    assert d[RODATA_HDR_RGB:RODATA_HDR_RGB + 40] == (
        b'AB30AB24AR30AR24RG16XB30XB24XR30XR24AB4H'
    )
    assert d[RODATA_GEN_YUV:RODATA_GEN_YUV + 20] == b'R8  NV12NV21YV129997'
    assert bytes(d[GENERIC_INIT_START:GENERIC_INIT_END]) == ORIG_GENERIC_INIT
    d[GENERIC_INIT_START:GENERIC_INIT_END] = build_generic_linear_init_body()

    if args.tiled_plugin:
        inject_tiled_plugin_needed(d)

    open(args.dst, 'wb').write(d)
    mode = 'tiled-plugin (native AB24 + DT_NEEDED libigdgmm_android.so + strict CPU-lock)' if args.tiled_plugin else (
        'keep-ab24 (native AB24 for AMD overlays)' if keep_ab24 else
        'default (XB24 for Intel Gen<=8 + SwiftShader CPU-lock)'
    )
    print(f'patched [{mode}]: amdgpu backend + HDR formats (AB30/XB30/AR30/XR30/AB4H/P010) + YV12 512px alignment')


if __name__ == '__main__':
    main()
