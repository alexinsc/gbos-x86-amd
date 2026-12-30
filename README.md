# gbos-x86-amd

**Googlebook OS (`lapis`, Android 17 Desktop build `17068098`) tuned for AMD Ryzen / Zen 3 x86_64 laptops.**

![Googlebook OS](https://img.shields.io/badge/Googlebook_OS-17068098-4285F4?logo=android&logoColor=white)
![Kernel](https://img.shields.io/badge/Kernel-6.18.70--gbos--whl_%2371-FCC624?logo=linux&logoColor=black)
![Mesa](https://img.shields.io/badge/Mesa-26.3.3-red)
![Release](https://img.shields.io/badge/Release-amd--r1-2ea44f)
![Upstream](https://img.shields.io/badge/Fork_of-linuxkid473%2Fgbos--x86-181717?logo=github)

> [!IMPORTANT]
> No full Google OS image is stored in this repository — `./build.sh` streams only the partitions it needs from Google's official recovery download. As in upstream `gbos-x86`, `usb/patched/` and `usb/libkm_compat.so` contain modified copies of Google's proprietary libraries required by the build; Google's terms apply to them. `gbos-x86-amd` is an independent community fork, not affiliated with or endorsed by Google.

---

## What's New in This Fork

| Area | Details |
| :--- | :--- |
| **Kernel `6.18.70-gbos-whl #71`** | Upgraded to `android17-6.18-lts` (`9a2b741e39`), built with **Zen 3 ThinLTO** (`ZEN3=1`) and **KernelSU `v3.3.2`**. Includes `asus-wmi` S3 hotkey fixes and `drm/dp_mst` dock hub retry fixes. |
| **Mesa `26.3.3` + `libdrm 2.4.134`** | Rebuilt both `vulkan.radv.so` (RADV Vulkan HAL) and `radeonsi_drv_video.so` (VA-API `1.22.0`, encode + decode + VideoProc) with `-march=znver3`, `LTO=0` (matching Mesa 26.3.3 upstream policy), deferred swapchain binding, YV12 import fix, `queueCount=2` per-queue `hw_ctx`, BT.2020/BT.709/BT.601 YCbCr fallback, and decode dimension sync. |
| **AMD Display & Video** | GFX9 tiled gralloc backend (`AMD_TILING=1`, `NV12`/`P010` scanout + VCN flags), HWC3 HDR & dock-reconnect `CleanupPriorFrameResources` crash fix, and `c2-cros-codecs` seccomp allowlist additions (`clock_nanosleep`, `mkdirat`). |
| **Open Thermal HAL** | `thermal/` extended with `/sys/class/hwmon` support (`k10temp`, `amdgpu`, `mt7921_phy0`, `nvme`) so CPU/GPU/NVMe temperatures report natively in Android. |
| **Open Charge-Control HAL** | New `charge-control/` implementing `IDesktopPowerChargeControl` AIDL (opt-in `CHARGE_CONTROL_HAL=1`) to toggle battery charging optimization (80% cap) from Android Settings on laptops exposing `charge_control_end_threshold`. |
| **Audio & Peripherals** | ACP3x DMIC capture period fix (`2..8` periods, `1024..8192 B`), optional laptop speaker DSP profiles (`SPEAKER_PROFILE`), MediaTek MT7921 Wi-Fi/BT fixes (`disable_clc=1`), USB dock Ethernet preload (`r8152`, `r8153_ecm`, `ax88179`, `asix`), and `/dev/input` rebuild for first-connect USB/BT mouse & keyboard detection. |
| **Stability & Power** | Stage0 `/tmp` + BusyBox `ash` redirect fix (prevents init panic), `/dev/zram0` node creation fix when coldplug is skipped, ASUS EC `platform_profile` sync with Android power modes, opt-in `DEVICE_POWER_SAVING=1` (excludes webcam, MT7921, and docks), Phone Hub App Cast notification-tap crash fix, and trimmed KernelSU `sepolicy.rule`. |
| **Fedora / Podman Support** | `kernel/build_kernel.sh` and `tools/radv-android/build*.sh` auto-detect `docker` or `podman`, apply SELinux `:z` bind mounts, handle `localhost/` image names, and accept `JOBS=` to bound memory usage. |

---

## Tested Hardware & Compatibility

### Primary Hardware Profile
- **Laptop:** ASUS VivoBook M3402QA
- **CPU / GPU:** AMD Ryzen 7 5800HS (Zen 3) / Radeon Vega 8 (GFX9, DCN 2.1)
- **Display:** 2880×1800 @ 90 Hz OLED + external 60 Hz monitor over Dell Dock WD19S
- **Wireless / Audio:** MediaTek MT7921 (`13d3:3563`, Wi-Fi 6 + BT), Realtek ALC294 + AMD ACP3x DMIC
- **Dock:** Dell Dock WD19S (Realtek RTL8153 USB Ethernet `0bda:8153`)

### Other AMD Laptops
- **Zen 3 APUs** (Cezanne, Barcelo, Lucienne, Renoir — e.g. Ryzen 5 7530U IdeaPad Slim 5) can use the prebuilt `amd-r1` release binaries directly. `DEVICE_MODEL` is left unset by default so no laptop-specific identity is hardcoded.
- **Older or non-Zen 3 x86_64 CPUs** should rebuild locally with `ZEN3=0` (`kernel/build_kernel.sh`) and `MARCH=` (`tools/radv-android/build.sh`).

### Status Matrix

| Feature | Status | Notes |
| :--- | :---: | :--- |
| Boot, NVMe dual-boot, ZRAM swap | Working | Clean boot on `6.18.70-gbos-whl #71` + GRUB `#70` backup option |
| GPU acceleration (RADV, Mesa `26.3.3`) | Working | `GPU_VULKAN=auto`; opt-in `AMD_TILING=1`, `RADV_VULKAN_UI=1`, `HDR_DISPLAY=1` |
| Hardware video decode/encode (`radeonsi` VA-API) | Working | Opt-in `AMD_VAAPI=1` |
| Wi-Fi & Bluetooth (MT7921) | Working | `MODOPTS="mt7921_common.disable_clc=1"` enabled by default |
| Wired dock Ethernet (Dell WD19S / RTL8153) | Working | Preloaded via `hwdetect.sh` (`r8152`, `r8153_ecm`, `ax88179`, `asix`) |
| Speakers & internal DMIC mic (ALC294 + ACP3x) | Working | Optional speaker EQ via `SPEAKER_PROFILE` |
| Thermal sensors & 80% charge limit | Working | `THERMAL_HAL=1` (default), `CHARGE_CONTROL_HAL=1` (opt-in) |
| Phone Hub notifications & Quick Share | Working | Includes App Cast notification-tap crash fix |
| On-device AI / strict Play Integrity | Limited | Google servers require hardware key attestation unavailable on non-Google laptops |
| FocalTech fingerprint reader (`2808:a658`) | Unsupported | Deauthorized cleanly at boot to avoid USB reset storms |
| SELinux enforcing mode | Permissive | Policy rules trimmed in `usb/ksu/sepolicy.rule`; enforcing opt-in planned |

---

## Quick Start

### Prerequisites
- Linux (including **Fedora with Podman + SELinux enforcing**) or macOS
- **Docker** or **Podman** running
- `python3`, `curl`, and ~**35 GB** free disk space

### Clone & Build

```sh
git clone https://github.com/alexinsc/gbos-x86-amd && cd gbos-x86-amd
./build.sh
```

Common modes:

```sh
./build.sh --auto                        # Auto-detect host hardware and build a tailored image
./build.sh --standard                    # Live USB installer (MODE=ask)
./build.sh --looper --data-size 64       # Persistent portable USB image (64 GB sparse /data)
./build.sh --dualboot --target /dev/nvme0n1  # Install alongside existing OS
./build.sh --dry-run                     # Preview downloads and build steps without modifying anything
```

`./build.sh` automatically downloads and SHA-256 verifies:
1. Google's official `lapis` recovery partitions (`17068098`, streamed — the 19 GB disk image inside is never unpacked).
2. This fork's [`amd-r1` release assets](https://github.com/alexinsc/gbos-x86-amd/releases/tag/amd-r1):
   - `gbos86-modules-6.18.70-gbos-whl-r1.tar.xz` (`6.18.70-gbos-whl #71` modules)
   - `gbos86-radv-mesa-26.3.3-znver3.tar.xz` (Mesa `26.3.3` `vulkan.radv.so`, `znver3`)
   - `gbos_thermal_hal` (open thermal HAL with AMD `hwmon` support)
3. Shared runtime dependencies (`busybox`, firmware, KernelSU `v3.3.1` userspace/APK, SwiftShader fallback, Updater APK).

### Flash to USB

```sh
sudo dd if=dist/gbOS86-*.img of=/dev/sdX bs=4M status=progress conv=fsync
```

Disable **Secure Boot** in UEFI/BIOS and boot from the USB drive (or GRUB entry for dual-boot).

---

## AMD & Tuning Options (`usb/gbos.cfg`)

Edit `gbos/gbos.cfg` on the boot partition (`GBOSSYS` or USB stick) to toggle features without rebuilding:

| Option | Default | Description |
| :--- | :---: | :--- |
| `GPU_VULKAN` | `auto` | Uses `radv` on AMD GPUs when `vulkan.radv.so` is present; falls back to `swiftshader` |
| `AMD_VAAPI` | `0` | Bind Mesa `radeonsi_drv_video.so` for VCN hardware decode/encode/VideoProc |
| `AMD_TILING` | `0` | Enable AMD GFX9 `64K_S_X` tiled gralloc backend plugin |
| `HDR_DISPLAY` | `0` | Opt-in 10-bit Wide Color / HDR10 OLED path with `hwc3-service.drm.hdr` |
| `RADV_VULKAN_UI` | `0` | Native Vulkan HWUI + SkiaVK (uses `queueCount=2` in patched RADV) |
| `AMD_HW_OVERLAYS` | `0` | Enable AMD DCN hardware overlay planes |
| `RADV_CPU_BALANCED` | `0` | Switch `amd-pstate-epp` from performance to balanced under RADV |
| `THERMAL_HAL` | `1` | Open thermal HAL (`k10temp`, `amdgpu`, `mt7921_phy0`, `nvme` hwmon) |
| `CHARGE_CONTROL_HAL` | unset (`0`) | Open `IDesktopPowerChargeControl` AIDL HAL (80% charge limit toggle) |
| `SPEAKER_PROFILE` | `off` | Laptop speaker EQ preset: `off`, `flat`, `balanced`, `bass`, `vocal`, `movie`, `music` |
| `DEVICE_POWER_SAVING` | unset (`0`) | Opt-in runtime PM (hard-excludes UVC webcam, MT7921, and USB docks) |
| `ZRAM` | unset | Compressed swap size (e.g. `1` = half RAM, `75%`) |
| `PERF_TUNING` | unset (`0`) | Larger HWUI GPU caches, parallel `dex2oat`, disables `myasus` stub |
| `NVME_TUNE` | unset (`0`) | Set NVMe scheduler to `none` and tune `read_ahead_kb` |
| `ISA_HOT_PATCHES` | unset (`0`) | Bind patched `libhwui.so`, `libc.so`, and `linker64` for hot AVX-VNNI/GFNI traps |
| `CAM_UVC_FAST` | unset (`0`) | Disable USB autosuspend on `uvcvideo` webcams for faster startup |
| `WIFI_COUNTRY` | unset | Regulatory domain (e.g. `FR`, `US`) |
| `DEVICE_MODEL` | unset | Empty = stock Googlebook name; `auto` = DMI vendor/product; or custom string |
| `DEBUG_LOGS` | `0` | Enable full rotating `logcat.txt` and extended boot diagnostics |

---

## Building Components from Source

All build scripts automatically pick `docker` or `podman` (with SELinux `:z` mounts on Fedora).

```sh
# 1. Kernel (6.18.70-gbos-whl + KernelSU v3.3.2)
sh kernel/fetch_kernel_sources.sh
ZEN3=1 sh kernel/build_kernel.sh "" 12          # Use ZEN3=0 for generic x86_64

# 2. Mesa 26.3.3 RADV (Vulkan HAL) — keep LTO=0 (Mesa 26.3.3 rejects LTO upstream)
MARCH=znver3 LTO=0 KEEP_BUILD=0 JOBS=10 sh tools/radv-android/build.sh
cp build/radv/vulkan.radv.so usb/patched/vulkan.radv.so

# 3. Mesa 26.3.3 radeonsi (VA-API 1.22.0) — run sequentially after step 2
LTO=0 KEEP_BUILD=0 JOBS=10 sh tools/radv-android/build_vaapi.sh
cp build/vaapi/radeonsi_drv_video.so usb/patched/radeonsi_drv_video.so

# 4. Package RADV for GitHub releases
sh tools/package_radv.sh usb/patched/vulkan.radv.so dist/gbos86-radv.tar.xz

# 5. Open HALs (Android NDK)
sh thermal/build.sh
sh charge-control/build.sh
```

---

## Repository Layout & Docs

| Path | Contents |
| :--- | :--- |
| [build.sh](build.sh) | One-command builder (downloads Google `lapis` + `amd-r1` assets, builds USB/dual-boot images) |
| [kernel/](kernel/) | `6.18.70-gbos-whl` build script, Zen 3 config, `isa_emu`, ACP3x & stability patches, KernelSU |
| [tools/radv-android/](tools/radv-android/) | Mesa `26.3.3` RADV & `radeonsi` VA-API Android build scripts + `patch_mesa.py` |
| [tools/amdgpu-gralloc/](tools/amdgpu-gralloc/) | AMD GFX9 tiled minigbm backend plugin |
| [thermal/](thermal/) | Open thermal HAL (`hwmon` support for AMD APUs) |
| [charge-control/](charge-control/) | Open `IDesktopPowerChargeControl` AIDL HAL |
| [usb/](usb/) | `hook.sh`, `hwdetect.sh`, `optimize.sh`, `gbos.cfg`, `ksu/sepolicy.rule`, audio DSP profiles |
| [updater-app/](updater-app/) | Android Updater / Boot Options companion app |
| [porting.md](porting.md) | Guide for porting gbOS86 to newer Googlebook OS builds |
| [docs/system-update.md](docs/system-update.md) | Over-the-air update system design |
| [CHANGELOG.md](CHANGELOG.md) · [HANDOFF.md](HANDOFF.md) | Upstream changelog and engineering log |

---

## Credits, Licenses & AI Disclosure

- **Upstream project:** Forked from [`linuxkid473/gbos-x86`](https://github.com/linuxkid473/gbos-x86) with full commit history preserved.
  - Community site: https://gbos86.com · Discord: https://discord.gg/h9AD9fSnDT
- **Additional credits:** Selected fixes ported from [`Stark869/project-dessert-x86`](https://github.com/Stark869/project-dessert-x86) (App Cast notification-tap fix, opt-in `DEVICE_POWER_SAVING`, speaker DSP profiles, HWC3 dock-reconnect fix, VA-API seccomp syscalls).
- **Open-source components built from source:**
  - Linux kernel `6.18.70-gbos-whl` & KernelSU `v3.3.2` — **GPLv2** (sources fetched & patched via `kernel/`)
  - Mesa `26.3.3` & `libdrm 2.4.134` — **MIT** (patches & build scripts in `tools/radv-android/`)
- **AI-assisted development:** The patches, kernel/Mesa upgrades, and boot-log audits introduced in this fork (`vivobook-m3402qa`) were developed with AI assistance and verified directly on ASUS VivoBook M3402QA hardware.
