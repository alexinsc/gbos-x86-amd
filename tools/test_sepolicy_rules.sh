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

# --- 1b. R2 required rule coverage & sandbox isolation ------------------------------------------
check_rule() {
  if grep -qE "$1" "$RULE"; then ok "rule present: $2"; else bad "rule missing: $2"; fi
}
check_rule '^allow shell vendor_power_prop file \{[^}]*\bread\b[^}]*\}$' "allow shell vendor_power_prop file { ... read ... }"
check_rule '^dontaudit shell property_type file \{[^}]*\bread\b[^}]*\}$' "dontaudit shell property_type file { ... read ... }"
check_rule '^allow kernel vfat dir \{[^}]*(\badd_name\b[^}]*\bwrite\b|\bwrite\b[^}]*\badd_name\b)[^}]*\}$' "allow kernel vfat dir { add_name write ... }"
check_rule '^allow kernel vfat file \{[^}]*(\bcreate\b[^}]*\bwrite\b|\bwrite\b[^}]*\bcreate\b)[^}]*\}$' "allow kernel vfat file { create write ... }"
check_rule '^allow hal_graphics_composer_default vendor_mesa_prop file \{' "allow hal_graphics_composer_default vendor_mesa_prop file"
check_rule '^allow hal_graphics_composer_default sysfs dir \{' "allow hal_graphics_composer_default sysfs dir"
check_rule '^dontaudit untrusted_app kernel file \{' "dontaudit untrusted_app kernel file"
check_rule '^dontaudit untrusted_app_all domain dir \{' "dontaudit untrusted_app_all domain dir"
check_rule '^dontaudit untrusted_app_all domain file \{' "dontaudit untrusted_app_all domain file"
check_rule '^dontaudit untrusted_app_all domain lnk_file \{' "dontaudit untrusted_app_all domain lnk_file"
check_rule '^dontaudit gmscore_app domain dir \{' "dontaudit gmscore_app domain dir"
check_rule '^dontaudit gmscore_app domain file \{' "dontaudit gmscore_app domain file"
check_rule '^dontaudit gmscore_app domain lnk_file \{' "dontaudit gmscore_app domain lnk_file"
check_rule '^dontaudit priv_app proc_stat file \{' "dontaudit priv_app proc_stat file"
check_rule '^dontaudit priv_app fuse lnk_file \{' "dontaudit priv_app fuse lnk_file"
check_rule '^dontaudit priv_app sysfs dir \{' "dontaudit priv_app sysfs dir"
check_rule '^dontaudit priv_app sysfs file \{' "dontaudit priv_app sysfs file"
check_rule '^dontaudit system_app sysfs dir \{' "dontaudit system_app sysfs dir"
check_rule '^dontaudit system_app sysfs file \{' "dontaudit system_app sysfs file"
check_rule '^dontaudit permissioncontroller_app sysfs dir \{' "dontaudit permissioncontroller_app sysfs dir"
check_rule '^dontaudit permissioncontroller_app sysfs file \{' "dontaudit permissioncontroller_app sysfs file"
check_rule '^allow surfaceflinger sysfs dir \{' "allow surfaceflinger sysfs dir"
check_rule '^allow surfaceflinger sysfs file \{' "allow surfaceflinger sysfs file"

if grep -qE '^allow[[:space:]]+(untrusted_app(_[0-9]+|_all)?|gmscore_app)[[:space:]]+(kernel|priv_app|isolated_app(_all)?|domain)[[:space:]]' "$RULE"; then
  bad "app /proc walk rule uses allow instead of dontaudit"
else
  ok "app /proc walk rules strictly use dontaudit (no sandbox-weakening allow)"
fi

# --- 1c. Build 17068098 EROFS CIL symbol validation ---------------------------------------------
PARTS_DIR="$ROOT/lapis/parts"
if [ -f "$PARTS_DIR/system_a.img" ] && [ -f "$PARTS_DIR/system_ext_a.img" ] && \
   [ -f "$PARTS_DIR/product_a.img" ] && [ -f "$PARTS_DIR/vendor_a.img" ] && \
   { [ -e /lib64/liblz4.so.1 ] || [ -e /usr/lib64/liblz4.so.1 ]; }; then
  python3 - "$RULE" "$PARTS_DIR" <<'EOF'
import ctypes, os, re, struct, sys

rule_path, parts_dir = sys.argv[1], sys.argv[2]
lz4_path = "/lib64/liblz4.so.1" if os.path.exists("/lib64/liblz4.so.1") else "/usr/lib64/liblz4.so.1"
liblz4 = ctypes.CDLL(lz4_path)
liblz4.LZ4_decompress_safe_partial.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
liblz4.LZ4_decompress_safe_partial.restype = ctypes.c_int

class ErofsReader:
    def __init__(self, path):
        self.f = open(path, "rb")
        self.f.seek(1024)
        sb = self.f.read(128)
        magic, _, _, blkszbits, _, self.root_nid = struct.unpack_from("<IIIBBH", sb, 0)
        if magic != 0xE0F5E1E2:
            raise ValueError(f"{path}: bad EROFS magic {hex(magic)}")
        self.blksz = 1 << blkszbits
        self.meta_blkaddr, _ = struct.unpack_from("<II", sb, 40)
        self.feature_incompat = struct.unpack_from("<I", sb, 80)[0]

    def close(self):
        self.f.close()

    def read_inode(self, nid):
        off = self.meta_blkaddr * self.blksz + nid * 32
        self.f.seek(off)
        hdr = self.f.read(32)
        fmt, xattr_icount, mode = struct.unpack_from("<HHH", hdr, 0)
        if fmt & 1:
            self.f.seek(off)
            hdr = self.f.read(64)
            size = struct.unpack_from("<Q", hdr, 8)[0]
            u = struct.unpack_from("<I", hdr, 28)[0]
            isize = 64
        else:
            size = struct.unpack_from("<I", hdr, 8)[0]
            u = struct.unpack_from("<I", hdr, 12)[0]
            isize = 32
        layout = (fmt >> 1) & 7
        xsz = 0 if xattr_icount == 0 else (xattr_icount - 1) * 4 + 12
        return off + isize + xsz, mode, size, layout, u

    def read_file(self, nid):
        inline_off, _, size, layout, u = self.read_inode(nid)
        if layout == 0:
            self.f.seek(u * self.blksz)
            return self.f.read(size)
        elif layout == 2:
            nblks, rem = divmod(size, self.blksz)
            out = bytearray()
            if nblks:
                self.f.seek(u * self.blksz)
                out.extend(self.f.read(nblks * self.blksz))
            if rem:
                self.f.seek(inline_off)
                out.extend(self.f.read(rem))
            return bytes(out)
        elif layout == 3:
            return self._read_z_compact(inline_off, size)
        raise ValueError(f"unsupported EROFS layout {layout}")

    def _read_z_compact(self, inline_off, size):
        pos = (inline_off + 3) & ~3
        self.f.seek(pos)
        mhdr = self.f.read(8)
        h_advise, _, h_clusterbits = struct.unpack_from("<HBB", mhdr, 4)
        lclustersz = 1 << (12 + (h_clusterbits & 7))
        n_lc = (size + lclustersz - 1) // lclustersz
        zmap_off = pos + 8
        am = zmap_off & 31
        c4_init = (32 - am) // 4
        if c4_init == 8:
            c4_init = 0
        if not (h_advise & 1):
            c4_init, c2b, c4_end = n_lc, 0, 0
        else:
            c4_init = min(c4_init, n_lc)
            rem = n_lc - c4_init
            c2b = (rem // 16) * 16
            c4_end = rem - c2b
        self.f.seek(zmap_off)
        b_init = self.f.read(((c4_init + 1) // 2) * 8)
        b_2b = self.f.read((c2b // 16) * 32)
        b_end = self.f.read(((c4_end + 1) // 2) * 8)
        flat = []
        for buf, cnt, is_2b in ((b_init, c4_init, False), (b_2b, c2b, True), (b_end, c4_end, False)):
            if not cnt:
                continue
            step, vcnt = (32, 16) if is_2b else (8, 2)
            rem = cnt
            for p in range(0, len(buf), step):
                blkaddr = struct.unpack_from("<I", buf, p + (28 if is_2b else 4))[0]
                take = min(vcnt, rem)
                if is_2b:
                    bits = int.from_bytes(buf[p:p+28], "little")
                    entries = [((bits >> (j*14)) >> 12 & 3, (bits >> (j*14)) & 0xfff) for j in range(take)]
                else:
                    entries = [((v >> 12) & 3, v & 0xfff) for v in (struct.unpack_from("<H", buf, p + j*2)[0] for j in range(take))]
                for lt, lo in entries:
                    flat.append((lt, lo, blkaddr))
                rem -= take
        heads = [i for i, e in enumerate(flat) if e[0] in (0, 1, 3)]
        big_pcluster = bool(h_advise & 2)
        out = bytearray(size)
        prev_blk = None
        prev_cblks = 0
        for idx_h, hi in enumerate(heads):
            lt, lo, pack_blk = flat[hi]
            if lt == 0:
                cblks = 1
            elif big_pcluster and hi + 1 < n_lc and flat[hi + 1][0] == 2 and (flat[hi + 1][1] & 0x800):
                cblks = flat[hi + 1][1] & 0x7ff
            else:
                cblks = 1
            blk = pack_blk if prev_blk is None else prev_blk + prev_cblks
            prev_blk, prev_cblks = blk, cblks
            start = hi * lclustersz + lo
            end = heads[idx_h + 1] * lclustersz + flat[heads[idx_h + 1]][1] if idx_h + 1 < len(heads) else size
            dlen = end - start
            self.f.seek(blk * self.blksz)
            comp = self.f.read(cblks * self.blksz)
            if lt == 0:
                out[start:end] = comp[:dlen]
            else:
                zpad = 0
                if self.feature_incompat & 1:
                    while zpad < len(comp) and comp[zpad] == 0:
                        zpad += 1
                dst = ctypes.create_string_buffer(dlen)
                rc = liblz4.LZ4_decompress_safe_partial(comp[zpad:], dst, len(comp) - zpad, dlen, dlen)
                if rc < dlen:
                    raise RuntimeError(f"LZ4_decompress_safe_partial failed: rc={rc} < {dlen}")
                out[start:end] = dst.raw[:dlen]
        return bytes(out)

    def readdir(self, nid):
        data = self.read_file(nid)
        entries = {}
        pos = 0
        while pos < len(data):
            blk = data[pos:pos + self.blksz]
            if len(blk) < 12:
                break
            _, first_nameoff, _, _ = struct.unpack_from("<QHBB", blk, 0)
            if first_nameoff == 0 or first_nameoff > len(blk):
                break
            count = first_nameoff // 12
            for i in range(count):
                dnid, noff, _, _ = struct.unpack_from("<QHBB", blk, i * 12)
                next_off = struct.unpack_from("<H", blk, (i + 1) * 12 + 8)[0] if i + 1 < count else len(blk)
                name = blk[noff:next_off].split(b"\x00", 1)[0].decode("utf-8", "replace")
                if name:
                    entries[name] = dnid
            pos += self.blksz
        return entries

    def lookup(self, path):
        nid = self.root_nid
        for part in path.strip("/").split("/"):
            nid = self.readdir(nid)[part]
        return nid

cil_texts = []
for img, cil_path in [
    ("system_a.img", "system/etc/selinux/plat_sepolicy.cil"),
    ("system_ext_a.img", "etc/selinux/system_ext_sepolicy.cil"),
    ("product_a.img", "etc/selinux/product_sepolicy.cil"),
    ("vendor_a.img", "etc/selinux/vendor_sepolicy.cil"),
]:
    r = ErofsReader(os.path.join(parts_dir, img))
    try:
        cil_texts.append(r.read_file(r.lookup(cil_path)).decode("utf-8"))
    finally:
        r.close()

cil = "\n".join(cil_texts)
types = set(re.findall(r'\((?:type|typealias|typeattribute)\s+([A-Za-z0-9_.-]+)\)', cil))
commons = {n: set(p.split()) for n, p in re.findall(r'\(common\s+([A-Za-z0-9_.-]+)\s+\(([^)]*)\)\)', cil)}
classes = {}
for name, perms in re.findall(r'\(class\s+([A-Za-z0-9_.-]+)\s+\(([^)]*)\)\)', cil):
    classes.setdefault(name, set()).update(perms.split())
for cls, com in re.findall(r'\(classcommon\s+([A-Za-z0-9_.-]+)\s+([A-Za-z0-9_.-]+)\)', cil):
    classes.setdefault(cls, set()).update(commons.get(com, ()))

missing = []
with open(rule_path) as f:
    for ln, raw in enumerate(f, 1):
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        m = re.match(r'^(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+\{\s*([^}]+?)\s*\}$', s)
        if not m:
            continue
        _, src, tgt, cls, pstr = m.groups()
        for t in (src, tgt):
            if t not in types:
                missing.append(f"line {ln}: unknown type/attr '{t}'")
        if cls not in classes:
            missing.append(f"line {ln}: unknown class '{cls}'")
        else:
            for p in pstr.split():
                if p not in classes[cls]:
                    missing.append(f"line {ln}: unknown perm '{p}' for class '{cls}'")

if missing:
    for e in missing[:20]:
        print(e, file=sys.stderr)
    sys.exit(1)
print(f"CIL verified: {len(types)} types/attrs, {len(classes)} classes, 0 missing symbols")
EOF
  if [ $? -eq 0 ]; then
    ok "sepolicy.rule: 100% of types/attrs/classes/perms exist in build 17068098 CIL"
  else
    bad "sepolicy.rule: missing symbols against build 17068098 CIL"
  fi
else
  ok "CIL symbol validation skipped (lapis/parts/*.img or liblz4.so.1 unavailable)"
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

# Case D: SEPOLICY=0 removes staged module and logs GBOS_SEPOLICY=0 (no KSU_SEPOLICY=0 typo)
if grep -q 'KSU_SEPOLICY=0' "$S"; then
  bad "usb/ksu/install.sh still has KSU_SEPOLICY=0 typo"
else
  ok "usb/ksu/install.sh has no KSU_SEPOLICY=0 typo"
fi
grep -q 'GBOS_SEPOLICY=0' "$S" && ok "usb/ksu/install.sh references GBOS_SEPOLICY=0" || bad "usb/ksu/install.sh missing GBOS_SEPOLICY=0"
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 0 > "$W/out_d.txt" 2>&1
[ ! -d "$W/data/adb/modules/gbos_sepolicy" ] && ok "SEPOLICY=0: removes gbos_sepolicy module" || bad "SEPOLICY=0: module directory still exists"
grep -q "sepolicy module removed (GBOS_SEPOLICY=0)" "$W/out_d.txt" && ok "SEPOLICY=0: logs removal with GBOS_SEPOLICY=0" || bad "SEPOLICY=0: missing GBOS_SEPOLICY=0 removal log"
PATH="$W/bin:$PATH" sh "$W/install.sh" 1 1 0 > "$W/out_d2.txt" 2>&1
grep -q "sepolicy module disabled (GBOS_SEPOLICY=0)" "$W/out_d2.txt" && ok "SEPOLICY=0: logs disabled with GBOS_SEPOLICY=0 when already absent" || bad "SEPOLICY=0: missing GBOS_SEPOLICY=0 disabled log"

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
