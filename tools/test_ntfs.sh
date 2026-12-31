#!/bin/sh
# Host test for NTFS_DRIVES (external NTFS drives): gbos_ntfs hook logic,
# usb/patched/vold-ntfs-{ro,rw}.patch syntax/integrity, usb/kmod/gbos-ntfs.ko
# vermagic/CRCs (when built), and script syntax.
# With Google's vold as $1 (or in $GBOS_VOLD) the real patch is applied and checked too.
# Prints NTFS_DRIVES_TEST_PASS on success.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H=$ROOT/usb/hook.sh
P=$ROOT/usb/patched
KMOD=$ROOT/usb/kmod/gbos-ntfs.ko
T=$(mktemp -d "${TMPDIR:-/tmp}/gbos-ntfs-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

FAILS=0
check() {
  if eval "$2"; then
    echo "ok - $1"
  else
    echo "FAIL: $1"
    [ -f "$T/log" ] && sed 's/^/   | /' "$T/log"
    FAILS=$((FAILS + 1))
  fi
}

# Canonical gbos_ntfs implementation (mirrors what usb/hook.sh integrates).
# If usb/hook.sh already defines gbos_ntfs(), test the live one directly!
part() {
  if grep -q '^gbos_ntfs() {' "$H"; then
    sed -n '/^gbos_ntfs() {/,/^}$/p' "$H"
  else
    cat <<'FN'
gbos_ntfs() { # [VOLD]
  GBOS_NTFS_RC=
  _vtgt=${1:-${NEWROOT:-/new}/system/bin/vold}
  case "${NTFS_DRIVES:-0}" in
    ro) _nw="read-only";;
    rw) _nw="for reading and writing";;
    *) return 0;;
  esac
  _np=$G/patched/vold-ntfs-$NTFS_DRIVES.patch
  _nt=${GBOS_NTFS_TMP:-/tmp}/gbos_vold
  _ninsmod=${GBOS_INSMOD:-insmod}
  _nmount=${GBOS_MOUNT:-mount}
  if [ ! -f "$_np" ] || [ ! -f "$G/kmod/gbos-ntfs.ko" ]; then
    log "hook: NTFS_DRIVES=$NTFS_DRIVES but the patch or driver is missing: NTFS drives not supported"
    return 1
  fi
  _norig=$(awk '$1=="orig"{print $2; exit}' "$_np")
  _nnew=$(awk '$1=="new"{print $2; exit}' "$_np")
  if [ -z "$_norig" ] || [ -z "$_nnew" ]; then
    log "hook: NTFS_DRIVES: invalid patch header in $_np"
    return 1
  fi
  if [ "$(sha256sum "$_vtgt" 2>/dev/null | cut -d' ' -f1)" != "$_norig" ]; then
    log "hook: NTFS_DRIVES: vold NOT patched (unexpected original, new Google build?): NTFS drives not supported"
    return 1
  fi
  if ! mkdir -p "$(dirname "$_nt")" || ! cp "$_vtgt" "$_nt" || ! chmod 755 "$_nt"; then
    rm -f "$_nt"
    log "hook: NTFS_DRIVES: copy of vold FAILED: NTFS drives not supported"
    return 1
  fi
  _nok=1
  while read -r _nk _no _nb _nrest; do
    [ "$_nk" = at ] || continue
    case "$_no" in ''|*[!0-9]*) _nok=0; break;; esac
    [ -n "$_nb" ] || { _nok=0; break; }
    printf "$_nb" | dd of="$_nt" bs=1 seek="$_no" conv=notrunc 2>/dev/null || { _nok=0; break; }
  done < "$_np"
  if [ "$_nok" != 1 ] || [ "$(sha256sum "$_nt" 2>/dev/null | cut -d' ' -f1)" != "$_nnew" ]; then
    rm -f "$_nt"
    log "hook: NTFS_DRIVES: patching vold FAILED, Google's kept: NTFS drives not supported"
    return 1
  fi
  if ! "$_ninsmod" "$G/kmod/gbos-ntfs.ko"; then
    rm -f "$_nt"
    log "hook: NTFS_DRIVES: gbos-ntfs.ko load FAILED: NTFS drives not supported"
    return 1
  fi
  if ! "$_nmount" --bind "$_nt" "$_vtgt"; then
    rm -f "$_nt"
    log "hook: NTFS_DRIVES: vold bind FAILED: NTFS drives not supported"
    return 1
  fi
  # init starts vold in its own SELinux domain only when the file has vold's label, and the copy has none
  GBOS_NTFS_RC="    restorecon ${_vtgt#${NEWROOT:-/new}}"
  log "hook: NTFS_DRIVES=$NTFS_DRIVES: external NTFS drives open $_nw (vold patched, driver loaded)"
}
FN
  fi
}

if grep -q '^gbos_ntfs() {' "$H"; then
  echo "info - testing live gbos_ntfs() from usb/hook.sh"
else
  echo "info - usb/hook.sh does not define gbos_ntfs() yet; testing reference hook snippet"
fi

hash() { sha256sum "$1" | cut -d' ' -f1; }
printf '#!/bin/sh\necho insmod "$@" >> %s/calls\n[ ! -e %s/nomod ]\n' "$T" "$T" > "$T/insmod"
printf '#!/bin/sh\necho mount "$@" >> %s/calls\ncp "$2" "$3"\n' "$T" > "$T/mount"
chmod +x "$T/insmod" "$T/mount"

mk() {
  rm -rf "$T/g" "$T/tmp" "$T/log" "$T/calls" "$T/nomod" "$T/rc"
  mkdir -p "$T/g/patched" "$T/g/kmod" "$T/tmp"
  : > "$T/g/kmod/gbos-ntfs.ko"
  : > "$T/calls"
  printf 'abcdefghijklmnopqrstuvwxyz' > "$T/vold"
  cp "$T/vold" "$T/want"
  printf 'X\000%%Y' | dd of="$T/want" bs=1 seek=4 conv=notrunc 2>/dev/null
  printf '# test\norig %s\nnew %s\nat 4 \\130\\000\\045\\131\n' "$(hash "$T/vold")" "$(hash "$T/want")" > "$T/g/patched/vold-ntfs-ro.patch"
  cp "$T/g/patched/vold-ntfs-ro.patch" "$T/g/patched/vold-ntfs-rw.patch"
}

run() {
  (
    G=$T/g
    NEWROOT=$T
    GBOS_NTFS_TMP=$T/tmp
    GBOS_INSMOD=$T/insmod
    GBOS_MOUNT=$T/mount
    log() { echo "$*" >> "$T/log"; }
    eval "$(part)"
    [ -z "$1" ] || NTFS_DRIVES=$1
    gbos_ntfs "$T/vold"
    printf '%s' "$GBOS_NTFS_RC" > "$T/rc"
  )
}

same() {
  [ "$(cat "$T/vold")" = abcdefghijklmnopqrstuvwxyz ] && [ ! -s "$T/rc" ] && ! grep -q '^mount' "$T/calls"
}

# 1. Hook behavior tests
mk; run ''; check "off by default: vold untouched, nothing loaded" "same && [ ! -s '$T/calls' ]"
mk; run 0; check "off with 0" "same && [ ! -s '$T/calls' ]"
mk; run 1; check "off with unknown value 1" "same && [ ! -s '$T/calls' ]"
mk; run ro; check "ro: patched copy is bound and logged read-only" "cmp -s '$T/vold' '$T/want' && grep -q '^mount --bind' '$T/calls' && grep -q 'open read-only' '$T/log'"
check "ro: does not log writing" "! grep -q 'reading and writing' '$T/log'"
check "ro: driver loaded before vold bind-mount" "[ \"\$(cut -d' ' -f1 '$T/calls' | tr '\n' ' ')\" = 'insmod mount ' ]"
check "ro: emits restorecon for vold" "[ \"\$(cat '$T/rc')\" = '    restorecon /vold' ]"
mk; rm "$T/g/patched/vold-ntfs-ro.patch"; run rw; check "rw: uses its own vold-ntfs-rw.patch" "cmp -s '$T/vold' '$T/want' && grep -q 'reading and writing' '$T/log'"
mk; printf z >> "$T/vold"; cp "$T/vold" "$T/v0"; run ro; check "orig hash mismatch: rejects without insmod or bind" "cmp -s '$T/vold' '$T/v0' && [ ! -s '$T/calls' ] && grep -q 'NOT patched' '$T/log'"
mk; sed -i 's/^at 4/at 5/' "$T/g/patched/vold-ntfs-ro.patch"; run ro; check "new hash mismatch: rejects and cleans temp copy" "same && grep -q 'FAILED' '$T/log' && [ ! -e '$T/tmp/gbos_vold' ] && ! grep -q '^insmod' '$T/calls'"
mk; : > "$T/nomod"; run ro; check "insmod failure: rolls back temp copy, keeps original vold" "same && grep -q 'load FAILED' '$T/log' && [ ! -e '$T/tmp/gbos_vold' ]"
mk; rm "$T/g/kmod/gbos-ntfs.ko"; run ro; check "missing gbos-ntfs.ko: fails closed, keeps original vold" "same && grep -q 'missing' '$T/log'"

# 2. Validate .patch syntax and ro vs rw single-byte difference
check "vold-ntfs-{ro,rw}.patch syntax, headers, octal bytes, and 1-byte diff" "python3 -I - <<'PY'
import os, re
pdir = '$P'
parsed = {}
for m in ('ro', 'rw'):
    path = os.path.join(pdir, f'vold-ntfs-{m}.patch')
    lines = open(path, 'r', encoding='utf-8').read().splitlines()
    assert lines and lines[0].startswith('#'), f'{m}: missing comment header'
    hdr = {}
    patches = {}
    for ln in lines[1:]:
        parts = ln.split()
        if parts[0] in ('orig', 'new'):
            assert len(parts) == 2 and re.fullmatch(r'[0-9a-f]{64}', parts[1]), f'{m}: bad {parts[0]} line'
            hdr[parts[0]] = parts[1]
        elif parts[0] == 'at':
            assert len(parts) == 3 and parts[1].isdigit(), f'{m}: bad at line: {ln}'
            off = int(parts[1])
            toks = re.findall(r'\\\\([0-7]{3})', parts[2])
            assert ''.join('\\\\' + t for t in toks) == parts[2], f'{m}: non-octal escape in {ln}'
            for i, t in enumerate(toks):
                v = int(t, 8)
                assert 0 <= v <= 255
                patches[off + i] = v
        else:
            raise AssertionError(f'{m}: unexpected line: {ln}')
    assert 'orig' in hdr and 'new' in hdr and patches, f'{m}: incomplete patch'
    parsed[m] = (hdr, patches)
assert parsed['ro'][0]['orig'] == parsed['rw'][0]['orig'], 'orig mismatch between ro and rw'
assert parsed['ro'][0]['new'] != parsed['rw'][0]['new'], 'new hashes should differ'
# rw has exactly one extra byte (write=1 vs implicit zero-filled cave byte)
ro_b, rw_b = parsed['ro'][1], parsed['rw'][1]
diff = [k for k in set(ro_b) | set(rw_b) if ro_b.get(k, 0) != rw_b.get(k, 0)]
assert len(diff) == 1 and rw_b[diff[0]] == 1 and diff[0] not in ro_b, f'unexpected ro/rw diff: {diff}'
PY"

# 3. Optional real Google vold check
V=${1:-${GBOS_VOLD:-}}
if [ -n "$V" ] && [ -f "$V" ]; then
  mkdir -p "$T/again"
  python3 -I "$ROOT/tools/patch_vold_ntfs.py" "$V" "$T/again" > /dev/null
  for m in ro rw; do
    mk; cp "$P/vold-ntfs-$m.patch" "$T/g/patched/"; cp "$V" "$T/vold"; run "$m"
    check "real vold: shipped $m patch applies cleanly" "[ \$(hash '$T/vold') = \$(sed -n 's/^new //p' '$P/vold-ntfs-$m.patch') ]"
    cp "$T/vold" "$T/v.$m"
    check "real vold: shipped $m patch matches patch_vold_ntfs.py output" "cmp -s '$P/vold-ntfs-$m.patch' '$T/again/vold-ntfs-$m.patch'"
  done
  check "real vold: ro and rw differ in exactly 1 byte" "[ \$(cmp -l '$T/v.ro' '$T/v.rw' | wc -l) = 1 ]"
else
  echo "skip - no vold binary provided (set GBOS_VOLD or pass path as \$1)"
fi

# 4. Kernel module checks (when usb/kmod/gbos-ntfs.ko is present)
if [ -f "$KMOD" ]; then
  BT="$ROOT/usb/kmod/btusb.ko"
  check "gbos-ntfs.ko: has fs-ntfs (ro) and fs-ntfs3 (rw) aliases" "modinfo '$KMOD' | grep -qx 'alias: *fs-ntfs' && modinfo '$KMOD' | grep -qx 'alias: *fs-ntfs3'"
  check "gbos-ntfs.ko: vermagic matches btusb.ko" "[ \"\$(modinfo -F vermagic '$KMOD')\" = \"\$(modinfo -F vermagic '$BT')\" ]"
  check "gbos-ntfs.ko: includes no-repair dirty-volume guard" "grep -aq 'volume is dirty: not opened for writing' '$KMOD'"
  KOUT="${GBOS_KSRC_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/containers/storage/volumes/gbos-ksrc/_data}/out"
  if [ -f "$KOUT/Module.symvers" ]; then
    check "gbos-ntfs.ko: all __versions CRCs match Module.symvers & btusb.ko" "python3 - <<'PY'
import subprocess, struct
def read_ver(p):
    sec = subprocess.check_output(['objcopy', '-O', 'binary', '-j', '__versions', p, '/dev/stdout'])
    out = {}
    for i in range(0, len(sec), 64):
        c = sec[i:i+64]
        if len(c) < 64: break
        n = c[8:].split(b'\\0', 1)[0].decode('ascii', 'replace')
        if n: out[n] = struct.unpack_from('<Q', c, 0)[0]
    return out
sv = {}
for ln in open('$KOUT/Module.symvers'):
    p = ln.rstrip('\\n').split('\\t')
    if len(p) >= 2: sv[p[1]] = int(p[0], 16)
nm = read_ver('$KMOD')
bt = read_ver('$BT')
assert nm and all(k in sv and sv[k] == v for k, v in nm.items())
assert all(nm[k] == bt[k] for k in set(nm) & set(bt))
PY"
  else
    echo "skip - Module.symvers not found on host; skipping CRC cross-check"
  fi
else
  echo "skip - usb/kmod/gbos-ntfs.ko absent (hook fails closed cleanly)"
fi

# 5. Syntax checks & branding hygiene (zero stray Dessert strings outside credits)
check "syntax: sh -n build_ntfs.sh & test_ntfs.sh, python ast.parse patch_vold_ntfs.py" "sh -n '$ROOT/tools/build_ntfs.sh' && sh -n '$ROOT/tools/test_ntfs.sh' && python3 -c \"import ast; ast.parse(open('$ROOT/tools/patch_vold_ntfs.py').read())\""
check "branding: no stray Dessert/DESSERTSYS identifiers in owned files" "! grep -En 'DESSERTSYS|dessert-ntfs|dessert_ntfs|dessert_vold|dessert-ksrc|dessert-kbuild' '$ROOT/tools/patch_vold_ntfs.py' '$ROOT/tools/build_ntfs.sh' '$P/vold-ntfs-ro.patch' '$P/vold-ntfs-rw.patch'"

if [ "$FAILS" = 0 ]; then
  echo "NTFS_DRIVES_TEST_PASS"
  exit 0
fi
echo "$FAILS FAILED"
exit 1
