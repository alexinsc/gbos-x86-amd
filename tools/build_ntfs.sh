#!/bin/sh
# Build the kernel's own NTFS driver (fs/ntfs3) as an out-of-tree module, usb/kmod/gbos-ntfs.ko,
# for NTFS_DRIVES (usb/hook.sh gbos_ntfs): the shipped kernel has CONFIG_NTFS3_FS off.
# Ported from Stark869/project-dessert-x86 (tools/build_ntfs.sh and kernel/*_ntfs/*.patch) for gbOS86.
#
#   sh tools/build_ntfs.sh [OUT.ko]      (default: usb/kmod/gbos-ntfs.ko)
#
# Built against the exact kernel tree and Module.symvers in the gbos-ksrc volume (container mode,
# matching kernel/build_kernel.sh) or directly on the host when GBOS_KSRC_DIR is set (or with --host).
# Stripped with llvm-strip and signed with that tree's module signing key. Rebuild after every kernel build!
#
# CONFIG_NTFS_FS adds the file system type "ntfs", which the driver only ever mounts read-only, remounts
# included; "ntfs3" can write.
# Embedded patches applied to the temporary copy of fs/ntfs3 (never mutates the kernel source tree):
#   1. no-repair:            a dirty volume or pending journal is refused for writing before touching disk.
#   2. one-owner:            every file uses the mount's uid/gid/fmask/dmask (as with vfat/exfat); no $LX*.
#   3. marked-until-ejected: VOLUME_FLAG_DIRTY stays set from first change until clean unmount.
#
# Note for kernel #72+: enabling CONFIG_NTFS3_FS=m in kernel/configure_whl.py would still require these
# three safety patches (or running this script immediately after build_kernel.sh to match #72's vermagic/CRCs).
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
MODE=auto
if [ "${1:-}" = "--host" ]; then
  MODE=host
  shift
fi
OUT=${1:-$ROOT/usb/kmod/gbos-ntfs.ko}
TMP=${OUT%.ko}.new.ko   # modinfo expects a .ko suffix
VOL=${GBOS_KERNEL_VOLUME:-gbos-ksrc}
KSRC_HOST=${GBOS_KSRC_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/containers/storage/volumes/$VOL/_data}

W=$(mktemp -d "${TMPDIR:-/tmp}/gbos-ntfs.XXXXXX")
trap 'rm -rf "$W"' EXIT

cat > "$W/no-repair.patch" <<'PATCH'
gbOS86 (from Stark869/project-dessert-x86): never repair an NTFS drive.
A volume marked dirty, or whose journal holds unfinished work, is refused for writing before
anything is written to it (upstream replays the journal first and checks the dirty mark afterwards).
vold then opens it read-only, and Windows repairs it (tools/patch_vold_ntfs.py).
--- a/super.c
+++ b/super.c
@@ -1305,4 +1305,9 @@
 	if (info->flags & VOLUME_FLAG_DIRTY) {
 		sbi->volume.real_dirty = true;
 		ntfs_info(sb, "It is recommened to use chkdsk.");
+		if (!ro && !options->force) {
+			ntfs_warn(sb, "volume is dirty: not opened for writing");
+			err = -EINVAL;
+			goto out;
+		}
 	}
--- a/fslog.c
+++ b/fslog.c
@@ -4731,5 +4731,4 @@
 	sbi->flags |= NTFS_FLAGS_NEED_REPLAY;
-	if (is_ro)
-		goto out;
+	goto out;
 
 	/* Reopen all of the attributes with dirty pages. */
PATCH

cat > "$W/one-owner.patch" <<'PATCH'
gbOS86 (from Stark869/project-dessert-x86): owner and permissions of every file are the mount options'
(uid, gid, fmask, dmask), as with vfat and exfat. Prevents Android apps from locking each other out via
$LXUID/$LXGID/$LXMOD extended attributes.
--- a/file.c
+++ b/file.c
@@ -782,6 +782,8 @@
 	if (unlikely(ntfs3_forced_shutdown(inode->i_sb)))
 		return -EIO;
 
+	ia_valid &= ~(ATTR_UID | ATTR_GID | ATTR_MODE);
+	attr->ia_valid = ia_valid;
 	err = setattr_prepare(idmap, dentry, attr);
 	if (err)
 		goto out;
--- a/inode.c
+++ b/inode.c
@@ -1309,6 +1309,9 @@
 		goto out2;
 	}
 
+	if (!S_ISLNK(mode))
+		mode = (mode & S_IFMT) | (0777 & (S_ISDIR(mode) ? sbi->options->fs_dmask_inv : sbi->options->fs_fmask_inv));
+
 	/* Mark rw ntfs as dirty. it will be cleared at umount. */
 	ntfs_set_state(sbi, NTFS_DIRTY_DIRTY);
 
@@ -1325,7 +1328,9 @@
 	}
 	inode = &ni->vfs_inode;
 	inode_init_owner(idmap, inode, dir, mode);
-	mode = inode->i_mode;
+	inode->i_uid = sbi->options->fs_uid;
+	inode->i_gid = sbi->options->fs_gid;
+	inode->i_mode = mode;
 
 	ni->i_crtime = current_time(inode);
 
--- a/xattr.c
+++ b/xattr.c
@@ -983,6 +983,7 @@
 	__le32 value;
 	struct ntfs_inode *ni = ntfs_i(inode);
 
+	return 0;
 	ni_lock(ni);
 	value = cpu_to_le32(i_uid_read(inode));
 	err = ntfs_set_ea(inode, "$LXUID", sizeof("$LXUID") - 1, &value,
@@ -1027,6 +1028,7 @@
 	size_t sz;
 	__le32 value[3];
 
+	return;
 	if (ntfs_get_ea(inode, "$LXUID", sizeof("$LXUID") - 1, &value[0],
 			sizeof(value[0]), &sz) == sizeof(value[0]) &&
 	    ntfs_get_ea(inode, "$LXGID", sizeof("$LXGID") - 1, &value[1],
PATCH

cat > "$W/marked-until-ejected.patch" <<'PATCH'
gbOS86 (from Stark869/project-dessert-x86): keep VOLUME_FLAG_DIRTY set from first change until clean
unmount so unplugging after sync/fsync is still recognised as uncleanly closed (required by no-repair).
--- a/file.c
+++ b/file.c
@@ -1398,10 +1398,8 @@
 		ret = ni_write_parents(ntfs_i(inode), !datasync);
 	}
 
-	if (!ret) {
-		ntfs_set_state(sbi, NTFS_DIRTY_CLEAR);
+	if (!ret)
 		ntfs_update_mftmirr(sbi, false);
-	}
 
 	err = sync_blockdev(sb->s_bdev);
 	if (unlikely(err && !ret))
--- a/super.c
+++ b/super.c
@@ -806,9 +806,6 @@
 			err = err2;
 	}
 
-	if (!err)
-		ntfs_set_state(sbi, NTFS_DIRTY_CLEAR);
-
 	ntfs_update_mftmirr(sbi, wait);
 
 	return err;
PATCH

cat > "$W/openssl-sha1.cnf" <<'EOF'
openssl_conf = openssl_init
[openssl_init]
alg_section = evp_properties
[evp_properties]
rh-allow-sha1-signatures = yes
EOF

build_host() {
  K="$1"
  C=$(ls -d "$K"/inputs/clang-r5849* | head -1)
  CC_BIN="$C/bin/clang-22"
  [ -x "$CC_BIN" ] || CC_BIN="$C/bin/clang"
  rm -rf "$W/ntfs"
  cp -r "$K/src/fs/ntfs3" "$W/ntfs"
  cd "$W/ntfs"
  git apply -p1 --verbose "$W/no-repair.patch" "$W/one-owner.patch" "$W/marked-until-ejected.patch" >&2
  export PATH="$C/bin:$PATH" LD_LIBRARY_PATH="$C/lib:${LD_LIBRARY_PATH:-}"
  make -C "$K/src" O="$K/out" ARCH=x86_64 LLVM="$C/bin/" CC="$CC_BIN" M="$W/ntfs" \
    CONFIG_NTFS3_FS=m CONFIG_NTFS3_LZX_XPRESS=y \
    KCFLAGS="-DCONFIG_NTFS_FS=1 -DCONFIG_NTFS3_LZX_XPRESS=1" \
    -j"${JOBS:-$(nproc)}" modules >&2
  cp "$W/ntfs/ntfs3.ko" "$TMP"
  "$C/bin/llvm-strip" --strip-debug "$TMP"
  # OpenSSL 3 on Fedora disables SHA-1 CMS signing by default; allow it only for kernel CONFIG_MODULE_SIG_SHA1=y.
  if ! "$K/out/scripts/sign-file" sha1 "$K/out/certs/signing_key.pem" "$K/out/certs/signing_key.x509" "$TMP" 2>/dev/null; then
    OPENSSL_CONF="$W/openssl-sha1.cnf" "$K/out/scripts/sign-file" sha1 "$K/out/certs/signing_key.pem" "$K/out/certs/signing_key.x509" "$TMP"
  fi
}

if [ "$MODE" = host ]; then
  [ -d "$KSRC_HOST/src/fs/ntfs3" ] && [ -f "$KSRC_HOST/out/Module.symvers" ] || {
    echo "build_ntfs: host kernel tree missing under $KSRC_HOST" >&2
    exit 1
  }
  build_host "$KSRC_HOST"
else
  CONTAINER=${CONTAINER:-$(command -v docker || command -v podman || true)}
  [ -n "$CONTAINER" ] || { echo "build_ntfs: neither docker nor podman is installed (try --host)" >&2; exit 1; }
  "$CONTAINER" run --rm --network none --platform linux/amd64 \
    -v "$VOL:/build" -v "$W:/k:ro,z" gbos-kbuild sh -c '
      set -e
      rm -rf /build/ntfs && cp -r /build/src/fs/ntfs3 /build/ntfs && cd /build/ntfs
      git apply -p1 --verbose /k/no-repair.patch /k/one-owner.patch /k/marked-until-ejected.patch >&2
      C=$(ls -d /build/inputs/clang-r5849* | head -1)
      CC_BIN=$C/bin/clang-22
      [ -x "$CC_BIN" ] || CC_BIN=$C/bin/clang
      export PATH=$C/bin:$PATH LD_LIBRARY_PATH=$C/lib:${LD_LIBRARY_PATH:-}
      make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=$CC_BIN M=/build/ntfs \
        CONFIG_NTFS3_FS=m CONFIG_NTFS3_LZX_XPRESS=y \
        KCFLAGS="-DCONFIG_NTFS_FS=1 -DCONFIG_NTFS3_LZX_XPRESS=1" \
        -j"$(nproc)" modules >&2
      cp ntfs3.ko out.ko
      $C/bin/llvm-strip --strip-debug out.ko
      /build/out/scripts/sign-file sha1 /build/out/certs/signing_key.pem /build/out/certs/signing_key.x509 out.ko
    '
  "$CONTAINER" run --rm --platform linux/amd64 -v "$VOL:/build:ro" gbos-kbuild cat /build/ntfs/out.ko > "$TMP"
fi

# Verify mandatory safety properties before replacing OUT.
modinfo "$TMP" | grep -q '^alias: *fs-ntfs$' || { rm -f "$TMP"; echo "build_ntfs: module has no read-only \"ntfs\" alias" >&2; exit 1; }
grep -aq 'volume is dirty: not opened for writing' "$TMP" || { rm -f "$TMP"; echo "build_ntfs: missing no-repair dirty-volume guard" >&2; exit 1; }
if [ -f "$KSRC_HOST/out/include/config/kernel.release" ]; then
  _want_rel=$(cat "$KSRC_HOST/out/include/config/kernel.release")
  _got_vm=$(modinfo -F vermagic "$TMP")
  case "$_got_vm" in
    "$_want_rel "*) ;;
    *) rm -f "$TMP"; echo "build_ntfs: vermagic mismatch (got '$_got_vm', expected prefix '$_want_rel ')" >&2; exit 1;;
  esac
fi

mkdir -p "$(dirname "$OUT")"
mv "$TMP" "$OUT"
modinfo "$OUT" | grep -E '^(vermagic|depends|sig_key|sig_hashalgo|alias):' || true
sha256sum "$OUT"
