#!/system/bin/sh
# gbOS86 System flags (ported from Stark869/project-dessert-x86): hidden Android switches set from gbos.cfg.
#   system_flags.sh early LOG KEY=VALUE...   at "on boot", before SystemUI and the launcher read the properties
#   system_flags.sh late  LOG KEY=VALUE...   at boot_completed: reserved for late/settings-service flags
# An empty value means the option is not set. The default of every option is Google's own behaviour, reached by taking
# our value away rather than writing a copy of Google's. Only a value this script set itself is taken away (marker
# persist.gbos.flag.<key>), so a value set by hand in a root shell stays until the option is explicitly used.
# Supported keys (early): UI_BLUR, WINDOW_CORNERS, WINDOW_SHADOWS, WINDOW_LIMIT, DESK_LIMIT.
# Invalid values are logged and ignored without overwriting any existing property value.
MODE=${1:-}; LOG=${2:-/dev/null}
[ $# -ge 2 ] && shift 2
say() { echo "$(date +%T 2>/dev/null) $MODE: $*" >> "$LOG" 2>/dev/null; }

opt() { # KEY ARGS...: the value given for KEY
  _ok=$1; shift
  for _oa in "$@"; do
    case "$_oa" in
      "$_ok="*) echo "${_oa#*=}"; return 0;;
    esac
  done
}
marked() { [ "$(getprop "persist.gbos.flag.$1")" = 1 ]; }
mark() { setprop "persist.gbos.flag.$1" "$2"; }

flag_prop() { # KEY PROPERTY VALUE: VALUE empty = Google's default (clear only if we set it)
  if [ -n "$3" ]; then
    if setprop "$2" "$3"; then mark "$1" 1; say "$1: $2=$3"; else say "$1: setprop $2 $3 failed"; fi
  elif marked "$1"; then
    if setprop "$2" ""; then mark "$1" ""; say "$1: $2 cleared (Google's default)"; else say "$1: clearing $2 failed"; fi
  fi
}

flag_switch() { # KEY OPTION PROPERTY OFF-VALUE ARGS...
  _fs_key=$1; _fs_opt=$2; _fs_prop=$3; _fs_off=$4; shift 4
  _fs_val=$(opt "$_fs_opt" "$@")
  case "$_fs_val" in
    0) flag_prop "$_fs_key" "$_fs_prop" "$_fs_off";;
    ''|1) flag_prop "$_fs_key" "$_fs_prop" "";;
    *) say "$_fs_key: $_fs_opt='$_fs_val' ignored (0 or 1)";;
  esac
}

flag_number() { # KEY OPTION PROPERTY ARGS... -- CHOICES...
  _fn_key=$1; _fn_opt=$2; _fn_prop=$3; shift 3
  _fn_val=
  while [ $# -gt 0 ]; do
    case "$1" in
      --) shift; break;;
      "$_fn_opt="*) _fn_val=${1#*=};;
    esac
    shift
  done
  case "$_fn_val" in
    ''|auto) flag_prop "$_fn_key" "$_fn_prop" "";;
    *)
      for _fn_c in "$@"; do
        if [ "$_fn_c" = "$_fn_val" ]; then
          flag_prop "$_fn_key" "$_fn_prop" "$_fn_val"
          return 0
        fi
      done
      say "$_fn_key: $_fn_opt='$_fn_val' ignored (auto, $*)"
      ;;
  esac
}

early() {
  flag_switch blur UI_BLUR persist.sysui.disableBlur true "$@"
  flag_switch corners WINDOW_CORNERS persist.wm.debug.desktop_use_rounded_corners false "$@"
  flag_switch shadows WINDOW_SHADOWS persist.wm.debug.desktop_use_window_shadows false "$@"
  flag_number windows WINDOW_LIMIT persist.wm.debug.desktop_max_task_limit "$@" -- 4 6 8 12
  flag_number desks DESK_LIMIT persist.wm.debug.desktop_max_desk_limit "$@" -- 2 6 8
}

late() {
  say "no late flags configured"
  return 0
}

case "$MODE" in
  early) early "$@";;
  late) late "$@";;
  *) echo "usage: system_flags.sh early|late LOG KEY=VALUE..." >&2; exit 2;;
esac
