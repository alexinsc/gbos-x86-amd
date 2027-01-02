#!/bin/sh
# Host test for usb/selinux_enforce.sh (SELINUX_ENFORCE): verifies syntax, off-gates, fail-closed handling when the
# kernel switch param or selinux_enforce.cil or GBOS_SELINUX_CERT is missing, trying -> failed rollback detection,
# and that nothing is modified on disk in fallback cases. mount and the compiler are stubbed.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ok=0; fail() { echo "FAIL: $*" >&2; [ ! -f "$T/log" ] || cat "$T/log" >&2; exit 1; }; pass() { ok=$((ok + 1)); echo "ok - $*"; }
A=$T/new; G=$T/g; N=7
DUMMY_CERT=deadbeef0123456789abcdef
TEST_CIL=';; host-test-only placeholder'

sh -n "$ROOT/usb/selinux_enforce.sh" || fail "sh -n usb/selinux_enforce.sh failed"
pass "sh -n usb/selinux_enforce.sh"

sed "s#/dev/.gbos-selinux#$T/work#g; s#/tmp/selinux#$T/tmpsel#g; s#/proc/mounts#$T/mounts#g" "$ROOT/usb/selinux_enforce.sh" > "$T/s.sh"

reset() {
  rm -rf "$A" "$G" "$T/param" "$T/tmpsel" "$T/work"
  mkdir -p "$A/system/etc/init" "$A/system/etc/selinux" "$A/vendor/etc/selinux" "$A/vendor/etc/init" "$G/logs" "$G/update"
  printf 'service a /x\n    seclabel u:r:shell:s0\n' > "$A/system/etc/init/gbos.rc"
  echo 'user=_app' > "$A/system/etc/selinux/plat_seapp_contexts"
  echo '<policy></policy>' > "$A/system/etc/selinux/plat_mac_permissions.xml"
  echo old > "$A/vendor/etc/selinux/precompiled_sepolicy"
  cp "$ROOT/usb/selinux_enforce.sh" "$G/"
  printf '%s\n' "$TEST_CIL" > "$G/selinux_enforce.cil"
  echo 0 > "$T/param"; : > "$T/log"; : > "$T/mounts"
}

run() ( # $1 = SELINUX_ENFORCE, $2 = compile result (0 = ok), $3 = cert (default DUMMY_CERT)
  SELINUX_ENFORCE=$1
  GBOS_ENFORCE_PARAM=$T/param
  GBOS_SELINUX_CERT=${3-$DUMMY_CERT}
  log() { echo "$*" >> "$T/log"; }
  umount() { cp "$1.orig" "$1"; }
  mount() {
    eval "_l=\$$#"
    case "$_l" in *"${BADMOUNT:-none}") return 1;; esac
    cp "$_l" "$_l.orig"; echo "x $_l x" >> "$T/mounts"
    case "$_l" in *precompiled_sepolicy) _f=policy;; *mac_permissions.xml) _f=mac;; *) _f=seapp;; esac
    cp "$T/tmpsel/$_f" "$_l"
  }
  . "$T/s.sh"
  gbos_selinux_compile() { [ "${CC:-0}" = 0 ] && echo new > "$2"; }
  CC=${2:-0}
  gbos_selinux_enforce "$A"
)

off() {
  [ ! -f "$T/param" ] || [ "$(cat "$T/param")" = 0 ] || fail "$1: enforcing was turned on"
  grep -q 'u:r:shell:s0' "$A/system/etc/init/gbos.rc" || fail "$1: gbos.rc changed"
  [ "$(cat "$A/vendor/etc/selinux/precompiled_sepolicy")" = old ] || fail "$1: policy replaced"
  [ ! -f "$A/system/etc/init/gbos_selinux.rc" ] || fail "$1: extra rc created"
  pass "$1: stays off, nothing changed"
}

# Off-gates
reset; run 0; off "SELINUX_ENFORCE=0"; [ ! -s "$T/log" ] || fail "option off logged output"
reset; run ''; off "SELINUX_ENFORCE unset"
reset; rm "$T/param"; run 1; off "missing kernel switch param"
reset; rm "$G/selinux_enforce.cil"; run 1; off "missing selinux_enforce.cil"
reset; run 1 0 ''; off "missing GBOS_SELINUX_CERT"
reset; FROM=stick run 1; off "live stick (FROM=stick)"
reset; echo phase=trying > "$G/update/state"; run 1; off "update trial boot"
reset; run 1 1; off "policy compile failure"

for b in precompiled_sepolicy plat_seapp_contexts plat_mac_permissions.xml; do
  reset; BADMOUNT=$b run 1
  ! grep -rq "gbos_app\|seinfo value" "$A/system/etc/selinux/plat_seapp_contexts" "$A/system/etc/selinux/plat_mac_permissions.xml" || fail "$b: left partial state"
  off "$b bind-mount failure"
done

# Enforcing ON (stubbed compiler & mount, test-only cert/cil in temp dir)
reset; FROM=nvme run 1
[ "$(cat "$T/param")" = 1 ] || fail "on: kernel switch not enabled"
grep -q 'u:r:gbos:s0' "$A/system/etc/init/gbos.rc" || fail "on: gbos.rc label not updated"
grep -q 'seinfo=gbos isPrivApp=false name=org.gbos86.updater domain=gbos_app' "$A/system/etc/selinux/plat_seapp_contexts" || fail "on: updater domain missing"
grep -q 'seinfo=gbos isPrivApp=false name=org.gbos86.gamebar domain=gbos_app' "$A/system/etc/selinux/plat_seapp_contexts" || fail "on: gamebar domain missing"
grep -q "signature=\"$DUMMY_CERT\"" "$A/system/etc/selinux/plat_mac_permissions.xml" || fail "on: signer cert missing"
grep -q "^trying .* 7$" "$G/selinux.state" || fail "on: selinux.state not trying"
pass "on: everything in place (org.gbos86.updater, org.gbos86.gamebar, gbos.rc, trying state)"

# Rollback detection: trying -> failed
again() {
  cp "$G/selinux.state" "$T/st"; cp -r "$G/logs" "$T/l"
  reset
  cp "$T/st" "$G/selinux.state"; rm -rf "$G/logs"; mv "$T/l" "$G/logs"
}

mkdir -p "$G/logs/boot-7"; echo 1 > "$G/logs/boot-7/boot-completed"
again; N=8; run 1
[ "$(cat "$T/param")" = 1 ] || fail "after finished boot: turned off"
pass "after finished boot: stays on"

mkdir -p "$G/logs/boot-8"; echo 1 > "$G/logs/boot-8/boot-completed"
echo 'name: main  >>> system_server <<<' > "$G/logs/boot-8/crash.txt"
cp -r "$G" "$T/keep"
again; N=9; run 1
[ "$(cat "$T/param")" = 1 ] || fail "one crash: turned off"
pass "one crash of system_server: stays on"

rm -rf "$G"; cp -r "$T/keep" "$G"; echo '>>> system_server <<<' >> "$G/logs/boot-8/crash.txt"
again; N=9; run 1
off "two system_server crashes (trying -> failed)"
grep -q '^failed ' "$G/selinux.state" || fail "crash rollback: state not failed"

rm -rf "$G"; mv "$T/keep" "$G"; rm -r "$G/logs/boot-8"; mkdir -p "$G/logs/boot-8"
again; N=9; run 1
off "missing boot-completed (trying -> failed)"
grep -q '^failed ' "$G/selinux.state" || fail "incomplete boot rollback: state not failed"

again; N=10; run 1
off "failed KEY N persists on next boot"

again; printf '%s\n' ';; changed' >> "$G/selinux_enforce.cil"; run 1
[ "$(cat "$T/param")" = 1 ] || fail "changed cil: still blocked"
pass "changed rules change key and retry"

reset; echo "failed x 1" > "$G/selinux.state"; run 0
[ ! -f "$G/selinux.state" ] || fail "SELINUX_ENFORCE=0 did not clear failed state"
pass "SELINUX_ENFORCE=0 clears failed state"

# Policy cache: compile once, hit cache on matching key, recompile when .cil changes
reset; FROM=nvme; CC_COUNT=$T/cc_count; echo 0 > "$CC_COUNT"
run_counted() (
  SELINUX_ENFORCE=1
  GBOS_ENFORCE_PARAM=$T/param
  GBOS_SELINUX_CERT=$DUMMY_CERT
  log() { echo "$*" >> "$T/log"; }
  umount() { cp "$1.orig" "$1"; }
  mount() {
    eval "_l=\$$#"
    cp "$_l" "$_l.orig"; echo "x $_l x" >> "$T/mounts"
    case "$_l" in *precompiled_sepolicy) _f=policy;; *mac_permissions.xml) _f=mac;; *) _f=seapp;; esac
    cp "$T/tmpsel/$_f" "$_l"
  }
  . "$T/s.sh"
  gbos_selinux_compile() {
    _n=$(cat "$CC_COUNT"); echo $((_n + 1)) > "$CC_COUNT"
    echo "compiled-$((_n + 1))" > "$2"
  }
  gbos_selinux_enforce "$A"
)
run_counted
[ "$(cat "$CC_COUNT")" = 1 ] && [ -s "$G/selinux.cache" ] && [ -s "$G/selinux.cache.key" ] && grep -q ', compiled)' "$T/log" || fail "cache miss: first boot did not compile and populate cache"
pass "cache: first boot compiles and populates selinux.cache"
cp "$G/selinux.cache" "$T/c"; cp "$G/selinux.cache.key" "$T/ck"; reset; cp "$T/c" "$G/selinux.cache"; cp "$T/ck" "$G/selinux.cache.key"
run_counted
[ "$(cat "$CC_COUNT")" = 1 ] && grep -q ', cached)' "$T/log" || fail "cache hit: second boot recompiled instead of using cache"
pass "cache: matching key skips compile and logs cached"
cp "$G/selinux.cache" "$T/c"; cp "$G/selinux.cache.key" "$T/ck"; reset; cp "$T/c" "$G/selinux.cache"; cp "$T/ck" "$G/selinux.cache.key"
printf '%s\n' ';; invalidated' >> "$G/selinux_enforce.cil"
run_counted
[ "$(cat "$CC_COUNT")" = 2 ] && grep -q ', compiled)' "$T/log" || fail "cache invalidation: changed cil did not recompile"
pass "cache: changed cil invalidates key and recompiles"

echo "SELINUX_ENFORCE_TEST_PASS ($ok)"
