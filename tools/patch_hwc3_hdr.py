#!/usr/bin/env python3
"""Unlock HDR10 + Wide Color + AMD DCN 2.1 overlay safety guards in Google's drm_hwcomposer (hwc3-service.drm).

  patch_hwc3_hdr.py IN OUT

Google's lapis build sets vendor.hwc.drm.enable_color_pipeline=true, which requires every non-cursor DRM plane to expose a
COLOR_PIPELINE property with a validated 1x "3x4 Matrix" + 2x "1D LUT" (with SIZE) colorop chain (ValidateColorPipeline @ 0x3ba70).
AMD DCN 2.1 (Cezanne/Renoir, kernel 6.18) does not expose plane COLOR_PIPELINE (and upstream 6.18 DCN 3.0+ pipelines use
1D_CURVE/3D_LUT which hwc3-drm does not recognize), so hook.sh sets vendor.hwc.drm.enable_color_pipeline=false.

With enable_color_pipeline=false, hwc3-drm's atomic commit path (CommitColorspace, CommitHdrMetadata, CommitCtm,
CommitComposition, GetClientTargetProperty -> RGBA_FP16 on ST2084/HLG frames, GetHdrCapabilities -> EDID luminance, and clearing
CRTC GAMMA_LUT to bypass) already works cleanly with SurfaceFlinger GPU composition (ANGLE/SkiaVK + RADV).

Patches applied (all byte-verified against Google build 17068098, sha256 pinned):

  1. 0x4dba7 (HwcDisplay::Init -> InitHdrSupported entry):
     `0f 84 51 ed ff ff` (je 0x4c8fe after `cmp BYTE PTR [rcx+0x50], 0` [vendor.hwc.drm.persistent_hdr]) -> 6x `90` (NOP).
     Allows internal eDP-1 to enter InitHdrSupported even when vendor.hwc.drm.persistent_hdr=false (dynamic HDR), while
     InitHdrSupported still requires CRTC GAMMA_LUT+CTM, connector HDR_OUTPUT_METADATA+Colorspace, and EDID HDR types.
  2. 0x4e197 (HwcDisplay::Init -> InitHdrSupported):
     `74 52` (je 0x4e1eb after `cmp BYTE PTR [r13+0x2d2], 0`) -> `90 90` (NOP).
     Lets has_hdr_support_ depend on CRTC GAMMA_LUT+CTM, connector HDR_OUTPUT_METADATA+Colorspace, and EDID HDR types.
  3. 0x4e813 (HwcDisplay::GetColorModes):
     `0f 84 db 00 00 00` (je 0x4e8f4 after `cmp BYTE PTR [rax+0x48], 0`) -> 6x `90` (NOP).
     Allows advertising NATIVE, SRGB, and BT.2020/HDR10 EDID color modes instead of NATIVE-only.
  4. 0x555dc (HwcDisplayConfigs::Fill):
     `74 40` (je 0x5561e after `test bl, bl`) -> `90 90` (NOP).
     Bypasses the enable_color_pipeline gate for HDR10 display configurations.
  5. 0x555f8 (HwcDisplayConfigs::Fill):
     `75 24` (jne 0x5561e after `cmp BYTE PTR [r12+rax], 1`) -> `90 90` (NOP).
     Allows advertising {HDR10, SDR} configs on internal eDP-1 even when vendor.hwc.drm.persistent_hdr=false (dynamic HDR),
     avoiding crushed SDR desktop gamma (since enable_color_pipeline=false leaves CRTC GAMMA_LUT in bypass, eotf=2 must only
     activate when SurfaceFlinger switches to BT2100_PQ and writes ST2084-encoded values into RGBA_FP16).
  6. 0x108 / 0x110 (ELF64 RX PT_LOAD #3 p_filesz / p_memsz):
     Bump `0x5b020` -> `0x5b080` so the 96 zero-padded bytes at 0x73020..0x7307f (same 4K RX page as .plt, before .data.rel.ro
     at 0x74000) form an executable code cave.
  7. 0x3c1ac (DrmPlane::IsValidForLayer) -> 0x73020 cave (AMD DCN 2.1 overlay safety guard):
     amdgpu_dm_plane_init only attaches COLOR_ENCODING/COLOR_RANGE to PRIMARY planes (not OVERLAY plane-4..6), and
     amdgpu_dm_plane_fill_blending_from_plane_state omits AB4H from its per_pixel_alpha whitelist. Reject NV12/P010 on any
     plane with empty color_encoding_enum_map_ ([rdi+0xb50] == 0) so YUV video goes to PRIMARY or CLIENT with accurate
     BT.709/BT.2020 coefficients, and reject translucent AB4H (blend_mode [rsi+0x78] != 1/None) on those same overlay planes.
  8. 0x26f02 (DrmAtomicStateManager::CleanupPriorFrameResources, upstream eb5b57b / hwc-cleanup.patch, report bf0a9932):
     When a monitor/dock disconnects or reconnects leaving frame_objects_.size() <= 1, the failure branch aborts
     hwc3-service.drm (black screen + display restart). Replace the 11-byte report entry with `incl 0xf4(%rbx)`
     (copied from 0x26dd8, frames_tracked_++) followed by `jmp 0x26e61` (clear last_present_fence_ and return).
"""
import hashlib
import os
import struct
import sys

ORIG_SHA = '691171eadb61519abbe34c40796a03e8904f399ce66b5c944da04731679fb371'

# Build the 58-byte code cave at 0x73020 programmatically so every branch offset is exact.
# Entered from DrmPlane::IsValidForLayer @ 0x3c1ac:
#   rdi = DrmPlane*, rsi = DrmHwcLayer* (fourcc @ +0x8, blend_mode @ +0x78: 1=None, 2=PreMult, 3=Coverage)
#   returns to 0x3c1b3 (allow, with esi=fourcc and rax=[rdi+0x78]) or 0x3c1e2 (reject -> return false).
def _build_overlay_guard_cave(base=0x73020):
    buf = bytearray()
    fixups = []
    labels = {}

    def emit(b):
        buf.extend(b)

    def jcc8(op, target):
        emit(bytes([op, 0]))
        fixups.append((len(buf) - 1, base + len(buf), target, 1))

    def jmp32(target_va):
        rel = target_va - (base + len(buf) + 5)
        emit(b'\xe9' + struct.pack('<i', rel))

    emit(bytes.fromhex('8b4608'))                  # mov eax, DWORD PTR [rsi+0x8]   ; fourcc
    emit(bytes.fromhex('8b4e78'))                  # mov ecx, DWORD PTR [rsi+0x78]  ; blend_mode
    emit(bytes.fromhex('4883bf500b000000'))        # cmp QWORD PTR [rdi+0xb50], 0   ; color_encoding map empty?
    jcc8(0x75, 'allow')                            # jne .allow                     ; PRIMARY has COLOR_ENCODING
    emit(bytes.fromhex('3d4e563132'))              # cmp eax, 0x3231564e            ; 'NV12'
    jcc8(0x74, 'reject')                           # je  .reject
    emit(bytes.fromhex('3d50303130'))              # cmp eax, 0x30313050            ; 'P010'
    jcc8(0x74, 'reject')                           # je  .reject
    emit(bytes.fromhex('3d41423448'))              # cmp eax, 0x48344241            ; 'AB4H'
    jcc8(0x75, 'allow')                            # jne .allow
    emit(bytes.fromhex('83f901'))                  # cmp ecx, 0x1                   ; HwcBlendMode::kNone?
    jcc8(0x75, 'reject')                           # jne .reject                    ; translucent AB4H -> CLIENT
    labels['allow'] = base + len(buf)
    emit(bytes.fromhex('89c6'))                    # mov esi, eax                   ; original 0x3c1ac
    emit(bytes.fromhex('488b4778'))                # mov rax, QWORD PTR [rdi+0x78]  ; original 0x3c1af
    jmp32(0x3c1b3)                                 # jmp 0x3c1b3
    labels['reject'] = base + len(buf)
    jmp32(0x3c1e2)                                 # jmp 0x3c1e2

    for patch_off, next_va, name, width in fixups:
        rel = labels[name] - next_va
        assert -128 <= rel <= 127 and width == 1, f'bad rel8 {rel} for {name}'
        buf[patch_off] = rel & 0xff
    assert len(buf) == 58, f'unexpected cave size {len(buf)}'
    return bytes(buf)


OVERLAY_GUARD_CAVE = _build_overlay_guard_cave(0x73020)

# Reference anchors verified untouched for DrmAtomicStateManager::CleanupPriorFrameResources (build 17068098).
CLEANUP_ANCHORS = [
    (0x26dbd, bytes.fromhex('4883bbd8000000010f8637010000'), 'cmpq $1,0xd8(%rbx); jbe 0x26f02'),
    (0x26dd8, bytes.fromhex('ff83f4000000'), 'incl 0xf4(%rbx) (frames_tracked_++)'),
    (0x26e61, bytes.fromhex('c5f9efc0'), 'vpxor ... (clear last_present_fence_ and return)'),
]

CLEANUP_COUNT = bytes.fromhex('ff83f4000000')
CLEANUP_JUMP = b'\xe9' + struct.pack('<i', 0x26e61 - (0x26f02 + len(CLEANUP_COUNT) + 5))
CLEANUP_PATCH = CLEANUP_COUNT + CLEANUP_JUMP
assert CLEANUP_PATCH.hex() == 'ff83f4000000e954ffffff', CLEANUP_PATCH.hex()

PATCHES = [
    # (file_offset, expected_bytes, replacement_bytes, description)
    (0x4dba7, bytes.fromhex('0f8451edffff'), bytes.fromhex('909090909090'),
     'HwcDisplay::Init: allow internal eDP to run InitHdrSupported when persistent_hdr=false'),
    (0x4e197, bytes.fromhex('7452'), bytes.fromhex('9090'),
     'InitHdrSupported: bypass has_color_pipeline_support_ (+0x2d2) gate'),
    (0x4e813, bytes.fromhex('0f84db000000'), bytes.fromhex('909090909090'),
     'GetColorModes: bypass enable_color_pipeline (+0x48) gate'),
    (0x555dc, bytes.fromhex('7440'), bytes.fromhex('9090'),
     'HwcDisplayConfigs::Fill: bypass enable_color_pipeline gate for HDR10 configs'),
    (0x555f8, bytes.fromhex('7524'), bytes.fromhex('9090'),
     'HwcDisplayConfigs::Fill: allow dynamic HDR10 configs on internal eDP when persistent_hdr=false'),
    (0x00108, struct.pack('<QQ', 0x5b020, 0x5b020), struct.pack('<QQ', 0x5b080, 0x5b080),
     'ELF RX PT_LOAD #3: extend p_filesz/p_memsz 0x5b020 -> 0x5b080 for 0x73020 cave'),
    (0x3c1ac, bytes.fromhex('8b7608488b4778'), bytes.fromhex('e96f6e03009090'),
     'DrmPlane::IsValidForLayer: jump to 0x73020 overlay YUV/AB4H safety guard'),
    (0x73020, bytes(len(OVERLAY_GUARD_CAVE)), OVERLAY_GUARD_CAVE,
     '0x73020 cave: reject NV12/P010 and translucent AB4H on planes without COLOR_ENCODING'),
    (0x26f02, bytes.fromhex('488d3d55e8fdff488d15af'), CLEANUP_PATCH,
     'CleanupPriorFrameResources: count frame and clear fence instead of aborting on dock reconnect (eb5b57b)'),
]


def main():
    if len(sys.argv) != 3:
        sys.exit('usage: patch_hwc3_hdr.py IN OUT')
    src, dst = sys.argv[1], sys.argv[2]
    d = bytearray(open(src, 'rb').read())
    got_sha = hashlib.sha256(d).hexdigest()
    if got_sha != ORIG_SHA:
        sys.exit(f'unexpected hwc3-service.drm (sha256 {got_sha} != pinned {ORIG_SHA})')
    for off, exp, desc in CLEANUP_ANCHORS:
        got = bytes(d[off:off + len(exp)])
        assert got == exp, f'anchor 0x{off:x} ({desc}): expected {exp.hex()}, got {got.hex()}'
    for off, exp, rep, desc in PATCHES:
        assert len(exp) == len(rep), desc
        got = bytes(d[off:off + len(exp)])
        assert got == exp, f'0x{off:x} ({desc}): expected {exp.hex()}, got {got.hex()}'
        d[off:off + len(rep)] = rep
    with open(dst, 'wb') as f:
        f.write(d)
    os.chmod(dst, 0o755)
    print(f'patched {dst} ({len(d)} bytes, sha256 {hashlib.sha256(d).hexdigest()}):')
    for off, exp, desc in CLEANUP_ANCHORS:
        got = bytes(d[off:off + len(exp)])
        assert got == exp, f'anchor 0x{off:x} ({desc}): expected {exp.hex()}, got {got.hex()}'
    for off, exp, rep, desc in PATCHES:
        print(f'  0x{off:05x}: {len(rep):2d}B ({desc})')


if __name__ == '__main__':
    main()

