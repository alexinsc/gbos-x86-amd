#!/bin/sh
# Host verification for the binary patch diet:
# 1. tools/gen_binary_patch.py --self-test
# 2. Syntax & metadata validation for all generated usb/patched/*.patch files
# 3. Migrated/replaced Google binaries are absent from usb/patched/
# 4. POSIX/BusyBox printf+dd round-trip reconstruction against /tmp/gbos-orig-17068098/ (skipped gracefully if absent)
# 5. usb/apex_patch.sh patch mode (tmpfs, printf+dd, chmod, sha256 verify, bind, mismatch reject, fallback .so)
#
#   sh tools/test_patch_diet.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT HUP INT TERM

FAILS=0
CHECKS=0
ok()   { CHECKS=$((CHECKS + 1)); printf 'ok   %s\n' "$*"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL %s\n' "$*" >&2; }

BB="$ROOT/kernel/out/busybox"
if [ -x "$BB" ]; then
  ASH="$BB sh"
else
  ASH="sh"
fi

# 1. gen_binary_patch.py self-test
if python3 "$ROOT/tools/gen_binary_patch.py" --self-test >/dev/null; then
  ok "gen_binary_patch.py --self-test"
else
  fail "gen_binary_patch.py --self-test"
fi

# 2. Validate every migrated .patch file syntax & headers
PATCH_SPECS="
hwc3-hdr.patch:hwc3-service.drm:691171eadb61519abbe34c40796a03e8904f399ce66b5c944da04731679fb371:a33be48445c8c84c0a3c3bea99fba58753448d6b6adae09510e71fa80bdf9434
libhwui.patch:libhwui.so:89bc7e7aab59792b932ca7e2564d1ddca40141335c0105327b259225a47765a7:06a714eb09937e33f9f072b205b6296c8f739215907ef49553f4ded56dd9c690
libc.patch:libc.so:cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91:f8f1fca909a2ff8b602912a65c2092e0e5b4053fd63ae02da1ed793d7cb176c5
linker64.patch:linker64:72a818e0c73483b9b6946348d689a5009f8a1fc9067f533f75a4083cc6161856:a7f65f536262beb0ea9aaf36f96b8bebcd86c7c75e75c604cbd108adeb57ec83
libFraunhoferAAC.patch:libFraunhoferAAC.so:563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f:eca9f275d36bfc53ad036595a81432fc70f861bbfd9ae6acce539873ff395fb0
"

python3 - "$ROOT" <<'PY' && ok "patch syntax & headers valid (all 5 migrated + 2 existing)" || fail "patch syntax & headers validation"
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
pdir = root / "usb" / "patched"
expected = [
    "hwc3-hdr.patch",
    "libhwui.patch",
    "libc.patch",
    "linker64.patch",
    "libFraunhoferAAC.patch",
    "hwc-cleanup.patch",
    "sysui-login.patch",
]
hex64 = re.compile(r"^[0-9a-f]{64}$")
octal = re.compile(r"^(\\[0-7]{3})+$")
for name in expected:
    p = pdir / name
    assert p.is_file(), f"missing {p}"
    orig = new = None
    ats = 0
    for raw in p.read_text(encoding="ascii").splitlines():
        if not raw or raw.startswith("#"):
            continue
        parts = raw.split()
        if parts[0] == "orig":
            assert len(parts) == 2 and hex64.match(parts[1]), f"bad orig in {name}: {raw}"
            orig = parts[1]
        elif parts[0] == "new":
            assert len(parts) == 2 and hex64.match(parts[1]), f"bad new in {name}: {raw}"
            new = parts[1]
        elif parts[0] == "at":
            assert len(parts) == 3 and parts[1].isdigit() and octal.match(parts[2]), f"bad at in {name}: {raw}"
            ats += 1
        else:
            raise AssertionError(f"unknown line in {name}: {raw}")
    assert orig and new and ats >= 1, f"incomplete patch {name}"
PY

# 3. Migrated/replaced Google binaries deleted; MANIFEST + open-source files kept
for gone in hwc3-service.drm.hdr libhwui.so libc.so linker64 libFraunhoferAAC.so libnative_bridge_vdso.so; do
  if [ ! -e "$ROOT/usb/patched/$gone" ]; then
    ok "deleted usb/patched/$gone"
  else
    fail "still present: usb/patched/$gone"
  fi
done
for kept in MANIFEST system.libz.so vendor.libz.so libcrypto.so libcrypto_httpengine.so libgbm.amdgpu.so libminigbm_gralloc.amdgpu.so libminigbm_gralloc.amdgpu.ab24.so libminigbm_gralloc.amdgpu.tiled.so libminigbm_amdgpu_backend.so radeonsi_drv_video.so vulkan.radv.so vulkan.swiftshader.so hwc-cleanup.patch sysui-login.patch; do
  if [ -f "$ROOT/usb/patched/$kept" ]; then
    ok "kept usb/patched/$kept"
  else
    fail "missing kept file: usb/patched/$kept"
  fi
done

# 4. Full POSIX/BusyBox printf+dd reconstruction against /tmp/gbos-orig-17068098/ (skip gracefully if absent)
ORIG_DIR=${GBOS_ORIG_DIR:-/tmp/gbos-orig-17068098}
if [ -d "$ORIG_DIR" ]; then
  for spec in $PATCH_SPECS; do
    pf=${spec%%:*}; rest=${spec#*:}; ob=${rest%%:*}; rest=${rest#*:}; wo=${rest%%:*}; wn=${rest#*:}
    if [ ! -f "$ORIG_DIR/$ob" ]; then
      printf 'skip %s (missing %s/%s)\n' "$pf" "$ORIG_DIR" "$ob"
      continue
    fi
    cp "$ORIG_DIR/$ob" "$T/$ob"
    got_o=$(sha256sum "$T/$ob" | cut -d' ' -f1)
    if [ "$got_o" != "$wo" ]; then
      fail "orig sha256 mismatch for $ob ($got_o != $wo)"
      continue
    fi
    $ASH -c '
      while read -r k o b rest; do
        [ "$k" = at ] || continue
        printf "$b" | dd of="$1" bs=1 seek="$o" conv=notrunc 2>/dev/null || exit 1
      done < "$2"
    ' _ "$T/$ob" "$ROOT/usb/patched/$pf"
    got_n=$(sha256sum "$T/$ob" | cut -d' ' -f1)
    if [ "$got_n" = "$wn" ]; then
      ok "rebuilt $ob via $pf (sha256 $got_n)"
    else
      fail "rebuilt $ob via $pf mismatch (got $got_n, expected $wn)"
    fi
    rm -f "$T/$ob"
  done
else
  printf 'skip reconstruction tests (%s absent)\n' "$ORIG_DIR"
fi

# 5. Test usb/apex_patch.sh syntax and ISA_HOT_PATCHES=1 patch mode with fake files
if sh -n "$ROOT/usb/apex_patch.sh"; then
  ok "sh -n usb/apex_patch.sh"
else
  fail "sh -n usb/apex_patch.sh"
fi

# Build a fake root matching real offsets (sparse-like minimal files via python3)
FAKE_G="$T/gbos"
FAKE_A="$T/apex"
FAKE_H="$T/hot"
FAKE_M="$T/mounts"
FAKE_LOG="$T/apex.log"
FAKE_BIN="$T/bin"
mkdir -p "$FAKE_G/patched" "$FAKE_A/com.android.runtime/lib64/bionic" "$FAKE_A/com.android.runtime/bin" "$FAKE_A/com.android.media.swcodec/lib64" "$FAKE_BIN"
: > "$FAKE_M"
: > "$FAKE_LOG"
cat > "$FAKE_BIN/getprop" <<'EOF'
#!/bin/sh
[ "$1" = ro.gbos.isa_hot_patches ] && echo 1 || echo ""
EOF
cat > "$FAKE_BIN/mount" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$T/mounts.calls"
if [ "\$1" = -t ] && [ "\$2" = tmpfs ]; then
  printf 'tmpfs %s tmpfs rw 0 0\n' "\$6" >> "$FAKE_M"
  mkdir -p "\$6"
fi
exit 0
EOF
chmod +x "$FAKE_BIN/getprop" "$FAKE_BIN/mount"

# 5a. Patch mode: generate real patches targeting small synthetic originals, wait —
# apex_patch.sh pins build 17068098 orig SHA-256s, so test patch mode against real
# originals when available AND test fallback + mismatch-rejection with synthetic files!
if [ -f "$ORIG_DIR/libc.so" ] && [ -f "$ORIG_DIR/linker64" ] && [ -f "$ORIG_DIR/libFraunhoferAAC.so" ]; then
  cp "$ORIG_DIR/libc.so" "$FAKE_A/com.android.runtime/lib64/bionic/libc.so"
  cp "$ORIG_DIR/linker64" "$FAKE_A/com.android.runtime/bin/linker64"
  cp "$ORIG_DIR/libFraunhoferAAC.so" "$FAKE_A/com.android.media.swcodec/lib64/libFraunhoferAAC.so"
  cp "$ROOT/usb/patched/libc.patch" "$ROOT/usb/patched/linker64.patch" "$ROOT/usb/patched/libFraunhoferAAC.patch" "$FAKE_G/patched/"
  : > "$T/mounts.calls"
  : > "$FAKE_LOG"
  : > "$FAKE_M"
  GBOS_ROOT="$FAKE_G" GBOS_APEX_ROOT="$FAKE_A" GBOS_ISA_HOT_DIR="$FAKE_H" \
    GBOS_MOUNT="$FAKE_BIN/mount" GBOS_GETPROP="$FAKE_BIN/getprop" \
    GBOS_MOUNTS="$FAKE_M" GBOS_LOG_FILE="$FAKE_LOG" \
    $ASH "$ROOT/usb/apex_patch.sh"
  [ "$(grep -c '^-t tmpfs ' "$T/mounts.calls")" = 1 ] \
    && ok "apex_patch.sh mounted tmpfs once for all 3 patches" || fail "apex_patch.sh tmpfs mount count != 1"
  [ "$(grep -c '^-o bind ' "$T/mounts.calls")" = 3 ] \
    && ok "apex_patch.sh bind-mounted all 3 reconstructed binaries" || fail "apex_patch.sh bind count != 3"
  [ "$(sha256sum "$FAKE_H/libc.so" | cut -d' ' -f1)" = "f8f1fca909a2ff8b602912a65c2092e0e5b4053fd63ae02da1ed793d7cb176c5" ] \
    && ok "apex_patch.sh rebuilt libc.so matches sha256" || fail "apex_patch.sh libc.so sha256 mismatch"
  [ "$(sha256sum "$FAKE_H/linker64" | cut -d' ' -f1)" = "a7f65f536262beb0ea9aaf36f96b8bebcd86c7c75e75c604cbd108adeb57ec83" ] \
    && ok "apex_patch.sh rebuilt linker64 matches sha256" || fail "apex_patch.sh linker64 sha256 mismatch"
  [ "$(sha256sum "$FAKE_H/libFraunhoferAAC.so" | cut -d' ' -f1)" = "eca9f275d36bfc53ad036595a81432fc70f861bbfd9ae6acce539873ff395fb0" ] \
    && ok "apex_patch.sh rebuilt libFraunhoferAAC.so matches sha256" || fail "apex_patch.sh libFraunhoferAAC.so sha256 mismatch"
  [ -x "$FAKE_H/linker64" ] \
    && ok "apex_patch.sh set 0755 on linker64" || fail "apex_patch.sh linker64 not executable"
  [ "$(stat -c '%a' "$FAKE_H/libc.so")" = "644" ] \
    && ok "apex_patch.sh set 0644 on libc.so" || fail "apex_patch.sh libc.so mode != 644"
  # Corrupted patch test (bad new hash) must NOT bind-mount
  rm -rf "$FAKE_H"/*
  sed 's/^new .*/new 0000000000000000000000000000000000000000000000000000000000000000/' "$ROOT/usb/patched/libc.patch" > "$FAKE_G/patched/libc.patch"
  rm -f "$FAKE_G/patched/linker64.patch" "$FAKE_G/patched/libFraunhoferAAC.patch"
  : > "$T/mounts.calls"
  : > "$FAKE_LOG"
  : > "$FAKE_M"
  GBOS_ROOT="$FAKE_G" GBOS_APEX_ROOT="$FAKE_A" GBOS_ISA_HOT_DIR="$FAKE_H" \
    GBOS_MOUNT="$FAKE_BIN/mount" GBOS_GETPROP="$FAKE_BIN/getprop" \
    GBOS_MOUNTS="$FAKE_M" GBOS_LOG_FILE="$FAKE_LOG" \
    $ASH "$ROOT/usb/apex_patch.sh"
  grep -q 'sha256 mismatch' "$FAKE_LOG" && [ "$(grep -c '^-o bind ' "$T/mounts.calls")" = 0 ] \
    && ok "apex_patch.sh rejected bad-new-sha256 patch and cleaned up" || fail "apex_patch.sh failed to reject bad patch"
  [ ! -e "$FAKE_H/libc.so" ] && ok "apex_patch.sh removed bad tmpfs output" || fail "apex_patch.sh left bad tmpfs output"
else
  # Synthetic fallback/rejection tests when real 17068098 originals are absent
  printf 'wrong-libc' > "$FAKE_A/com.android.runtime/lib64/bionic/libc.so"
  cp "$ROOT/usb/patched/libc.patch" "$FAKE_G/patched/libc.patch"
  : > "$T/mounts.calls"
  : > "$FAKE_LOG"
  GBOS_ROOT="$FAKE_G" GBOS_APEX_ROOT="$FAKE_A" GBOS_ISA_HOT_DIR="$FAKE_H" \
    GBOS_MOUNT="$FAKE_BIN/mount" GBOS_GETPROP="$FAKE_BIN/getprop" \
    GBOS_MOUNTS="$FAKE_M" GBOS_LOG_FILE="$FAKE_LOG" \
    $ASH "$ROOT/usb/apex_patch.sh"
  grep -q 'left alone' "$FAKE_LOG" && [ ! -s "$T/mounts.calls" ] \
    && ok "apex_patch.sh rejected mismatched libc.so (synthetic)" || fail "apex_patch.sh mismatch rejection failed"
fi

# 5b. Fallback test: invoke _ih_apply_patch logic for full .so path when .patch absent (wrong hash leaves alone)
rm -f "$FAKE_G/patched"/*
printf 'not-real' > "$FAKE_A/com.android.runtime/lib64/bionic/libc.so"
printf 'fallback-so' > "$FAKE_G/patched/libc.so"
: > "$T/mounts.calls"
: > "$FAKE_LOG"
: > "$FAKE_M"
GBOS_ROOT="$FAKE_G" GBOS_APEX_ROOT="$FAKE_A" GBOS_ISA_HOT_DIR="$FAKE_H" \
  GBOS_MOUNT="$FAKE_BIN/mount" GBOS_GETPROP="$FAKE_BIN/getprop" \
  GBOS_MOUNTS="$FAKE_M" GBOS_LOG_FILE="$FAKE_LOG" \
  $ASH "$ROOT/usb/apex_patch.sh"
grep -q 'left alone' "$FAKE_LOG" && [ ! -s "$T/mounts.calls" ] \
  && ok "apex_patch.sh fallback .so path rejects mismatched original" || fail "apex_patch.sh fallback check failed"

if [ "$FAILS" -ne 0 ]; then
  printf '%d FAILED\n' "$FAILS" >&2
  exit 1
fi
printf 'PATCH_DIET_TEST_PASS (%d checks)\n' "$CHECKS"
