#!/bin/sh
# Unit test for per-power-source CPU limits and AMD ABM panel power saving (gbos_cpu_limits, gbos_cpu_limits_watch,
# gbos_cpu_limits_config, gbos_cpu_limits_props, and gbos_amd_powertool coexistence) against fake sysfs trees.
# Sources directly from usb/optimize.sh / usb/hook.sh / usb/gbos.cfg when the marker blocks are integrated there;
# otherwise extracts the exact copy-ready blocks from /tmp/w5-power-spec.md.
#   sh tools/test_power_limits.sh        (also: busybox sh tools/test_power_limits.sh)
# Prints POWER_LIMITS_TEST_PASS on success.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
U=$HERE/../usb
SPEC=${POWER_SPEC:-/tmp/w5-power-spec.md}
T=$(mktemp -d "${TMPDIR:-/tmp}/powerlim.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n + 1)); echo "ok   $1"; }
bad() { n=$((n + 1)); fails=$((fails + 1)); echo "FAIL $1"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

extract_block() { # file marker_name out_file
  awk -v s="# --- $2 (" -v e="# --- end $2 ---" '
    index($0, s) == 1 { on=1 }
    on { print }
    on && $0 == e { exit }
  ' "$1" > "$3"
  [ -s "$3" ]
}

extract_spec_section() { # section_header fence_index(1-based) out_file
  awk -v hdr="$1" -v want="$2" '
    $0 == hdr { in_sec=1; next }
    in_sec && /^## / { exit }
    in_sec && /^```sh$/ { f++; if (f == want) { on=1; next } }
    on && /^```$/ { exit }
    on { print }
  ' "$SPEC" > "$3"
  [ -s "$3" ]
}

# Load gbos_cpu_limits block (optimize.sh if integrated, else /tmp/w5-power-spec.md)
if extract_block "$U/optimize.sh" "cpu limits" "$T/opt_limits.sh"; then
  SRC_OPT="usb/optimize.sh"
elif [ -f "$SPEC" ] && extract_spec_section "## 2. Exact Block for \`usb/optimize.sh\`" 1 "$T/opt_limits.sh"; then
  SRC_OPT="$SPEC"
else
  echo "FAIL: cpu limits block not found in $U/optimize.sh or $SPEC" >&2
  exit 1
fi

# Load gbos_cpu_limits_config / gbos_cpu_limits_props block (hook.sh if integrated, else /tmp/w5-power-spec.md)
if extract_block "$U/hook.sh" "cpu limits" "$T/hook_limits.sh"; then
  SRC_HOOK="usb/hook.sh"
elif [ -f "$SPEC" ] && extract_spec_section "## 3. Exact Block & Wiring for \`usb/hook.sh\`" 1 "$T/hook_limits.sh"; then
  SRC_HOOK="$SPEC"
else
  echo "FAIL: hook cpu limits block not found in $U/hook.sh or $SPEC" >&2
  exit 1
fi

# Load gbos.cfg option blocks (usb/gbos.cfg if integrated, else /tmp/w5-power-spec.md)
if grep -q '^#@option CPU_MAX_BAT$' "$U/gbos.cfg"; then
  CFG_SRC="$U/gbos.cfg"
elif [ -f "$SPEC" ] && extract_spec_section "## 4. Exact \`#@option\` Blocks for \`usb/gbos.cfg\`" 1 "$T/cfg_blocks.cfg"; then
  CFG_SRC="$T/cfg_blocks.cfg"
else
  echo "FAIL: #@option CPU_MAX_BAT not found in $U/gbos.cfg or $SPEC" >&2
  exit 1
fi

echo "# sources: opt=$SRC_OPT hook=$SRC_HOOK cfg=$CFG_SRC"

# Syntax check extracted blocks first
sh -n "$T/opt_limits.sh" && ok "syntax: optimize cpu-limits block (sh -n)" || bad "syntax: optimize cpu-limits block"
sh -n "$T/hook_limits.sh" && ok "syntax: hook cpu-limits block (sh -n)" || bad "syntax: hook cpu-limits block"

. "$T/opt_limits.sh"
. "$T/hook_limits.sh"

# Mock Android properties & hook log
PROPS=$T/props
LOG=$T/hook.log
getprop() { sed -n "s/^$1=//p" "$PROPS" 2>/dev/null | tail -n 1; }
setprop() { echo "$1=$2" >> "$PROPS"; }
log()     { echo "$*" >> "$LOG"; }

CPUSYS=$T/cpu
CPUFREQ=$T/cpu/cpufreq
PSUPPLY=$T/ps
DRMSYS=$T/drm
CPUSTATE=$T/st
KMSG=$T/kmsg
export CPUSYS CPUFREQ PSUPPLY DRMSYS CPUSTATE KMSG

supply() { # name type online [scope]
  mkdir -p "$PSUPPLY/$1"
  echo "$2" > "$PSUPPLY/$1/type"
  [ "$3" = - ] || echo "$3" > "$PSUPPLY/$1/online"
  [ -z "${4:-}" ] || echo "$4" > "$PSUPPLY/$1/scope"
}

mkpanel() { # connector_name initial_level
  mkdir -p "$DRMSYS/$1/amdgpu"
  echo "$2" > "$DRMSYS/$1/amdgpu/panel_power_savings"
}

mkamd() { # AMD Ryzen Zen 3 style (amd-pstate-epp, global cpufreq/boost, eDP panel)
  rm -rf "$T/cpu" "$T/ps" "$T/drm" "$T/st"
  : > "$PROPS"; : > "$KMSG"; : > "$LOG"
  mkdir -p "$CPUFREQ"
  echo 1 > "$CPUFREQ/boost"
  for x in 0:4463000 8:3800000; do
    p=$CPUFREQ/policy${x%:*}
    f=${x#*:}
    mkdir -p "$p"
    echo amd-pstate-epp > "$p/scaling_driver"
    echo powersave > "$p/scaling_governor"
    echo "$f" > "$p/cpuinfo_max_freq"
    echo "$f" > "$p/scaling_max_freq"
    echo 400000 > "$p/cpuinfo_min_freq"
    echo balance_performance > "$p/energy_performance_preference"
  done
  supply BAT0 Battery -
  supply AC Mains 0
  mkpanel card1-eDP-1 0
}

mkintel() { # Intel hybrid style (intel_pstate/no_turbo)
  rm -rf "$T/cpu" "$T/ps" "$T/drm" "$T/st"
  : > "$PROPS"; : > "$KMSG"; : > "$LOG"
  mkdir -p "$CPUFREQ" "$CPUSYS/intel_pstate"
  echo 0 > "$CPUSYS/intel_pstate/no_turbo"
  for x in 0:4800000 4:3600000; do
    p=$CPUFREQ/policy${x%:*}
    f=${x#*:}
    mkdir -p "$p"
    echo intel_pstate > "$p/scaling_driver"
    echo powersave > "$p/scaling_governor"
    echo "$f" > "$p/cpuinfo_max_freq"
    echo "$f" > "$p/scaling_max_freq"
    echo 400000 > "$p/cpuinfo_min_freq"
    echo balance_performance > "$p/energy_performance_preference"
  done
  supply BAT0 Battery -
  supply AC Mains 0
}

limits() { # bat_str ac_str [panel_val]
  setprop ro.gbos.cpu_limits_battery "$1"
  setprop ro.gbos.cpu_limits_ac "$2"
  [ -n "${3:-}" ] && setprop ro.gbos.panel_power_saving "$3"
}

amd_now() {
  echo "$(cat "$CPUFREQ/policy0/scaling_max_freq") $(cat "$CPUFREQ/policy8/scaling_max_freq") $(cat "$CPUFREQ/boost" 2>/dev/null || echo -) $(cat "$CPUFREQ/policy0/energy_performance_preference" 2>/dev/null || echo -) $(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings" 2>/dev/null || echo -)"
}

intel_now() {
  echo "$(cat "$CPUFREQ/policy0/scaling_max_freq") $(cat "$CPUFREQ/policy4/scaling_max_freq") $(cat "$CPUSYS/intel_pstate/no_turbo" 2>/dev/null || echo -) $(cat "$CPUFREQ/policy0/energy_performance_preference" 2>/dev/null || echo -)"
}

plug() {
  echo "$1" > "$PSUPPLY/AC/online"
  gbos_cpu_limits
}

# ---------------------------------------------------------------- 1. Unset defaults do nothing
mkamd
gbos_cpu_limits force
is "defaults unset: sysfs untouched" "$(amd_now)" "4463000 3800000 1 balance_performance 0"
is "defaults unset: no state dir created" "$([ -d "$CPUSTATE" ] && echo yes || echo no)" "no"
is "defaults unset: no kmsg emitted" "$(cat "$KMSG")" ""
is "defaults unset: sys.gbos.cpu_limits unset" "$(getprop sys.gbos.cpu_limits)" ""

# ---------------------------------------------------------------- 2. AMD Zen 3 AC vs battery transitions
mkamd
limits "50 off power" "auto auto auto"
gbos_cpu_limits force
is "AMD battery: 50% cap per policy, boost off, EPP power, ABM untouched" "$(amd_now)" "2231500 1900000 0 power 0"
is "AMD battery: single kmsg line" "$(grep -c '^gbos-cpu-limits:' "$KMSG")" "1"
grep -q 'gbos-cpu-limits: battery: wanted max 50, turbo off, EPP power; now 1900000 kHz/power, 2231500 kHz/power, turbo off' "$KMSG" \
  && ok "AMD battery: kmsg format matches" || bad "AMD battery: kmsg='$(cat "$KMSG")'"

: > "$KMSG"
gbos_cpu_limits; gbos_cpu_limits
is "AMD redundant power_supply events do nothing" "$(cat "$KMSG")" ""

plug 1
is "AMD AC (auto): restored exact stock values" "$(amd_now)" "4463000 3800000 1 balance_performance 0"
plug 0
is "AMD unplug: battery limits re-applied" "$(amd_now)" "2231500 1900000 0 power 0"

# Both sets configured, and cpuinfo_max_freq shrinks when boost is off
mkamd
limits "40 auto balance_power" "80 off performance"
gbos_cpu_limits force
is "AMD both sets: battery" "$(amd_now)" "1785200 1520000 1 balance_power 0"
plug 1
is "AMD both sets: AC" "$(amd_now)" "3570400 3040000 0 performance 0"
echo 2300000 > "$CPUFREQ/policy0/cpuinfo_max_freq"
plug 0
is "AMD max % stays relative to pre-turbo-off top speed" "$(amd_now)" "1785200 1520000 1 balance_power 0"

# Never cap below cpuinfo_min_freq
mkamd
echo 2000000 > "$CPUFREQ/policy0/cpuinfo_min_freq"
limits "30 auto auto" "auto auto auto"
gbos_cpu_limits force
is "CPU_MAX clamped to cpuinfo_min_freq" "$(cat "$CPUFREQ/policy0/scaling_max_freq")" "2000000"

# BIOS already disabled AMD boost -> returning to AC auto never turns it back on
mkamd
echo 0 > "$CPUFREQ/boost"
limits "auto off auto" "auto auto auto"
gbos_cpu_limits force
plug 1
is "BIOS-disabled AMD boost stays off on AC auto" "$(cat "$CPUFREQ/boost")" "0"

# ---------------------------------------------------------------- 3. Per-policy boost (Linux 6.11+ amd-pstate)
mkamd
rm -f "$CPUFREQ/boost"
echo 1 > "$CPUFREQ/policy0/boost"
echo 0 > "$CPUFREQ/policy8/boost" # simulate policy8 already disabled by firmware
limits "auto off auto" "auto auto auto"
gbos_cpu_limits force
is "per-policy boost off" "$(cat "$CPUFREQ/policy0/boost") $(cat "$CPUFREQ/policy8/boost")" "0 0"
plug 1
is "per-policy boost restores only what we turned off" "$(cat "$CPUFREQ/policy0/boost") $(cat "$CPUFREQ/policy8/boost")" "1 0"

# ---------------------------------------------------------------- 4. Intel intel_pstate/no_turbo
mkintel
limits "50 off power" "auto auto auto"
gbos_cpu_limits force
is "Intel battery: 50% cap, no_turbo=1, EPP power" "$(intel_now)" "2400000 1800000 1 power"
plug 1
is "Intel AC (auto): restored stock" "$(intel_now)" "4800000 3600000 0 balance_performance"

mkintel
echo 1 > "$CPUSYS/intel_pstate/no_turbo"
limits "auto off auto" "auto auto auto"
gbos_cpu_limits force
plug 1
is "BIOS-disabled Intel turbo stays off on AC auto" "$(cat "$CPUSYS/intel_pstate/no_turbo")" "1"

# CPU without turbo switch or EPP
mkamd
rm -f "$CPUFREQ/boost" "$CPUFREQ"/policy*/energy_performance_preference
limits "50 off power" "auto auto auto"
gbos_cpu_limits force
grep -q 'now 1900000 kHz/no EPP, 2231500 kHz/no EPP, turbo: no switch on this CPU' "$KMSG" \
  && ok "CPU without boost/EPP: cap works and logs clearly" || bad "no boost/EPP: kmsg='$(cat "$KMSG")'"

# No cpufreq at all
mkamd
rm -rf "$CPUFREQ"/policy*
limits "50 off power" "auto auto auto"
gbos_cpu_limits force
grep -q 'no cpufreq' "$KMSG" && ok "no cpufreq: exits cleanly and logs" || bad "no cpufreq: kmsg='$(cat "$KMSG")'"

# ---------------------------------------------------------------- 5. EBUSY governor safety on amd-pstate-epp
mkamd
echo performance > "$CPUFREQ/policy0/scaling_governor"
echo performance > "$CPUFREQ/policy0/energy_performance_preference"
limits "auto auto power" "auto auto auto"
gbos_cpu_limits force
is "EBUSY fix: governor dropped to powersave before EPP power" "$(cat "$CPUFREQ/policy0/scaling_governor")/$(cat "$CPUFREQ/policy0/energy_performance_preference")" "powersave/power"
plug 1
is "EBUSY fix: AC auto restores performance governor & EPP" "$(cat "$CPUFREQ/policy0/scaling_governor")/$(cat "$CPUFREQ/policy0/energy_performance_preference")" "performance/performance"

# Global CPU_PERFORMANCE=1 respected (does not fight governor=performance)
mkamd
echo performance > "$CPUFREQ/policy0/scaling_governor"
echo performance > "$CPUFREQ/policy0/energy_performance_preference"
setprop ro.gbos.cpu_performance 1
limits "auto auto power" "auto auto auto"
gbos_cpu_limits force
is "CPU_PERFORMANCE=1 respected: governor stays performance" "$(cat "$CPUFREQ/policy0/scaling_governor")/$(cat "$CPUFREQ/policy0/energy_performance_preference")" "performance/performance"
grep -q 'EPP refused (CPU_PERFORMANCE=1)' "$KMSG" && ok "CPU_PERFORMANCE=1 refusal logged" || bad "CPU_PERFORMANCE=1 refusal not logged: '$(cat "$KMSG")'"

# ---------------------------------------------------------------- 6. Coexistence with gbos_amd_powertool
mkamd
limits "70 auto power" "auto auto auto"
gbos_cpu_limits force
is "coexist: battery override active" "$(cat "$CPUFREQ/policy0/energy_performance_preference")" "power"
# Simulate gbos_amd_powertool recording a new baseline via gbos_cpu_limits_epp
gbos_cpu_limits_epp balance_power
is "coexist: gbos_amd_powertool baseline updated, override preserved" "$(cat "$CPUFREQ/policy0/energy_performance_preference")/$(cat "$CPUSTATE/policy0.epp")" "power/balance_power"
is "coexist: active_epp helper returns override on battery" "$(gbos_cpu_limits_active_epp)" "power"
plug 1
is "coexist: AC auto restores latest gbos_amd_powertool baseline" "$(cat "$CPUFREQ/policy0/energy_performance_preference")" "balance_power"
is "coexist: active_epp helper returns empty on AC auto" "$(gbos_cpu_limits_active_epp)" ""

# Also test actual gbos_amd_powertool from usb/optimize.sh when integrated
if grep -q 'gbos_cpu_limits_active_epp' "$U/optimize.sh"; then
  extract_block "$U/optimize.sh" "AMD powertool handler" "$T/pt_handler.sh"
  . "$T/pt_handler.sh"
  mkamd
  mkdir -p "$T/pp_class/platform-profile-0"
  echo "quiet balanced performance" > "$T/pp_class/platform-profile-0/choices"
  echo balanced > "$T/pp_class/platform-profile-0/profile"
  echo Discharging > "$PSUPPLY/BAT0/status"
  PSY_ROOT=$PSUPPLY PLATFORM_PROFILE_CLASS=$T/pp_class PLATFORM_PROFILE_ACPI=$T/pp_acpi POWERTOOL_STATE_DIR=$T/pt_st PERF_DEBOUNCE_S=0
  export PSY_ROOT PLATFORM_PROFILE_CLASS PLATFORM_PROFILE_ACPI POWERTOOL_STATE_DIR PERF_DEBOUNCE_S
  limits "auto auto power" "auto auto auto"
  gbos_cpu_limits force
  gbos_amd_powertool set-soc-slider balanced 1 4
  is "integrated powertool: battery EPP override stays power" "$(cat "$CPUFREQ/policy0/energy_performance_preference")" "power"
  is "integrated powertool: platform_profile still managed" "$(cat "$T/pp_class/platform-profile-0/profile")" "balanced"
  plug 1
  is "integrated powertool: AC auto restores balance_power baseline" "$(cat "$CPUFREQ/policy0/energy_performance_preference")" "balance_power"
  rm -rf "$T/pp_class" "$T/pt_st"
  . "$T/opt_limits.sh"
fi

# ---------------------------------------------------------------- 7. AMD panel_power_savings (ABM 0-4)
mkamd
setprop ro.gbos.panel_power_saving 1
gbos_cpu_limits force
is "ABM=1 on battery writes level 3" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "3"
grep -q 'panel ABM 3' "$KMSG" && ok "ABM=1 battery logged" || bad "ABM=1 battery log missing: '$(cat "$KMSG")'"
# Non-eDP connector left completely alone
mkpanel card1-DP-1 0
plug 1
is "ABM=1 on AC restores level 0" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "0"
grep -q 'panel ABM 0' "$KMSG" && ok "ABM=1 AC restore logged" || bad "ABM=1 AC log missing: '$(cat "$KMSG")'"

mkamd
setprop ro.gbos.panel_power_saving 2
gbos_cpu_limits force
is "ABM=2 explicit level on battery" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "2"
plug 1
is "ABM=2 restored to 0 on AC" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "0"

mkamd
setprop ro.gbos.panel_power_saving 4
gbos_cpu_limits force
is "ABM=4 explicit max level on battery" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "4"

# Desktop (no battery) never touches panel_power_savings
mkamd
rm -rf "$PSUPPLY"/BAT*
echo 2 > "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings"
setprop ro.gbos.panel_power_saving 1
gbos_cpu_limits force
is "ABM=1 desktop (no battery): panel left untouched" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "2"

# Non-AMD / missing eDP panel_power_savings sysfs handled cleanly
mkamd
rm -rf "$DRMSYS"/*
setprop ro.gbos.panel_power_saving 1
gbos_cpu_limits force
grep -q 'panel ABM: no eDP sysfs' "$KMSG" && ok "ABM=1 missing eDP sysfs: clean no-op logged" || bad "ABM missing sysfs: '$(cat "$KMSG")'"

# PANEL_POWER_SAVING=0 never touches panel_power_savings even when CPU limits are active
mkamd
echo 2 > "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings"
limits "50 auto auto" "auto auto auto" "0"
gbos_cpu_limits force
is "ABM=0 with CPU limits active: panel untouched" "$(cat "$DRMSYS/card1-eDP-1/amdgpu/panel_power_savings")" "2"

# ---------------------------------------------------------------- 8. Power source detection
src() { gbos_on_ac && echo ac || echo battery; }
mkamd; is "power source: laptop on battery" "$(src)" battery
supply usb1 USB 1; is "power source: USB-C charger online=1" "$(src)" ac
supply usb1 USB 2; is "power source: USB-C PD charger online=2" "$(src)" ac
supply usb1 USB 0; supply mouse Battery 1 Device; supply pad USB 1 Device
is "power source: peripheral Device batteries ignored" "$(src)" battery
rm -rf "$PSUPPLY"/*; is "power source: desktop without battery" "$(src)" ac
supply mouse Battery - Device; is "power source: desktop with wireless mouse" "$(src)" ac

# ---------------------------------------------------------------- 9. Watcher fallback when busybox uevent missing
mkamd
limits "50 auto auto" "auto auto auto"
BUSYBOX=$T/no_such_busybox gbos_cpu_limits_watch
is "watch fallback applies limits once when busybox missing" "$(cat "$CPUFREQ/policy0/scaling_max_freq")" "2231500"
grep -q 'busybox uevent unavailable' "$KMSG" && ok "watch fallback logged" || bad "watch fallback log missing: '$(cat "$KMSG")'"

# ---------------------------------------------------------------- 10. hook.sh config & props generation
unset CPU_MAX_BAT CPU_TURBO_BAT CPU_EPP_BAT CPU_MAX_AC CPU_TURBO_AC CPU_EPP_AC PANEL_POWER_SAVING
: > "$LOG"
gbos_cpu_limits_config
is "hook all unset: empty rc, empty props, no log" "${GBOS_CPU_LIMITS_RC}$(gbos_cpu_limits_props)$(cat "$LOG")" ""

CPU_MAX_BAT=60; CPU_TURBO_AC=off; CPU_EPP_AC='power; reboot'; PANEL_POWER_SAVING=1
gbos_cpu_limits_config
is "hook props sanitized & emitted" "$(gbos_cpu_limits_props | tr '\n' ' ')" "ro.gbos.cpu_limits_battery=60 auto auto ro.gbos.cpu_limits_ac=auto off auto ro.gbos.panel_power_saving=1 "
echo "$GBOS_CPU_LIMITS_RC" | grep -q '^    seclabel u:r:shell:s0$' && ! echo "$GBOS_CPU_LIMITS_RC" | grep -q '\$' \
  && ok "hook init service: explicit seclabel u:r:shell:s0 and zero \$" || bad "hook init service invalid"
echo "$GBOS_CPU_LIMITS_RC" | grep -q '^on property:vendor\.powertool\.init=1$' \
  && ok "hook init trigger: vendor.powertool.init=1" || bad "hook init trigger missing"

# PANEL_POWER_SAVING=1 alone emits service + panel prop without cpu_limits_* props
unset CPU_MAX_BAT CPU_TURBO_BAT CPU_EPP_BAT CPU_MAX_AC CPU_TURBO_AC CPU_EPP_AC
PANEL_POWER_SAVING=1
gbos_cpu_limits_config
is "hook panel-only: only ro.gbos.panel_power_saving=1 emitted" "$(gbos_cpu_limits_props | tr '\n' ' ')" "ro.gbos.panel_power_saving=1 "
[ -n "$GBOS_CPU_LIMITS_RC" ] && ok "hook panel-only: watcher service emitted" || bad "hook panel-only: watcher service missing"

# Invalid PANEL_POWER_SAVING value sanitized to 0
PANEL_POWER_SAVING=9
gbos_cpu_limits_config
is "hook panel invalid (9): disabled cleanly" "${GBOS_CPU_LIMITS_RC}$(gbos_cpu_limits_props)" ""

# ---------------------------------------------------------------- 11. gbos.cfg #@option consistency & branding
for k in MAX TURBO EPP; do
  for x in BAT AC; do
    opt="CPU_${k}_$x"
    grep -qx "#@option $opt" "$CFG_SRC" || bad "cfg missing #@option $opt"
    blk=$(awk -v o="$opt" '$0=="#@option "o{on=1} on{print} on && $0==""{exit}' "$CFG_SRC")
    echo "$blk" | grep -qx '#@default auto' || bad "cfg $opt default is not auto"
    for v in $(echo "$blk" | sed -n 's/^#@values //p' | tr '|' '\n' | sed 's/=.*//; s/ //g'); do
      case $k in
        MAX)   g=$(gbos_cpu_limits_set "$v" x x); g=${g%% *} ;;
        TURBO) g=$(gbos_cpu_limits_set x "$v" x); g=${g#* }; g=${g% *} ;;
        EPP)   g=$(gbos_cpu_limits_set x x "$v"); g=${g##* } ;;
      esac
      [ "$g" = "$v" ] || bad "cfg offers $opt=$v, hook sanitizes to '$g'"
    done
  done
done
ok "cfg: all 6 CPU_* options accepted by hook sanitizer and default to auto"

pblk=$(awk '$0=="#@option PANEL_POWER_SAVING"{on=1} on{print} on && $0==""{exit}' "$CFG_SRC")
echo "$pblk" | grep -qx '#@type switch' && echo "$pblk" | grep -qx '#@on 1' && echo "$pblk" | grep -qx '#@off 0' && echo "$pblk" | grep -qx '#@default 0' \
  && ok "cfg: PANEL_POWER_SAVING is opt-in switch (default 0)" || bad "cfg: PANEL_POWER_SAVING block malformed"

if grep -E '^#@(label|help) ' "$CFG_SRC" | grep -qiE 'dessert'; then
  bad "cfg: stray Dessert branding in user-facing #@label/#@help"
else
  ok "cfg: zero stray Dessert branding in user-facing labels/help"
fi

# Check no stray Dessert / dessert.cfg / DESSERTSYS in functional code (ignore attribution comment lines)
if grep -vE '^[[:space:]]*#' "$T/opt_limits.sh" "$T/hook_limits.sh" | grep -qiE 'dessert'; then
  bad "code: stray dessert reference outside comments"
else
  ok "code: zero stray dessert references outside comments"
fi

# If integrated in usb/hook.sh, verify wiring lines too
if [ "$SRC_HOOK" = "usb/hook.sh" ]; then
  grep -q '^  gbos_cpu_limits_config$' "$U/hook.sh" \
    && grep -q '^\$GBOS_CPU_LIMITS_RC$' "$U/hook.sh" \
    && grep -q '^  gbos_cpu_limits_props$' "$U/hook.sh" \
    && ok "hook.sh: all 3 wiring lines present" || bad "hook.sh: wiring incomplete"
fi

echo "$n checks, $fails failed"
[ "$fails" = 0 ] && echo POWER_LIMITS_TEST_PASS || exit 1
