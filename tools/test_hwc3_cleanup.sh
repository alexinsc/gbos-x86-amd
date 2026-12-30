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

if fails:
    print(f"{fails} FAILED", file=sys.stderr)
    sys.exit(1)
print(f"HWC3_CLEANUP_TEST_PASS ({checks} checks)")
PY
