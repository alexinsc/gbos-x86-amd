#!/bin/sh
# Host unit tests for Wave 2 hardening functions in usb/hook.sh:
#   gbos_cad_off, gbos_max_map_count, gbos_hwc_cleanup, gbos_login_on_monitor.
# Uses synthetic files, fake mount/umount hooks, and no root.
#   sh tools/test_wave2_hardening.sh
# Prints WAVE2_HARDENING_TEST_PASS at the end.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HOOK=$ROOT/usb/hook.sh
T=$(mktemp -d "${TMPDIR:-/tmp}/wave2.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); echo "ok   $*"; }
bad() { n=$((n+1)); fails=$((fails+1)); echo "FAIL $*"; }
check() { if "$@"; then return 0; fi; return 1; }

# Extract the wave2 hardening block without running the top-level calls on real /proc.
sed -n '/^# --- wave2 hardening ---/,/^# --- end wave2 hardening ---/p' "$HOOK" \
  | grep -v -E '^(gbos_cad_off|gbos_max_map_count)$' > "$T/wave2.sh"
[ -s "$T/wave2.sh" ] && ok "extracted wave2 hardening block from hook.sh" || { bad "wave2 marker block missing"; exit 1; }

log() { echo "$*" >> "$T/log"; }

cat > "$T/fake_mount" <<'EOF'
#!/bin/sh
echo "MOUNT $*" >> "$T_MOUNTS"
exit "${FAKE_MOUNT_RC:-0}"
EOF
cat > "$T/fake_umount" <<'EOF'
#!/bin/sh
echo "UMOUNT $*" >> "$T_MOUNTS"
exit "${FAKE_UMOUNT_RC:-0}"
EOF
chmod +x "$T/fake_mount" "$T/fake_umount"
export T_MOUNTS="$T/mounts"

. "$T/wave2.sh"

# ----------------------------------------------------------------------------- gbos_cad_off
: > "$T/log"
echo 1 > "$T/cad"
GBOS_CAD_PROC="$T/cad" CAD_REBOOT=0 gbos_cad_off
[ "$(cat "$T/cad")" = 0 ] && ok "gbos_cad_off: default writes 0" || bad "gbos_cad_off: expected 0, got $(cat "$T/cad")"

echo 1 > "$T/cad"
GBOS_CAD_PROC="$T/cad" CAD_REBOOT=1 gbos_cad_off
[ "$(cat "$T/cad")" = 1 ] && ok "gbos_cad_off: CAD_REBOOT=1 keeps 1" || bad "gbos_cad_off: CAD_REBOOT=1 overwrote cad"

GBOS_CAD_PROC="$T/cad.missing" CAD_REBOOT=0 gbos_cad_off \
  && ok "gbos_cad_off: missing file handled cleanly" || bad "gbos_cad_off: missing file failed"

# ----------------------------------------------------------------------------- gbos_max_map_count
echo 65530 > "$T/mm"
GBOS_MAX_MAP_PROC="$T/mm" gbos_max_map_count
[ "$(cat "$T/mm")" = 1048576 ] && ok "gbos_max_map_count: raises 65530 -> 1048576" || bad "gbos_max_map_count: got $(cat "$T/mm")"

echo 2097152 > "$T/mm"
GBOS_MAX_MAP_PROC="$T/mm" gbos_max_map_count
[ "$(cat "$T/mm")" = 2097152 ] && ok "gbos_max_map_count: never lowers 2097152" || bad "gbos_max_map_count: lowered to $(cat "$T/mm")"

echo 1048576 > "$T/mm"
GBOS_MAX_MAP_PROC="$T/mm" gbos_max_map_count
[ "$(cat "$T/mm")" = 1048576 ] && ok "gbos_max_map_count: keeps 1048576" || bad "gbos_max_map_count: got $(cat "$T/mm")"

GBOS_MAX_MAP_PROC="$T/mm.missing" gbos_max_map_count \
  && ok "gbos_max_map_count: missing file handled cleanly" || bad "gbos_max_map_count: missing file failed"

# ----------------------------------------------------------------------------- helpers for patch tests
make_patch() { # SRC PATCH_OUT OFFSET OCTAL_BYTES [FORCE_NEW_SHA]
  python3 - "$1" "$2" "$3" "$4" "${5:-}" <<'PY'
import hashlib, pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_bytes()
out = pathlib.Path(sys.argv[2])
off = int(sys.argv[3])
oct_s = sys.argv[4]
force_new = sys.argv[5]
rep = bytes(int(m.group(1), 8) for m in re.finditer(r'\\([0-7]{3})', oct_s))
patched = bytearray(src)
patched[off:off + len(rep)] = rep
orig_sha = hashlib.sha256(src).hexdigest()
new_sha = force_new or hashlib.sha256(patched).hexdigest()
out.write_text(f"# synthetic test patch\norig {orig_sha}\nnew {new_sha}\nat {off} {oct_s}\n")
PY
}

G="$T/gbos"
NEWROOT="$T/new"
mkdir -p "$G/patched" "$NEWROOT/vendor/bin/hw" "$NEWROOT/system_ext/priv-app/SystemUITitan"
HWC_TGT="$NEWROOT/vendor/bin/hw/android.hardware.composer.hwc3-service.drm"
SYSUI_TGT="$NEWROOT/system_ext/priv-app/SystemUITitan/SystemUITitan.apk"

# ----------------------------------------------------------------------------- gbos_hwc_cleanup
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"A"*64)' "$HWC_TGT"
make_patch "$HWC_TGT" "$G/patched/hwc-cleanup.patch" 16 '\377\203\364\000\000\000\351\124\377\377\377'

# Opt-out HWC_PATCH=0
: > "$T/mounts"; : > "$T/log"
HWC_PATCH=0 GBOS_HWC3_HDR_ACTIVE=0 GBOS_AMD_OVERLAYS_ACTIVE=0 \
  GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
  gbos_hwc_cleanup "$HWC_TGT"
[ -z "${GBOS_HWC_RC:-}" ] && [ ! -s "$T/mounts" ] \
  && ok "gbos_hwc_cleanup: HWC_PATCH=0 skips" || bad "gbos_hwc_cleanup: HWC_PATCH=0 acted"

# Non-overlap with GBOS_HWC3_HDR_ACTIVE=1
: > "$T/mounts"; : > "$T/log"
HWC_PATCH=1 GBOS_HWC3_HDR_ACTIVE=1 GBOS_AMD_OVERLAYS_ACTIVE=0 \
  GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
  gbos_hwc_cleanup "$HWC_TGT"
[ -z "${GBOS_HWC_RC:-}" ] && [ ! -s "$T/mounts" ] \
  && ok "gbos_hwc_cleanup: skips when GBOS_HWC3_HDR_ACTIVE=1" || bad "gbos_hwc_cleanup: ran despite HDR active"

# Non-overlap with GBOS_AMD_OVERLAYS_ACTIVE=1
: > "$T/mounts"; : > "$T/log"
HWC_PATCH=1 GBOS_HWC3_HDR_ACTIVE=0 GBOS_AMD_OVERLAYS_ACTIVE=1 \
  GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
  gbos_hwc_cleanup "$HWC_TGT"
[ -z "${GBOS_HWC_RC:-}" ] && [ ! -s "$T/mounts" ] \
  && ok "gbos_hwc_cleanup: skips when GBOS_AMD_OVERLAYS_ACTIVE=1" || bad "gbos_hwc_cleanup: ran despite overlays active"

# Happy path
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/hwctmp"
HWC_PATCH=1 GBOS_HWC3_HDR_ACTIVE=0 GBOS_AMD_OVERLAYS_ACTIVE=0 \
  GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
  gbos_hwc_cleanup "$HWC_TGT"
rc=$?
want_sha=$(awk '$1=="new"{print $2}' "$G/patched/hwc-cleanup.patch")
got_sha=$(sha256sum "$T/hwctmp/gbos_hwc/service" 2>/dev/null | cut -d' ' -f1)
if [ "$rc" = 0 ] && [ "$got_sha" = "$want_sha" ] && \
   [ "$(sed -n '1p' "$T/mounts")" = "MOUNT -t tmpfs -o size=4m,mode=0755 tmpfs $T/hwctmp/gbos_hwc" ] && \
   [ "$(sed -n '2p' "$T/mounts")" = "MOUNT --bind $T/hwctmp/gbos_hwc/service $HWC_TGT" ] && \
   [ "$(sed -n '3p' "$T/mounts")" = "UMOUNT $T/hwctmp/gbos_hwc" ] && \
   [ "${GBOS_HWC_RC:-}" = "    restorecon /vendor/bin/hw/android.hardware.composer.hwc3-service.drm" ]; then
  ok "gbos_hwc_cleanup: happy path patches, verifies sha256, mounts tmpfs, binds, unmounts, sets GBOS_HWC_RC"
else
  bad "gbos_hwc_cleanup: happy path failed (rc=$rc got=$got_sha want=$want_sha rc_line='${GBOS_HWC_RC:-}')"
  cat "$T/mounts"; cat "$T/log"
fi

# Bad orig rejected
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/hwctmp"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"B"*64)' "$HWC_TGT"
if HWC_PATCH=1 GBOS_HWC3_HDR_ACTIVE=0 GBOS_AMD_OVERLAYS_ACTIVE=0 \
     GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
     gbos_hwc_cleanup "$HWC_TGT"; then
  bad "gbos_hwc_cleanup: accepted bad orig"
elif [ -z "${GBOS_HWC_RC:-}" ] && [ ! -s "$T/mounts" ]; then
  ok "gbos_hwc_cleanup: bad orig rejected without mounting"
else
  bad "gbos_hwc_cleanup: bad orig had side effects"
fi

# Bad new sha rejected (and tmpfs unmounted)
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/hwctmp"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"A"*64)' "$HWC_TGT"
make_patch "$HWC_TGT" "$G/patched/hwc-cleanup.patch" 16 '\377\203\364\000' '0000000000000000000000000000000000000000000000000000000000000000'
if HWC_PATCH=1 GBOS_HWC3_HDR_ACTIVE=0 GBOS_AMD_OVERLAYS_ACTIVE=0 \
     GBOS_HWC_TMP="$T/hwctmp" GBOS_MOUNT="$T/fake_mount" GBOS_UMOUNT="$T/fake_umount" \
     gbos_hwc_cleanup "$HWC_TGT"; then
  bad "gbos_hwc_cleanup: accepted bad new sha"
elif [ -z "${GBOS_HWC_RC:-}" ] && grep -q '^UMOUNT ' "$T/mounts" && ! grep -q '^MOUNT --bind' "$T/mounts"; then
  ok "gbos_hwc_cleanup: bad new sha rejected and tmpfs unmounted"
else
  bad "gbos_hwc_cleanup: bad new sha handling failed"; cat "$T/mounts"
fi

# ----------------------------------------------------------------------------- gbos_login_on_monitor
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"X"*128)' "$SYSUI_TGT"
touch -t 202501020304.05 "$SYSUI_TGT"
make_patch "$SYSUI_TGT" "$G/patched/sysui-login.patch" 32 '\245\033\075\337'

# Opt-out LOGIN_ON_MONITOR=0
: > "$T/mounts"; : > "$T/log"
LOGIN_ON_MONITOR=0 GBOS_LOGIN_TMP="$T/logintmp" GBOS_MOUNT="$T/fake_mount" gbos_login_on_monitor "$SYSUI_TGT"
[ -z "${GBOS_LOGIN_RC:-}" ] && [ ! -s "$T/mounts" ] \
  && ok "gbos_login_on_monitor: LOGIN_ON_MONITOR=0 skips" || bad "gbos_login_on_monitor: opt-out acted"

# Happy path
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/logintmp"
LOGIN_ON_MONITOR=1 GBOS_LOGIN_TMP="$T/logintmp" GBOS_MOUNT="$T/fake_mount" gbos_login_on_monitor "$SYSUI_TGT"
rc=$?
want_sha=$(awk '$1=="new"{print $2}' "$G/patched/sysui-login.patch")
got_sha=$(sha256sum "$T/logintmp/gbos_sysui.apk" 2>/dev/null | cut -d' ' -f1)
src_mt=$(stat -c %Y "$SYSUI_TGT")
dst_mt=$(stat -c %Y "$T/logintmp/gbos_sysui.apk" 2>/dev/null || echo -1)
if [ "$rc" = 0 ] && [ "$got_sha" = "$want_sha" ] && [ "$src_mt" = "$dst_mt" ] && \
   [ "$(cat "$T/mounts")" = "MOUNT --bind $T/logintmp/gbos_sysui.apk $SYSUI_TGT" ] && \
   [ "${GBOS_LOGIN_RC:-}" = "    restorecon /system_ext/priv-app/SystemUITitan/SystemUITitan.apk" ]; then
  ok "gbos_login_on_monitor: happy path patches, verifies sha256, preserves mtime, binds, sets GBOS_LOGIN_RC"
else
  bad "gbos_login_on_monitor: happy path failed (rc=$rc got=$got_sha want=$want_sha mt=$src_mt/$dst_mt rc_line='${GBOS_LOGIN_RC:-}')"
  cat "$T/mounts"; cat "$T/log"
fi

# Bad orig rejected
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/logintmp"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"Y"*128)' "$SYSUI_TGT"
if LOGIN_ON_MONITOR=1 GBOS_LOGIN_TMP="$T/logintmp" GBOS_MOUNT="$T/fake_mount" gbos_login_on_monitor "$SYSUI_TGT"; then
  bad "gbos_login_on_monitor: accepted bad orig"
elif [ -z "${GBOS_LOGIN_RC:-}" ] && [ ! -s "$T/mounts" ]; then
  ok "gbos_login_on_monitor: bad orig rejected without mounting"
else
  bad "gbos_login_on_monitor: bad orig had side effects"
fi

# Bad new sha rejected
: > "$T/mounts"; : > "$T/log"; rm -rf "$T/logintmp"
python3 -c 'import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b"X"*128)' "$SYSUI_TGT"
make_patch "$SYSUI_TGT" "$G/patched/sysui-login.patch" 32 '\245\033\075\337' 'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff'
if LOGIN_ON_MONITOR=1 GBOS_LOGIN_TMP="$T/logintmp" GBOS_MOUNT="$T/fake_mount" gbos_login_on_monitor "$SYSUI_TGT"; then
  bad "gbos_login_on_monitor: accepted bad new sha"
elif [ -z "${GBOS_LOGIN_RC:-}" ] && [ ! -e "$T/logintmp/gbos_sysui.apk" ] && [ ! -s "$T/mounts" ]; then
  ok "gbos_login_on_monitor: bad new sha rejected and temp APK removed"
else
  bad "gbos_login_on_monitor: bad new sha handling failed"
fi

# ----------------------------------------------------------------------------- shipped patches & hook.sh wiring
hwc_orig=$(awk '$1=="orig"{print $2}' "$ROOT/usb/patched/hwc-cleanup.patch")
grep -qx "GBOS_HWC3_SHA=$hwc_orig" "$HOOK" \
  && ok "shipped hwc-cleanup.patch orig matches GBOS_HWC3_SHA" || bad "hwc-cleanup.patch orig mismatch"
[ "$(grep -c '^at ' "$ROOT/usb/patched/sysui-login.patch")" = 4 ] \
  && ok "shipped sysui-login.patch has 4 at lines" || bad "sysui-login.patch at line count mismatch"
hwc_call=$(grep -n '^  gbos_hwc_cleanup ' "$HOOK" | head -n1 | cut -d: -f1)
login_call=$(grep -n '^  gbos_login_on_monitor ' "$HOOK" | head -n1 | cut -d: -f1)
rc_heredoc=$(grep -n '^  cat > /tmp/sysinit/gbos.rc <<RC$' "$HOOK" | head -n1 | cut -d: -f1)
if [ -n "$hwc_call" ] && [ -n "$login_call" ] && [ -n "$rc_heredoc" ] && \
   [ "$hwc_call" -lt "$rc_heredoc" ] && [ "$login_call" -lt "$rc_heredoc" ]; then
  ok "hook.sh calls gbos_hwc_cleanup ($hwc_call) and gbos_login_on_monitor ($login_call) before gbos.rc ($rc_heredoc)"
else
  bad "hook.sh call ordering wrong (hwc=$hwc_call login=$login_call rc=$rc_heredoc)"
fi
awk '/^on early-init$/{p=1; next} /^on /{p=0} p' "$HOOK" | grep -qx '\$GBOS_HWC_RC' \
  && awk '/^on early-init$/{p=1; next} /^on /{p=0} p' "$HOOK" | grep -qx '\$GBOS_LOGIN_RC' \
  && ok "hook.sh expands GBOS_HWC_RC and GBOS_LOGIN_RC inside on early-init" \
  || bad "hook.sh missing GBOS_HWC_RC/GBOS_LOGIN_RC inside on early-init"
grep -qx 'gbos_cad_off' "$HOOK" && grep -qx 'gbos_max_map_count' "$HOOK" \
  && ok "hook.sh calls gbos_cad_off and gbos_max_map_count" || bad "hook.sh missing cad/max_map calls"

if [ "$fails" = 0 ]; then
  echo "WAVE2_HARDENING_TEST_PASS ($n checks)"
else
  echo "$fails FAILED"
  exit 1
fi
