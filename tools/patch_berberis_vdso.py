#!/usr/bin/env python3
"""Patch Google build 17068098's /system/lib64/berberis/arm64/libnative_bridge_vdso.so.

Root cause (ASUS VivoBook M3402QA, boots 2/4/6):
  libndk_translation.so (BuildId efa179bf70f5bf7b7a1d8e7b1e38d8bd) aborts in
  berberis::VdsoJniTrampolines::VdsoJniTrampolines() (jni_trampolines.cc:319)
  because FindSymbol("native_bridge_jni_trampolines") returns NULL (0) in the
  shipped arm64/libnative_bridge_vdso.so, which only exports 4 symbols
  (native_bridge_trace, native_bridge_intercept_symbol, native_bridge_post_init,
  native_bridge_call_guest) and has a 0x2c-byte .text section.

  Berberis requires `size >= 0xcf8` (3320 bytes = 415 * 8-byte stubs) inside
  the guest vdso RX segment, where each slot at `base + idx * 8` is registered
  via WrapGuestFunction(guest_addr, 0, adapter, name). Both LOAD 01 (R,
  0x4000..0x7fff) and LOAD 02 (R E, 0x8000..0xbfff) have ~15-16 KiB of free
  zero padding inside their existing 16 KiB pages, so this patch keeps the exact
  file size (34,600 bytes) and leaves every existing section/symbol untouched:

  - Appends 415 * 8-byte `mov x3, #0; br x3` stubs (030080d2 60003fd6) at file
    offset 0x4030 / vaddr 0x8030 (length 0xcf8 -> ends at vaddr 0x8d28) and
    expands LOAD 02 + .text sh_size from 0x2c to 0xd28.
  - Rebuilds .dynsym (6 entries), .gnu.hash (valid djb2/bloom, required by
    Berberis tiny_symbol_table.cc:170 CHECK is_gnu_hash_), SysV .hash, and
    .dynstr inside LOAD 01's free padding at file offset 0x0500 / vaddr 0x4500,
    updating LOAD 01, .dynamic tags, and section headers [3..6] + [9].

Usage:
  patch_berberis_vdso.py <orig_vdso.so> <out_vdso.so>
  patch_berberis_vdso.py --check <vdso.so>
  patch_berberis_vdso.py --self-test <orig_vdso.so>
"""

import hashlib
import os
import struct
import sys
import tempfile

ORIG_SHA256 = "1f6b995d02b4123e52d10a963ad657526f08b28aa03c206e5329287dabcc316c"
EXPECTED_SIZE = 34600

TRAMP_NAME = b"native_bridge_jni_trampolines"
TRAMP_FILE_OFF = 0x4030
TRAMP_VADDR = 0x8030
TRAMP_STUB = bytes.fromhex("030080d260003fd6")  # mov x3, #0; br x3
TRAMP_COUNT = 415
TRAMP_SIZE = TRAMP_COUNT * len(TRAMP_STUB)  # 0xcf8 (3320 bytes)
NEW_TEXT_SIZE = 0xD28  # 0x8000..0x8d28 (4-byte pad after 0x802c + 0xcf8 stubs)

NEW_META_FILE_OFF = 0x0500
NEW_META_VADDR = 0x4500
LOAD1_VADDR = 0x4000
LOAD1_PAGE_END = 0x4000  # file offset limit for LOAD 01 (16 KiB page)
LOAD2_FILE_OFF = 0x4000
LOAD2_VADDR = 0x8000
LOAD2_PAGE_END = 0x8000  # file offset limit for LOAD 02 (16 KiB page)

ORIG_SYMS = [
    b"native_bridge_trace",
    b"native_bridge_intercept_symbol",
    b"native_bridge_post_init",
    b"native_bridge_call_guest",
]
ALL_SYMS = ORIG_SYMS + [TRAMP_NAME]

DT_NULL = 0
DT_HASH = 4
DT_STRTAB = 5
DT_SYMTAB = 6
DT_STRSZ = 10
DT_GNU_HASH = 0x6FFFFEF5

PT_LOAD = 1
SHT_DYNSYM = 11
SHT_STRTAB = 3
SHT_HASH = 5
SHT_GNU_HASH = 0x6FFFFFF6
SHT_DYNAMIC = 6
SHT_PROGBITS = 1

STB_GLOBAL = 1
STT_FUNC = 2
SHN_TEXT = 9


def gnu_hash(name: bytes) -> int:
    h = 5381
    for b in name:
        h = ((h << 5) + h + b) & 0xFFFFFFFF
    return h


def sysv_hash(name: bytes) -> int:
    h = 0
    for b in name:
        h = ((h << 4) + b) & 0xFFFFFFFF
        g = h & 0xF0000000
        if g:
            h ^= g >> 24
        h &= ~g & 0xFFFFFFFF
    return h


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def parse_dynamic(data: bytes, dyn_off: int, dyn_size: int) -> dict:
    tags = {}
    for off in range(dyn_off, dyn_off + dyn_size, 16):
        tag, val = struct.unpack_from("<QQ", data, off)
        tags[tag] = val
        if tag == DT_NULL:
            break
    return tags


def parse_shdrs(data: bytes) -> list:
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    assert e_shentsize == 64
    shdrs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        shdrs.append(list(struct.unpack_from("<IIQQQQIIQQ", data, off)))
    return shdrs


def write_shdr(buf: bytearray, idx: int, fields: list) -> None:
    e_shoff = struct.unpack_from("<Q", buf, 40)[0]
    e_shentsize = struct.unpack_from("<H", buf, 58)[0]
    struct.pack_into("<IIQQQQIIQQ", buf, e_shoff + idx * e_shentsize, *fields)


def parse_phdrs(data: bytes) -> list:
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    assert e_phentsize == 56
    phdrs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        phdrs.append(list(struct.unpack_from("<IIQQQQQQ", data, off)))
    return phdrs


def write_phdr(buf: bytearray, idx: int, fields: list) -> None:
    e_phoff = struct.unpack_from("<Q", buf, 32)[0]
    e_phentsize = struct.unpack_from("<H", buf, 54)[0]
    struct.pack_into("<IIQQQQQQ", buf, e_phoff + idx * e_phentsize, *fields)


def vaddr_to_off(phdrs: list, vaddr: int) -> int:
    for p_type, _, p_offset, p_vaddr, _, p_filesz, _, _ in phdrs:
        if p_type == PT_LOAD and p_vaddr <= vaddr < p_vaddr + p_filesz:
            return p_offset + (vaddr - p_vaddr)
    raise ValueError(f"vaddr {hex(vaddr)} not inside any PT_LOAD")


def gnu_hash_lookup(data: bytes, name: bytes):
    """Simulate Berberis TinySymbolTable::FindSymbol using DT_GNU_HASH."""
    phdrs = parse_phdrs(data)
    shdrs = parse_shdrs(data)
    dyn_sh = next(s for s in shdrs if s[1] == SHT_DYNAMIC)
    dyn = parse_dynamic(data, dyn_sh[4], dyn_sh[5])
    if DT_GNU_HASH not in dyn:
        raise ValueError("missing DT_GNU_HASH (tiny_symbol_table.cc:170 CHECK failed: is_gnu_hash_)")

    symtab_off = vaddr_to_off(phdrs, dyn[DT_SYMTAB])
    strtab_off = vaddr_to_off(phdrs, dyn[DT_STRTAB])
    strsz = dyn[DT_STRSZ]
    gh_off = vaddr_to_off(phdrs, dyn[DT_GNU_HASH])

    nbuckets, symoffset, bloom_size, bloom_shift = struct.unpack_from("<IIII", data, gh_off)
    bloom_off = gh_off + 16
    buckets_off = bloom_off + bloom_size * 8
    chains_off = buckets_off + nbuckets * 4

    h = gnu_hash(name)
    word = struct.unpack_from("<Q", data, bloom_off + ((h // 64) % bloom_size) * 8)[0]
    mask = (1 << (h & 63)) | (1 << ((h >> bloom_shift) & 63))
    if (word & mask) != mask:
        return None

    symidx = struct.unpack_from("<I", data, buckets_off + (h % nbuckets) * 4)[0]
    if symidx < symoffset:
        return None

    while True:
        chain_val = struct.unpack_from("<I", data, chains_off + (symidx - symoffset) * 4)[0]
        if (chain_val & ~1) == (h & ~1):
            st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from(
                "<IBBHQQ", data, symtab_off + symidx * 24
            )
            if st_name < strsz:
                end = data.find(b"\x00", strtab_off + st_name, strtab_off + strsz)
                if end != -1 and data[strtab_off + st_name : end] == name:
                    return (st_value, st_size, st_info, st_shndx)
        if chain_val & 1:
            return None
        symidx += 1


def sysv_hash_lookup(data: bytes, name: bytes):
    """Verify SysV DT_HASH lookup as well."""
    phdrs = parse_phdrs(data)
    shdrs = parse_shdrs(data)
    dyn_sh = next(s for s in shdrs if s[1] == SHT_DYNAMIC)
    dyn = parse_dynamic(data, dyn_sh[4], dyn_sh[5])
    symtab_off = vaddr_to_off(phdrs, dyn[DT_SYMTAB])
    strtab_off = vaddr_to_off(phdrs, dyn[DT_STRTAB])
    strsz = dyn[DT_STRSZ]
    h_off = vaddr_to_off(phdrs, dyn[DT_HASH])
    nbuckets, nchains = struct.unpack_from("<II", data, h_off)
    buckets_off = h_off + 8
    chains_off = buckets_off + nbuckets * 4
    symidx = struct.unpack_from("<I", data, buckets_off + (sysv_hash(name) % nbuckets) * 4)[0]
    seen = 0
    while symidx != 0 and seen <= nchains:
        seen += 1
        st_name, st_info, _, st_shndx, st_value, st_size = struct.unpack_from(
            "<IBBHQQ", data, symtab_off + symidx * 24
        )
        end = data.find(b"\x00", strtab_off + st_name, strtab_off + strsz)
        if end != -1 and data[strtab_off + st_name : end] == name:
            return (st_value, st_size, st_info, st_shndx)
        symidx = struct.unpack_from("<I", data, chains_off + symidx * 4)[0]
    return None


def verify_patched(data: bytes) -> list:
    errors = []
    if len(data) != EXPECTED_SIZE:
        errors.append(f"unexpected file size {len(data)} != {EXPECTED_SIZE}")
    if data[:4] != b"\x7fELF":
        return ["missing ELF magic"]

    phdrs = parse_phdrs(data)
    shdrs = parse_shdrs(data)

    # Check LOAD 01 and LOAD 02 bounds and alignment
    load1 = phdrs[1]
    load2 = phdrs[2]
    if load1[0] != PT_LOAD or load1[3] != LOAD1_VADDR:
        errors.append(f"LOAD 01 unexpected: {load1}")
    elif load1[5] != load1[6] or load1[2] + load1[5] > LOAD1_PAGE_END:
        errors.append(f"LOAD 01 exceeds 16 KiB page: {load1}")
    if load2[0] != PT_LOAD or load2[3] != LOAD2_VADDR:
        errors.append(f"LOAD 02 unexpected: {load2}")
    elif load2[5] < NEW_TEXT_SIZE or load2[5] != load2[6] or load2[2] + load2[5] > LOAD2_PAGE_END:
        errors.append(f"LOAD 02 unexpected size/bounds: {load2}")

    # Check .text section header
    text_sh = shdrs[SHN_TEXT]
    if text_sh[1] != SHT_PROGBITS or text_sh[3] != LOAD2_VADDR or text_sh[5] < NEW_TEXT_SIZE:
        errors.append(f".text shdr unexpected: {text_sh}")

    # Check all 415 stubs are intact
    expected_stubs = TRAMP_STUB * TRAMP_COUNT
    if data[TRAMP_FILE_OFF : TRAMP_FILE_OFF + TRAMP_SIZE] != expected_stubs:
        errors.append("trampoline stub region does not match 415 x (mov x3, #0; br x3)")

    # Check original 44-byte .text (0x8000..0x802c) untouched
    orig_text = TRAMP_STUB * 3 + bytes.fromhex("1f2003d5") * 3 + TRAMP_STUB
    if data[0x4000:0x402C] != orig_text:
        errors.append("original vdso stubs corrupted")

    # Check all 5 exported symbols via BOTH DT_GNU_HASH and DT_HASH
    expected = {
        b"native_bridge_trace": (0x8000, 0x0),
        b"native_bridge_intercept_symbol": (0x8008, 0x0),
        b"native_bridge_post_init": (0x8010, 0x0),
        b"native_bridge_call_guest": (0x801C, 0x0),
        TRAMP_NAME: (TRAMP_VADDR, TRAMP_SIZE),
    }
    for name, (exp_val, exp_sz) in expected.items():
        g_res = gnu_hash_lookup(data, name)
        s_res = sysv_hash_lookup(data, name)
        if g_res is None:
            errors.append(f"GNU hash lookup failed for {name.decode()}")
        else:
            val, sz, info, shndx = g_res
            if val != exp_val or sz != exp_sz or info != ((STB_GLOBAL << 4) | STT_FUNC) or shndx != SHN_TEXT:
                errors.append(f"GNU hash mismatch for {name.decode()}: {g_res}")
        if s_res is None:
            errors.append(f"SysV hash lookup failed for {name.decode()}")
        elif s_res != g_res:
            errors.append(f"SysV hash != GNU hash for {name.decode()}: {s_res} vs {g_res}")

    if gnu_hash_lookup(data, b"nonexistent_berberis_symbol") is not None:
        errors.append("GNU hash lookup returned hit for nonexistent symbol")

    # Check section/dynamic consistency
    dyn_sh = next(s for s in shdrs if s[1] == SHT_DYNAMIC)
    dyn = parse_dynamic(data, dyn_sh[4], dyn_sh[5])
    if shdrs[3][1] != SHT_DYNSYM or shdrs[3][3] != dyn[DT_SYMTAB]:
        errors.append(".dynsym shdr/DT_SYMTAB mismatch")
    if shdrs[4][1] != SHT_GNU_HASH or shdrs[4][3] != dyn[DT_GNU_HASH]:
        errors.append(".gnu.hash shdr/DT_GNU_HASH mismatch")
    if shdrs[5][1] != SHT_HASH or shdrs[5][3] != dyn[DT_HASH]:
        errors.append(".hash shdr/DT_HASH mismatch")
    if shdrs[6][1] != SHT_STRTAB or shdrs[6][3] != dyn[DT_STRTAB] or shdrs[6][5] != dyn[DT_STRSZ]:
        errors.append(".dynstr shdr/DT_STRTAB/DT_STRSZ mismatch")

    return errors


def patch_vdso(data: bytes) -> bytes:
    digest = sha256_bytes(data)
    if digest != ORIG_SHA256:
        if not verify_patched(data):
            return data
        raise SystemExit(
            f"ERROR: unexpected input sha256 {digest} (expected {ORIG_SHA256})"
        )
    if len(data) != EXPECTED_SIZE:
        raise SystemExit(f"ERROR: unexpected input size {len(data)} != {EXPECTED_SIZE}")

    buf = bytearray(data)
    phdrs = parse_phdrs(buf)
    shdrs = parse_shdrs(buf)

    # Confirm free zero padding before writing anything
    if any(b != 0 for b in buf[0x0404:LOAD1_PAGE_END]):
        raise SystemExit("ERROR: LOAD 01 padding 0x0404..0x3fff is not all zero")
    if any(b != 0 for b in buf[0x402C:LOAD2_PAGE_END]):
        raise SystemExit("ERROR: LOAD 02 padding 0x402c..0x7fff is not all zero")

    # Parse existing .dynsym and .dynstr so we preserve all 4 original symbols + SONAME
    orig_dynsym_sh = shdrs[3]
    orig_dynstr_sh = shdrs[6]
    orig_dynstr = bytes(buf[orig_dynstr_sh[4] : orig_dynstr_sh[4] + orig_dynstr_sh[5]])
    orig_syms = []
    n_orig = orig_dynsym_sh[5] // 24
    for i in range(n_orig):
        orig_syms.append(list(struct.unpack_from("<IBBHQQ", buf, orig_dynsym_sh[4] + i * 24)))
    assert n_orig == 5, f"expected 5 .dynsym entries, got {n_orig}"

    # Build new .dynstr (keep original bytes intact so existing st_name/DT_SONAME stay identical)
    tramp_name_off = len(orig_dynstr)
    new_dynstr = orig_dynstr + TRAMP_NAME + b"\x00"

    # Build new .dynsym (index 0 NULL, 1..4 original, 5 native_bridge_jni_trampolines)
    new_syms = orig_syms + [
        [tramp_name_off, (STB_GLOBAL << 4) | STT_FUNC, 0, SHN_TEXT, TRAMP_VADDR, TRAMP_SIZE]
    ]
    new_dynsym = b"".join(struct.pack("<IBBHQQ", *s) for s in new_syms)

    # Build new .gnu.hash (nbuckets=1, symoffset=1, bloom_size=1, bloom_shift=26)
    nbuckets = 1
    symoffset = 1
    bloom_size = 1
    bloom_shift = 26
    hashes = []
    bloom = 0
    for s in new_syms[symoffset:]:
        end = new_dynstr.find(b"\x00", s[0])
        name = new_dynstr[s[0] : end]
        h = gnu_hash(name)
        hashes.append(h)
        bloom |= (1 << (h & 63)) | (1 << ((h >> bloom_shift) & 63))
    chains = [(h & ~1) | (1 if i == len(hashes) - 1 else 0) for i, h in enumerate(hashes)]
    new_gnu_hash = struct.pack(
        "<IIIIQI", nbuckets, symoffset, bloom_size, bloom_shift, bloom, 1
    ) + b"".join(struct.pack("<I", c) for c in chains)

    # Build new SysV .hash (matching original nbuckets=5, nchains=len(new_syms))
    sysv_nbuckets = 5
    sysv_nchains = len(new_syms)
    buckets = [0] * sysv_nbuckets
    sysv_chains = [0] * sysv_nchains
    for idx in range(1, sysv_nchains):
        end = new_dynstr.find(b"\x00", new_syms[idx][0])
        name = new_dynstr[new_syms[idx][0] : end]
        b = sysv_hash(name) % sysv_nbuckets
        sysv_chains[idx] = buckets[b]
        buckets[b] = idx
    new_sysv_hash = struct.pack(
        f"<II{sysv_nbuckets}I{sysv_nchains}I",
        sysv_nbuckets,
        sysv_nchains,
        *buckets,
        *sysv_chains,
    )

    # Lay out rebuilt metadata inside LOAD 01 free padding (starting at 0x0500 / vaddr 0x4500)
    def align_up(x: int, a: int) -> int:
        return (x + a - 1) & ~(a - 1)

    cur_off = NEW_META_FILE_OFF
    dynsym_off = cur_off
    cur_off = align_up(dynsym_off + len(new_dynsym), 8)
    gnuhash_off = cur_off
    cur_off = align_up(gnuhash_off + len(new_gnu_hash), 4)
    hash_off = cur_off
    cur_off = align_up(hash_off + len(new_sysv_hash), 1)
    dynstr_off = cur_off
    meta_end_off = align_up(dynstr_off + len(new_dynstr), 8)

    if meta_end_off > LOAD1_PAGE_END:
        raise SystemExit(f"ERROR: metadata overflowed LOAD 01 page ({hex(meta_end_off)})")

    dynsym_va = LOAD1_VADDR + dynsym_off
    gnuhash_va = LOAD1_VADDR + gnuhash_off
    hash_va = LOAD1_VADDR + hash_off
    dynstr_va = LOAD1_VADDR + dynstr_off

    # Clear old dynamic tables (leaves .note.* and .eh_frame* intact)
    for i in range(orig_dynsym_sh[4], orig_dynstr_sh[4] + orig_dynstr_sh[5]):
        buf[i] = 0

    # Write rebuilt dynamic tables
    buf[dynsym_off : dynsym_off + len(new_dynsym)] = new_dynsym
    buf[gnuhash_off : gnuhash_off + len(new_gnu_hash)] = new_gnu_hash
    buf[hash_off : hash_off + len(new_sysv_hash)] = new_sysv_hash
    buf[dynstr_off : dynstr_off + len(new_dynstr)] = new_dynstr

    # Write 415 * 8-byte `mov x3, #0; br x3` stubs at 0x4030 / vaddr 0x8030
    buf[TRAMP_FILE_OFF : TRAMP_FILE_OFF + TRAMP_SIZE] = TRAMP_STUB * TRAMP_COUNT

    # Update LOAD 01 and LOAD 02 program headers
    load1 = phdrs[1]
    load1[5] = meta_end_off
    load1[6] = meta_end_off
    write_phdr(buf, 1, load1)

    load2 = phdrs[2]
    load2[5] = NEW_TEXT_SIZE
    load2[6] = NEW_TEXT_SIZE
    write_phdr(buf, 2, load2)

    # Update .dynamic entries
    dyn_sh = next(s for s in shdrs if s[1] == SHT_DYNAMIC)
    updates = {
        DT_SYMTAB: dynsym_va,
        DT_GNU_HASH: gnuhash_va,
        DT_HASH: hash_va,
        DT_STRTAB: dynstr_va,
        DT_STRSZ: len(new_dynstr),
    }
    for off in range(dyn_sh[4], dyn_sh[4] + dyn_sh[5], 16):
        tag, _ = struct.unpack_from("<QQ", buf, off)
        if tag in updates:
            struct.pack_into("<Q", buf, off + 8, updates[tag])
        if tag == DT_NULL:
            break

    # Update section headers [3] .dynsym, [4] .gnu.hash, [5] .hash, [6] .dynstr, [9] .text
    shdrs[3][3], shdrs[3][4], shdrs[3][5] = dynsym_va, dynsym_off, len(new_dynsym)
    shdrs[4][3], shdrs[4][4], shdrs[4][5] = gnuhash_va, gnuhash_off, len(new_gnu_hash)
    shdrs[5][3], shdrs[5][4], shdrs[5][5] = hash_va, hash_off, len(new_sysv_hash)
    shdrs[6][3], shdrs[6][4], shdrs[6][5] = dynstr_va, dynstr_off, len(new_dynstr)
    shdrs[9][5] = NEW_TEXT_SIZE
    for idx in (3, 4, 5, 6, 9):
        write_shdr(buf, idx, shdrs[idx])

    out = bytes(buf)
    errs = verify_patched(out)
    if errs:
        raise SystemExit("ERROR: self-verification failed:\n  " + "\n  ".join(errs))
    return out


def self_test(orig_path: str) -> int:
    orig = open(orig_path, "rb").read()
    assert sha256_bytes(orig) == ORIG_SHA256, "orig sha256 mismatch"
    assert gnu_hash_lookup(orig, TRAMP_NAME) is None, "orig unexpectedly has symbol"
    for name in ORIG_SYMS:
        assert gnu_hash_lookup(orig, name) is not None, f"orig missing {name}"

    patched = patch_vdso(orig)
    errs = verify_patched(patched)
    assert not errs, f"verify_patched failed: {errs}"

    # Idempotency: running patch_vdso on already-patched bytes returns identical bytes
    patched2 = patch_vdso(patched)
    assert patched2 == patched, "patch_vdso is not idempotent"

    # Negative control: mutated input must be rejected
    bad = bytearray(orig)
    bad[0x4000] ^= 0xFF
    rejected = False
    try:
        patch_vdso(bytes(bad))
    except SystemExit:
        rejected = True
    assert rejected, "patch_vdso failed to reject modified input"

    print(f"SELF_TEST_PASS orig={sha256_bytes(orig)[:12]} patched={sha256_bytes(patched)} size={len(patched)}")
    return 0


def main() -> int:
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "--check":
        data = open(args[1], "rb").read()
        errs = verify_patched(data)
        if errs:
            print("CHECK_FAIL:")
            for e in errs:
                print(" ", e)
            return 1
        print(f"CHECK_PASS {args[1]} sha256={sha256_bytes(data)} size={len(data)}")
        return 0
    if len(args) == 2 and args[0] == "--self-test":
        return self_test(args[1])
    if len(args) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    src, dst = args
    orig = open(src, "rb").read()
    patched = patch_vdso(orig)
    os.makedirs(os.path.dirname(os.path.abspath(dst)), exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=os.path.dirname(os.path.abspath(dst)), delete=False) as tf:
        tf.write(patched)
        tmp = tf.name
    os.chmod(tmp, 0o644)
    os.replace(tmp, dst)
    print(f"PATCHED {dst} sha256={sha256_bytes(patched)} size={len(patched)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
