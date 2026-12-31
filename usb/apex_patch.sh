#!/system/bin/sh
# Run by init right after apexd has activated all APEXes (and before zygote): bind the SHA-NI-free libcrypto (our source-built
# BoringSSL, or Google's with the SHA-NI patch) over every APEX copy whose sha256 a MANIFEST apex line names. Mounts go into init's (default) namespace.
# The "apex" lines of patched/MANIFEST (tools/port_build.py) give the path inside an APEX, the sha256 of the original
# and the patched file; a copy with any other hash is left alone and logged, so a new Google build shows up here.
_gbos=${GBOS_ROOT:-/postinstall/gbos}
_apex=${GBOS_APEX_ROOT:-/apex}
_mount=${GBOS_MOUNT:-mount}
_getprop=${GBOS_GETPROP:-getprop}
_hot_dir=${GBOS_ISA_HOT_DIR:-/dev/.gbos-isa-hot}
_mounts=${GBOS_MOUNTS:-/proc/mounts}
_log() {
  if [ -n "${GBOS_LOG_FILE:-}" ]; then
    printf '%s\n' "$*" >> "$GBOS_LOG_FILE"
  else
    log -t gbos "$*"
  fi
}

M=$_gbos/patched/MANIFEST
if [ -f "$M" ]; then
  _prev_p=
  ours=
  _patched=" "
  while read -r kind rel want file rest; do
    [ "$kind" = apex ] || continue
    P=$_gbos/$file
    [ -f "$P" ] || { _log "apex_patch: $P missing"; continue; }
    # several apex lines may name the same file (our BoringSSL replaces more than one original): cache ours hash and skip bound targets
    if [ "$P" != "$_prev_p" ]; then
      _prev_p=$P
      ours=$(sha256sum "$P" | cut -d' ' -f1)
    fi
    _cands=""
    for d in "$_apex"/*; do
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
        "$_mount" -o bind "$P" "$f" && { _patched="$_patched$f "; _log "apex_patch: patched $f"; } || _log "apex_patch: bind FAILED $f"
      else
        _log "apex_patch: $f left alone (sha256 $have, patch is for $want)"
      fi
    done <<EOF
$_batch
EOF
  done < "$M"
else
  _log "apex_patch: $M missing"
fi

# Opt-in hot Zen 3 isa_emu bypasses (ISA_HOT_PATCHES=1 in gbos.cfg -> ro.gbos.isa_hot_patches=1).
# Prefers tiny POSIX printf+dd .patch files reconstructed into a dedicated tmpfs (/dev/.gbos-isa-hot,
# which survives switch_root), falling back to full pre-patched binaries if present.
_ih_mounted=0
_ih_ensure_tmpfs() {
  [ "$_ih_mounted" = 1 ] && return 0
  if [ -r "$_mounts" ] && grep -q " $_hot_dir " "$_mounts" 2>/dev/null; then
    _ih_mounted=1
    return 0
  fi
  mkdir -p "$_hot_dir" || { _log "apex_patch: isa_hot cannot create $_hot_dir"; return 1; }
  if "$_mount" -t tmpfs -o size=16m,mode=0755 tmpfs "$_hot_dir"; then
    _ih_mounted=1
    return 0
  fi
  _log "apex_patch: isa_hot tmpfs mount FAILED on $_hot_dir"
  return 1
}

_ih_apply_patch() {
  _ap_patch=$1; _ap_tgt=$2; _ap_want=$3; _ap_mode=$4; _ap_have=$5
  _ap_orig=; _ap_new=
  while read -r _ap_k _ap_v _ap_rest; do
    case "$_ap_k" in
      orig) [ -z "$_ap_orig" ] && _ap_orig=$_ap_v ;;
      new)  [ -z "$_ap_new" ]  && _ap_new=$_ap_v ;;
    esac
  done < "$_ap_patch"
  if [ -z "$_ap_orig" ] || [ -z "$_ap_new" ]; then
    _log "apex_patch: isa_hot invalid patch header in $_ap_patch"
    return 1
  fi
  if [ "$_ap_orig" != "$_ap_want" ]; then
    _log "apex_patch: isa_hot $_ap_patch orig $_ap_orig != expected $_ap_want"
    return 1
  fi
  if [ "$_ap_have" = "$_ap_new" ]; then
    _log "apex_patch: isa_hot $_ap_tgt already patched"
    return 0
  fi
  if [ "$_ap_have" != "$_ap_orig" ]; then
    _log "apex_patch: isa_hot $_ap_tgt left alone (sha256 $_ap_have)"
    return 1
  fi
  _ih_ensure_tmpfs || return 1
  _ap_out="$_hot_dir/${_ap_tgt##*/}"
  if ! cp "$_ap_tgt" "$_ap_out" || ! chmod "$_ap_mode" "$_ap_out"; then
    rm -f "$_ap_out"
    _log "apex_patch: isa_hot copy to $_ap_out FAILED"
    return 1
  fi
  _ap_ok=1
  while read -r _ap_k _ap_o _ap_b _ap_rest; do
    [ "$_ap_k" = at ] || continue
    case "$_ap_o" in ''|*[!0-9]*) _ap_ok=0; break;; esac
    [ -n "$_ap_b" ] || { _ap_ok=0; break; }
    printf "$_ap_b" | dd of="$_ap_out" bs=1 seek="$_ap_o" conv=notrunc 2>/dev/null || { _ap_ok=0; break; }
  done < "$_ap_patch"
  if [ "$_ap_ok" != 1 ]; then
    rm -f "$_ap_out"
    _log "apex_patch: isa_hot patch apply FAILED for $_ap_tgt"
    return 1
  fi
  _ap_got=$(sha256sum "$_ap_out" 2>/dev/null | cut -d' ' -f1)
  if [ "$_ap_got" != "$_ap_new" ]; then
    rm -f "$_ap_out"
    _log "apex_patch: isa_hot sha256 mismatch for $_ap_tgt (got ${_ap_got:-missing}, expected $_ap_new)"
    return 1
  fi
  if command -v chcon >/dev/null 2>&1; then
    _ap_ctx=$(ls -Zd "$_ap_tgt" 2>/dev/null)
    _ap_ctx=${_ap_ctx%% *}
    case "$_ap_ctx" in
      u:object_r:*) chcon "$_ap_ctx" "$_ap_out" 2>/dev/null || true ;;
    esac
  fi
  if "$_mount" -o bind "$_ap_out" "$_ap_tgt"; then
    _log "apex_patch: isa_hot patched $_ap_tgt (from ${_ap_patch##*/}, sha256 $_ap_new)"
    return 0
  fi
  rm -f "$_ap_out"
  _log "apex_patch: isa_hot bind FAILED $_ap_tgt"
  return 1
}

if command -v "$_getprop" >/dev/null 2>&1 && [ "$("$_getprop" ro.gbos.isa_hot_patches)" = 1 ]; then
  _ih_cands=""
  for _spec in \
    "$_apex/com.android.runtime/lib64/bionic/libc.so:cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91:0644:$_gbos/patched/libc.patch:$_gbos/patched/libc.so" \
    "$_apex/com.android.runtime/bin/linker64:72a818e0c73483b9b6946348d689a5009f8a1fc9067f533f75a4083cc6161856:0755:$_gbos/patched/linker64.patch:$_gbos/patched/linker64" \
    "$_apex/com.android.media.swcodec/lib64/libFraunhoferAAC.so:563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f:0644:$_gbos/patched/libFraunhoferAAC.patch:$_gbos/patched/libFraunhoferAAC.so"; do
    _t=${_spec%%:*}; _r=${_spec#*:}; _r=${_r#*:}; _r=${_r#*:}; _pf=${_r%%:*}; _fb=${_r#*:}
    if [ -f "$_t" ] && { [ -f "$_pf" ] || [ -f "$_fb" ]; }; then
      _ih_cands="$_ih_cands $_t"
    fi
  done
  if [ -n "$_ih_cands" ]; then
    _ih_hashes=$(sha256sum $_ih_cands 2>/dev/null)
    while read -r _ih_h _ih_f; do
      [ -n "$_ih_f" ] || continue
      case "$_ih_f" in
        "$_apex"/com.android.runtime/lib64/bionic/libc.so)
          _w=cb7b088eaf73ea0100a91d4c40052c519bb5809e64e1dd1168604bfeb74bea91
          _m=0644
          _pf=$_gbos/patched/libc.patch
          _fb=$_gbos/patched/libc.so ;;
        "$_apex"/com.android.runtime/bin/linker64)
          _w=72a818e0c73483b9b6946348d689a5009f8a1fc9067f533f75a4083cc6161856
          _m=0755
          _pf=$_gbos/patched/linker64.patch
          _fb=$_gbos/patched/linker64 ;;
        "$_apex"/com.android.media.swcodec/lib64/libFraunhoferAAC.so)
          _w=563e55c24db2b840885e899b355ee9e2e143c32e07f341dc2f8ba78a61ad2c0f
          _m=0644
          _pf=$_gbos/patched/libFraunhoferAAC.patch
          _fb=$_gbos/patched/libFraunhoferAAC.so ;;
        *) continue ;;
      esac
      if [ -f "$_pf" ]; then
        _ih_apply_patch "$_pf" "$_ih_f" "$_w" "$_m" "$_ih_h" || true
      elif [ "$_ih_h" = "$_w" ]; then
        "$_mount" -o bind "$_fb" "$_ih_f" && _log "apex_patch: isa_hot patched $_ih_f" || _log "apex_patch: isa_hot bind FAILED $_ih_f"
      else
        _log "apex_patch: isa_hot $_ih_f left alone (sha256 $_ih_h)"
      fi
    done <<EOF
$_ih_hashes
EOF
  fi
fi
