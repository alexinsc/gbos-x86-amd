#!/system/bin/sh
# Run by init right after apexd has activated all APEXes (and before zygote): bind the SHA-NI-free libcrypto (our source-built
# BoringSSL, or Google's with the SHA-NI patch) over every APEX copy whose sha256 a MANIFEST apex line names. Mounts go into init's (default) namespace.
# The "apex" lines of patched/MANIFEST (tools/port_build.py) give the path inside an APEX, the sha256 of the original
# and the patched file; a copy with any other hash is left alone and logged, so a new Google build shows up here.
M=/postinstall/gbos/patched/MANIFEST
[ -f $M ] || { log -t gbos "apex_patch: $M missing"; exit 0; }
while read -r kind rel want file rest; do
  [ "$kind" = apex ] || continue
  P=/postinstall/gbos/$file
  [ -f $P ] || { log -t gbos "apex_patch: $P missing"; continue; }
  # several apex lines may name the same file (our BoringSSL replaces more than one original): a copy bound by an earlier line is skipped
  ours=$(sha256sum $P | cut -d' ' -f1)
  for d in /apex/*; do
    case $d in *@*) continue;; esac
    f=$d/$rel
    [ -f $f ] || continue
    have=$(sha256sum $f | cut -d' ' -f1)
    [ "$have" = "$ours" ] && continue
    if [ "$have" = "$want" ]; then
      mount -o bind $P $f && log -t gbos "apex_patch: patched $f" || log -t gbos "apex_patch: bind FAILED $f"
    else
      log -t gbos "apex_patch: $f left alone (sha256 $have, patch is for $want)"
    fi
  done
done < $M

# Opt-in hot Zen 3 isa_emu bypasses (ISA_HOT_PATCHES=1 in gbos.cfg -> ro.gbos.isa_hot_patches=1)
if command -v getprop >/dev/null 2>&1 && [ "$(getprop ro.gbos.isa_hot_patches)" = 1 ]; then
  for _spec in \
    "/apex/com.android.runtime/lib64/bionic/libc.so:cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91:/postinstall/gbos/patched/libc.so" \
    "/apex/com.android.runtime/bin/linker64:72a818e0c73483b9b6946348d689a5009f8a1fc9067f533f75a4083cc6161856:/postinstall/gbos/patched/linker64" \
    "/apex/com.android.media.swcodec/lib64/libFraunhoferAAC.so:563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f:/postinstall/gbos/patched/libFraunhoferAAC.so"; do
    _t=${_spec%%:*}; _rest=${_spec#*:}; _w=${_rest%%:*}; _p=${_rest#*:}
    [ -f "$_t" ] && [ -f "$_p" ] || continue
    _h=$(sha256sum "$_t" | cut -d' ' -f1)
    if [ "$_h" = "$_w" ]; then
      mount -o bind "$_p" "$_t" && log -t gbos "apex_patch: isa_hot patched $_t" || log -t gbos "apex_patch: isa_hot bind FAILED $_t"
    else
      log -t gbos "apex_patch: isa_hot $_t left alone (sha256 $_h)"
    fi
  done
fi
