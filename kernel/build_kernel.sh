#!/bin/sh
# Build the gbOS86 kernel: AOSP android17-6.18 + our patches + KernelSU, in the gbos-kbuild
# container, with the sources in the docker volume gbos-ksrc (kernel/fetch_kernel_sources.sh).
#
#   sh kernel/build_kernel.sh [BASE_CONFIG] [JOBS]
#
#   BASE_CONFIG  a kernel .config to start from. Default: the one embedded in the shipped kernel
#                (usb/out/BOOTX64.EFI), extracted with tools/extract_ikconfig.py. The upstream
#                source is Google's recovery kernel config (README "Building from scratch").
#   JOBS         parallel compile jobs (default: nproc)
#
# What it does:
#   1. applies the patches (isa_emu, ashmem, i915 colours, SELinux, Surface, ALC269 quirks, SoundWire) and
#      KernelSU (kernel/kernelsu/apply.sh)
#   2. writes the config (kernel/configure_whl.py --generic), the kernel command line and the
#      initramfs path, then olddefconfig
#   3. builds bzImage + modules
#   4. modules_install -> the stage0 initramfs (kernel/stage0_modules.txt) -> rebuild, so the
#      initramfs is embedded in the kernel
#   5. copies bzImage to usb/out/BOOTX64.EFI, the modules to usb/modules/ and the Bluetooth modules
#      to usb/kmod/
#
# The kernel image is the bootable kernel (BOOTX64.EFI): copy it to both EFI copies on the stick
# (EFI/BOOT/ and GBOS/EFI/BOOT/) and pick "1 Update" to install it on the internal disk.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
JOBS=${2:-$(nproc)}
VOL=${GBOS_KERNEL_VOLUME:-gbos-ksrc}
C=${CLANG_DIR:-/build/inputs/clang-r584948b}
ZEN3=${ZEN3:-0}
AMD_UCODE=${AMD_UCODE:-1}
AMD_UCODE_DIR=${AMD_UCODE_DIR:-/lib/firmware/amd-ucode}
CONTAINER=${CONTAINER:-$(command -v docker || command -v podman || true)}
[ -n "$CONTAINER" ] || { echo "neither docker nor podman is installed" >&2; exit 1; }

# The base config: the one embedded in the shipped kernel, unless one is given.
BASE=${1:-}
W=$(mktemp -d "${TMPDIR:-/tmp}/kcfg.XXXXXX"); trap 'rm -rf "$W"' EXIT
if [ -z "$BASE" ]; then
  BASE=$W/base.config
  python3 "$ROOT/tools/extract_ikconfig.py" "$ROOT/usb/out/BOOTX64.EFI" > "$BASE" \
    || { echo "no base config: pass one, or extract it with tools/extract_ikconfig.py"; exit 1; }
  echo "base config: extracted from $(basename "$ROOT/usb/out/BOOTX64.EFI")"
else
  echo "base config: $BASE"
  cp "$BASE" "$W/base.config"
  BASE=$W/base.config
fi
chmod 755 "$W"
chmod 644 "$BASE"
# Stage AMD early CPU microcode into the temp /cfg bind mount (never committed to git).
if [ "$AMD_UCODE" = 1 ] && [ -f "$AMD_UCODE_DIR/microcode_amd_fam19h.bin" ]; then
  mkdir -p "$W/fw/amd-ucode"
  _uc_list=""
  for _uc in microcode_amd_fam17h.bin microcode_amd_fam19h.bin microcode_amd_fam1ah.bin; do
    if [ -f "$AMD_UCODE_DIR/$_uc" ]; then
      cp "$AMD_UCODE_DIR/$_uc" "$W/fw/amd-ucode/$_uc"
      chmod 644 "$W/fw/amd-ucode/$_uc"
      _uc_list="${_uc_list:+$_uc_list }amd-ucode/$_uc"
    fi
  done
  [ -n "$_uc_list" ] && echo "AMD microcode staged for EXTRA_FIRMWARE: $_uc_list"
fi

"$CONTAINER" run --rm -i --platform linux/amd64 -v "$VOL":/build -v "$ROOT":/host:ro -v "$W":/cfg:z gbos-kbuild bash -s <<EOF
set -e
if [ -x $C/bin/clang-22 ]; then
  CC_BIN=$C/bin/clang-22
elif [ -x $C/bin/clang ]; then
  CC_BIN=$C/bin/clang
else
  echo "missing clang in $C (set CLANG_DIR to an installed toolchain)" >&2; exit 1
fi
echo "toolchain: \$CC_BIN (\$(\$CC_BIN --version | head -n 1))"
export PATH=$C/bin:\$PATH LD_LIBRARY_PATH=$C/lib:\$LD_LIBRARY_PATH
# KernelSU reads its version from its own git checkout; the volume's files are root's, the
# checkout on the host is not, so git would refuse it without this.
git config --global --add safe.directory /build/inputs/KernelSU
mkdir -p /build/out
# Continue the kernel build number ("Linux version ... #N"): the build increments the .version
# file in the build directory, so the number of the kernel that is being replaced goes in.
prev=""
if [ -f /host/usb/out/BOOTX64.EFI ]; then
  prev=\$(grep -a -m1 -o '#[0-9]\+ ' /host/usb/out/BOOTX64.EFI | head -1 | tr -dc '0-9')
  [ -n "\$prev" ] && echo "\$prev" > /build/out/.version && echo "kernel build number: #\$((prev + 1))"
fi
cd /build/src
# Pin the kernel release to "<ver>-gbos-whl": without this, scripts/setlocalversion appends "+" when the tree is a (dirty) git checkout
# and nothing when it is a tarball, so the release (and the module directory the stick needs) depended on how the sources were unpacked.
: > .scmversion
# ... but this kernel's scripts/setlocalversion ignores .scmversion (it prints "+" for any git checkout past the tag): make it stop there.
sed -i 's|^\\tif ! head=\\\$(git rev-parse --verify HEAD 2>/dev/null); then|\\tif test -e "\\\$srctree/.scmversion" \\|\\| ! head=\\\$(git rev-parse --verify HEAD 2>/dev/null); then|' scripts/setlocalversion
grep -q 'srctree/.scmversion' scripts/setlocalversion || { echo "setlocalversion patch did not apply" >&2; exit 1; }

# 1. the patches
export P=/host/kernel/isa_emu_patch
sh \$P/apply.sh
P=/host/kernel/ashmem_shim sh /host/kernel/ashmem_shim/apply.sh
for s in i915_color_pipeline i915_edp_colorspace i915_edp_no_colorspace i915_edp_full_range \\
         i915_ignore_gamma amdgpu_edp_colorspace acp3x_pdm_periods debug_selinux surface_sl7_sam alc269_hp_envy13_aq alc269_infinix_inbook_x3 speakup_say_from_to; do
  sh \$P/\$s.sh > /dev/null
done
python3 \$P/sdw_sl7.py /build/src > /dev/null
python3 \$P/sdw_link_skip.py /build/src > /dev/null
python3 /host/kernel/isa_emu_patch/camera_7320.py /build/src
python3 \$P/bt_fixes.py /build/src
python3 \$P/x509_loader_pad.py /build/src
# Backported stable/upstream/dessert patches (kernel/stable/series)
if [ -f /host/kernel/stable/series ]; then
  mkdir -p .gbos-stable
  while read -r sp; do
    [ -n "\$sp" ] || continue
    if [ -f ".gbos-stable/\$sp" ]; then
      echo "stable: already applied \$sp"
    elif git apply --check -p1 "/host/kernel/stable/\$sp" 2>/dev/null; then
      git apply -p1 "/host/kernel/stable/\$sp"
      : > ".gbos-stable/\$sp"
      echo "stable: applied \$sp"
    elif git apply --reverse --check -p1 "/host/kernel/stable/\$sp" 2>/dev/null; then
      : > ".gbos-stable/\$sp"
      echo "stable: already upstream \$sp"
    else
      echo "stable: FAILED to apply \$sp" >&2
      git apply --check -p1 "/host/kernel/stable/\$sp" >&2
      exit 1
    fi
  done < /host/kernel/stable/series
fi
P=/host/kernel/kernelsu sh /host/kernel/kernelsu/apply.sh | tail -2
P=/host/kernel/surface sh /host/kernel/surface/apply.sh
P=/host/kernel/max98390 sh /host/kernel/max98390/apply.sh

# 2. the config
cp /cfg/base.config /build/out/.config
CFG_FLAGS="--generic"
CMDLINE_VAL="\$(cat /host/kernel/isa_emu_patch/generic_cmdline.txt)"
if [ "$ZEN3" = 1 ]; then
  CFG_FLAGS="--generic --zen3"
  CMDLINE_VAL="\$CMDLINE_VAL nmi_watchdog=0"
fi
python3 /host/kernel/configure_whl.py \$CFG_FLAGS /build/out/.config /build/out/.config.new
cp /build/out/.config.new /build/out/.config
/build/src/scripts/config --file /build/out/.config \\
  --set-str CMDLINE "\$CMDLINE_VAL" \\
  --set-str INITRAMFS_SOURCE ""
if [ -f /cfg/fw/amd-ucode/microcode_amd_fam19h.bin ]; then
  _uc_cfg=""
  for _uc in microcode_amd_fam17h.bin microcode_amd_fam19h.bin microcode_amd_fam1ah.bin; do
    [ -f "/cfg/fw/amd-ucode/\$_uc" ] && _uc_cfg="\${_uc_cfg:+\$_uc_cfg }amd-ucode/\$_uc"
  done
  /build/src/scripts/config --file /build/out/.config \\
    --set-str EXTRA_FIRMWARE "\$_uc_cfg" \\
    --set-str EXTRA_FIRMWARE_DIR "/cfg/fw"
  echo "configured EXTRA_FIRMWARE=\$_uc_cfg"
fi
make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN olddefconfig > /dev/null
if [ -f /cfg/fw/amd-ucode/microcode_amd_fam19h.bin ]; then
  grep -q 'CONFIG_EXTRA_FIRMWARE=".*microcode_amd_fam19h.bin' /build/out/.config || { echo "EXTRA_FIRMWARE microcode assertion failed" >&2; exit 1; }
  echo "AMD microcode config assertion: PASS"
fi
python3 /host/kernel/configure_whl.py --check /build/out/.config
if [ "$ZEN3" = 1 ]; then
  for sym in CONFIG_HZ_1000=y CONFIG_SENSORS_K10TEMP=m CONFIG_DRM_AMDGPU_USERPTR=y CONFIG_LTO_CLANG_THIN=y CONFIG_X86_NATIVE_CPU=y CONFIG_AMD_PMC=m CONFIG_SND_HDA_RECONFIG=y CONFIG_SND_HDA_HWDEP=y CONFIG_SND_SOC_AMD_RENOIR_MACH=m; do
    grep -qx "\$sym" /build/out/.config || { echo "ZEN3 config assertion failed: missing \$sym" >&2; exit 1; }
  done
  for offsym in CONFIG_INIT_ON_ALLOC_DEFAULT_ON CONFIG_KFENCE; do
    ! grep -q "^\$offsym=y" /build/out/.config || { echo "ZEN3 config assertion failed: \$offsym should be off" >&2; exit 1; }
  done
  echo "ZEN3 config assertions: PASS"
fi

# 3. the kernel and the modules (with automatic ThinLTO -> LTO_NONE fallback if needed)
if ! make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN -j$JOBS bzImage modules; then
  if [ "$ZEN3" = 1 ] && grep -qx "CONFIG_LTO_CLANG_THIN=y" /build/out/.config; then
    echo "WARN: ThinLTO build failed; retrying with LTO_NONE (keeping all other Zen 3 options)" >&2
    /build/src/scripts/config --file /build/out/.config -d LTO_CLANG_THIN -e LTO_NONE
    make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN olddefconfig > /dev/null
    make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN -j$JOBS bzImage modules
  else
    exit 1
  fi
fi

# 4. the stage0 initramfs (busybox + init + the modules stage0 loads) and the kernel with it
rm -rf /build/modroot_all
make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN \\
  modules_install INSTALL_MOD_PATH=/build/modroot_all INSTALL_MOD_STRIP=1 > /dev/null
sh /host/kernel/make_stage0_initramfs.sh /build/modroot_all /build/out/gbos_stage0.cpio
/build/src/scripts/config --file /build/out/.config --set-str INITRAMFS_SOURCE /build/out/gbos_stage0.cpio
make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN olddefconfig > /dev/null
[ -n "\$prev" ] && echo "\$prev" > /build/out/.version
make -C /build/src O=/build/out ARCH=x86_64 LLVM=$C/bin/ CC=\$CC_BIN -j$JOBS bzImage
echo "BUILD OK"
EOF

# 5. the results
mkdir -p "$ROOT/usb/out" "$ROOT/usb/kmod"
"$CONTAINER" run --rm -i --platform linux/amd64 -v "$VOL":/build -v "$ROOT":/host gbos-kbuild bash -s <<EOF
set -e
cp /build/out/arch/x86/boot/bzImage /host/usb/out/BOOTX64.EFI
# The module tree goes to usb/modules/lib/modules/<uname -r>/, the layout the release tarball
# has and the one usb/hwdetect.sh expects (it binds gbos/modules/lib/modules over /lib/modules).
rm -rf /host/usb/modules
mkdir -p /host/usb/modules/lib
cp -a /build/modroot_all/lib/modules /host/usb/modules/lib/
rm -f /host/usb/modules/lib/modules/*/build
# usb/hwdetect.sh binds gbos/modules/lib/modules/\$(uname -r): the directory name has to be the running kernel's release.
rel=\$(cat /build/out/include/config/kernel.release)
[ -f /host/usb/modules/lib/modules/\$rel/modules.dep ] || { echo "module tree is not usb/modules/lib/modules/\$rel" >&2; exit 1; }
# Include the kernel and actual module tree so added or changed modules trigger deployment.
sh /host/kernel/module_build_id.sh /host/usb/out/BOOTX64.EFI /host/usb/modules/lib/modules/\$rel > /host/usb/modules/lib/modules/\$rel/gbos-build-id
# In rootless Podman uid 0 inside maps to the host user; only chown when running under real root Docker.
if [ "\$(stat -c %u /host/usb)" != 0 ]; then
  chown -R $(id -u):$(id -g) /host/usb/modules /host/usb/kmod /host/usb/out/BOOTX64.EFI
fi
for m in btusb btintel btrtl; do
  f=\$(find /build/out/drivers/bluetooth -name "\$m.ko" | head -1)
  [ -n "\$f" ] && cp "\$f" /host/usb/kmod/\$m.ko
done
EOF
echo "kernel: usb/out/BOOTX64.EFI ($(wc -c < "$ROOT/usb/out/BOOTX64.EFI" | tr -d " ") bytes)"
echo "modules: $(find "$ROOT/usb/modules" -name '*.ko' | wc -l) in usb/modules/"
echo
echo "Test it:  kernel/isa_emu_test/run_isa_qemu.py usb/out/BOOTX64.EFI   (expects ISA_EMU_TEST_PASS)"
echo "Ship it:  copy usb/out/BOOTX64.EFI to both EFI copies on the stick, then '1 Update'."
