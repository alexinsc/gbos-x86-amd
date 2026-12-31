# SELinux enforcing mode (SELINUX_ENFORCE=1 in gbos.cfg, off by default). Sourced at the end of hook.sh, in stage0.
# Everything here is undone by a restart: the policy is a bind mount and the kernel switch lives in memory.
# Whatever goes wrong before the last line, Android starts in permissive mode as before (SELinux logs, blocks nothing).
#
#   $G/selinux.state        "trying KEY N" from a boot with enforcing on until the next boot; "failed KEY N" after a
#                           boot that did not finish or crashed repeatedly. KEY covers the rules, this script, the
#                           signing certificate, the kernel, and Google's policy: after a failure enforcing stays off
#                           until one of them changes, or SELINUX_ENFORCE is set to 0 for one boot.
#
# Requirements before enabling SELINUX_ENFORCE=1 (NOT shipped yet — enforcing fails closed cleanly until all exist):
#   1. A kernel exposing writable /sys/module/kernel/parameters/gbos_selinux_enforce (or legacy dessert_selinux_enforce).
#      NOTE: kernel 6.18.70 #71 does NOT expose this sysfs parameter yet.
#   2. $G/selinux_enforce.cil containing the gbOS86 CIL policy rules (domains gbos, gbos_app, etc.).
#   3. GBOS_SELINUX_CERT set to the lowercase hex DER certificate of usb/gbos86-updater.apk (extracted from the real
#      signing key with tools/apk_cert.py; do NOT ship a placeholder or upstream Dessert cert).
#
# Coexistence with KernelSU live rules (usb/ksu/sepolicy.rule):
#   This script runs in stage0 before switch_root and bind-mounts a compiled precompiled_sepolicy.
#   usb/ksu/sepolicy.rule is applied later during `on post-fs-data` by `ksud sepolicy apply` when GBOS_SEPOLICY=1
#   (default in hook.sh) to quiet permissive AVC storms. When turning on SELINUX_ENFORCE=1 after rebuilding the kernel
#   and authoring selinux_enforce.cil, either verify ksud's live rules do not conflict with gbos.cil or set
#   GBOS_SEPOLICY=0 once all required rules are consolidated into selinux_enforce.cil.
GBOS_SELINUX_CERT=${GBOS_SELINUX_CERT:-}

gbos_selinux_key() { # $1 = Android root
  { cat "$G/selinux_enforce.cil" "$G/selinux_enforce.sh" "$1"/system/etc/selinux/plat_sepolicy_and_mapping.sha256 "$1"/vendor/etc/selinux/precompiled_sepolicy 2>/dev/null
    printf '%s\n' "${GBOS_SELINUX_CERT:-}"
    uname -rv; } | sha256sum | cut -c1-16
}

gbos_selinux_compile() { # $1 = Android root, $2 = output, in /dev; Google's own compiler, the way init calls it
  _v=$(sed -n '1{s/[^0-9]//g;p;}' "$1/vendor/etc/selinux/plat_sepolicy_vers.txt")
  [ -n "$_v" ] || { echo "no plat_sepolicy_vers.txt"; return 1; }
  set -- "$1" "$2" /system/etc/selinux/plat_sepolicy.cil "/system/etc/selinux/mapping/$_v.cil" /vendor/etc/selinux/plat_pub_versioned.cil /vendor/etc/selinux/vendor_sepolicy.cil
  for _f in "$3" "$4" "$5" "$6"; do [ -f "$1$_f" ] || { echo "missing $_f"; return 1; }; done
  for _f in "/system/etc/selinux/mapping/$_v.compat.cil" "/system/etc/selinux/plat_sepolicy_genfs_$(tr -dc 0-9 < "$1/vendor/etc/selinux/genfs_labels_version.txt" 2>/dev/null).cil" /system_ext/etc/selinux/system_ext_sepolicy.cil \
            "/system_ext/etc/selinux/mapping/$_v.cil" "/system_ext/etc/selinux/mapping/$_v.compat.cil" /product/etc/selinux/product_sepolicy.cil \
            "/product/etc/selinux/mapping/$_v.cil" /odm/etc/selinux/odm_sepolicy.cil; do
    [ -f "$1$_f" ] && set -- "$@" "$_f"
  done
  _root=$1; _out=$2; shift 2
  # The compiler writes to /dev: Android's own is an empty read-only folder until switch_root, so lend it ours.
  mount --bind /dev "$_root/dev" || { echo "cannot lend /dev"; return 1; }
  LD_LIBRARY_PATH=/system/lib64/bootstrap:/system/lib64 chroot "$_root" /system/bin/bootstrap/linker64 /system/bin/secilc -m -M true -G -N \
    -c 30 -o "$_out" -f /dev/null "$@" /dev/.gbos-selinux/gbos.cil 2>&1 | tail -5
  umount "$_root/dev" || umount -l "$_root/dev"
  [ -s "$_out" ]
}

gbos_selinux_enforce() { # $1 = Android root
  _st=$G/selinux.state
  _p=${GBOS_ENFORCE_PARAM:-/sys/module/kernel/parameters/gbos_selinux_enforce}
  if [ -z "${GBOS_ENFORCE_PARAM:-}" ] && [ ! -w "$_p" ] && [ -w /sys/module/kernel/parameters/dessert_selinux_enforce ]; then
    _p=/sys/module/kernel/parameters/dessert_selinux_enforce
  fi
  if [ "${SELINUX_ENFORCE:-0}" != 1 ]; then [ ! -f "$_st" ] || rm -f "$_st"; return 0; fi
  if [ ! -w "$_p" ]; then log "hook: selinux: enforcing NOT on: this kernel does not expose gbos_selinux_enforce"; return 0; fi
  # Running from the stick: /data is in memory and its folders have no labels, so apps would be refused their own files.
  if [ "${FROM:-nvme}" != nvme ]; then log "hook: selinux: enforcing NOT on: not an installed system"; return 0; fi
  if [ ! -f "$G/selinux_enforce.cil" ]; then log "hook: selinux: enforcing NOT on: selinux_enforce.cil missing"; return 0; fi
  if [ -z "${GBOS_SELINUX_CERT:-}" ]; then log "hook: selinux: enforcing NOT on: GBOS_SELINUX_CERT not set"; return 0; fi
  if [ -f "$G/update/state" ]; then log "hook: selinux: enforcing NOT on for this boot: an update is being tried"; return 0; fi
  _key=$(gbos_selinux_key "$1"); read -r _s _k _n 2>/dev/null < "$_st" || _s=
  # If the previous boot with enforcing enabled still has its log folder and never reached boot_completed,
  # or core Android processes crashed twice or more, treat it as failed and stay permissive until key/config changes.
  if [ "$_s" = trying ] && [ -d "$G/logs/boot-$_n" ]; then
    _c=$(cat "$G/logs/boot-$_n"/crash.txt* 2>/dev/null | grep -acE '>>> (system_server|zygote64|surfaceflinger) <<<|FATAL EXCEPTION IN SYSTEM PROCESS' || true)
    if [ ! -f "$G/logs/boot-$_n/boot-completed" ] || [ "${_c:-0}" -ge 2 ]; then _s=failed; echo "failed $_k $_n" > "$_st"; sync; fi
  fi
  if [ "$_s" = failed ] && [ "$_k" = "$_key" ]; then
    log "hook: selinux: enforcing NOT on: previous boot with it on (boot-$_n) did not finish or kept crashing; set SELINUX_ENFORCE=0 for one boot to retry"; return 0
  fi
  _d=/dev/.gbos-selinux; mkdir -p "$_d" && cp "$G/selinux_enforce.cil" "$_d/gbos.cil" || { log "hook: selinux: enforcing NOT on: no work folder"; return 0; }
  if ! _o=$(gbos_selinux_compile "$1" "$_d/policy"); then
    log "hook: selinux: enforcing NOT on: the policy did not compile: $(printf '%s' "$_o" | tr '\n' ' ' | cut -c1-300)"; rm -rf "$_d"; return 0
  fi
  mkdir -p /tmp/selinux && mv "$_d/policy" /tmp/selinux/policy; rm -rf "$_d"
  _i=$1/system/etc/init; _e=$1/system/etc/selinux
  if ! _o=$(gbos_selinux_files "$1" 2>&1); then
    log "hook: selinux: enforcing NOT on: could not put the files in place: $(printf '%s' "$_o" | tr '\n' ' ' | cut -c1-200)"
    # All or nothing: Google's policy knows none of our domains, so nothing may keep naming them.
    for _f in "$1/vendor/etc/selinux/precompiled_sepolicy" "$_e/plat_seapp_contexts" "$_e/plat_mac_permissions.xml"; do
      if grep -q " $_f " /proc/mounts; then umount "$_f"; fi
    done
    rm -f "$_i/gbos_selinux.rc"; [ ! -s /tmp/selinux/gbos.rc ] || cat /tmp/selinux/gbos.rc > "$_i/gbos.rc"
    return 0
  fi
  # Not part of gbos.rc: single exec lines in Google's own init files (bind mounts hook.sh made). One that stays as it is only runs blocked.
  for _f in $(grep -rl 'u:r:shell:s0.*/postinstall/' "$_i" "$1/vendor/etc/init" 2>/dev/null); do
    sed '/\/postinstall\//s/u:r:shell:s0/u:r:gbos:s0/' "$_f" > /tmp/selinux/rc && cat /tmp/selinux/rc > "$_f" || log "hook: selinux: $_f keeps the shell label"
  done
  echo "trying $_key $N" > "$_st"; sync
  if echo 1 > "$_p" 2>/dev/null && [ "$(cat "$_p")" = 1 ]; then log "hook: selinux: enforcing ON (policy $(wc -c < /tmp/selinux/policy) bytes, key $_key)"
  else rm -f "$_st"; log "hook: selinux: enforcing NOT on: the kernel refused (our policy is loaded, it only logs)"; fi
}

gbos_selinux_files() { # $1 = Android root; the policy, the domains of gbOS86's services and updater app, and device labels
  _t=/tmp/selinux
  [ -n "${GBOS_SELINUX_CERT:-}" ] || { echo "GBOS_SELINUX_CERT empty"; return 1; }
  cp "$_i/gbos.rc" $_t/gbos.rc && sed 's/u:r:shell:s0/u:r:gbos:s0/' $_t/gbos.rc > $_t/rc || return 1
  # Updater in its own app domain (selinux_enforce.cil): without it, it could not reach the updater service.
  # Android refuses its whole app list, and does not start, when a line names an app without the seinfo its signature gives it.
  sed "s#<policy>#&<signer signature=\"$GBOS_SELINUX_CERT\"><seinfo value=\"gbos\"/></signer>#" "$_e/plat_mac_permissions.xml" > $_t/mac || return 1
  grep -q 'seinfo value="gbos"' $_t/mac || { echo "no <policy> in plat_mac_permissions.xml"; return 1; }
  { cat "$_e/plat_seapp_contexts"
    echo "user=_app seinfo=gbos isPrivApp=false name=org.gbos86.updater domain=gbos_app type=app_data_file levelFrom=all"
  } > $_t/seapp || return 1
  chmod 644 $_t/mac $_t/seapp $_t/policy
  mount --bind $_t/policy "$1/vendor/etc/selinux/precompiled_sepolicy" && mount --bind $_t/seapp "$_e/plat_seapp_contexts" \
    && mount --bind $_t/mac "$_e/plat_mac_permissions.xml" || return 1
  cat $_t/rc > "$_i/gbos.rc" && printf 'on early-init\n    restorecon_recursive /dev\n' > "$_i/gbos_selinux.rc"
}
