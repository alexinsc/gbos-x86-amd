#!/bin/sh
# Boot param gbos_permissive keeps SELinux permissive (ignores setenforce 1).
# One-way sysfs switch /sys/module/kernel/parameters/gbos_selinux_enforce (adapted from
# Stark869/project-dessert-x86 kernel/small_changes.py) lets stage0 (usb/selinux_enforce.sh)
# re-enable enforcing mode before SELinux policy is loaded; locked once initialized. Idempotent.
set -e
F=/build/src/security/selinux/selinuxfs.c
grep -q gbos_selinux_enforce "$F" && exit 0

if ! grep -q '#include <linux/moduleparam.h>' "$F"; then
  sed -i '/^#include <linux\/ctype.h>$/a #include <linux/moduleparam.h>' "$F"
fi

if ! grep -q 'gbos_permissive' "$F"; then
  sed -i '/^static ssize_t sel_write_enforce(struct file \*file, const char __user \*buf,$/i \
static bool gbos_permissive;\
static int __init gbos_permissive_setup(char *s) { gbos_permissive = true; return 1; }\
__setup("gbos_permissive", gbos_permissive_setup);\
' "$F"
  sed -i 's/^\tnew_value = !!scan_value;$/\tnew_value = !!scan_value;\n\tif (gbos_permissive \&\& new_value) {\n\t\tpr_warn_once("SELinux: gbos_permissive: ignoring setenforce 1\\n");\n\t\tnew_value = 0;\n\t}/' "$F"
fi

sed -i '/^__setup("gbos_permissive", gbos_permissive_setup);$/a \
\
static int gbos_enforce_set(const char *val, const struct kernel_param *kp)\
{\
\tbool enforce;\
\tint err = kstrtobool(val, &enforce);\
\n\tif (err)\
\t\treturn err;\
\t/* one way only, and only between the start of user space and the loading of the policy */\
\tif (!enforce || system_state != SYSTEM_RUNNING || selinux_initialized())\
\t\treturn -EPERM;\
\tgbos_permissive = false;\
\treturn 0;\
}\
\
static int gbos_enforce_get(char *buf, const struct kernel_param *kp)\
{\
\treturn sysfs_emit(buf, "%d\\n", !gbos_permissive);\
}\
\
static const struct kernel_param_ops gbos_enforce_ops = {\
\t.set = gbos_enforce_set,\
\t.get = gbos_enforce_get,\
};\
__core_param_cb(gbos_selinux_enforce, &gbos_enforce_ops, NULL, 0600);' "$F"

grep -q '__core_param_cb(gbos_selinux_enforce,' "$F" || { echo "debug_selinux: gbos_selinux_enforce patch failed" >&2; exit 1; }
grep -q 'gbos_permissive_setup' "$F" || { echo "debug_selinux: gbos_permissive_setup missing" >&2; exit 1; }
grep -n -A4 'new_value = !!scan_value' "$F"
grep -n 'gbos_selinux_enforce' "$F"
