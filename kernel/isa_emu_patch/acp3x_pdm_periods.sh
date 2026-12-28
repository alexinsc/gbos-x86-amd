#!/bin/sh
# Run inside the kernel source root (/build/src). Idempotent.
# Relax AMD ACP3x Renoir PDM DMA period constraints so Android's dras/tinyalsa
# (which opens hw:acp,0 with period_count=2, period_size=480|960 S32_LE stereo = 3840|7680 B)
# can negotiate hw_params cleanly instead of failing with -EINVAL.
set -e
H=sound/soc/amd/renoir/rn_acp3x.h
[ -f "$H" ] || { echo "acp3x_pdm_periods: missing $H" >&2; exit 1; }

sed -i \
  -e 's/^#define CAPTURE_MIN_NUM_PERIODS[[:space:]]\+[0-9]\+$/#define CAPTURE_MIN_NUM_PERIODS     2/' \
  -e 's/^#define CAPTURE_MAX_NUM_PERIODS[[:space:]]\+[0-9]\+$/#define CAPTURE_MAX_NUM_PERIODS     8/' \
  -e 's/^#define CAPTURE_MIN_PERIOD_SIZE[[:space:]]\+[0-9]\+$/#define CAPTURE_MIN_PERIOD_SIZE     1024/' \
  "$H"

grep -qx '#define CAPTURE_MIN_NUM_PERIODS     2' "$H" || { echo "acp3x_pdm_periods: MIN_NUM_PERIODS patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MAX_NUM_PERIODS     8' "$H" || { echo "acp3x_pdm_periods: MAX_NUM_PERIODS patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MIN_PERIOD_SIZE     1024' "$H" || { echo "acp3x_pdm_periods: MIN_PERIOD_SIZE patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MAX_PERIOD_SIZE     8192' "$H" || { echo "acp3x_pdm_periods: MAX_PERIOD_SIZE unexpected" >&2; exit 1; }
echo "acp3x_pdm_periods: OK (periods 2..8, period_bytes 1024..8192, max_buffer 65536)"
