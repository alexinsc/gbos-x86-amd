#!/system/bin/sh
# Icon packs: gbOS86 Control > Settings > General > Icon pack. Root, started by sysupdate.sh (the Control app's request) and by init
# (service gbos_icons, "watch"). The work is done by icon-tool.jar (icon-tool/): "render" reads the pack without root, "apply" swaps.
#   icons.sh set USER PACK      use this icon pack ("none": every app's own icon)
#   icons.sh status USER        pack=PACKAGE or pack=none, and the last run's numbers
#   icons.sh sync USER          the chosen pack once more (new and updated apps)
#   icons.sh watch              sync now, and again whenever an app was installed, updated or removed. Ends when no pack is chosen.
# /data/misc/gbos86/icons (root only): choice.USER, state.USER, last.USER, icon-tool.jar. Pictures: a folder of the shell user, deleted after use.
# GBOS_ICONS_*: tests only.
IC_G=${GBOS_ICONS_G:-/postinstall/gbos}
IC_D=${GBOS_ICONS_DIR:-/data/misc/gbos86/icons}
IC_W=${GBOS_ICONS_WORK:-/data/local/tmp/gbos-icons}
IC_WAIT=${GBOS_ICONS_WAIT:-10}      # seconds between tries before the first unlock
IC_QUIET=${GBOS_ICONS_QUIET:-4}     # seconds without another change before the icons are looked at
IC_BOOT=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
umask 077

ic_die() { echo "$*"; exit 1; }
ic_user() { case "$1" in ''|*[!0-9]*) ic_die "bad user";; esac; }
ic_tool() { CLASSPATH=$IC_D/icon-tool.jar app_process /system/bin org.gbos86.icons.Main "$@" 2>&1; }

ic_lock() {
  _i=0
  until mkdir "$IC_D/lock" 2>/dev/null; do
    _p=$(cat "$IC_D/lock/pid" 2>/dev/null)
    [ "$(cat "$IC_D/lock/boot" 2>/dev/null)" = "$IC_BOOT" ] || _p=${_p:+gone}      # from before a restart: the number may be another program's now
    if [ -z "$_p" ] && [ $_i -gt 5 ] || { [ -n "$_p" ] && [ ! -d "/proc/$_p" ]; }; then rm -rf "$IC_D/lock"; continue; fi
    _i=$((_i + 1)); [ $_i -gt 120 ] && ic_die "another change is still running"
    sleep 1
  done
  echo "$IC_BOOT" > "$IC_D/lock/boot"; echo $$ > "$IC_D/lock/pid"; IC_LOCKED=1
}
ic_end() { [ -n "$IC_LOCKED" ] && rm -rf "$IC_D/lock" "$IC_W"; }
trap ic_end EXIT

ic_prepare() {
  mkdir -p "$IC_D" && chmod 700 "$IC_D" || ic_die "cannot make $IC_D"
  cmp -s "$IC_G/icon-tool.jar" "$IC_D/icon-tool.jar" && return 0
  # Android refuses code that anybody could write to
  cp "$IC_G/icon-tool.jar" "$IC_D/icon-tool.part" && chmod 400 "$IC_D/icon-tool.part" && mv -f "$IC_D/icon-tool.part" "$IC_D/icon-tool.jar" \
    || ic_die "cannot copy icon-tool.jar"
}

ic_run() { # USER PACK: render, then apply. 3 = the user has not unlocked yet
  rm -rf "$IC_W"; mkdir -p "$IC_W" && chmod 700 "$IC_W" || return 1
  [ -f "$IC_D/state.$1" ] && cp "$IC_D/state.$1" "$IC_W/state.txt" && chmod 644 "$IC_W/state.txt"
  chown -R 2000:2000 "$IC_W"
  ic_tool render "$1" "$2" "$IC_W" || return $?
  # Android's idmap service may read files of this type only; as shell_data_file it refuses them ("commit failed") when SELinux blocks
  chcon -R u:object_r:apk_tmp_file:s0 "$IC_W" 2>/dev/null
  ic_tool apply "$1" "$IC_W" "$IC_D/state.$1"
}

ic_sync() { # USER
  _pk=$(cat "$IC_D/choice.$1" 2>/dev/null)
  [ -n "$_pk" ] || return 0
  if ! pm path --user "$1" "$_pk" >/dev/null 2>&1; then
    sleep "$IC_WAIT"                                      # gone for a moment while it is updated?
    if ! pm path --user "$1" "$_pk" >/dev/null 2>&1; then
      ic_tool clear "$1" "$IC_D/state.$1" > "$IC_D/last.$1"; _r=$?
      [ $_r = 0 ] && { rm -f "$IC_D/choice.$1"; echo "The icon pack was removed: every app has its own icon again."; }
      return $_r
    fi
  fi
  ic_run "$1" "$_pk" > "$IC_D/last.new"; _r=$?
  if [ $_r = 4 ]; then rm -f "$IC_D/state.$1"; ic_run "$1" "$_pk" > "$IC_D/last.new"; _r=$?; fi
  mv -f "$IC_D/last.new" "$IC_D/last.$1"
  return $_r
}

ic_status() { # USER
  _pk=$(cat "$IC_D/choice.$1" 2>/dev/null)
  echo "pack=${_pk:-none}"
  [ -n "$_pk" ] || return 0
  grep -E '^(icons|kept|changed|error)=' "$IC_D/last.$1" 2>/dev/null
  return 0
}

ic_watch() {
  ls "$IC_D"/choice.* >/dev/null 2>&1 || exit 0
  ic_all
  # Android writes packages.list anew after every install, update and removal
  inotifyd - /data/system:y 2>/dev/null | while read -r _ev _dir _file; do
    [ "$_file" = packages.list ] || continue
    while read -r -t "$IC_QUIET" _ev; do :; done
    ls "$IC_D"/choice.* >/dev/null 2>&1 || { kill -TERM "$(ic_child inotifyd)" 2>/dev/null; break; }
    ic_all
  done
}
ic_child() { for _s in /proc/[0-9]*/stat; do read -r _a _b _c _e _f < "$_s" 2>/dev/null; [ "$_e" = "$$" ] && [ "$_b" = "($1)" ] && echo "$_a"; done; }
ic_all() {
  for _c in "$IC_D"/choice.*; do
    [ -f "$_c" ] || continue
    _us=${_c##*.}
    while :; do
      ( ic_lock; ic_sync "$_us" >/dev/null; _r=$?; ic_end; exit $_r ); [ $? = 3 ] || break   # a subshell has no EXIT trap
      sleep "$IC_WAIT"
    done
  done
}

case "${1:-}" in
  set)
    ic_user "$2"
    case "$3" in ''|*[!A-Za-z0-9_.]*) ic_die "bad pack name";; esac
    ic_prepare; ic_lock
    if [ "$3" = none ]; then
      ic_tool clear "$2" "$IC_D/state.$2" > "$IC_D/last.$2" || { tail -n 3 "$IC_D/last.$2"; exit 1; }
      rm -f "$IC_D/choice.$2"
    else
      pm path --user "$2" "$3" >/dev/null 2>&1 || ic_die "this icon pack is not installed"
      _was=$(cat "$IC_D/choice.$2" 2>/dev/null)
      echo "$3" > "$IC_D/choice.$2"
      ic_sync "$2"; _r=$?
      if [ $_r != 0 ]; then
        if [ -n "$_was" ]; then echo "$_was" > "$IC_D/choice.$2"; else rm -f "$IC_D/choice.$2"; fi
        tail -n 3 "$IC_D/last.$2"; exit 1
      fi
      setprop ctl.start gbos_icons 2>/dev/null         # does nothing when it runs already
    fi
    ic_status "$2";;
  status) ic_user "$2"; ic_status "$2";;
  sync) ic_user "$2"; ic_prepare; ic_lock; ic_sync "$2" || exit $?; ic_status "$2";;
  watch) ls "$IC_D"/choice.* >/dev/null 2>&1 || exit 0; ic_prepare; ic_watch;;
  *) ic_die "usage: icons.sh set USER PACK|none | status USER | sync USER | watch";;
esac
