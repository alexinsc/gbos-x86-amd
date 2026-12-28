#!/bin/sh
# Ignore the Colorspace property on eDP (AMD) when no HDR_OUTPUT_METADATA is set.
# On SDR-only laptops, Google's drm_hwcomposer can set eDP Colorspace to BT2020_RGB while SurfaceFlinger
# outputs sRGB (has_wide_color_display=false), making panels whose EDID lists BT2020RGB (e.g., issue 39,
# Lenovo 83KG LEN145WQ+) map sRGB into BT.2020 and look pale.
# However, unconditionally forcing DRM_MODE_COLORIMETRY_DEFAULT on eDP would silently break true 10-bit
# HDR10 + BT.2020 on HDR OLED eDP panels (e.g., Samsung SDC4171) where hwc3-drm sets HDR_OUTPUT_METADATA
# (ST.2084 PQ or persistent-HDR metadata) alongside BT2020_RGB. Therefore, only fall back to
# DRM_MODE_COLORIMETRY_DEFAULT on eDP when !connector_state->hdr_output_metadata; external DP/HDMI and
# HDR-active eDP streams honour connector_state->colorspace unchanged.
# Idempotent (also upgrades trees patched by the earlier unconditional version of this script).
set -e
cd "${KSRC:-/build/src}/drivers/gpu/drm/amd/display/amdgpu_dm"
if grep -q 'kernel/isa_emu_patch/amdgpu_edp_colorspace.sh' amdgpu_dm.c && \
   grep -q '!connector_state->hdr_output_metadata' amdgpu_dm.c; then
  echo already
  exit 0
fi
python3 - amdgpu_dm.c <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
upstream = """	enum dc_color_space color_space = COLOR_SPACE_SRGB;

	switch (connector_state->colorspace) {
"""
prev_patch = """	enum dc_color_space color_space = COLOR_SPACE_SRGB;
	enum drm_colorspace colorspace = connector_state->colorspace;

	/* gbos: eDP always gets the default colorimetry (kernel/isa_emu_patch/amdgpu_edp_colorspace.sh). */
	if (connector_state->connector &&
	    connector_state->connector->connector_type == DRM_MODE_CONNECTOR_eDP)
		colorspace = DRM_MODE_COLORIMETRY_DEFAULT;

	switch (colorspace) {
"""
new = """	enum dc_color_space color_space = COLOR_SPACE_SRGB;
	enum drm_colorspace colorspace = connector_state->colorspace;

	/* gbos: eDP falls back to default colorimetry only when HDR metadata is absent (kernel/isa_emu_patch/amdgpu_edp_colorspace.sh). */
	if (connector_state->connector &&
	    connector_state->connector->connector_type == DRM_MODE_CONNECTOR_eDP &&
	    !connector_state->hdr_output_metadata)
		colorspace = DRM_MODE_COLORIMETRY_DEFAULT;

	switch (colorspace) {
"""
if s.count(upstream) == 1:
    s = s.replace(upstream, new)
elif s.count(prev_patch) == 1:
    s = s.replace(prev_patch, new)
else:
    raise AssertionError("anchor mismatch")
open(p, 'w').write(s)
EOF
grep -n -B3 -A5 'kernel/isa_emu_patch/amdgpu_edp_colorspace.sh' amdgpu_dm.c
