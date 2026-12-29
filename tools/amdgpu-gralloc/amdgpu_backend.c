/*
 * AMD GFX9 (Cezanne DCN 2.1, PCI 1002:1638) GPU-tiled minigbm backend plugin for gbOS86.
 *
 * Loaded via DT_NEEDED (SONAME libigdgmm_android.so, bind-mounted over unused Intel
 * /vendor/lib64/libigdgmm_android.so) by libminigbm_gralloc.amdgpu.tiled.so.
 *
 * Preserves 100% of Google's Android 17 C++ cros_gralloc_driver / cros_gralloc_buffer /
 * AIDL / libc++ ABI while hooking backend_komeda (renamed "amdgpu") to allocate:
 *   - Non-DCC GFX9 64K_S_X GPU-tiled VRAM|GTT buffers via Mesa's AddrLib (libaddrlib.a +
 *     libamd_common.a) + DRM_IOCTL_AMDGPU_GEM_CREATE + DRM_IOCTL_AMDGPU_GEM_METADATA for
 *     GPU-only RGB/HDR surfaces (RENDERING|TEXTURE|SCANOUT, no SW_*, no LINEAR, no CURSOR).
 *   - Linear dumb buffers (preserving #18 YV12 512px alignment, native AB24, and HDR
 *     AB30/XB30/AR30/XR30/AB4H/P010 formats) for CPU-mapped, cursor, small (<64px), YUV,
 *     and video-codec surfaces.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <android/log.h>
#include <drm.h>
#include <drm_fourcc.h>
#include <amdgpu.h>
#include <amdgpu_drm.h>
#include <xf86drm.h>

#include "ac_gpu_info.h"
struct drm_amdgpu_info_uq_metadata;
#include "ac_linux_drm.h"
#include "ac_surface.h"
#include "util/format/u_format.h"

#define LOG_TAG "minigbm_amdgpu"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

#define DRV_MAX_PLANES 4

/* Exact Android 17 minigbm BO_USE_* bitmasks (verified from cros_gralloc_convert_usage). */
#define BO_USE_NONE                0ULL
#define BO_USE_SCANOUT             (1ULL << 0)   /* 0x00001 */
#define BO_USE_CURSOR              (1ULL << 1)   /* 0x00002 */
#define BO_USE_RENDERING           (1ULL << 2)   /* 0x00004 */
#define BO_USE_LINEAR              (1ULL << 4)   /* 0x00010 */
#define BO_USE_TEXTURE             (1ULL << 5)   /* 0x00020 */
#define BO_USE_CAMERA_WRITE        (1ULL << 6)   /* 0x00040 */
#define BO_USE_CAMERA_READ         (1ULL << 7)   /* 0x00080 */
#define BO_USE_PROTECTED           (1ULL << 8)   /* 0x00100 */
#define BO_USE_SW_READ_OFTEN       (1ULL << 9)   /* 0x00200 */
#define BO_USE_SW_READ_RARELY      (1ULL << 10)  /* 0x00400 */
#define BO_USE_SW_WRITE_OFTEN      (1ULL << 11)  /* 0x00800 */
#define BO_USE_SW_WRITE_RARELY     (1ULL << 12)  /* 0x01000 */
#define BO_USE_HW_VIDEO_DECODER    (1ULL << 13)  /* 0x02000 */
#define BO_USE_HW_VIDEO_ENCODER    (1ULL << 14)  /* 0x04000 */
#define BO_USE_TEST_ALLOC          (1ULL << 15)  /* 0x08000 */
#define BO_USE_FRONT_RENDERING     (1ULL << 16)  /* 0x10000 */
#define BO_USE_RENDERSCRIPT        (1ULL << 17)  /* 0x20000 */
#define BO_USE_GPU_DATA_BUFFER     (1ULL << 18)  /* 0x40000 */
#define BO_USE_SENSOR_DIRECT_DATA  (1ULL << 19)  /* 0x80000 */

#define BO_USE_SW_MASK (BO_USE_SW_READ_OFTEN | BO_USE_SW_READ_RARELY | \
                        BO_USE_SW_WRITE_OFTEN | BO_USE_SW_WRITE_RARELY)

#define BO_USE_LINEAR_ONLY_MASK (BO_USE_SW_MASK | BO_USE_LINEAR | BO_USE_CURSOR | \
                                 BO_USE_CAMERA_WRITE | BO_USE_CAMERA_READ | \
                                 BO_USE_HW_VIDEO_DECODER | BO_USE_HW_VIDEO_ENCODER | \
                                 BO_USE_GPU_DATA_BUFFER | BO_USE_SENSOR_DIRECT_DATA)

#define BO_USE_TILED_RGB (BO_USE_SCANOUT | BO_USE_RENDERING | BO_USE_TEXTURE | \
                          BO_USE_FRONT_RENDERING | BO_USE_RENDERSCRIPT)

#define BO_USE_LINEAR_RGB (BO_USE_TILED_RGB | BO_USE_LINEAR | BO_USE_SW_MASK) /* 0x31e35 */
#define BO_USE_LINEAR_YUV (BO_USE_LINEAR | BO_USE_TEXTURE | BO_USE_SW_MASK | \
                           BO_USE_FRONT_RENDERING | BO_USE_RENDERSCRIPT)       /* 0x31e30 */

#define DRM_FORMAT_YVU420_ANDROID fourcc_code('9', '9', '9', '7')

/* Exact binary-verified ABI structs from Google's vendor libminigbm_gralloc.so (build 17068098). */
struct driver;
struct bo;
struct backend;
struct drv_array;

struct drv_import_fd_data {
    int fds[DRV_MAX_PLANES];
    uint32_t strides[DRV_MAX_PLANES];
    uint32_t offsets[DRV_MAX_PLANES];
    uint64_t format_modifier;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint64_t use_flags;
};

struct vma {
    void *addr;
    size_t length;
    uint32_t handle;
    uint32_t map_flags;
    int32_t refcount;
    uint32_t map_strides[DRV_MAX_PLANES];
    void *priv;
};

struct mapping {
    struct vma *vma;
    uint32_t rect[4];
    uint32_t refcount;
};

struct format_metadata {
    uint32_t priority;
    uint32_t tiling;
    uint64_t modifier;
};

union bo_handle {
    void *ptr;
    int32_t s32;
    uint32_t u32;
    int64_t s64;
    uint64_t u64;
};

struct bo_metadata {
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t tiling;
    size_t num_planes;
    uint32_t offsets[DRV_MAX_PLANES];
    uint32_t sizes[DRV_MAX_PLANES];
    uint32_t strides[DRV_MAX_PLANES];
    uint64_t format_modifier;
    uint64_t use_flags;
    size_t total_size;
    bool cached;
    uint8_t _pad[23];
};

struct bo {
    struct driver *drv;
    struct bo_metadata meta;
    bool is_test_buffer;
    uint8_t _pad81[7];
    union bo_handle handle;
    void *priv;
};

_Static_assert(offsetof(struct bo, meta.width) == 0x08, "bo.meta.width");
_Static_assert(offsetof(struct bo, meta.num_planes) == 0x18, "bo.meta.num_planes");
_Static_assert(offsetof(struct bo, meta.offsets) == 0x20, "bo.meta.offsets");
_Static_assert(offsetof(struct bo, meta.sizes) == 0x30, "bo.meta.sizes");
_Static_assert(offsetof(struct bo, meta.strides) == 0x40, "bo.meta.strides");
_Static_assert(offsetof(struct bo, meta.format_modifier) == 0x50, "bo.meta.format_modifier");
_Static_assert(offsetof(struct bo, meta.use_flags) == 0x58, "bo.meta.use_flags");
_Static_assert(offsetof(struct bo, meta.total_size) == 0x60, "bo.meta.total_size");
_Static_assert(offsetof(struct bo, meta.cached) == 0x68, "bo.meta.cached");
_Static_assert(offsetof(struct bo, is_test_buffer) == 0x80, "bo.is_test_buffer");
_Static_assert(offsetof(struct bo, handle) == 0x88, "bo.handle");
_Static_assert(offsetof(struct bo, priv) == 0x90, "bo.priv");
_Static_assert(sizeof(struct bo) == 0x98, "sizeof(struct bo)");

struct driver {
    int fd;
    uint32_t _pad04;
    struct backend *backend;
    void *priv;
    pthread_mutex_t buffer_table_lock;
    void *buffer_table;
    pthread_mutex_t mappings_lock;
    struct drv_array *mappings;
    struct drv_array *combos;
    bool compression;
    bool log_alloc;
    uint8_t _pad82[6];
};

_Static_assert(offsetof(struct driver, fd) == 0x00, "driver.fd");
_Static_assert(offsetof(struct driver, backend) == 0x08, "driver.backend");
_Static_assert(offsetof(struct driver, priv) == 0x10, "driver.priv");
_Static_assert(offsetof(struct driver, buffer_table) == 0x40, "driver.buffer_table");
_Static_assert(offsetof(struct driver, mappings) == 0x70, "driver.mappings");
_Static_assert(offsetof(struct driver, combos) == 0x78, "driver.combos");
_Static_assert(sizeof(struct driver) == 0x88, "sizeof(struct driver)");

struct backend {
    const char *name;
    void *_reserved08;
    int (*init)(struct driver *drv);
    void (*close)(struct driver *drv);
    int (*bo_create)(struct bo *bo, uint32_t width, uint32_t height, uint32_t format,
                     uint64_t use_flags);
    int (*bo_create_with_modifiers)(struct bo *bo, uint32_t width, uint32_t height,
                                    uint32_t format, const uint64_t *modifiers, uint32_t count);
    int (*bo_compute_metadata)(struct bo *bo, uint32_t width, uint32_t height, uint32_t format,
                               uint64_t use_flags, const uint64_t *modifiers, uint32_t count);
    int (*bo_create_from_metadata)(struct bo *bo);
    void *_reserved40;
    int (*bo_destroy)(struct bo *bo);
    int (*bo_import)(struct bo *bo, struct drv_import_fd_data *data);
    int (*bo_export)(struct bo *bo, size_t plane);
    void *(*bo_map)(struct bo *bo, struct vma *vma, uint32_t map_flags);
    int (*bo_unmap)(struct bo *bo, struct vma *vma);
    int (*bo_invalidate)(struct bo *bo, struct mapping *mapping);
    int (*bo_flush)(struct bo *bo, struct mapping *mapping);
    void (*resolve_format_and_use_flags)(struct driver *drv, uint32_t format, uint64_t use_flags,
                                         uint32_t *out_format, uint64_t *out_use_flags);
    size_t (*num_planes_from_modifier)(struct driver *drv, uint32_t format, uint64_t modifier);
    int (*resource_info)(struct bo *bo, uint32_t strides[DRV_MAX_PLANES],
                         uint32_t offsets[DRV_MAX_PLANES], uint64_t *format_modifier);
    uint32_t (*get_max_texture_2d_size)(struct driver *drv);
    bool (*is_protected_usage_permitted)(struct driver *drv, uint64_t use_flags);
};

_Static_assert(offsetof(struct backend, init) == 0x10, "backend.init");
_Static_assert(offsetof(struct backend, bo_create) == 0x20, "backend.bo_create");
_Static_assert(offsetof(struct backend, bo_create_with_modifiers) == 0x28, "backend.bo_create_with_modifiers");
_Static_assert(offsetof(struct backend, bo_compute_metadata) == 0x30, "backend.bo_compute_metadata");
_Static_assert(offsetof(struct backend, bo_create_from_metadata) == 0x38, "backend.bo_create_from_metadata");
_Static_assert(offsetof(struct backend, bo_destroy) == 0x48, "backend.bo_destroy");
_Static_assert(offsetof(struct backend, bo_import) == 0x50, "backend.bo_import");
_Static_assert(offsetof(struct backend, bo_export) == 0x58, "backend.bo_export");
_Static_assert(offsetof(struct backend, bo_map) == 0x60, "backend.bo_map");
_Static_assert(offsetof(struct backend, bo_unmap) == 0x68, "backend.bo_unmap");
_Static_assert(offsetof(struct backend, bo_invalidate) == 0x70, "backend.bo_invalidate");
_Static_assert(offsetof(struct backend, bo_flush) == 0x78, "backend.bo_flush");
_Static_assert(offsetof(struct backend, resolve_format_and_use_flags) == 0x80, "backend.resolve");
_Static_assert(offsetof(struct backend, num_planes_from_modifier) == 0x88, "backend.num_planes");
_Static_assert(offsetof(struct backend, resource_info) == 0x90, "backend.resource_info");
_Static_assert(offsetof(struct backend, get_max_texture_2d_size) == 0x98, "backend.max_tex");
_Static_assert(offsetof(struct backend, is_protected_usage_permitted) == 0xa0, "backend.protected");
_Static_assert(sizeof(struct backend) == 0xa8, "sizeof(struct backend)");

/* Symbols exported by Google's libminigbm_gralloc.so */
extern struct backend backend_komeda;
extern void drv_add_combination(struct driver *drv, uint32_t format,
                                struct format_metadata *metadata, uint64_t use_flags);
extern void drv_add_combinations(struct driver *drv, const uint32_t *formats, uint32_t num_formats,
                                 struct format_metadata *metadata, uint64_t use_flags);
extern void drv_modify_combination(struct driver *drv, uint32_t format,
                                   struct format_metadata *metadata, uint64_t use_flags);
extern void drv_modify_linear_combinations(struct driver *drv);
extern int drv_dumb_bo_create(struct bo *bo, uint32_t width, uint32_t height, uint32_t format,
                              uint64_t use_flags);
extern int drv_dumb_bo_destroy(struct bo *bo);
extern int drv_gem_bo_destroy(struct bo *bo);
extern int drv_prime_bo_import(struct bo *bo, struct drv_import_fd_data *data);
extern int drv_prime_bo_export(struct bo *bo, size_t plane);
extern void *drv_dumb_bo_map(struct bo *bo, struct vma *vma, uint32_t map_flags);
extern int drv_bo_munmap(struct bo *bo, struct vma *vma);
extern void drv_resolve_format_and_use_flags_helper(struct driver *drv, uint32_t format,
                                                    uint64_t use_flags, uint32_t *out_format,
                                                    uint64_t *out_use_flags);
extern int drv_bo_from_format(struct bo *bo, uint32_t stride, uint32_t aligned_height,
                              uint32_t format);
extern uint32_t drv_stride_from_format(uint32_t format, uint32_t width, size_t plane);

struct amdgpu_drv_priv {
    ac_drm_device *dev;
    struct radeon_info info;
    struct ac_addrlib *addrlib;
    uint64_t tiled_mod;
    uint32_t swizzle_mode;
    bool tiling_enabled;
};

static int (*g_orig_komeda_init)(struct driver *drv) = NULL;
static struct backend g_amdgpu_backend;

static const uint32_t k_rgb_hdr_formats[] = {
    DRM_FORMAT_ABGR2101010,
    DRM_FORMAT_ABGR8888,
    DRM_FORMAT_ARGB2101010,
    DRM_FORMAT_ARGB8888,
    DRM_FORMAT_RGB565,
    DRM_FORMAT_XBGR2101010,
    DRM_FORMAT_XBGR8888,
    DRM_FORMAT_XRGB2101010,
    DRM_FORMAT_XRGB8888,
    DRM_FORMAT_ABGR16161616F,
};

static const uint32_t k_yuv_formats[] = {
    DRM_FORMAT_R8,
    DRM_FORMAT_NV12,
    DRM_FORMAT_NV21,
    DRM_FORMAT_YVU420,
    DRM_FORMAT_YVU420_ANDROID,
};

static enum pipe_format drm_fourcc_to_pipe_format(uint32_t fourcc, uint32_t *out_bpe) {
    switch (fourcc) {
    case DRM_FORMAT_ABGR8888:
        *out_bpe = 4;
        return PIPE_FORMAT_R8G8B8A8_UNORM;
    case DRM_FORMAT_XBGR8888:
        *out_bpe = 4;
        return PIPE_FORMAT_R8G8B8X8_UNORM;
    case DRM_FORMAT_ARGB8888:
        *out_bpe = 4;
        return PIPE_FORMAT_B8G8R8A8_UNORM;
    case DRM_FORMAT_XRGB8888:
        *out_bpe = 4;
        return PIPE_FORMAT_B8G8R8X8_UNORM;
    case DRM_FORMAT_ABGR2101010:
        *out_bpe = 4;
        return PIPE_FORMAT_R10G10B10A2_UNORM;
    case DRM_FORMAT_XBGR2101010:
        *out_bpe = 4;
        return PIPE_FORMAT_R10G10B10X2_UNORM;
    case DRM_FORMAT_ARGB2101010:
        *out_bpe = 4;
        return PIPE_FORMAT_B10G10R10A2_UNORM;
    case DRM_FORMAT_XRGB2101010:
        *out_bpe = 4;
        return PIPE_FORMAT_B10G10R10X2_UNORM;
    case DRM_FORMAT_RGB565:
        *out_bpe = 2;
        return PIPE_FORMAT_B5G6R5_UNORM;
    case DRM_FORMAT_ABGR16161616F:
        *out_bpe = 8;
        return PIPE_FORMAT_R16G16B16A16_FLOAT;
    default:
        *out_bpe = 0;
        return PIPE_FORMAT_NONE;
    }
}

static bool modifier_list_contains(const uint64_t *modifiers, uint32_t count, uint64_t target) {
    for (uint32_t i = 0; i < count; i++) {
        if (modifiers[i] == target)
            return true;
    }
    return false;
}

static uint64_t select_gfx9_tiled_modifier(const struct radeon_info *info) {
    const struct ac_modifier_options opts = {
        .dcc = false,
        .dcc_retile = false,
    };
    unsigned count = 0;
    ac_get_supported_modifiers(info, &opts, PIPE_FORMAT_R8G8B8A8_UNORM, &count, NULL);
    if (count == 0)
        return DRM_FORMAT_MOD_INVALID;

    uint64_t *mods = calloc(count, sizeof(uint64_t));
    if (!mods)
        return DRM_FORMAT_MOD_INVALID;

    ac_get_supported_modifiers(info, &opts, PIPE_FORMAT_R8G8B8A8_UNORM, &count, mods);

    /*
     * On Cezanne (GFX9 / DCN 2.1, AMDGPU_FAMILY_RV = 0x8e):
     * amdgpu_dm_plane_format_mod_supported REJECTS 64K_D / 64K_D_X for cpp < 8,
     * whereas 64K_S_X and 64K_S are accepted for all 16/32/64bpp RGB & HDR formats.
     * Prefer 64K_S_X (non-DCC) first, then 64K_S (non-DCC).
     */
    uint64_t chosen = DRM_FORMAT_MOD_INVALID;
    for (unsigned i = 0; i < count; i++) {
        uint64_t m = mods[i];
        if (!IS_AMD_FMT_MOD(m) || AMD_FMT_MOD_GET(DCC, m))
            continue;
        if (AMD_FMT_MOD_GET(TILE, m) == AMD_FMT_MOD_TILE_GFX9_64K_S_X) {
            chosen = m;
            break;
        }
    }
    if (chosen == DRM_FORMAT_MOD_INVALID) {
        for (unsigned i = 0; i < count; i++) {
            uint64_t m = mods[i];
            if (!IS_AMD_FMT_MOD(m) || AMD_FMT_MOD_GET(DCC, m))
                continue;
            if (AMD_FMT_MOD_GET(TILE, m) == AMD_FMT_MOD_TILE_GFX9_64K_S) {
                chosen = m;
                break;
            }
        }
    }

    free(mods);
    return chosen;
}

static bool should_use_tiled(const struct amdgpu_drv_priv *priv, uint32_t width, uint32_t height,
                             uint32_t format, uint64_t use_flags, const uint64_t *modifiers,
                             uint32_t count) {
    if (!priv || !priv->tiling_enabled || priv->tiled_mod == DRM_FORMAT_MOD_INVALID)
        return false;

    uint32_t bpe = 0;
    if (drm_fourcc_to_pipe_format(format, &bpe) == PIPE_FORMAT_NONE)
        return false;

    /* Small surfaces (<64px, e.g. cursor/icon sprites) stay linear to avoid 64KB tile waste
     * and satisfy DCN 2.1 linear-only cursor planes. */
    if (width < 64 || height < 64)
        return false;

    if (modifiers && count > 0) {
        return modifier_list_contains(modifiers, count, priv->tiled_mod);
    }

    /* Any CPU access, explicit linear, cursor, camera, video codec, or data buffer -> linear. */
    if (use_flags & BO_USE_LINEAR_ONLY_MASK)
        return false;

    /* Require at least one GPU usage flag. */
    if (!(use_flags & (BO_USE_RENDERING | BO_USE_TEXTURE | BO_USE_SCANOUT)))
        return false;

    return true;
}

static int compute_tiled_surface(const struct amdgpu_drv_priv *priv, struct bo *bo, uint32_t width,
                                 uint32_t height, uint32_t format, uint64_t use_flags) {
    uint32_t bpe = 0;
    enum pipe_format pfmt = drm_fourcc_to_pipe_format(format, &bpe);
    if (pfmt == PIPE_FORMAT_NONE || bpe == 0)
        return -EINVAL;

    struct ac_surf_config config;
    memset(&config, 0, sizeof(config));
    config.info.width = width;
    config.info.height = height;
    config.info.depth = 1;
    config.info.array_size = 1;
    config.info.levels = 1;
    config.info.samples = 1;
    config.info.storage_samples = 1;
    config.info.num_channels = 4;
    config.blk_w = 1;
    config.blk_h = 1;
    config.bpe = (uint8_t)bpe;
    config.surf_flags = RADEON_SURF_DISABLE_DCC | RADEON_SURF_NO_FMASK |
                        RADEON_SURF_NO_HTILE | RADEON_SURF_SHAREABLE;
    if (use_flags & BO_USE_SCANOUT)
        config.surf_flags |= RADEON_SURF_SCANOUT;
    config.modifier = priv->tiled_mod;

    struct radeon_surf surf;
    int r = ac_compute_surface(priv->addrlib, &priv->info, &config, RADEON_SURF_MODE_2D, &surf);
    if (r != 0 || surf.total_size == 0 || surf.u.gfx9.surf_pitch == 0) {
        LOGE("ac_compute_surface failed (r=%d, %ux%u fourcc=0x%08x mod=0x%llx)",
             r, width, height, format, (unsigned long long)priv->tiled_mod);
        return -EINVAL;
    }

    uint64_t row_pitch = (uint64_t)surf.u.gfx9.surf_pitch * (uint64_t)surf.bpe;
    if (row_pitch > UINT32_MAX || surf.total_size > UINT32_MAX)
        return -EINVAL;

    uint64_t tiling_flags = 0;
    ac_surface_compute_bo_metadata(&priv->info, &surf, &tiling_flags);

    bo->meta.num_planes = 1;
    bo->meta.format_modifier = priv->tiled_mod;
    uint32_t packed_tiling = (uint32_t)(tiling_flags & 0x7fffffffULL);
    if (tiling_flags & (1ULL << AMDGPU_TILING_SCANOUT_SHIFT))
        packed_tiling |= 0x80000000u;
    bo->meta.tiling = packed_tiling;
    bo->meta.offsets[0] = 0;
    bo->meta.strides[0] = (uint32_t)row_pitch;
    bo->meta.sizes[0] = (uint32_t)surf.total_size;
    bo->meta.total_size = surf.total_size;
    return 0;
}

static int amdgpu_bo_compute_metadata(struct bo *bo, uint32_t width, uint32_t height,
                                      uint32_t format, uint64_t use_flags,
                                      const uint64_t *modifiers, uint32_t count) {
    struct amdgpu_drv_priv *priv = (struct amdgpu_drv_priv *)bo->drv->priv;

    if (should_use_tiled(priv, width, height, format, use_flags, modifiers, count)) {
        if (compute_tiled_surface(priv, bo, width, height, format, use_flags) == 0)
            return 0;
        /* If caller strictly demanded only non-linear modifiers, do not silently fall back. */
        if (modifiers && count > 0 && !modifier_list_contains(modifiers, count, DRM_FORMAT_MOD_LINEAR))
            return -EINVAL;
    }

    if (modifiers && count > 0 && !modifier_list_contains(modifiers, count, DRM_FORMAT_MOD_LINEAR))
        return -EINVAL;

    /* Linear metadata (used for BO_USE_TEST_ALLOC and before drv_dumb_bo_create). */
    bo->meta.format_modifier = DRM_FORMAT_MOD_LINEAR;
    bo->meta.tiling = 0;
    uint32_t w_aligned = width;
    if (format == DRM_FORMAT_YVU420 || format == DRM_FORMAT_YVU420_ANDROID)
        w_aligned = (width + 511u) & ~511u;
    uint32_t stride = drv_stride_from_format(format, w_aligned, 0);
    stride = (stride + 255u) & ~255u;
    return drv_bo_from_format(bo, stride, height, format);
}

static int amdgpu_bo_create_from_metadata(struct bo *bo) {
    if (bo->meta.format_modifier == DRM_FORMAT_MOD_LINEAR) {
        bo->priv = NULL;
        uint32_t w_aligned = bo->meta.width;
        if (bo->meta.format == DRM_FORMAT_YVU420 || bo->meta.format == DRM_FORMAT_YVU420_ANDROID)
            w_aligned = (w_aligned + 511u) & ~511u;
        return drv_dumb_bo_create(bo, w_aligned, bo->meta.height, bo->meta.format,
                                  bo->meta.use_flags);
    }

    /* Real GPU-tiled allocation via DRM_IOCTL_AMDGPU_GEM_CREATE + DRM_IOCTL_AMDGPU_GEM_METADATA. */
    union drm_amdgpu_gem_create gem_create;
    memset(&gem_create, 0, sizeof(gem_create));
    gem_create.in.bo_size = (bo->meta.total_size + 4095ULL) & ~4095ULL;
    gem_create.in.alignment = 65536ULL;
    gem_create.in.domains = AMDGPU_GEM_DOMAIN_VRAM | AMDGPU_GEM_DOMAIN_GTT;
    gem_create.in.domain_flags = 0;

    int ret = drmIoctl(bo->drv->fd, DRM_IOCTL_AMDGPU_GEM_CREATE, &gem_create);
    if (ret != 0) {
        LOGE("DRM_IOCTL_AMDGPU_GEM_CREATE failed (size=%llu errno=%d)",
             (unsigned long long)gem_create.in.bo_size, errno);
        return -errno;
    }

    uint32_t handle = gem_create.out.handle;

    struct drm_amdgpu_gem_metadata meta;
    memset(&meta, 0, sizeof(meta));
    meta.handle = handle;
    meta.op = AMDGPU_GEM_METADATA_OP_SET_METADATA;
    uint64_t tiling_info = (uint64_t)(bo->meta.tiling & 0x7fffffffu);
    if (bo->meta.tiling & 0x80000000u)
        tiling_info |= (1ULL << AMDGPU_TILING_SCANOUT_SHIFT);
    meta.data.tiling_info = tiling_info;

    ret = drmIoctl(bo->drv->fd, DRM_IOCTL_AMDGPU_GEM_METADATA, &meta);
    if (ret != 0) {
        LOGE("DRM_IOCTL_AMDGPU_GEM_METADATA(SET) failed (handle=%u swizzle=%u errno=%d)",
             handle, bo->meta.tiling, errno);
        struct drm_gem_close gem_close;
        memset(&gem_close, 0, sizeof(gem_close));
        gem_close.handle = handle;
        drmIoctl(bo->drv->fd, DRM_IOCTL_GEM_CLOSE, &gem_close);
        return -errno;
    }

    bo->handle.u32 = handle;
    bo->priv = (void *)(uintptr_t)1; /* GEM BO tag */
    return 0;
}

static int amdgpu_bo_destroy(struct bo *bo) {
    if (bo->priv != NULL)
        return drv_gem_bo_destroy(bo);
    return drv_dumb_bo_destroy(bo);
}

static void *amdgpu_bo_map(struct bo *bo, struct vma *vma, uint32_t map_flags) {
    if (bo->meta.format_modifier != DRM_FORMAT_MOD_LINEAR) {
        LOGE("Refusing raw CPU mmap on tiled AMD BO (fourcc=0x%08x mod=0x%llx %ux%u)",
             bo->meta.format, (unsigned long long)bo->meta.format_modifier,
             bo->meta.width, bo->meta.height);
        errno = EACCES;
        return MAP_FAILED;
    }

    if (bo->priv != NULL) {
        union drm_amdgpu_gem_mmap mmap_arg;
        memset(&mmap_arg, 0, sizeof(mmap_arg));
        mmap_arg.in.handle = bo->handle.u32;
        if (drmIoctl(bo->drv->fd, DRM_IOCTL_AMDGPU_GEM_MMAP, &mmap_arg) == 0) {
            size_t len = 0;
            for (size_t p = 0; p < bo->meta.num_planes; p++)
                len += bo->meta.sizes[p];
            if (len == 0)
                len = bo->meta.total_size;
            vma->length = len;
            int prot = PROT_READ | ((map_flags & 2u) ? PROT_WRITE : 0);
            return mmap(NULL, vma->length, prot, MAP_SHARED, bo->drv->fd,
                        (off_t)mmap_arg.out.addr_ptr);
        }
    }

    return drv_dumb_bo_map(bo, vma, map_flags);
}

static int amdgpu_bo_invalidate(struct bo *bo, struct mapping *mapping) {
    (void)mapping;
    if (bo->meta.format_modifier != DRM_FORMAT_MOD_LINEAR)
        return -EACCES;

    union drm_amdgpu_gem_wait_idle wait;
    memset(&wait, 0, sizeof(wait));
    wait.in.handle = bo->handle.u32;
    struct timespec ts;
    uint64_t timeout_ns = 1000000000ULL; /* 1s */
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0)
        timeout_ns += (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    wait.in.timeout = timeout_ns;
    drmIoctl(bo->drv->fd, DRM_IOCTL_AMDGPU_GEM_WAIT_IDLE, &wait);
    return 0;
}

static uint32_t amdgpu_get_max_texture_2d_size(struct driver *drv) {
    (void)drv;
    return 16384u;
}

static bool amdgpu_is_protected_usage_permitted(struct driver *drv, uint64_t use_flags) {
    (void)drv;
    return (use_flags & BO_USE_PROTECTED) == 0;
}

static void amdgpu_plugin_close(struct driver *drv) {
    struct amdgpu_drv_priv *priv = (struct amdgpu_drv_priv *)drv->priv;
    if (!priv)
        return;
    if (priv->addrlib)
        ac_addrlib_destroy(priv->addrlib);
    if (priv->dev)
        ac_drm_device_deinitialize(priv->dev);
    free(priv);
    drv->priv = NULL;
}

static int amdgpu_plugin_init(struct driver *drv) {
    struct amdgpu_drv_priv *priv = calloc(1, sizeof(*priv));
    if (!priv)
        goto fallback_linear;

    uint32_t major = 0, minor = 0;
    int init_r = ac_drm_device_initialize(drv->fd, false, &major, &minor, &priv->dev);
    if (init_r != 0 || !priv->dev) {
        LOGW("ac_drm_device_initialize failed (fd=%d r=%d errno=%d); falling back to linear",
             drv->fd, init_r, errno);
        goto fallback_free;
    }

    priv->info.drm_major = major;
    priv->info.drm_minor = minor;
    priv->info.is_virtio = false;

    if (!ac_query_gpu_info(drv->fd, priv->dev, &priv->info, false, false)) {
        LOGW("ac_query_gpu_info failed (fd=%d drm=%u.%u); falling back to linear",
             drv->fd, major, minor);
        goto fallback_free;
    }

    if (priv->info.gfx_level != GFX9) {
        LOGW("Non-GFX9 AMD GPU (gfx_level=%d, chip=%s); falling back to linear",
             priv->info.gfx_level, priv->info.marketing_name);
        goto fallback_free;
    }

    priv->addrlib = ac_addrlib_create(&priv->info, NULL);
    if (!priv->addrlib) {
        LOGW("ac_addrlib_create failed; falling back to linear");
        goto fallback_free;
    }

    priv->tiled_mod = select_gfx9_tiled_modifier(&priv->info);
    if (priv->tiled_mod == DRM_FORMAT_MOD_INVALID) {
        LOGW("No non-DCC GFX9 64K_S_X / 64K_S modifier available; falling back to linear");
        goto fallback_free;
    }

    priv->swizzle_mode = (uint32_t)AMD_FMT_MOD_GET(TILE, priv->tiled_mod);
    priv->tiling_enabled = true;

    drv->priv = priv;
    drv->backend = &g_amdgpu_backend;

    /* 1. Register GFX9 64K_S_X tiled combinations (priority 2 > linear priority 1) for GPU-only RGB/HDR. */
    struct format_metadata tiled_meta = {
        .priority = 2,
        .tiling = priv->swizzle_mode,
        .modifier = priv->tiled_mod,
    };
    drv_add_combinations(drv, k_rgb_hdr_formats,
                         (uint32_t)(sizeof(k_rgb_hdr_formats) / sizeof(k_rgb_hdr_formats[0])),
                         &tiled_meta, BO_USE_TILED_RGB);

    /* 2. Register linear combinations (priority 1) for all RGB/HDR + BG24 + YUV/P010 formats. */
    struct format_metadata linear_meta = {
        .priority = 1,
        .tiling = 0,
        .modifier = DRM_FORMAT_MOD_LINEAR,
    };
    drv_add_combinations(drv, k_rgb_hdr_formats,
                         (uint32_t)(sizeof(k_rgb_hdr_formats) / sizeof(k_rgb_hdr_formats[0])),
                         &linear_meta, BO_USE_LINEAR_RGB);
    drv_add_combination(drv, DRM_FORMAT_BGR888, &linear_meta, BO_USE_LINEAR_RGB);
    drv_add_combinations(drv, k_yuv_formats,
                         (uint32_t)(sizeof(k_yuv_formats) / sizeof(k_yuv_formats[0])),
                         &linear_meta, BO_USE_LINEAR_YUV);
    drv_add_combination(drv, DRM_FORMAT_P010, &linear_meta,
                        BO_USE_LINEAR_YUV | BO_USE_SCANOUT |
                        BO_USE_HW_VIDEO_DECODER | BO_USE_HW_VIDEO_ENCODER);

    drv_modify_combination(drv, DRM_FORMAT_R8, &linear_meta, 0xc60c0ULL);
    drv_modify_combination(drv, DRM_FORMAT_NV12, &linear_meta, 0x60c0ULL | BO_USE_SCANOUT);
    drv_modify_combination(drv, DRM_FORMAT_NV21, &linear_meta, 0x4000ULL);
    drv_modify_linear_combinations(drv);

    LOGI("Initialized AMD GFX9 tiled backend (%s): mod=0x%016llx swizzle=%u (non-DCC 64K_S_X + HDR10 + linear fallback)",
         priv->info.marketing_name, (unsigned long long)priv->tiled_mod, priv->swizzle_mode);
    return 0;

fallback_free:
    if (priv->addrlib)
        ac_addrlib_destroy(priv->addrlib);
    if (priv->dev)
        ac_drm_device_deinitialize(priv->dev);
    free(priv);
fallback_linear:
    if (g_orig_komeda_init)
        return g_orig_komeda_init(drv);
    return -ENODEV;
}

static struct backend g_amdgpu_backend = {
    .name = "amdgpu",
    .init = amdgpu_plugin_init,
    .close = amdgpu_plugin_close,
    .bo_create = NULL,
    .bo_create_with_modifiers = NULL,
    .bo_compute_metadata = amdgpu_bo_compute_metadata,
    .bo_create_from_metadata = amdgpu_bo_create_from_metadata,
    .bo_destroy = amdgpu_bo_destroy,
    .bo_import = drv_prime_bo_import,
    .bo_export = drv_prime_bo_export,
    .bo_map = amdgpu_bo_map,
    .bo_unmap = drv_bo_munmap,
    .bo_invalidate = amdgpu_bo_invalidate,
    .bo_flush = NULL,
    .resolve_format_and_use_flags = drv_resolve_format_and_use_flags_helper,
    .num_planes_from_modifier = NULL,
    .resource_info = NULL,
    .get_max_texture_2d_size = amdgpu_get_max_texture_2d_size,
    .is_protected_usage_permitted = amdgpu_is_protected_usage_permitted,
};

/*
 * Hook backend_komeda (renamed "amdgpu" in libminigbm_gralloc.amdgpu.tiled.so) at library load.
 * backend_komeda lives in .data.rel.ro (GNU_RELRO); temporarily unprotect its page to install
 * amdgpu_plugin_init, then restore PROT_READ. When drv_create() runs, amdgpu_plugin_init swaps
 * heap-allocated drv->backend = &g_amdgpu_backend.
 */
__attribute__((constructor))
static void minigbm_amdgpu_backend_register(void) {
    long pagesz = sysconf(_SC_PAGESIZE);
    if (pagesz <= 0)
        pagesz = 4096;

    uintptr_t addr = (uintptr_t)&backend_komeda.init;
    uintptr_t page = addr & ~((uintptr_t)pagesz - 1u);
    size_t span = ((addr + sizeof(backend_komeda.init) - page) + (size_t)pagesz - 1u) &
                  ~((size_t)pagesz - 1u);

    if (mprotect((void *)page, span, PROT_READ | PROT_WRITE) != 0) {
        LOGE("mprotect(RW) on backend_komeda failed (errno=%d); staying on linear fallback", errno);
        return;
    }

    g_orig_komeda_init = backend_komeda.init;
    backend_komeda.init = amdgpu_plugin_init;

    mprotect((void *)page, span, PROT_READ);
    LOGI("Hooked backend_komeda.init -> amdgpu_plugin_init");
}
