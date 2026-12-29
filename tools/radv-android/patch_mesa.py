#!/usr/bin/env python3
"""Run from the Mesa source root; idempotent.

RADV's own vkGetAndroidHardwareBufferPropertiesANDROID returns format UNDEFINED / externalFormat 0 for a YV12 buffer, so Skia fails
("Failed to create valid YCbCr conversion information") and SurfaceFlinger aborts. Renaming it makes the entrypoint table fall back to
the common vk_common_ implementation, which reports YV12 as external format G8_B8_R8_3PLANE_420.

GBOS Android's minigbm backend cannot allocate TMZ-protected buffers. Disable RADV's TMZ capability so Android does not select protected
rendering paths that the allocator cannot satisfy.

Android HWUI (ro.hwui.use_vulkan=true) asserts queueProps[i].queueFamilyProperties.queueCount >= 2 on the graphics queue family.
On Android, expose queueCount = 2 for RADV_QUEUE_GENERAL, give virtual graphics queues (idx > 0) their own radeon_winsys_ctx
(avoiding queue_syncobj/last_submission/fence_bo races on shared device->hw_ctx[priority]), and modulo-map the hardware ring index
via radv_queue_hw_index() so 1-GFX-ring GPUs (e.g. Cezanne/Renoir) always submit to ring 0 instead of kernel -EINVAL."""
import sys

P = 'src/amd/vulkan/radv_android.c'
OLD = 'VkResult\nradv_GetAndroidHardwareBufferPropertiesANDROID('
NEW = 'static VkResult __attribute__((unused))\ngbos_unused_radv_GetAndroidHardwareBufferPropertiesANDROID('
TMZ_P = 'src/amd/vulkan/radv_physical_device.c'
TMZ_OLD = '''bool
radv_tmz_enabled(const struct radv_physical_device *pdev)
{
   const struct radv_instance *instance = radv_physical_device_instance(pdev);

   /* TODO: Fix GFX/SDMA rings hang on GFX9 APUs. */
   const bool radv_supports_tmz = pdev->info.gfx_level >= GFX10 || pdev->info.family == CHIP_VEGA10;

   return pdev->info.has_tmz_support && radv_supports_tmz && !(RADV_DEBUG(instance, NO_TMZ));
}'''
TMZ_NEW = '''bool
radv_tmz_enabled(const struct radv_physical_device *pdev)
{
    (void)pdev;
   return false;
}'''
TMZ_PREVIOUS = '''bool
radv_tmz_enabled(const struct radv_physical_device *pdev)
{
   return false;
}'''

QCOUNT_OLD = '''         *pQueueFamilyProperties[idx] = (VkQueueFamilyProperties){
            .queueFlags = gfx_flags | radv_queue_family_protected_flag(pdev, RADV_QUEUE_GENERAL),
            .queueCount = 1,
            .timestampValidBits = 64,
            .minImageTransferGranularity = (VkExtent3D){1, 1, 1},
         };'''
QCOUNT_NEW = '''         *pQueueFamilyProperties[idx] = (VkQueueFamilyProperties){
            .queueFlags = gfx_flags | radv_queue_family_protected_flag(pdev, RADV_QUEUE_GENERAL),
#if DETECT_OS_ANDROID
            .queueCount = 2,
#else
            .queueCount = 1,
#endif
            .timestampValidBits = 64,
            .minImageTransferGranularity = (VkExtent3D){1, 1, 1},
         };'''

QH_P = 'src/amd/vulkan/radv_queue.h'
QH_STRUCT_OLD = '''struct radv_queue {
   struct vk_queue vk;
   struct radeon_winsys_ctx *hw_ctx;
   enum radeon_ctx_priority priority;'''
QH_STRUCT_NEW = '''struct radv_queue {
   struct vk_queue vk;
   struct radeon_winsys_ctx *hw_ctx;
   bool owns_hw_ctx;
   enum radeon_ctx_priority priority;'''

QH_DECL_OLD = 'enum amd_ip_type radv_queue_ring(const struct radv_queue *queue);'
QH_DECL_NEW = '''enum amd_ip_type radv_queue_ring(const struct radv_queue *queue);

int radv_queue_hw_index(const struct radv_queue *queue);'''

QC_P = 'src/amd/vulkan/radv_queue.c'
QC_EMPTY_OLD = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = queue->vk.index_in_family,
      .secure = submission->is_protected,
   };'''
QC_EMPTY_NEW = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = radv_queue_hw_index(queue),
      .secure = submission->is_protected,
   };'''

QC_NORMAL_OLD = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = queue->vk.index_in_family,
      .cs_array = cs_array,'''
QC_NORMAL_NEW = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = radv_queue_hw_index(queue),
      .cs_array = cs_array,'''

QC_INTERNAL_OLD = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = queue->vk.index_in_family,
      .cs_array = &cs,'''
QC_INTERNAL_NEW = '''   struct radv_winsys_submit_info submit = {
      .ip_type = radv_queue_ring(queue),
      .queue_index = radv_queue_hw_index(queue),
      .cs_array = &cs,'''

QC_INIT_OLD = '''   if (queue->state.qf == RADV_QUEUE_VIDEO_ENC && device->hw_vcn_enc_ctx)
      queue->hw_ctx = device->hw_vcn_enc_ctx;
   else
      queue->hw_ctx = device->hw_ctx[queue->priority];

   VkResult result = vk_queue_init(&queue->vk, &device->vk, create_info, idx);
   if (result != VK_SUCCESS)
      return result;'''
QC_INIT_NEW = '''   if (queue->state.qf == RADV_QUEUE_VIDEO_ENC && device->hw_vcn_enc_ctx)
      queue->hw_ctx = device->hw_vcn_enc_ctx;
   else if (queue->state.qf == RADV_QUEUE_GENERAL && idx > 0) {
      VkResult ctx_res = device->ws->ctx_create(device->ws, queue->priority, &queue->hw_ctx);
      if (ctx_res != VK_SUCCESS)
         return ctx_res;
      queue->owns_hw_ctx = true;
   } else
      queue->hw_ctx = device->hw_ctx[queue->priority];

   VkResult result = vk_queue_init(&queue->vk, &device->vk, create_info, idx);
   if (result != VK_SUCCESS) {
      if (queue->owns_hw_ctx && queue->hw_ctx)
         device->ws->ctx_destroy(queue->hw_ctx);
      return result;
   }'''

QC_FAIL_OLD = '''   return VK_SUCCESS;
fail:
   vk_queue_finish(&queue->vk);
   return result;'''
QC_FAIL_NEW = '''   return VK_SUCCESS;
fail:
   vk_queue_finish(&queue->vk);
   if (queue->owns_hw_ctx && queue->hw_ctx)
      device->ws->ctx_destroy(queue->hw_ctx);
   return result;'''
QC_FAIL_PREVIOUS = '''   return VK_SUCCESS;
fail:
   if (queue->owns_hw_ctx && queue->hw_ctx)
      device->ws->ctx_destroy(queue->hw_ctx);
   vk_queue_finish(&queue->vk);
   return result;'''

QC_FINISH_OLD = '''   radv_queue_state_finish(&queue->state, device);
   vk_queue_finish(&queue->vk);
}'''
QC_FINISH_NEW = '''   radv_queue_state_finish(&queue->state, device);
   vk_queue_finish(&queue->vk);
   if (queue->owns_hw_ctx && queue->hw_ctx)
      device->ws->ctx_destroy(queue->hw_ctx);
}'''
QC_FINISH_PREVIOUS = '''   radv_queue_state_finish(&queue->state, device);
   if (queue->owns_hw_ctx && queue->hw_ctx)
      device->ws->ctx_destroy(queue->hw_ctx);
   vk_queue_finish(&queue->vk);
}'''

QC_RING_OLD = '''enum amd_ip_type
radv_queue_ring(const struct radv_queue *queue)
{
   struct radv_device *device = radv_queue_device(queue);
   const struct radv_physical_device *pdev = radv_device_physical(device);
   return radv_queue_family_to_ring(pdev, queue->state.qf);
}'''
QC_RING_NEW = '''enum amd_ip_type
radv_queue_ring(const struct radv_queue *queue)
{
   struct radv_device *device = radv_queue_device(queue);
   const struct radv_physical_device *pdev = radv_device_physical(device);
   return radv_queue_family_to_ring(pdev, queue->state.qf);
}

int
radv_queue_hw_index(const struct radv_queue *queue)
{
   if (queue->state.qf == RADV_QUEUE_GENERAL) {
      struct radv_device *device = radv_queue_device(queue);
      const struct radv_physical_device *pdev = radv_device_physical(device);
      uint32_t num_queues = pdev->info.ip[AMD_IP_GFX].num_queues;
      return num_queues ? (queue->vk.index_in_family % num_queues) : 0;
   }
   return queue->vk.index_in_family;
}'''

DH_P = 'src/amd/vulkan/tools/radv_debug_hang.c'
DH_WAIT1_OLD = 'if (!ws->ctx_wait_idle(queue->hw_ctx, ring, queue->vk.index_in_family))'
DH_WAIT1_NEW = 'if (!ws->ctx_wait_idle(queue->hw_ctx, ring, radv_queue_hw_index(queue)))'
DH_WAIT2_OLD = '   ws->ctx_wait_idle(queue->hw_ctx, ring, queue->vk.index_in_family);'
DH_WAIT2_NEW = '   ws->ctx_wait_idle(queue->hw_ctx, ring, radv_queue_hw_index(queue));'

VA_CTX_P = 'src/gallium/frontends/va/context.c'
VA_CTX_OLD = '''      max_supported_height = drv->vscreen->pscreen->get_video_param(drv->vscreen->pscreen,
                     config->profile, config->entrypoint,
                     PIPE_VIDEO_CAP_MAX_HEIGHT);

      if (picture_width < min_supported_width || picture_height < min_supported_height ||
          picture_width > max_supported_width || picture_height > max_supported_height)
         return VA_STATUS_ERROR_RESOLUTION_NOT_SUPPORTED;'''
VA_CTX_NEW = '''      max_supported_height = drv->vscreen->pscreen->get_video_param(drv->vscreen->pscreen,
                     config->profile, config->entrypoint,
                     PIPE_VIDEO_CAP_MAX_HEIGHT);

      /* ChromeOS cros-codecs creates a dummy initial VAContext before parsing bitstream
       * headers using tiny placeholder dimensions (< min_width/min_height), which Intel iHD
       * accepts. For decode (create_decoder == false), VCN codec creation is deferred until
       * EndPicture, so clamp below-minimum decode dimensions up to min_supported. */
      if (is_decode) {
         if (min_supported_width > 0 && picture_width < min_supported_width)
            picture_width = min_supported_width;
         if (min_supported_height > 0 && picture_height < min_supported_height)
            picture_height = min_supported_height;
      }

      if (picture_width < min_supported_width || picture_height < min_supported_height ||
          picture_width > max_supported_width || picture_height > max_supported_height)
         return VA_STATUS_ERROR_RESOLUTION_NOT_SUPPORTED;'''

def patch_once(path, old, new, previous=None):
    source = open(path).read()
    if new in source:
        print('already patched:', path)
    elif previous and previous in source:
        open(path, 'w').write(source.replace(previous, new))
        print('updated patch:', path)
    elif source.count(old) != 1:
        sys.exit(f'{path}: anchor found {source.count(old)} times')
    else:
        open(path, 'w').write(source.replace(old, new))
        print('patched:', path)


DRIVER = sys.argv[1] if len(sys.argv) > 1 else 'amd'
if DRIVER == 'amd':
    patch_once(P, OLD, NEW)
    patch_once(TMZ_P, TMZ_OLD, TMZ_NEW, TMZ_PREVIOUS)
    patch_once(TMZ_P, QCOUNT_OLD, QCOUNT_NEW)
    patch_once(QH_P, QH_STRUCT_OLD, QH_STRUCT_NEW)
    patch_once(QH_P, QH_DECL_OLD, QH_DECL_NEW)
    patch_once(QC_P, QC_EMPTY_OLD, QC_EMPTY_NEW)
    patch_once(QC_P, QC_NORMAL_OLD, QC_NORMAL_NEW)
    patch_once(QC_P, QC_INTERNAL_OLD, QC_INTERNAL_NEW)
    patch_once(QC_P, QC_INIT_OLD, QC_INIT_NEW)
    patch_once(QC_P, QC_FAIL_OLD, QC_FAIL_NEW, QC_FAIL_PREVIOUS)
    patch_once(QC_P, QC_FINISH_OLD, QC_FINISH_NEW, QC_FINISH_PREVIOUS)
    patch_once(QC_P, QC_RING_OLD, QC_RING_NEW)
    patch_once(DH_P, DH_WAIT1_OLD, DH_WAIT1_NEW)
    patch_once(DH_P, DH_WAIT2_OLD, DH_WAIT2_NEW)
elif DRIVER == 'vaapi':
    patch_once(VA_CTX_P, VA_CTX_OLD, VA_CTX_NEW)
else:
    print('no patches for', DRIVER)
