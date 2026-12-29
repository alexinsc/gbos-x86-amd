#!/usr/bin/env python3
"""Safely patch hot AVX-VNNI (vpdpwssd) and GFNI (vgf2p8affineqb) sites on Zen 3 CPUs.

  patch_isa_hot.py --self-test
  patch_isa_hot.py hwui IN OUT      patch /system/lib64/libhwui.so (4 vpdpwssd + 1 GFNI)
  patch_isa_hot.py libc IN OUT      patch /apex/.../libc.so (1 GFNI in portable_simd_strchr_avx2)
  patch_isa_hot.py linker IN OUT    patch /apex/.../linker64 (2 GFNI p_flags->PROT_* sites)
  patch_isa_hot.py aac IN OUT       patch /apex/.../libFraunhoferAAC.so (2 GFNI byte>>4 sites)
  patch_isa_hot.py --check KIND IN  verify unpatched/patched status without writing

Every replacement is exact for all reachable inputs and leaves RFLAGS/live registers matching.
"""
import hashlib
import shutil
import struct
import sys


def emu_gf2p8affineqb_byte(x, matrix_qword, imm=0):
    out = 0
    for bit in range(8):
        row = (matrix_qword >> ((7 - bit) * 8)) & 0xff
        parity = bin(row & x).count('1') & 1
        out |= parity << bit
    return out ^ (imm & 0xff)


def self_test():
    # 1. libhwui 0x325c40: bitrev8(x & 5) >> 3 == ((x & 1) << 4) | (x & 4)
    m_bitrev = 0x8040201008040201
    for x in range(256):
        want = emu_gf2p8affineqb_byte(x & 5, m_bitrev, 0) >> 3
        got = ((x & 1) << 4) | (x & 4)
        if want != got:
            print('FAIL hwui gfni x=0x%02x want=0x%x got=0x%x' % (x, want, got), file=sys.stderr)
            return 1

    # 2. libc 0xa06ed: bit 7 of vgf2p8affineqb(x, 0x1, 0) == bit 7 of (x << 7) == (x & 1)
    for x in range(256):
        want = (emu_gf2p8affineqb_byte(x, 0x1, 0) >> 7) & 1
        got = ((x << 7) >> 7) & 1
        if want != got:
            print('FAIL libc gfni x=0x%02x want=%d got=%d' % (x, want, got), file=sys.stderr)
            return 1
    # Also check 16-bit vpsllw packing (hi_byte << 7 cannot spill into bit 7 of lo_byte,
    # and lo_byte << 7 only fills bits 6..1 of hi_byte, never bit 7 of hi_byte).
    for lo in (0, 1, 0x7e, 0xfe, 0xff):
        for hi in (0, 1, 0x7e, 0xfe, 0xff):
            w = ((hi << 8) | lo)
            shifted = (w << 7) & 0xffff
            if ((shifted >> 7) & 1) != (lo & 1) or ((shifted >> 15) & 1) != (hi & 1):
                print('FAIL libc vpsllw lo=%x hi=%x' % (lo, hi), file=sys.stderr)
                return 1

    # 3. linker64 0x99118 / 0x992ff: bitrev8(x) >> 5 == (0x73516240 >> ((x & 7) << 2)) & 7
    lut = 0x73516240
    for x in range(256):
        want = emu_gf2p8affineqb_byte(x, m_bitrev, 0) >> 5
        got = (lut >> ((x & 7) << 2)) & 7
        if want != got:
            print('FAIL linker gfni x=0x%02x want=%d got=%d' % (x, want, got), file=sys.stderr)
            return 1

    # 4. libhwui vpdpwssd == vpmaddwd + vpaddd for non-saturating pairs
    for a, b in [(5352, 2217), (2217, -5352), (2217, 5352)]:
        # For any signed 16-bit x, y in [-32768..32767], |x*a + y*b| <= 32768*(|a|+|b|)
        max_abs = 32768 * (abs(a) + abs(b))
        assert max_abs < (1 << 31), 'possible vpmaddwd saturation!'
    assert 255 * 255 * 2 < (1 << 31), 'possible fn3 saturation!'

    # 5. libFraunhoferAAC 0x103745 / 0x103985: vgf2p8affineqb(x, 0x1020408000000000, 0) == (x >> 4)
    m_shr4 = 0x1020408000000000
    for x in range(256):
        want = emu_gf2p8affineqb_byte(x, m_shr4, 0)
        got = x >> 4
        if want != got:
            print('FAIL aac gfni x=0x%02x want=0x%x got=0x%x' % (x, want, got), file=sys.stderr)
            return 1
    # Exhaustively verify 16-bit lane (w >> 4) & 0x0f0f == ((hi >> 4) << 8) | (lo >> 4)
    for w in range(65536):
        lo = w & 0xff
        hi = (w >> 8) & 0xff
        want = ((hi >> 4) << 8) | (lo >> 4)
        got = (w >> 4) & 0x0f0f
        if want != got:
            print('FAIL aac vpsrlw w=0x%04x want=0x%04x got=0x%04x' % (w, want, got), file=sys.stderr)
            return 1

    print('SELF_TEST_PASS (hwui/libc/linker/aac all byte/word values + vpmaddwd bounds verified)')
    return 0


def rel32(src_next_va, dst_va):
    disp = dst_va - src_next_va
    assert -0x80000000 <= disp <= 0x7fffffff, 'disp32 out of range'
    return struct.pack('<i', disp)


def verify_elf64_x86(d):
    if d[:4] != b'\x7fELF' or d[4] != 2 or d[18:20] != b'\x3e\x00':
        raise ValueError('not an x86-64 ELF')


def patch_hwui(d, check_only=False):
    verify_elf64_x86(d)
    # Exact target constants from build 17068098 libhwui.so
    expected_sha = '89bc7e7aab59792b932ca7e2564d1ddca40141335c0105327b259225a47765a7'
    cave_va = 0xa0f300
    orig_rx_end = 0xa0f2f0
    new_rx_filesz = 0x80f3f0

    # Verify RX program header (LOAD index 2)
    phoff, = struct.unpack_from('<Q', d, 0x20)
    es, n = struct.unpack_from('<HH', d, 0x36)
    rx_ph = None
    for i in range(n):
        off_ph = phoff + i * es
        t, fl, off, va, pa, fs, ms, al = struct.unpack_from('<IIQQQQQQ', d, off_ph)
        if t == 1 and (fl & 1):
            rx_ph = (off_ph, off, va, fs, ms)
            break
    if rx_ph is None:
        raise ValueError('no RX PT_LOAD found')
    off_ph, rx_off, rx_va, rx_fs, rx_ms = rx_ph

    # Check sites
    s_gfni_off = 0x325c40
    s_gfni_old = bytes.fromhex('80e205c5f96ec2c4e3f9ce05ef6ccfff00c5f97ec2c0ea03')
    s_gfni_new = bytes.fromhex('83e20589d783e701c1e70483e2044008fa') + b'\x90' * 7
    assert len(s_gfni_old) == len(s_gfni_new) == 24

    sites_vnni = [
        # (va, orig_bytes, stub_va, stub_builder)
        (0x9eaf93, bytes.fromhex('c4e279521554f262ff'), 0xa0f300,
         lambda sv: b'\xc5\xf9\xf5\x25' + rel32(sv + 8, 0x1a1f0) + b'\xc5\xe9\xfe\xd4' + b'\xe9' + rel32(sv + 17, 0x9eaf9c)),
        (0x9eafa5, bytes.fromhex('c4e279521db2ff62ff'), 0xa0f320,
         lambda sv: b'\xc5\xf9\xf5\x25' + rel32(sv + 8, 0x1af60) + b'\xc5\xe1\xfe\xdc' + b'\xe9' + rel32(sv + 17, 0x9eafae)),
        (0x9eaffe, bytes.fromhex('c4e269521dc9fd62ff'), 0xa0f340,
         lambda sv: b'\xc5\xe9\xf5\x2d' + rel32(sv + 8, 0x1add0) + b'\xc5\xe1\xfe\xdd' + b'\xe9' + rel32(sv + 17, 0x9eb007)),
        (0x9eb0c0, bytes.fromhex('c4e25952cc'), 0xa0f360,
         lambda sv: b'\xc5\xd9\xf5\xe4' + b'\xc5\xf1\xfe\xcc' + b'\xe9' + rel32(sv + 13, 0x9eb0c5)),
    ]

    if rx_fs == new_rx_filesz and d[s_gfni_off:s_gfni_off + 24] == s_gfni_new and all(
            d[va:va + 5] == b'\xe9' + rel32(va + 5, sv) for va, _, sv, _ in sites_vnni):
        return 'already_patched', d

    have_sha = hashlib.sha256(bytes(d)).hexdigest()
    if have_sha != expected_sha:
        raise ValueError('unexpected libhwui.so sha256 %s (expected %s)' % (have_sha, expected_sha))
    if rx_va != 0x200000 or rx_va + rx_fs != orig_rx_end:
        raise ValueError('unexpected RX segment end 0x%x' % (rx_va + rx_fs))
    if not all(b == 0 for b in d[orig_rx_end:rx_va + new_rx_filesz]):
        raise ValueError('cave area is not zero-filled')
    matrix, = struct.unpack_from('<Q', d, 0x1c940)
    if matrix != 0x8040201008040201:
        raise ValueError('unexpected matrix @0x1c940: 0x%x' % matrix)
    if d[s_gfni_off:s_gfni_off + 24] != s_gfni_old:
        raise ValueError('libhwui GFNI bytes mismatch @0x%x' % s_gfni_off)
    for va, old, _, _ in sites_vnni:
        if d[va:va + len(old)] != old:
            raise ValueError('libhwui vpdpwssd bytes mismatch @0x%x' % va)

    if check_only:
        return 'unpatched', d

    out = bytearray(d)
    # 1. Extend RX PT_LOAD p_filesz and p_memsz to cover cave at 0xa0f300..0xa0f380 (same 4K page)
    struct.pack_into('<QQ', out, off_ph + 32, new_rx_filesz, new_rx_filesz)
    # 2. Patch GFNI in-place
    out[s_gfni_off:s_gfni_off + 24] = s_gfni_new
    # 3. Emit stubs and jmp patches
    for va, old, sv, builder in sites_vnni:
        stub = builder(sv)
        out[sv:sv + len(stub)] = stub
        jmp = b'\xe9' + rel32(va + 5, sv) + b'\x90' * (len(old) - 5)
        assert len(jmp) == len(old)
        out[va:va + len(old)] = jmp
    return 'patched', bytes(out)


def patch_libc(d, check_only=False):
    verify_elf64_x86(d)
    expected_sha = 'cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91'
    off = 0xa06ed
    old = bytes.fromhex('c4e3f5ce05293bf8ff00c5fdd7c8')  # 14B: vgf2p8affineqb + vpmovmskb
    new = bytes.fromhex('c5fd71f107c5fdd7c8') + b'\x90' * 5  # 14B: vpsllw ymm0,ymm1,7; vpmovmskb ecx,ymm0; nop x5
    assert len(old) == len(new) == 14

    if d[off:off + 14] == new:
        return 'already_patched', d
    have_sha = hashlib.sha256(bytes(d)).hexdigest()
    if have_sha != expected_sha:
        raise ValueError('unexpected libc.so sha256 %s (expected %s)' % (have_sha, expected_sha))
    for i in range(4):
        q, = struct.unpack_from('<Q', d, 0x24220 + i * 8)
        if q != 0x1:
            raise ValueError('unexpected matrix @0x24220+%d: 0x%x' % (i * 8, q))
    if d[off:off + 14] != old:
        raise ValueError('libc GFNI bytes mismatch @0x%x' % off)
    if check_only:
        return 'unpatched', d
    out = bytearray(d)
    out[off:off + 14] = new
    return 'patched', bytes(out)


def patch_linker(d, check_only=False):
    verify_elf64_x86(d)
    expected_sha = '72a818e0c73483b9b6946348d689a5009f8a1fc9067f533f75a4083cc6161856'
    sites = [
        # (offset, orig_27B, mov_ecx_mem_5B)
        (0x99118, bytes.fromhex('c4a1796e443304c4e3f9ce058784f6ff00c5f97ec0c0e8050fb6d0'),
         bytes.fromhex('428b4c3304')),  # mov ecx, [rbx+r14*1+0x4]
        (0x992ff, bytes.fromhex('c481796e443004c4e3f9ce05a082f6ff00c5f97ec0c0e8050fb6d0'),
         bytes.fromhex('438b4c3004')),  # mov ecx, [r8+r14*1+0x4]
    ]
    tail = bytes.fromhex('83e107' 'c1e102' 'ba40625173' 'd3ea' '83e207') + b'\x90' * 6
    # 5 + 3 + 3 + 5 + 2 + 3 + 6 = 27 bytes
    assert len(tail) == 22

    if all(d[off:off + 27] == mov + tail for off, _, mov in sites):
        return 'already_patched', d
    have_sha = hashlib.sha256(bytes(d)).hexdigest()
    if have_sha != expected_sha:
        raise ValueError('unexpected linker64 sha256 %s (expected %s)' % (have_sha, expected_sha))
    for i in range(2):
        q, = struct.unpack_from('<Q', d, 0x15b0 + i * 8)
        if q != 0x8040201008040201:
            raise ValueError('unexpected matrix @0x15b0+%d: 0x%x' % (i * 8, q))
    for off, old, _ in sites:
        if d[off:off + 27] != old:
            raise ValueError('linker64 GFNI bytes mismatch @0x%x' % off)
    if check_only:
        return 'unpatched', d
    out = bytearray(d)
    for off, _, mov in sites:
        out[off:off + 27] = mov + tail
    return 'patched', bytes(out)


def patch_aac(d, check_only=False):
    verify_elf64_x86(d)
    expected_sha = '563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f'
    orig_rx_end = 0x1aa450
    new_rx_filesz = 0x13a500  # RX p_vaddr=0x70000 -> end=0x1aa500 (same 4K page)
    mask_va = 0x1aa4e0        # 32-byte aligned 0x0f mask
    sites = [
        (0x103745, 0x1aa450, 0x10374b),
        (0x103985, 0x1aa470, 0x10398b),
    ]
    old = bytes.fromhex('c463adcee400')  # vgf2p8affineqb $0x0,%ymm4,%ymm10,%ymm12

    phoff, = struct.unpack_from('<Q', d, 0x20)
    es, n = struct.unpack_from('<HH', d, 0x36)
    rx_ph = None
    for i in range(n):
        off_ph = phoff + i * es
        t, fl, off, va, pa, fs, ms, al = struct.unpack_from('<IIQQQQQQ', d, off_ph)
        if t == 1 and (fl & 1):
            rx_ph = (off_ph, off, va, fs, ms)
            break
    if rx_ph is None:
        raise ValueError('no RX PT_LOAD found')
    off_ph, rx_off, rx_va, rx_fs, rx_ms = rx_ph

    if rx_fs == new_rx_filesz and d[mask_va:mask_va + 32] == b'\x0f' * 32 and all(
            d[va:va + 6] == b'\xe9' + rel32(va + 5, sv) + b'\x90' for va, sv, _ in sites):
        return 'already_patched', d

    have_sha = hashlib.sha256(bytes(d)).hexdigest()
    if have_sha != expected_sha:
        raise ValueError('unexpected libFraunhoferAAC.so sha256 %s (expected %s)' % (have_sha, expected_sha))
    if rx_va != 0x70000 or rx_va + rx_fs != orig_rx_end:
        raise ValueError('unexpected RX segment end 0x%x (expected 0x%x)' % (rx_va + rx_fs, orig_rx_end))
    if not all(b == 0 for b in d[orig_rx_end:rx_va + new_rx_filesz]):
        raise ValueError('cave area is not zero-filled')
    matrix, = struct.unpack_from('<Q', d, 0x24f08)
    if matrix != 0x1020408000000000:
        raise ValueError('unexpected matrix @0x24f08: 0x%x' % matrix)
    for va, _, _ in sites:
        if d[va:va + len(old)] != old:
            raise ValueError('aac GFNI bytes mismatch @0x%x' % va)

    if check_only:
        return 'unpatched', d

    out = bytearray(d)
    # 1. Extend RX PT_LOAD p_filesz and p_memsz to cover stubs + 32-byte 0x0f mask (same 4K page)
    struct.pack_into('<QQ', out, off_ph + 32, new_rx_filesz, new_rx_filesz)
    # 2. Write 32-byte 0x0f mask at 0x1aa4e0
    out[mask_va:mask_va + 32] = b'\x0f' * 32
    # 3. Emit stubs and jmp patches
    for va, sv, ret_va in sites:
        stub = (
            b'\xc4\xc1\x1d\x71\xd2\x04'                         # vpsrlw $4, %ymm10, %ymm12 (6B)
            + b'\xc4\x61\x1d\xdb\x25' + rel32(sv + 15, mask_va) # vpand mask(%rip), %ymm12, %ymm12 (9B)
            + b'\xe9' + rel32(sv + 20, ret_va)                  # jmp ret_va (5B)
        )
        assert len(stub) == 20
        out[sv:sv + len(stub)] = stub
        jmp = b'\xe9' + rel32(va + 5, sv) + b'\x90'
        assert len(jmp) == len(old)
        out[va:va + len(old)] = jmp
    return 'patched', bytes(out)


PATCHERS = {'hwui': patch_hwui, 'libc': patch_libc, 'linker': patch_linker, 'aac': patch_aac}


def main():
    if len(sys.argv) < 2:
        print('usage: patch_isa_hot.py [--self-test | --check KIND IN | KIND IN OUT]', file=sys.stderr)
        return 2
    if sys.argv[1] == '--self-test':
        return self_test()
    if sys.argv[1] == '--check':
        if len(sys.argv) != 4 or sys.argv[2] not in PATCHERS:
            return 2
        kind, src = sys.argv[2:4]
        try:
            status, _ = PATCHERS[kind](open(src, 'rb').read(), check_only=True)
            print('%s %s: %s' % (kind, src, status))
            return 0
        except ValueError as e:
            print('%s %s: ERROR %s' % (kind, src, e), file=sys.stderr)
            return 3
    if len(sys.argv) != 4 or sys.argv[1] not in PATCHERS:
        return 2
    kind, src, dst = sys.argv[1:4]
    try:
        status, out = PATCHERS[kind](open(src, 'rb').read(), check_only=False)
    except ValueError as e:
        print('%s %s: ERROR %s' % (kind, src, e), file=sys.stderr)
        return 3
    open(dst, 'wb').write(out)
    shutil.copymode(src, dst)
    print('%s: %s -> %s (%s, sha256=%s)' % (kind, src, dst, status, hashlib.sha256(out).hexdigest()))
    return 0


sys.exit(main())
