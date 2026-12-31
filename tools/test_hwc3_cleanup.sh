#!/bin/sh
# Host verification for usb/patched/hwc3-hdr.patch (HDR + overlay guards + eb5b57b dock-reconnect cleanup fix),
# usb/patched/hwc-cleanup.patch, and the c2-cros-codecs seccomp allowlist wiring in usb/hook.sh. No root, read-only.
#   sh tools/test_hwc3_cleanup.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python3 - "$ROOT" <<'PY'
import hashlib
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / "tools"))
import patch_hwc3_hdr as p

fails = 0
checks = 0

def check(cond, msg):
    global checks, fails
    checks += 1
    if cond:
        print(f"ok   {msg}")
    else:
        fails += 1
        print(f"FAIL {msg}", file=sys.stderr)

def parse_patch(path):
    lines = path.read_text().splitlines()
    orig = next((l.split()[1] for l in lines if l.startswith("orig ")), "")
    new = next((l.split()[1] for l in lines if l.startswith("new ")), "")
    runs = []
    for l in lines:
        if l.startswith("at "):
            _, off_s, esc = l.split(None, 2)
            raw = esc.encode("ascii").decode("unicode_escape").encode("latin1")
            runs.append((int(off_s), raw))
    return orig, new, runs

def apply_runs(buf, runs):
    out = bytearray(buf)
    for off, raw in runs:
        out[off:off + len(raw)] = raw
    return bytes(out)

hdr_patch = root / "usb" / "patched" / "hwc3-hdr.patch"
check(hdr_patch.is_file(), "usb/patched/hwc3-hdr.patch exists")
check(not (root / "usb" / "patched" / "hwc3-service.drm.hdr").exists(),
      "migrated binary usb/patched/hwc3-service.drm.hdr removed")
hdr_orig, hdr_new, hdr_runs = parse_patch(hdr_patch)
hook = (root / "usb" / "hook.sh").read_text()
check(f"GBOS_HWC3_SHA={hdr_orig}" in hook and len(hdr_orig) == 64,
      "hwc3-hdr.patch orig matches GBOS_HWC3_SHA in hook.sh")
check(len(hdr_new) == 64 and all(c in "0123456789abcdef" for c in hdr_new),
      "hwc3-hdr.patch new is valid sha256 hex")
check(len(hdr_runs) > 0, f"hwc3-hdr.patch has {len(hdr_runs)} hunk(s)")

orig_candidates = [
    pathlib.Path("/tmp/gbos-orig-17068098/android.hardware.composer.hwc3-service.drm"),
    pathlib.Path("/tmp/gbos-orig-17068098/hwc3-service.drm"),
    pathlib.Path("/tmp/gbos-orig-17068098/vendor/bin/hw/android.hardware.composer.hwc3-service.drm"),
]
orig_bin = next((c for c in orig_candidates if c.is_file()), None)
if orig_bin is not None:
    orig_data = orig_bin.read_bytes()
    check(hashlib.sha256(orig_data).hexdigest() == hdr_orig,
          f"unmodified orig binary matches hdr_orig ({orig_bin})")
    data = apply_runs(orig_data, hdr_runs)
    check(hashlib.sha256(data).hexdigest() == hdr_new,
          "hwc3-hdr.patch reconstructs expected new SHA-256")
    for off, exp, desc in p.CLEANUP_ANCHORS:
        got = data[off:off + len(exp)]
        check(got == exp, f"anchor 0x{off:05x} ({desc})")
    for off, exp, rep, desc in p.PATCHES:
        got = data[off:off + len(rep)]
        check(got == rep, f"patch 0x{off:05x} ({len(rep)}B): {desc}")
else:
    print("skip unmodified 17068098 hwc3-service.drm not present in /tmp/gbos-orig-17068098/")
    # Still verify every PATCHES replacement byte range is covered by hdr_runs
    covered = {}
    for off, raw in hdr_runs:
        for i, b in enumerate(raw):
            covered[off + i] = b
    for off, exp, rep, desc in p.PATCHES:
        diffs_ok = all((exp[i] == rep[i]) or (covered.get(off + i) == rep[i]) for i in range(len(rep)))
        check(diffs_ok, f"hdr patch covers 0x{off:05x} ({len(rep)}B): {desc}")

seccomp_block = ""
for line in hook.splitlines():
    if "sched_setscheduler" in line or seccomp_block:
        seccomp_block += line + "\n"
        if "; do" in line:
            break
check("clock_nanosleep" in seccomp_block, "hook.sh c2-cros-codecs seccomp includes clock_nanosleep")
check("mkdirat" in seccomp_block, "hook.sh c2-cros-codecs seccomp includes mkdirat")
check("kcmp" in seccomp_block and "sched_setscheduler" in seccomp_block,
      "hook.sh c2-cros-codecs seccomp retains kcmp and sched_setscheduler")

# Verify hook.sh wires hwc3-hdr.patch via dedicated 4 MiB tmpfs + restorecon
check("hwc3-hdr.patch" in hook and "size=4m,mode=0755" in hook and "restorecon /vendor/bin/hw/android.hardware.composer.hwc3-service.drm" in hook,
      "hook.sh applies hwc3-hdr.patch on 4 MiB tmpfs with restorecon")

# Verify usb/patched/hwc-cleanup.patch metadata matches GBOS_HWC3_SHA and hook.sh wiring
patch_path = root / "usb" / "patched" / "hwc-cleanup.patch"
check(patch_path.is_file(), "usb/patched/hwc-cleanup.patch exists")
orig, new, runs = parse_patch(patch_path)
check(f"GBOS_HWC3_SHA={orig}" in hook and len(orig) == 64,
      "hwc-cleanup.patch orig matches GBOS_HWC3_SHA in hook.sh")
check(len(new) == 64 and all(c in "0123456789abcdef" for c in new),
      "hwc-cleanup.patch new is valid sha256 hex")
check(len(runs) == 1 and runs[0][0] == 159490,
      "hwc-cleanup.patch targets offset 159490")
check("gbos_hwc_cleanup" in hook and "GBOS_HWC3_HDR_ACTIVE" in hook and "GBOS_HWC_RC" in hook,
      "hook.sh defines gbos_hwc_cleanup with HDR non-overlap and GBOS_HWC_RC")

if fails:
    print(f"{fails} FAILED", file=sys.stderr)
    sys.exit(1)
print(f"HWC3_CLEANUP_TEST_PASS ({checks} checks)")
PY
