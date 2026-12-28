#!/usr/bin/env python3
"""Let Google's vendor libgbm.so (minigbm) allocate buffers on an AMD GPU, as plain linear dumb buffers.

  patch_libgbm_amdgpu.py IN OUT

minigbm picks a backend by comparing the DRM driver name (drmGetVersion) with each backend's `name`. Google's build
has no amdgpu backend (i915/xe/radeon/nouveau/virtgpu/vkms/... only), so gralloc fails on a Ryzen laptop. The vkms
backend is minigbm's "generic linear dumb buffer" one (every render/texture/scanout format, DRM_IOCTL_MODE_CREATE_DUMB,
nothing driver specific), and libgbm already contains an unreferenced "amdgpu" string. So the vkms backend's name pointer
(.data.rel.ro, 0x2c740; RELR relocation, the file holds the link-time address) is pointed at that string: the vkms
backend now answers to "amdgpu" and, as a side effect, no longer to "vkms" (the virtual test driver, never used here).

Second edit (P010 + 10-bit/FP16 HDR formats for c2-cros-codecs VA-API on AMD VCN 2.0): generic_linear_init (0x12f30)
only registers 6 RGB formats at .rodata 0x8010 (AR24/XR24/AB24/XB24/BG24/RG16) and 5 YUV/R8 formats at 0x8030
(R8/NV12/NV21/YV12/9997), omitting P010 (10-bit HDR10 HEVC/VP9 decode), AB30, XB30, AR30, XR30, and AB4H.
Folding its 5 redundant stack initializations of linear_meta = {1, 0} (0x12f49..0x1301c, 211 bytes) into a single
-0x20(%rbp) struct lets us register .rodata 0x83e0 (10 RGB+HDR formats, flags 0x31e35), preserve BG24 (0x31e35) and
0x8030 (R8/NV12/NV21/YV12/9997, 0x31e30), add P010 (0x31e31), and preserve all modify calls in-place.

Only applied to the exact original (sha256 pinned): it is the offset into one specific build.
"""
import hashlib, struct, sys

ORIG_SHA = '64a0f2537a5917822cb3f538dc74229e7ccf4ca45a30265bb97f742678ba294e'
NAME_PTR_OFF = 0x2c740   # backend_vkms.name
VKMS, AMDGPU = 0x66dd, 0x6b63   # addresses of the strings "vkms" and "amdgpu" in .rodata

# generic_linear_init (0x12f30) in-place format registration block (0x12f49..0x1301c, 211 bytes)
GENERIC_INIT_START = 0x12f49
GENERIC_INIT_END = 0x1301c
RODATA_HDR_RGB = 0x83e0   # 10 entries: AB30, AB24, AR30, AR24, RG16, XB30, XB24, XR30, XR24, AB4H
RODATA_GEN_YUV = 0x8030   # 5 entries: R8  , NV12, NV21, YV12, 9997
PLT_ADD_COMBINATIONS = 0x27aa0
PLT_ADD_COMBINATION = 0x27e40
PLT_MODIFY_COMBINATION = 0x27e50
PLT_MODIFY_LINEAR = 0x27e60
ORIG_GENERIC_INIT = bytes.fromhex(
    '48c745e00100000048c745e800000000488d35b050ffff488d4de041b8351e03'
    '00ba06000000e82c4b010048c745d00100000048c745d800000000488d35a550'
    'ffff488d4dd041b8301e03004889dfba05000000e8fe4a010048c745c0010000'
    '0048c745c800000000488d55c0b9c0600c004889dfbe52382020e8884e010048'
    'c745b00100000048c745b800000000488d55b0b9c06000004889dfbe4e563132'
    'e8624e010048c745a00100000048c745a800000000488d55a0b9004000004889'
    'dfbe4e563231e83c4e01004889dfe8444e0100'
)


def build_generic_linear_init_body():
    """Assemble replacement for 0x12f49..0x1301c reusing -0x20(%rbp) = {1, 0}."""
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

    # 1. 10 RGB + 10-bit/FP16 HDR formats (rdi is already drv == rbx at 0x12f49)
    emit_add_combinations(RODATA_HDR_RGB, 10, 0x31e35, set_rdi=False)
    # 2. Preserve BG24 (RGB_888)
    emit_one_combo(PLT_ADD_COMBINATION, b'BG24', 0x31e35)
    # 3. Preserve R8, NV12, NV21, YV12, 9997
    emit_add_combinations(RODATA_GEN_YUV, 5, 0x31e30)
    # 4. Add P010 (10-bit HDR10 YUV for c2-cros-codecs VA-API, linear + scanout + texture/SW)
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


def main():
    src, dst = sys.argv[1], sys.argv[2]
    d = bytearray(open(src, 'rb').read())
    if hashlib.sha256(d).hexdigest() != ORIG_SHA:
        sys.exit('unexpected libgbm.so (sha256 differs from the build this patch was made for)')
    assert d[VKMS:VKMS + 5] == b'vkms\0' and d[AMDGPU:AMDGPU + 7] == b'amdgpu\0' and d[AMDGPU - 1] == 0
    (cur,) = struct.unpack_from('<Q', d, NAME_PTR_OFF)
    assert cur == VKMS, hex(cur)
    struct.pack_into('<Q', d, NAME_PTR_OFF, AMDGPU)
    assert d[RODATA_HDR_RGB:RODATA_HDR_RGB + 40] == (
        b'AB30AB24AR30AR24RG16XB30XB24XR30XR24AB4H'
    )
    assert d[RODATA_GEN_YUV:RODATA_GEN_YUV + 20] == b'R8  NV12NV21YV129997'
    assert bytes(d[GENERIC_INIT_START:GENERIC_INIT_END]) == ORIG_GENERIC_INIT
    d[GENERIC_INIT_START:GENERIC_INIT_END] = build_generic_linear_init_body()
    open(dst, 'wb').write(d)
    print('patched: backend "vkms" now matches DRM driver "amdgpu" '
          '(with AB30/XB30/AR30/XR30/AB4H/P010 HDR formats + BG24/NV21 preserved)')


if __name__ == '__main__':
    main()
