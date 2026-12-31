#!/bin/sh
set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
HOOK=${HOOK:-$SCRIPT_DIR/../usb/hook.sh}
T=$(mktemp -d /tmp/tgpu.XXXXXX); trap 'rm -rf "$T"' EXIT

sed -n '/^# --- software rendering for GPUs/,/^# --- end software rendering ---/p' "$HOOK" > "$T/gpu.sh"
sed -n '/^# --- terminal GPU acceleration ---/,/^# --- end terminal GPU acceleration ---/p' "$HOOK" > "$T/tgpu.sh"
[ -s "$T/gpu.sh" ] && [ -s "$T/tgpu.sh" ] || { echo "FAIL: missing marker blocks"; exit 1; }

log() { echo "$*" >> "$T/log"; }
sleep() { :; }
mount() { return 0; }
dmesg() { :; }

WANT_VK=5c687450523ea9ed9e8d4d9cc98ef4fef6c8d592d46db4bf425ad571dc6f7c73
sha256sum() {
  case "$1" in
    */vulkan.intel.so) echo "${FAKE_VK_SHA:-$WANT_VK}  $1" ;;
    *) command sha256sum "$@" ;;
  esac
}

. "$T/gpu.sh"
. "$T/tgpu.sh"

# Create a character device node (or symlink /dev/null when running unprivileged without CAP_MKNOD)
mkcdev() { mknod -m 0666 "$1" c "$2" "$3" 2>/dev/null || ln -sf /dev/null "$1"; }

# Override [ -c ... ] helper checks via real char devs in /tmp (or /dev/null symlink if unprivileged)
fails=0; n=0
setup_env() {
  rm -rf "$T/sys" "$T/dev" "$T/new" "$T/gbos" "$T/log"
  mkdir -p "$T/sys/class/drm" "$T/sys/bus/pci/devices" "$T/drivers" "$T/dev/dri" \
           "$T/new/vendor/overlay" "$T/new/vendor/lib64/hw" "$T/new/system/lib64" \
           "$T/new/system/apex/com.google.android.virt.apex" "$T/gbos/display"
  : > "$T/new/system/lib64/libvulkan.so"
  : > "$T/new/vendor/lib64/hw/vulkan.intel.so"
  echo "dummy-apk" > "$T/gbos/display/gbos-terminal-gfxstream.apk"
  mkcdev "$T/dev/kvm" 10 232
  mkcdev "$T/dev/udmabuf" 10 125
}

add_drm() { # card render drv vendor devid
  _c=$1; _r=$2; _drv=$3; _ven=$4; _dev=$5
  mkdir -p "$T/drivers/$_drv" "$T/sys/bus/pci/devices/0000:00:02.0"
  echo "$_ven" > "$T/sys/bus/pci/devices/0000:00:02.0/vendor"
  echo "0x030000" > "$T/sys/bus/pci/devices/0000:00:02.0/class"
  echo "$_dev" > "$T/sys/bus/pci/devices/0000:00:02.0/device"
  ln -s "$T/drivers/$_drv" "$T/sys/bus/pci/devices/0000:00:02.0/driver"
  mkdir -p "$T/sys/class/drm/$_c"
  ln -s "$T/sys/bus/pci/devices/0000:00:02.0" "$T/sys/class/drm/$_c/device"
  mkcdev "$T/dev/dri/$_c" 226 0
  if [ -n "$_r" ]; then
    mkdir -p "$T/sys/class/drm/$_r"
    ln -s "$T/sys/bus/pci/devices/0000:00:02.0" "$T/sys/class/drm/$_r/device"
    echo "226:128" > "$T/sys/class/drm/$_r/dev"
    mkcdev "$T/dev/dri/$_r" 226 128
  fi
}

run_case() { # name expected_rc
  n=$((n+1))
  SYSFS=$T/sys DEV_DRI=$T/dev/dri DEV_KVM=$T/dev/kvm DEV_UDMABUF=$T/dev/udmabuf NEWROOT=$T/new G=$T/gbos
  export SYSFS DEV_DRI DEV_KVM DEV_UDMABUF NEWROOT G
  gbos_terminal_gpu_select
  _rc=$?
  _staged=0; [ -f "$T/new/vendor/overlay/gbos-terminal-gfxstream.apk" ] && _staged=1
  _want_staged=0; [ "$2" = 0 ] && _want_staged=1
  if [ "$_rc" = "$2" ] && [ "$_staged" = "$_want_staged" ]; then
    echo "ok   $1 -> rc=$_rc staged=$_staged ($(tail -n1 "$T/log"))"
  else
    echo "FAIL $1 -> rc=$_rc (want $2) staged=$_staged (want $_want_staged)"
    cat "$T/log"
    fails=$((fails+1))
  fi
}

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto; unset FAKE_VK_SHA
run_case "Dell Vostro 3400 (8086:9a78 i915)" 0

setup_env; add_drm card0 renderD128 xe 0x8086 0x9a78; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Intel xe Gen12+" 0

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; GPU_SW=1; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Software rendering active (GPU_SW=1)" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; GPU_SW=0; GPU_SOFTWARE=1; TERMINAL_GPU=auto
run_case "Forced GPU_SOFTWARE=1" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=0
run_case "Disabled via TERMINAL_GPU=0" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x1616; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Intel Broadwell Gen 8 (legacy)" 1

setup_env; add_drm card0 renderD128 amdgpu 0x1002 0x1638; GPU_SW=1; GPU_VK=radv; GPU_SOFTWARE=auto; TERMINAL_GPU=auto; FAKE_VK_SHA=radv-bound-not-intel
run_case "AMD amdgpu with RADV active (GPU_SW=1, GPU_VK=radv)" 0
unset FAKE_VK_SHA

setup_env; add_drm card0 renderD128 amdgpu 0x1002 0x1638; GPU_SW=1; GPU_VK=swiftshader; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "AMD amdgpu with SwiftShader (blocked)" 1

setup_env; add_drm card0 renderD128 amdgpu 0x1002 0x1638; GPU_SW=0; unset GPU_VK; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "AMD amdgpu (no Intel Vulkan, RADV inactive)" 1

setup_env; add_drm card0 "" simpledrm 0x1234 0x1111; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "QEMU simpledrm / no render node" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; rm -f "$T/dev/kvm"; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Missing /dev/kvm" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; rm -f "$T/dev/udmabuf"; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Missing /dev/udmabuf" 1

setup_env; add_drm card0 renderD128 i915 0x8086 0x9a78; FAKE_VK_SHA=deadbeef; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Unverified/replaced vulkan.intel.so" 1
unset FAKE_VK_SHA

setup_env; add_drm card0 "" vkms 0x0000 0x0000; : > "$T/new/vendor/overlay/gbos-terminal-gfxstream.apk"; GPU_SW=0; GPU_SOFTWARE=auto; TERMINAL_GPU=auto
run_case "Stale overlay cleanup on failure" 1

[ "$fails" = 0 ] && echo "TERMINAL_GPU_TEST_PASS ($n checks)" || { echo "$fails FAILED"; exit 1; }