#!/bin/sh
# Host verification for AMD gralloc / VA-API binaries (no root, no mounts, read-only).
# Checks ELF sanity, existing patch_gralloc_amdgpu.py edits, generic_linear_init consistency,
# NV12/P010 use_flags in both linear fallback (.so) and tiled plugin (libminigbm_amdgpu_backend.so),
# and radeonsi_drv_video.so sanity.
#   sh tools/test_amd_video_gralloc.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python3 - "$ROOT" <<'PY'
import pathlib
import struct
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
patched = root / "usb" / "patched"
sys.path.insert(0, str(root / "tools"))
import patch_gralloc_amdgpu as pga

fails = 0
checks = 0

def ok(msg):
    global checks
    checks += 1
    print(f"ok   {msg}")

def fail(msg):
    global checks, fails
    checks += 1
    fails += 1
    print(f"FAIL {msg}", file=sys.stderr)

def check_elf_dyn(path):
    out = subprocess.check_output(["readelf", "-h", "-d", str(path)], text=True)
    if "DYN (Shared object file)" not in out or "Advanced Micro Devices X86-64" not in out:
        fail(f"{path.name}: not ELF64 x86-64 DYN")
        return ""
    ok(f"{path.name}: ELF64 x86-64 DYN")
    return out

want_generic = pga.build_generic_linear_init_body()
expected_align = b"\xe8" + ((pga.CAVE - (pga.ALIGN_SITE + 5)) & 0xFFFFFFFF).to_bytes(4, "little") + b"\x0f\x1f\x00"
expected_cave = bytes.fromhex("4181c4ff010000" "664181e400fe" "c3")

variants = [
    ("libminigbm_gralloc.amdgpu.so",       b"intel\0\0", b"\xb8XB24", False),
    ("libminigbm_gralloc.amdgpu.ab24.so",  b"intel\0\0", b"\xb8AB24", False),
    ("libminigbm_gralloc.amdgpu.tiled.so", b"pastel\0",  b"\xb8AB24", True),
]

for name, want_pastel, want_fourcc, want_tiled in variants:
    p = patched / name
    if not p.is_file():
        fail(f"{name}: missing")
        continue
    dyn = check_elf_dyn(p)
    if "Library soname: [libminigbm_gralloc.so]" in dyn:
        ok(f"{name}: SONAME libminigbm_gralloc.so")
    else:
        fail(f"{name}: unexpected SONAME")
    if want_tiled:
        if "Shared library: [libigdgmm_android.so]" in dyn and "libgralloctypes.so" not in dyn and "libnativewindow.so" not in dyn:
            ok(f"{name}: DT_NEEDED libigdgmm_android.so (unused gralloc/nativewindow dropped)")
        else:
            fail(f"{name}: tiled DT_NEEDED mismatch")
    else:
        if "libigdgmm_android.so" not in dyn and "libgralloctypes.so" in dyn and "libnativewindow.so" in dyn:
            ok(f"{name}: stock DT_NEEDED preserved (no plugin dep)")
        else:
            fail(f"{name}: non-tiled DT_NEEDED mismatch")

    d = p.read_bytes()
    if d[pga.KOMEDA:pga.KOMEDA + 7] == b"amdgpu\0":
        ok(f"{name}: komeda -> amdgpu @ {hex(pga.KOMEDA)}")
    else:
        fail(f"{name}: komeda patch broken @ {hex(pga.KOMEDA)}")

    if d[pga.PASTEL:pga.PASTEL + 7] == want_pastel:
        ok(f"{name}: pastel slot @ {hex(pga.PASTEL)} == {want_pastel!r}")
    else:
        fail(f"{name}: pastel slot @ {hex(pga.PASTEL)} got {d[pga.PASTEL:pga.PASTEL + 7]!r}")

    if d[pga.ALIGN_SITE:pga.ALIGN_SITE + 8] == expected_align and d[pga.CAVE:pga.CAVE + 14] == expected_cave:
        ok(f"{name}: YV12 512px align trampoline + cave intact")
    else:
        fail(f"{name}: YV12 512px align patch broken")

    if d[pga.RGBA8888_SITE - 1:pga.RGBA8888_SITE + 4] == want_fourcc:
        ok(f"{name}: RGBA_8888 fourcc == {want_fourcc[1:].decode()}")
    else:
        fail(f"{name}: RGBA_8888 fourcc mismatch: {d[pga.RGBA8888_SITE - 1:pga.RGBA8888_SITE + 4]!r}")

    if d[pga.GENERIC_INIT_START:pga.GENERIC_INIT_END] == want_generic:
        ok(f"{name}: generic_linear_init matches patch_gralloc_amdgpu.py")
    else:
        fail(f"{name}: generic_linear_init drifted from patch_gralloc_amdgpu.py")

    # Guard against accidental application of raw upstream f13e5a7 offsets
    if d[0xEFDC:0xEFE1] == bytes.fromhex("b9c0600000") or d[0xF002:0xF007] == bytes.fromhex("b900400000"):
        fail(f"{name}: unexpectedly matches unrewritten upstream f13e5a7 layout")
    else:
        ok(f"{name}: confirmed rewritten generic_linear_init (upstream f13e5a7 offsets N/A)")

    # Report/validate exact P010 (0xefb4) and NV12 (0xefe0) immediates
    p010_op, p010_flags = d[0xEFB4], struct.unpack_from("<I", d, 0xEFB5)[0]
    nv12_op, nv12_flags = d[0xEFE0], struct.unpack_from("<I", d, 0xEFE1)[0]
    if p010_op == 0xB9 and p010_flags in (0x31E31, 0x37EF1):
        tag = "includes DEC|ENC|CAM" if p010_flags == 0x37EF1 else "baseline (missing 0x60c0 DEC|ENC|CAM in linear fallback)"
        ok(f"{name}: P010 @ 0xefb4 use_flags=0x{p010_flags:x} [{tag}]")
    else:
        fail(f"{name}: unexpected P010 mov @ 0xefb4: op=0x{p010_op:x} flags=0x{p010_flags:x}")
    if nv12_op == 0xB9 and nv12_flags in (0x60C0, 0x60C1):
        tag = "includes SCANOUT" if nv12_flags == 0x60C1 else "baseline (missing BO_USE_SCANOUT 0x1 in linear fallback)"
        ok(f"{name}: NV12 @ 0xefe0 use_flags=0x{nv12_flags:x} [{tag}]")
    else:
        fail(f"{name}: unexpected NV12 mov @ 0xefe0: op=0x{nv12_op:x} flags=0x{nv12_flags:x}")

# AMD_TILING=1 plugin check (read-only)
backend = patched / "libminigbm_amdgpu_backend.so"
bdyn = check_elf_dyn(backend)
if "Library soname: [libigdgmm_android.so]" in bdyn and "Shared library: [libminigbm_gralloc.so]" in bdyn:
    ok("libminigbm_amdgpu_backend.so: SONAME libigdgmm_android.so, NEEDED libminigbm_gralloc.so")
else:
    fail("libminigbm_amdgpu_backend.so: unexpected SONAME/NEEDED")
bd = backend.read_bytes()
if struct.pack("<I", 0x60C1) in bd and struct.pack("<I", 0x37E31) in bd:
    ok("libminigbm_amdgpu_backend.so: compiled with NV12=0x60c1 (+SCANOUT) and P010=0x37e31 (+SCANOUT|DEC|ENC)")
else:
    fail("libminigbm_amdgpu_backend.so: missing expected NV12=0x60c1 or P010=0x37e31 immediate")

# radeonsi VA-API check (read-only)
va = patched / "radeonsi_drv_video.so"
check_elf_dyn(va)
nm = subprocess.check_output(["nm", "-D", str(va)], text=True)
if " T __vaDriverInit_1_22" in nm:
    ok("radeonsi_drv_video.so: exports __vaDriverInit_1_22")
else:
    fail("radeonsi_drv_video.so: missing __vaDriverInit_1_22")
if b"novideotiling" in va.read_bytes():
    ok("radeonsi_drv_video.so: contains AMD_DEBUG=novideotiling support")
else:
    fail("radeonsi_drv_video.so: missing novideotiling string")

if fails:
    print(f"{fails} FAILED", file=sys.stderr)
    sys.exit(1)
print(f"AMD_VIDEO_GRALLOC_TEST_PASS ({checks} checks)")
PY
