#!/usr/bin/env python3
"""Replace libz inflate's 3 GFNI vgf2p8affineqb 2-bit-reversal sequences with native x86-64.

  patch_libz_gfni.py IN OUT      patch (exit 0 if patched or already patched, 3 if unexpected)
  patch_libz_gfni.py --check IN  report only
  patch_libz_gfni.py --self-test verify mathematical equivalence for all 256 byte values

In Android 17's libz.so (both system and vendor), inflate computes the 2-bit reversal of a
Huffman code index using GFNI's `vgf2p8affineqb $0, %xmm0, %xmm1, %xmm1` with the bit-reversal
matrix qword `0x8040201008040201` followed by `shr $6`. On Zen 3 / Skylake CPUs lacking GFNI,
these 3 hot sites trapped into kernel `isa_emu` >1.2M times per boot.
"""
import shutil
import struct
import sys

BITREV_MATRIX_QWORD = 0x8040201008040201

# Pattern A (21 bytes):
#   c4 c1 79 6e ca          vmovd  %r10d, %xmm1
#   c4 e3 f1 ce c8 00       vgf2p8affineqb $0x0, %xmm0, %xmm1, %xmm1
#   c5 f9 7e c8             vmovd  %xmm1, %eax
#   c0 e8 06                shr    $0x6, %al
#   0f b6 d0                movzbl %al, %edx
# Replacement A (21 bytes):
#   44 89 d2                mov    %r10d, %edx
#   83 e2 03                and    $0x3, %edx
#   89 d0                   mov    %edx, %eax
#   01 c0                   add    %eax, %eax
#   d1 ea                   shr    $1, %edx
#   09 c2                   or     %eax, %edx
#   83 e2 03                and    $0x3, %edx
#   90 90 90 90             nop x4
PAT_A = bytes.fromhex('c4c1796eca' 'c4e3f1cec800' 'c5f97ec8' 'c0e806' '0fb6d0')
REP_A = bytes.fromhex('4489d2' '83e203' '89d0' '01c0' 'd1ea' '09c2' '83e203' '90909090')

# Pattern B (21 bytes):
#   c4 c1 79 6e c8          vmovd  %r8d, %xmm1
#   c4 e3 f1 ce c8 00       vgf2p8affineqb $0x0, %xmm0, %xmm1, %xmm1
#   c5 f9 7e c9             vmovd  %xmm1, %ecx
#   c0 e9 06                shr    $0x6, %cl
#   0f b6 f1                movzbl %cl, %esi
# Replacement B (21 bytes):
#   44 89 c6                mov    %r8d, %esi
#   83 e6 03                and    $0x3, %esi
#   89 f1                   mov    %esi, %ecx
#   01 c9                   add    %ecx, %ecx
#   d1 ee                   shr    $1, %esi
#   09 ce                   or     %ecx, %esi
#   83 e6 03                and    $0x3, %esi
#   90 90 90 90             nop x4
PAT_B = bytes.fromhex('c4c1796ec8' 'c4e3f1cec800' 'c5f97ec9' 'c0e906' '0fb6f1')
REP_B = bytes.fromhex('4489c6' '83e603' '89f1' '01c9' 'd1ee' '09ce' '83e603' '90909090')

assert len(PAT_A) == len(REP_A) == 21
assert len(PAT_B) == len(REP_B) == 21

PATTERNS = [('A', PAT_A, REP_A), ('B', PAT_B, REP_B)]
EXPECTED_MATRIX_VA = 0x2098


def emu_gf2p8affineqb_byte(x, matrix_qword, imm=0):
    out = 0
    for bit in range(8):
        row = (matrix_qword >> ((7 - bit) * 8)) & 0xff
        parity = bin(row & x).count('1') & 1
        out |= parity << bit
    return out ^ (imm & 0xff)


def replacement_2bit_rev(x):
    d = x & 3
    a = (d + d) & 0xffffffff
    d = (d >> 1) | a
    return d & 3


def self_test():
    for x in range(256):
        want = emu_gf2p8affineqb_byte(x, BITREV_MATRIX_QWORD, 0) >> 6
        got = replacement_2bit_rev(x)
        if want != got:
            print('FAIL for byte 0x%02x: want=%d got=%d' % (x, want, got), file=sys.stderr)
            return 1
    print('SELF_TEST_PASS (256/256 bytes match vgf2p8affineqb >> 6)')
    return 0


def load_segments(d):
    phoff, = struct.unpack_from('<Q', d, 0x20)
    es, n = struct.unpack_from('<HH', d, 0x36)
    segs = []
    for i in range(n):
        t, fl, off, va, _, fs, ms, _ = struct.unpack_from('<IIQQQQQQ', d, phoff + i * es)
        if t == 1:
            segs.append((off, va, fs))
    return segs


def va_to_off(segs, va):
    for off, sva, fs in segs:
        if sva <= va < sva + fs:
            return off + va - sva
    return None


def verify_matrix(d):
    segs = load_segments(d)
    off = va_to_off(segs, EXPECTED_MATRIX_VA)
    if off is None or off + 8 > len(d):
        raise ValueError('matrix VA 0x%x not mapped' % EXPECTED_MATRIX_VA)
    q, = struct.unpack_from('<Q', d, off)
    if q != BITREV_MATRIX_QWORD:
        raise ValueError('matrix at 0x%x is 0x%016x, expected 0x%016x' % (EXPECTED_MATRIX_VA, q, BITREV_MATRIX_QWORD))


def find_all(d):
    if d[:4] != b'\x7fELF' or d[4] != 2 or d[18:20] != b'\x3e\x00':
        raise ValueError('not an x86-64 ELF')
    verify_matrix(d)
    unpatched = []
    patched = []
    for name, pat, rep in PATTERNS:
        pos = 0
        while True:
            i = d.find(pat, pos)
            if i < 0:
                break
            unpatched.append((name, i, rep))
            pos = i + len(pat)
        pos = 0
        while True:
            i = d.find(rep, pos)
            if i < 0:
                break
            patched.append((name, i))
            pos = i + len(rep)
    return unpatched, patched


def main():
    if len(sys.argv) < 2:
        print('usage: patch_libz_gfni.py [--self-test | --check IN | IN OUT]', file=sys.stderr)
        return 2
    if sys.argv[1] == '--self-test':
        return self_test()
    if sys.argv[1] == '--check':
        try:
            d = open(sys.argv[2], 'rb').read()
            u, p = find_all(d)
            print('unpatched=%d %s; patched=%d %s' % (
                len(u), [(n, hex(o)) for n, o, _ in u],
                len(p), [(n, hex(o)) for n, o in p],
            ))
            return 0 if (len(u) == 3 and not p) or (len(p) == 3 and not u) else 3
        except ValueError as e:
            print('error:', e, file=sys.stderr)
            return 3
    if len(sys.argv) != 3:
        print('usage: patch_libz_gfni.py IN OUT', file=sys.stderr)
        return 2
    src, dst = sys.argv[1:3]
    d = bytearray(open(src, 'rb').read())
    try:
        u, p = find_all(bytes(d))
    except ValueError as e:
        print('%s: %s' % (src, e), file=sys.stderr)
        return 3
    if len(p) == 3 and not u:
        print('%s: already patched (3 GFNI sites)' % src)
        if src != dst:
            open(dst, 'wb').write(d)
            shutil.copymode(src, dst)
        return 0
    if len(u) != 3 or p:
        print('%s: expected 3 unpatched GFNI sites, found %d unpatched / %d patched' % (src, len(u), len(p)), file=sys.stderr)
        return 3
    for name, off, rep in u:
        d[off:off + len(rep)] = rep
        print('%s: patched site %s at 0x%x' % (src, name, off))
    open(dst, 'wb').write(d)
    shutil.copymode(src, dst)
    return 0


sys.exit(main())
