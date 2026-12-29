#!/bin/sh
# Test of KernelSU live sepolicy rules (usb/ksu/sepolicy.rule) and staging in usb/ksu/install.sh.
# Run: sh tools/test_sepolicy_rules.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/sepolicy.XXXXXX"); trap 'rm -rf "$W"' EXIT
fail=0; n=0
ok()  { n=$((n+1)); echo "ok   $*"; }
bad() { n=$((n+1)); fail=$((fail+1)); echo "FAIL $*"; }

RULE=$ROOT/usb/ksu/sepolicy.rule
S=$ROOT/usb/ksu/install.sh

# --- 1. Rule file grammar and duplicate checks ----------------------------------------------------
[ -f "$RULE" ] && ok "usb/ksu/sepolicy.rule exists" || { bad "usb/ksu/sepolicy.rule missing"; exit 1; }

python3 - "$RULE" <<'EOF'
import re, sys

path = sys.argv[1]
VALID_VERBS = {
    "allow", "auditallow", "dontaudit",
    "allowxperm", "auditallowxperm", "dontauditxperm",
}
IDENT = r"[A-Za-z0-9_-]+"
PAT = re.compile(rf"^({IDENT})\s+({IDENT})\s+({IDENT})\s+({IDENT})\s+\{{\s*([^}}]+?)\s*\}}$")

rules = 0
seen_keys = set()
errors = []

with open(path) as f:
    for lineno, raw in enumerate(f, 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if ":" in line:
            errors.append(f"line {lineno}: unexpected colon (MagiskPolicy forbids colons): {line}")
            continue
        if line.count("{") != 1 or line.count("}") != 1 or line.index("{") > line.index("}"):
            errors.append(f"line {lineno}: unbalanced braces: {line}")
            continue
        m = PAT.match(line)
        if not m:
            errors.append(f"line {lineno}: invalid grammar: {line}")
            continue
        verb, src, tgt, cls, pstr = m.groups()
        if verb not in VALID_VERBS:
            errors.append(f"line {lineno}: invalid verb '{verb}': {line}")
            continue
        perms = pstr.split()
        if not perms or any(not re.fullmatch(IDENT, p) for p in perms):
            errors.append(f"line {lineno}: invalid permissions '{pstr}': {line}")
            continue
        if len(perms) != len(set(perms)):
            errors.append(f"line {lineno}: duplicate permissions in line: {line}")
            continue
        key = (verb, src, tgt, cls)
        if key in seen_keys:
            errors.append(f"line {lineno}: duplicate rule key {key}")
            continue
        seen_keys.add(key)
        rules += 1

if rules == 0:
    errors.append("no rules found in sepolicy.rule")

if errors:
    for e in errors[:20]:
        print(e, file=sys.stderr)
    sys.exit(1)

print(f"parsed {rules} unique valid rules")
EOF
if [ $? -eq 0 ]; then
  ok "sepolicy.rule grammar valid (MagiskPolicy space-separated, no colons, balanced braces, valid verbs)"
  ok "sepolicy.rule has zero duplicate rules or permissions"
else
  bad "sepolicy.rule grammar or duplicate check failed"
fi

# --- 2. install.sh syntax and staging/cleanup/idempotency -----------------------------------------
[ -f "$S" ] && ok "usb/ksu/install.sh exists" || { bad "usb/ksu/install.sh missing"; exit 1; }
sh -n "$S" && ok "sh -n usb/ksu/install.sh" || bad "syntax error in usb/ksu/install.sh"

mkdir -p "$W/stick/gbos/ksu" "$W/stick/gbos/logs/boot-1" "$W/data" "$W/tmp" "$W/bin"
echo ksud > "$W/stick/gbos/ksu/ksud"
echo apk > "$W/stick/gbos/ksu/manager.apk"
cp "$RULE" "$W/stick/gbos/ksu/sepolicy.rule"

cat > "$W/bin/pm" <<'EOF'
#!/bin/sh
case "$1" in
  path) exit 1;;
  install) echo "Success"; exit 0;;
esac
exit 0
EOF
cat > "$W/bin/dmesg" <<'EOF'
#!/bin/sh
echo "KernelSU: welcome to KernelSU version 32680"
EOF
chmod 755 "$W/bin/pm" "$W/bin/dmesg"

sed -e "s#^G=/postinstall/gbos#G=$W/stick/gbos#" \
    -e "s#^N=\$1#N=1#" \
    -e "s#/data/local/tmp#$W/tmp#g" \
    -e "s#/data/adb#$W/data/adb#g" \
    "$S" > "$W/install.sh"

# Case A: SEPOLICY=1 (default), MANAGER=1
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 1 > "$W/out_a.txt" 2>&1
[ -f "$W/data/adb/ksud" ] && ok "SEPOLICY=1: ksud installed" || bad "SEPOLICY=1: ksud missing"
[ -f "$W/data/adb/modules/gbos_sepolicy/module.prop" ] && ok "SEPOLICY=1: module.prop staged" || bad "SEPOLICY=1: module.prop missing"
cmp -s "$RULE" "$W/data/adb/modules/gbos_sepolicy/sepolicy.rule" && ok "SEPOLICY=1: sepolicy.rule matches source" || bad "SEPOLICY=1: sepolicy.rule mismatch"
grep -q "^id=gbos_sepolicy$" "$W/data/adb/modules/gbos_sepolicy/module.prop" && ok "SEPOLICY=1: module.prop has id=gbos_sepolicy" || bad "SEPOLICY=1: module.prop missing id"
grep -q "sepolicy.rule staged" "$W/out_a.txt" && ok "SEPOLICY=1: first run reports staged" || bad "SEPOLICY=1: first run log wrong"

# Case B: Idempotent second run (unchanged files should not be recopied)
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 1 > "$W/out_b.txt" 2>&1
grep -q "sepolicy.rule already staged" "$W/out_b.txt" && ok "idempotency: unchanged sepolicy.rule skipped" || bad "idempotency: sepolicy.rule recopied"
grep -q "sepolicy module.prop already staged" "$W/out_b.txt" && ok "idempotency: unchanged module.prop skipped" || bad "idempotency: module.prop recopied"

# Case C: Updated rule triggers restage
echo "# updated" >> "$W/stick/gbos/ksu/sepolicy.rule"
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 1 > "$W/out_c.txt" 2>&1
cmp -s "$W/stick/gbos/ksu/sepolicy.rule" "$W/data/adb/modules/gbos_sepolicy/sepolicy.rule" && ok "update: modified sepolicy.rule restaged" || bad "update: sepolicy.rule not updated"
grep -q "sepolicy.rule staged" "$W/out_c.txt" && ok "update: log reports restaged" || bad "update: log missing staged message"

# Case D: SEPOLICY=0 removes staged module
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 0 > "$W/out_d.txt" 2>&1
[ ! -d "$W/data/adb/modules/gbos_sepolicy" ] && ok "SEPOLICY=0: removes gbos_sepolicy module" || bad "SEPOLICY=0: module directory still exists"
grep -q "sepolicy module removed" "$W/out_d.txt" && ok "SEPOLICY=0: logs removal" || bad "SEPOLICY=0: missing removal log"

# Case E: KSU_MANAGER=0 still installs ksud and stages sepolicy.rule, skips pm install
rm -rf "$W/data/adb"
cp "$RULE" "$W/stick/gbos/ksu/sepolicy.rule"
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 0 1 > "$W/out_e.txt" 2>&1
[ -f "$W/data/adb/ksud" ] && ok "KSU_MANAGER=0: ksud still installed" || bad "KSU_MANAGER=0: ksud missing"
[ -f "$W/data/adb/modules/gbos_sepolicy/sepolicy.rule" ] && ok "KSU_MANAGER=0: sepolicy.rule still staged" || bad "KSU_MANAGER=0: sepolicy.rule missing"
grep -q "pm install" "$W/out_e.txt" && bad "KSU_MANAGER=0: pm install ran" || ok "KSU_MANAGER=0: pm install skipped"
grep -q "manager app not installed (KSU_MANAGER=0)" "$W/out_e.txt" && ok "KSU_MANAGER=0: logs manager disabled" || bad "KSU_MANAGER=0: missing manager disabled log"

echo "$n checks, $fail failed"
[ $fail = 0 ] && echo SEPOLICY_TEST_PASS
exit $fail
