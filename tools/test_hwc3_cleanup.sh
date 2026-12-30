#!/bin/sh
# Host verification for usb/patched/hwc3-service.drm.hdr (HDR + overlay guards + eb5b57b dock-reconnect cleanup fix)
# and the c2-cros-codecs seccomp allowlist wiring in usb/hook.sh. No root, read-only.
#   sh tools/test_hwc3_cleanup.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python3 - "$ROOT" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(root / "tools"))
import patch_hwc3_hdr as p

bin_path = root / "usb" / "patched" / "hwc3-service.drm.hdr"
data = bin_path.read_bytes()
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

for off, exp, desc in p.CLEANUP_ANCHORS:
    got = data[off:off + len(exp)]
    check(got == exp, f"anchor 0x{off:05x} ({desc})")

for off, exp, rep, desc in p.PATCHES:
    got = data[off:off + len(rep)]
    check(got == rep, f"patch 0x{off:05x} ({len(rep)}B): {desc}")

hook = (root / "usb" / "hook.sh").read_text()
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

# Verify usb/patched/hwc-cleanup.patch metadata matches GBOS_HWC3_SHA and hook.sh wiring
patch_path = root / "usb" / "patched" / "hwc-cleanup.patch"
check(patch_path.is_file(), "usb/patched/hwc-cleanup.patch exists")
patch_lines = patch_path.read_text().splitlines()
orig = next((l.split()[1] for l in patch_lines if l.startswith("orig ")), "")
new = next((l.split()[1] for l in patch_lines if l.startswith("new ")), "")
at_lines = [l for l in patch_lines if l.startswith("at ")]
check(f"GBOS_HWC3_SHA={orig}" in hook and len(orig) == 64,
      "hwc-cleanup.patch orig matches GBOS_HWC3_SHA in hook.sh")
check(len(new) == 64 and all(c in "0123456789abcdef" for c in new),
      "hwc-cleanup.patch new is valid sha256 hex")
check(len(at_lines) == 1 and at_lines[0].startswith("at 159490 "),
      "hwc-cleanup.patch targets offset 159490")
check("gbos_hwc_cleanup" in hook and "GBOS_HWC3_HDR_ACTIVE" in hook and "GBOS_HWC_RC" in hook,
      "hook.sh defines gbos_hwc_cleanup with HDR non-overlap and GBOS_HWC_RC")

if fails:
    print(f"{fails} FAILED", file=sys.stderr)
    sys.exit(1)
print(f"HWC3_CLEANUP_TEST_PASS ({checks} checks)")
PY
