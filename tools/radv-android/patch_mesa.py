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
via radv_queue_hw_index() so 1-GFX-ring GPUs (e.g. Cezanne/Renoir) always submit to ring 0 instead of kernel -EINVAL.

Upstream Mesa caps RADV's apiVersion to Vulkan 1.1 under ANDROID_STRICT. Disable both ANDROID_STRICT guards so RADV exposes Vulkan 1.3+
(1.4 on GFX8+) as needed by the Android Camera HAL."""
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

VKVER_OLD = '''#ifdef ANDROID_STRICT
      .apiVersion'''
VKVER_NEW = '''#if 0 /* gbos-x86-amd: lift Vulkan 1.1 cap to 1.3+ for Camera HAL */
      .apiVersion'''

INST_H_P = 'src/amd/vulkan/radv_instance.h'
RADV_API_OLD = '''#ifdef ANDROID_STRICT
#define RADV_API_VERSION '''
RADV_API_NEW = '''#if 0 /* gbos-x86-amd */
#define RADV_API_VERSION '''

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

# RADV (-Dandroid-stub=true excludes IMapper5): preserve explicit BT.601 from gralloc0,
# mark missing/unspecified dataspace as UNDEFINED, and let vk_android.c pick BT.2020 for
# P010/P210, BT.709 for HD+ (>=1280x720), and BT.601 for SD.
UGC_P = 'src/util/u_gralloc/u_gralloc_cros_api.c'
UGC_FALLBACK_OLD = '''      *out = (struct u_gralloc_buffer_color_info){
         .yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601,'''
UGC_FALLBACK_NEW = '''      *out = (struct u_gralloc_buffer_color_info){
         .yuv_color_space = __DRI_YUV_COLOR_SPACE_UNDEFINED,'''

UGC_SWITCH_OLD = '''   case DATASPACE_STANDARD_BT601_625:
   case DATASPACE_STANDARD_BT601_625_UNADJUSTED:
   case DATASPACE_STANDARD_BT601_525:
   case DATASPACE_STANDARD_BT601_525_UNADJUSTED:
   default:
      out->yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601;
      break;'''
UGC_SWITCH_NEW = '''   case DATASPACE_STANDARD_BT601_625:
   case DATASPACE_STANDARD_BT601_625_UNADJUSTED:
   case DATASPACE_STANDARD_BT601_525:
   case DATASPACE_STANDARD_BT601_525_UNADJUSTED:
      out->yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601;
      break;
   default:
      out->yuv_color_space = __DRI_YUV_COLOR_SPACE_UNDEFINED;
      break;'''

UG_P = 'src/util/u_gralloc/u_gralloc.c'
UG_DEFAULT_OLD = '''   *out = (struct u_gralloc_buffer_color_info){
      .yuv_color_space = __DRI_YUV_COLOR_SPACE_ITU_REC601,'''
UG_DEFAULT_NEW = '''   *out = (struct u_gralloc_buffer_color_info){
      .yuv_color_space = __DRI_YUV_COLOR_SPACE_UNDEFINED,'''

VKA_P = 'src/vulkan/runtime/vk_android.c'
VKA_DEFAULT_OLD = '''   case __DRI_YUV_COLOR_SPACE_ITU_REC2020:
      p->suggestedYcbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_2020;
      break;
   default:
      break;'''
VKA_DEFAULT_NEW = '''   case __DRI_YUV_COLOR_SPACE_ITU_REC2020:
      p->suggestedYcbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_2020;
      break;
   default:
      if (info.drm_fourcc == DRM_FORMAT_P010 || info.drm_fourcc == DRM_FORMAT_P210)
         p->suggestedYcbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_2020;
      else if (desc.width >= 1280 || desc.height >= 720)
         p->suggestedYcbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_709;
      else
         p->suggestedYcbcrModel = VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_601;
      break;'''

# VA-API decode: sync template/decoder dimensions from parsed picture headers for VP9, H.264,
# and HEVC before codec creation so clamped 64x64 dummy contexts never init a tiny DPB/level.
VA_DEC_P = 'src/gallium/frontends/va/decode.c'
VA_DEC_OLD = '''   /* Create the decoder once max_references is known. */
   if (!context->decoder) {
      if (!context->target)
         return VA_STATUS_ERROR_INVALID_CONTEXT;

      if (format == PIPE_VIDEO_FORMAT_MPEG4_AVC)
         context->templat.level = u_get_h264_level(context->templat.width,
            context->templat.height, &context->templat.max_references);

      context->decoder = drv->pipe->create_video_codec(drv->pipe,
         &context->templat);

      if (!context->decoder)
         return VA_STATUS_ERROR_ALLOCATION_FAILED;

      pipe_reference_init(&context->decoder->reference, 1);
      context->needs_begin_frame = true;
   }

   if (format == PIPE_VIDEO_FORMAT_VP9) {
      context->decoder->width =
         context->desc.vp9.picture_parameter.frame_width;
      context->decoder->height =
         context->desc.vp9.picture_parameter.frame_height;
   }'''
VA_DEC_NEW = '''   /* Sync template/decoder dimensions from parsed picture headers before codec creation
    * (avoids 64x64 DPB / Level 1.0 init when vlVaCreateContext clamped dummy dimensions). */
   uint32_t pic_w = 0, pic_h = 0;
   if (format == PIPE_VIDEO_FORMAT_VP9) {
      pic_w = context->desc.vp9.picture_parameter.frame_width;
      pic_h = context->desc.vp9.picture_parameter.frame_height;
   } else if (format == PIPE_VIDEO_FORMAT_MPEG4_AVC &&
              context->desc.h264.pps && context->desc.h264.pps->sps) {
      pic_w = (context->desc.h264.pps->sps->pic_width_in_mbs_minus1 + 1u) * 16u;
      pic_h = (context->desc.h264.pps->sps->pic_height_in_mbs_minus1 + 1u) * 16u;
   } else if (format == PIPE_VIDEO_FORMAT_HEVC &&
              context->desc.h265.pps && context->desc.h265.pps->sps) {
      pic_w = context->desc.h265.pps->sps->pic_width_in_luma_samples;
      pic_h = context->desc.h265.pps->sps->pic_height_in_luma_samples;
   }
   if (pic_w > context->templat.width)
      context->templat.width = pic_w;
   if (pic_h > context->templat.height)
      context->templat.height = pic_h;

   /* Create the decoder once max_references is known. */
   if (!context->decoder) {
      if (!context->target)
         return VA_STATUS_ERROR_INVALID_CONTEXT;

      if (format == PIPE_VIDEO_FORMAT_MPEG4_AVC)
         context->templat.level = u_get_h264_level(context->templat.width,
            context->templat.height, &context->templat.max_references);

      context->decoder = drv->pipe->create_video_codec(drv->pipe,
         &context->templat);

      if (!context->decoder)
         return VA_STATUS_ERROR_ALLOCATION_FAILED;

      pipe_reference_init(&context->decoder->reference, 1);
      context->needs_begin_frame = true;
   }

   if (pic_w > 0 && pic_h > 0 &&
       (format == PIPE_VIDEO_FORMAT_VP9 ||
        format == PIPE_VIDEO_FORMAT_MPEG4_AVC ||
        format == PIPE_VIDEO_FORMAT_HEVC)) {
      context->decoder->width = pic_w;
      context->decoder->height = pic_h;
   }'''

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
    patch_once(TMZ_P, VKVER_OLD, VKVER_NEW)
    patch_once(INST_H_P, RADV_API_OLD, RADV_API_NEW)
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
    patch_once(UGC_P, UGC_FALLBACK_OLD, UGC_FALLBACK_NEW)
    patch_once(UGC_P, UGC_SWITCH_OLD, UGC_SWITCH_NEW)
    patch_once(UG_P, UG_DEFAULT_OLD, UG_DEFAULT_NEW)
    patch_once(VKA_P, VKA_DEFAULT_OLD, VKA_DEFAULT_NEW)
elif DRIVER == 'vaapi':
    patch_once(VA_CTX_P, VA_CTX_OLD, VA_CTX_NEW)
    patch_once(VA_DEC_P, VA_DEC_OLD, VA_DEC_NEW)
else:
    print('no patches for', DRIVER)
