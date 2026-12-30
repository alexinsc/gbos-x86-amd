#!/system/bin/sh
# Run by init right after apexd has activated all APEXes (and before zygote): bind the SHA-NI-free libcrypto (our source-built
# BoringSSL, or Google's with the SHA-NI patch) over every APEX copy whose sha256 a MANIFEST apex line names. Mounts go into init's (default) namespace.
# The "apex" lines of patched/MANIFEST (tools/port_build.py) give the path inside an APEX, the sha256 of the original
# and the patched file; a copy with any other hash is left alone and logged, so a new Google build shows up here.
M=/postinstall/gbos/patched/MANIFEST
[ -f $M ] || { log -t gbos "apex_patch: $M missing"; exit 0; }
_prev_p=
ours=
_patched=" "
while read -r kind rel want file rest; do
  [ "$kind" = apex ] || continue
  P=/postinstall/gbos/$file
  [ -f $P ] || { log -t gbos "apex_patch: $P missing"; continue; }
  # several apex lines may name the same file (our BoringSSL replaces more than one original): cache ours hash and skip bound targets
  if [ "$P" != "$_prev_p" ]; then
    _prev_p=$P
    ours=$(sha256sum "$P" | cut -d' ' -f1)
  fi
  _cands=""
  for d in /apex/*; do
    case $d in *@*) continue;; esac
    f=$d/$rel
    [ -f "$f" ] || continue
    case "$_patched" in *" $f "*) continue;; esac
    _cands="$_cands $f"
  done
  [ -n "$_cands" ] || continue
  _batch=$(sha256sum $_cands 2>/dev/null)
  while read -r have f; do
    [ -n "$f" ] || continue
    [ "$have" = "$ours" ] && { _patched="$_patched$f "; continue; }
    if [ "$have" = "$want" ]; then
      mount -o bind "$P" "$f" && { _patched="$_patched$f "; log -t gbos "apex_patch: patched $f"; } || log -t gbos "apex_patch: bind FAILED $f"
    else
      log -t gbos "apex_patch: $f left alone (sha256 $have, patch is for $want)"
    fi
  done <<EOF
$_batch
EOF
done < $M

# Opt-in hot Zen 3 isa_emu bypasses (ISA_HOT_PATCHES=1 in gbos.cfg -> ro.gbos.isa_hot_patches=1)
if command -v getprop >/dev/null 2>&1 && [ "$(getprop ro.gbos.isa_hot_patches)" = 1 ]; then
  _ih_cands=""
  for _spec in \
    "/apex/com.android.runtime/lib64/bionic/libc.so:cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91:/postinstall/gbos/patched/libc.so" \
    "/apex/com.android.runtime/bin/linker64:72a818e0c73483b9b6946348d089a5009f8a1fc9067f533f75a4083cc6161856:/postinstall/gbos/patched/linker64" \
    "/apex/com.android.media.swcodec/lib64/libFraunhoferAAC.so:563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f:/postinstall/gbos/patched/libFraunhoferAAC.so"; do
    _t=${_spec%%:*}; _rest=${_spec#*:}; _p=${_rest#*:}
    [ -f "$_t" ] && [ -f "$_p" ] && _ih_cands="$_ih_cands $_t"
  done
  if [ -n "$_ih_cands" ]; then
    _ih_hashes=$(sha256sum $_ih_cands 2>/dev/null)
    while read -r _ih_h _ih_f; do
      [ -n "$_ih_f" ] || continue
      case "$_ih_f" in
        /apex/com.android.runtime/lib64/bionic/libc.so)
          _w=cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91
          _p=/postinstall/gbos/patched/libc.so ;;
        /apex/com.android.runtime/bin/linker64)
          _w=72a818e0c73483b9b6946348d089a5009f8a1fc9067f533f75a4083cc6161856
          _p=/postinstall/gbos/patched/linker64 ;;
        /apex/com.android.media.swcodec/lib64/libFraunhoferAAC.so)
          _w=563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f
          _p=/postinstall/gbos/patched/libFraunhoferAAC.so ;;
        *) continue ;;
      esac
      if [ "$_ih_h" = "$_w" ]; then
        mount -o bind "$_p" "$_ih_f" && log -t gbos "apex_patch: isa_hot patched $_ih_f" || log -t gbos "apex_patch: isa_hot bind FAILED $_ih_f"
      else
        log -t gbos "apex_patch: isa_hot $_ih_f left alone (sha256 $_ih_h)"
      fi
    done <<EOF
$_ih_hashes
EOF
  fi
fi
