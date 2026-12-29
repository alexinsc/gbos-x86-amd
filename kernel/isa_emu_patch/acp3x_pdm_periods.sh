#!/bin/sh
# Run inside the kernel source root (/build/src). Idempotent.
# 1. Relax AMD ACP3x Renoir PDM DMA period constraints so Android's dras/tinyalsa
#    can negotiate hw_params cleanly for both normal (10-20 ms) and FAST/VoiceComm
#    (2.5-40 ms) capture without failing with -EINVAL.
# 2. Fix ACP3x close/reopen IRQ lockup (upstream 0c06c4ce0206 |= -> &=), sticky
#    ACP_EXTERNAL_INTR_STAT on edge-triggered MSI, monotonic pointer wraparound
#    on <4s reopen (> -> >=), and open() returning +1 instead of 0.
set -e
H=sound/soc/amd/renoir/rn_acp3x.h
C=sound/soc/amd/renoir/acp3x-pdm-dma.c
[ -f "$H" ] || { echo "acp3x_pdm_periods: missing $H" >&2; exit 1; }
[ -f "$C" ] || { echo "acp3x_pdm_periods: missing $C" >&2; exit 1; }

sed -i \
  -e 's/^#define CAPTURE_MIN_NUM_PERIODS[[:space:]]\+[0-9]\+$/#define CAPTURE_MIN_NUM_PERIODS     2/' \
  -e 's/^#define CAPTURE_MAX_NUM_PERIODS[[:space:]]\+[0-9]\+$/#define CAPTURE_MAX_NUM_PERIODS     8/' \
  -e 's/^#define CAPTURE_MIN_PERIOD_SIZE[[:space:]]\+[0-9]\+$/#define CAPTURE_MIN_PERIOD_SIZE     512/' \
  -e 's/^#define CAPTURE_MAX_PERIOD_SIZE[[:space:]]\+[0-9]\+$/#define CAPTURE_MAX_PERIOD_SIZE     16384/' \
  "$H"

grep -qx '#define CAPTURE_MIN_NUM_PERIODS     2' "$H" || { echo "acp3x_pdm_periods: MIN_NUM_PERIODS patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MAX_NUM_PERIODS     8' "$H" || { echo "acp3x_pdm_periods: MAX_NUM_PERIODS patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MIN_PERIOD_SIZE     512' "$H" || { echo "acp3x_pdm_periods: MIN_PERIOD_SIZE patch failed" >&2; exit 1; }
grep -qx '#define CAPTURE_MAX_PERIOD_SIZE     16384' "$H" || { echo "acp3x_pdm_periods: MAX_PERIOD_SIZE patch failed" >&2; exit 1; }

python3 - "$C" <<'PY'
import sys

path = sys.argv[1]
src = open(path, 'r').read()

patches = [
    (
        'disable_pdm_interrupts bitwise fix (0c06c4ce0206)',
        '\text_int_ctrl |= ~PDM_DMA_INTR_MASK;\n',
        '\text_int_ctrl &= ~PDM_DMA_INTR_MASK;\n',
    ),
    (
        'pdm_irq_handler always W1C-clear BIT(PDM_DMA_STAT)',
        '\tif ((val & BIT(PDM_DMA_STAT)) && rn_pdm_data->capture_stream) {\n'
        '\t\trn_writel(BIT(PDM_DMA_STAT), rn_pdm_data->acp_base +\n'
        '\t\t\t  ACP_EXTERNAL_INTR_STAT);\n'
        '\t\tsnd_pcm_period_elapsed(rn_pdm_data->capture_stream);\n'
        '\t\tcap_flag = 1;\n'
        '\t}\n',
        '\tif (val & BIT(PDM_DMA_STAT)) {\n'
        '\t\trn_writel(BIT(PDM_DMA_STAT), rn_pdm_data->acp_base +\n'
        '\t\t\t  ACP_EXTERNAL_INTR_STAT);\n'
        '\t\tif (rn_pdm_data->capture_stream)\n'
        '\t\t\tsnd_pcm_period_elapsed(rn_pdm_data->capture_stream);\n'
        '\t\tcap_flag = 1;\n'
        '\t}\n',
    ),
    (
        'stop_pdm_dma W1C-clear pending PDM IRQ status',
        '\trn_writel(0x01, acp_base + ACP_WOV_PDM_FIFO_FLUSH);\n'
        '\treturn 0;\n',
        '\trn_writel(0x01, acp_base + ACP_WOV_PDM_FIFO_FLUSH);\n'
        '\trn_writel(BIT(PDM_DMA_STAT), acp_base + ACP_EXTERNAL_INTR_STAT);\n'
        '\treturn 0;\n',
    ),
    (
        'acp_pdm_dma_open 64B step, W1C stale IRQ, return 0',
        '\tenable_pdm_interrupts(adata->acp_base);\n'
        '\n'
        '\tif (substream->stream == SNDRV_PCM_STREAM_CAPTURE)\n'
        '\t\tadata->capture_stream = substream;\n'
        '\n'
        '\tpdm_data->acp_base = adata->acp_base;\n'
        '\truntime->private_data = pdm_data;\n'
        '\treturn ret;\n',
        '\tret = snd_pcm_hw_constraint_step(runtime, 0,\n'
        '\t\t\t\t\t SNDRV_PCM_HW_PARAM_PERIOD_BYTES, 64);\n'
        '\tif (ret < 0) {\n'
        '\t\tdev_err(component->dev, "set period step constraint failed\\n");\n'
        '\t\tkfree(pdm_data);\n'
        '\t\treturn ret;\n'
        '\t}\n'
        '\n'
        '\trn_writel(BIT(PDM_DMA_STAT), adata->acp_base + ACP_EXTERNAL_INTR_STAT);\n'
        '\tenable_pdm_interrupts(adata->acp_base);\n'
        '\n'
        '\tif (substream->stream == SNDRV_PCM_STREAM_CAPTURE)\n'
        '\t\tadata->capture_stream = substream;\n'
        '\n'
        '\tpdm_data->acp_base = adata->acp_base;\n'
        '\truntime->private_data = pdm_data;\n'
        '\treturn 0;\n',
    ),
    (
        'acp_pdm_dma_pointer unsigned >= wrap fix',
        '\tif (bytescount > rtd->bytescount)\n'
        '\t\tbytescount -= rtd->bytescount;\n',
        '\tif (bytescount >= rtd->bytescount)\n'
        '\t\tbytescount -= rtd->bytescount;\n'
        '\telse\n'
        '\t\tbytescount = 0;\n',
    ),
]

changed = False
for desc, old, new in patches:
    if new in src:
        continue
    cnt = src.count(old)
    if cnt != 1:
        sys.exit(f'acp3x_pdm_periods: anchor for "{desc}" found {cnt} times in {path}')
    src = src.replace(old, new, 1)
    changed = True

if changed:
    with open(path, 'w') as f:
        f.write(src)
PY

echo "acp3x_pdm_periods: OK (periods 2..8, period_bytes 512..16384, max_buffer 131072 + IRQ/pointer/open fixes)"
