#!/system/bin/sh
# GBOS System, Performance, RAM and CPU Optimization
# Configured for PC hardware running gbOS86
#   optimize.sh               gbos_optimize (gbos.rc), once after boot_completed
#   optimize.sh cpu MODE      only gbos_cpu_power MODE (gbos.rc runs "cpu balanced" at boot_completed)
#   optimize.sh cpu-limits [watch]  only gbos_cpu_limits (watch: event-driven via busybox uevent on power_supply)
#   optimize.sh touchpad      only gbos_touchpad_defaults (gbos.rc, when user 10's storage is unlocked)
#   optimize.sh device-power  only gbos_device_power (PCIe ASPM, PCI and built-in USB runtime PM)
#   optimize.sh appcast       only gbos_appcast (hide App Cast entries while keeping Phone Hub notification tap)

# --- cpu power (tested by tools/test_power.sh) ---
# hook.sh puts every CPU at governor/EPP "performance" while Android boots, and gbos.rc kept the first four CPUs there for the
# whole session: intel_pstate's "performance" policy raises the HWP minimum to the maximum (battery, heat). Ported from
# itakosu55/gbos-x86-dynabook cba560b (confirmed on their hardware). At boot_completed Google's powertool sets its own default
# (governor powersave + EPP balance_performance) and the power HAL changes it later.
#   balanced     gbos.rc, at boot_completed, before powertool (system rc actions run before vendor ones), so powertool has the last
#                word as on Google's own machines. Undoes only the boot-time "performance": EPP drivers (intel_pstate,
#                amd-pstate-epp) get governor powersave + EPP balance_performance; the others (acpi-cpufreq, intel_cpufreq,
#                passive amd-pstate) get schedutil (or ondemand), because "powersave" pins them at their lowest frequency.
#   guard        after powertool, hardware GPU: only that last case, in case powertool picked "powersave" on such a driver.
#   performance  after powertool: software rendering (the CPU draws every frame) or CPU_PERFORMANCE=1 in gbos.cfg
#                (hook.sh sets ro.gbos.cpu_performance=1 for both).
# Writes one summary line to the kernel log (kmsg.log). CPUFREQ= and KMSG= are only for tests.
gbos_cpu_power() {
    _n=0; _all=
    for _p in "${CPUFREQ:-/sys/devices/system/cpu/cpufreq}"/policy*; do
        [ -f "$_p/scaling_governor" ] || continue
        _n=$((_n + 1))
        _gov=$(cat "$_p/scaling_governor" 2>/dev/null)
        if [ "$1" = performance ]; then
            echo performance > "$_p/scaling_governor" 2>/dev/null
            [ -f "$_p/energy_performance_preference" ] && echo performance > "$_p/energy_performance_preference" 2>/dev/null
        elif [ -f "$_p/energy_performance_preference" ]; then
            if [ "$1" = balanced ]; then
                # The governor first: intel_pstate refuses any other EPP (EBUSY) while the policy is "performance".
                [ "$_gov" = performance ] && echo powersave > "$_p/scaling_governor" 2>/dev/null
                [ "$(cat "$_p/energy_performance_preference" 2>/dev/null)" = performance ] \
                    && echo balance_performance > "$_p/energy_performance_preference" 2>/dev/null
            fi
        else
            case "$1:$_gov" in
                balanced:performance|balanced:powersave|guard:powersave)
                    for _g in schedutil ondemand; do
                        grep -qw "$_g" "$_p/scaling_available_governors" 2>/dev/null \
                            && { echo "$_g" > "$_p/scaling_governor" 2>/dev/null; break; }
                    done;;
            esac
        fi
        _epp=-; [ -f "$_p/energy_performance_preference" ] && _epp=$(cat "$_p/energy_performance_preference" 2>/dev/null)
        _all="$_all
$(cat "$_p/scaling_driver" 2>/dev/null) $(cat "$_p/scaling_governor" 2>/dev/null)/$_epp"
    done
    # One "driver governor/EPP" per distinct setting (all policies alike: one), e.g. "intel_pstate powersave/balance_performance".
    _all=$(echo "$_all" | sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    echo "gbos-cpu: $1: $_n cpufreq policies: ${_all:-none}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end cpu power ---
# --- cpu limits (tested by tools/test_power_limits.sh) ---
# Per-power-source CPU limits and optional AMD ABM panel power saving.
# Ported and adapted from Stark869/project-dessert-x86 (dessert_cpu_limits, dessert-pctool set_panels).
#   ro.gbos.cpu_limits_battery / _ac = "MAX TURBO EPP" (each "auto" or explicit override)
#     MAX    30|40|50|60|70|80|90 (% of pre-turbo-off cpuinfo_max_freq per policy)
#     TURBO  off (Intel intel_pstate/no_turbo, AMD cpufreq/boost, or per-policy policy*/boost)
#     EPP    performance|balance_performance|balance_power|power
#   ro.gbos.panel_power_saving = 0/unset (off) | 1 (ABM level 3 on battery, 0 on AC) | 2|3|4 (explicit ABM level)
# When all seven settings are unset/auto/0, nothing is read, written, or logged; gbos_amd_powertool stays 100% untouched.
# Pure POSIX sh (Android mksh and BusyBox ash compatible). Does not touch platform_profile, display modes, HDR, 90 Hz, or DPM.
# CPUFREQ=, CPUSYS=, PSUPPLY=, DRMSYS=, CPUSTATE=, BUSYBOX=, and KMSG= are only for tests.

gbos_power_source() { # sets _gbos_src=ac|battery and _gbos_has_bat=0|1 (ignores peripheral Device batteries)
    _gbos_has_bat=0
    _gbos_ac=0
    for _ps in "${PSUPPLY:-/sys/class/power_supply}"/*; do
        [ -d "$_ps" ] || continue
        [ "$(cat "$_ps/scope" 2>/dev/null)" = Device ] && continue
        _pt=$(cat "$_ps/type" 2>/dev/null)
        _po=$(cat "$_ps/online" 2>/dev/null)
        case "$_pt:$_po" in
            Battery:*) _gbos_has_bat=1 ;;
            Mains:1|USB*:[12]) _gbos_ac=1 ;; # 2: USB-C PD programmable voltage
        esac
    done
    if [ "$_gbos_ac" = 1 ] || [ "$_gbos_has_bat" = 0 ]; then
        _gbos_src=ac
    else
        _gbos_src=battery
    fi
}

gbos_on_ac() {
    gbos_power_source
    [ "$_gbos_src" = ac ]
}

gbos_cpu_put() { # FILE VALUE: write only when the current value differs
    [ "$(cat "$1" 2>/dev/null)" = "$2" ] || echo "$2" > "$1"
} 2>/dev/null

gbos_cpu_limits_parse() { # validates "MAX TURBO EPP" into _max _turbo _pref
    _max=auto; _turbo=auto; _pref=auto
    [ -n "${1:-}" ] || return 0
    set -- $1
    case "${1:-auto}" in 30|40|50|60|70|80|90) _max=$1 ;; esac
    case "${2:-auto}" in off) _turbo=off ;; esac
    case "${3:-auto}" in performance|balance_performance|balance_power|power) _pref=$3 ;; esac
}

gbos_cpu_limits_active_epp() { # prints the active user EPP override for the current power source, or empty when auto
    _cl_src=$(getprop sys.gbos.cpu_limits 2>/dev/null)
    case "$_cl_src" in ac|battery) ;; *) return 0 ;; esac
    _cl_raw=$(getprop "ro.gbos.cpu_limits_$_cl_src" 2>/dev/null)
    [ -n "$_cl_raw" ] || return 0
    gbos_cpu_limits_parse "$_cl_raw"
    [ "$_pref" != auto ] && echo "$_pref"
    return 0
}

gbos_panel_abm_target() { # prints target ABM level (0-4) for current source, or empty when disabled / no battery
    _pcfg=$(getprop ro.gbos.panel_power_saving 2>/dev/null)
    case "$_pcfg" in
        1) _plvl=3 ;;
        2|3|4) _plvl=$_pcfg ;;
        *) return 0 ;;
    esac
    [ "${_gbos_has_bat:-0}" = 1 ] || return 0
    if [ "${_gbos_src:-ac}" = battery ]; then echo "$_plvl"; else echo 0; fi
}

gbos_cpu_limits() { # [force]: apply limits for current power source; without force, no-op when source is unchanged
    _force=${1:-}
    gbos_power_source
    _src=$_gbos_src
    [ "$_force" != force ] && [ "$(getprop sys.gbos.cpu_limits 2>/dev/null)" = "$_src" ] && return 0

    _lim_raw=$(getprop "ro.gbos.cpu_limits_$_src" 2>/dev/null)
    gbos_cpu_limits_parse "$_lim_raw"
    _panel_raw=$(getprop ro.gbos.panel_power_saving 2>/dev/null)
    case "$_panel_raw" in 1|2|3|4) _panel=$_panel_raw ;; *) _panel=0 ;; esac

    _cf=${CPUFREQ:-/sys/devices/system/cpu/cpufreq}
    _cs=${CPUSYS:-/sys/devices/system/cpu}
    _drm=${DRMSYS:-/sys/class/drm}
    _st=${CPUSTATE:-/dev/.gbos-cpu}

    # Fast no-op when all options are default/off and no prior override marker exists to undo.
    _has_state=0
    for _sf in "$_st/turbo" "$_st/panel" "$_st"/*.max "$_st"/*.epp "$_st"/*.gov "$_st"/*.turbo; do
        [ -f "$_sf" ] && { _has_state=1; break; }
    done
    if [ "$_max" = auto ] && [ "$_turbo" = auto ] && [ "$_pref" = auto ] && [ "$_panel" = 0 ] && [ "$_has_state" = 0 ]; then
        return 0
    fi

    mkdir -p "$_st" 2>/dev/null || return 0
    _said=

    # Capture each policy's max frequency before touching turbo/boost (disabling boost lowers reported cpuinfo_max_freq).
    for _p in "$_cf"/policy*; do
        [ -d "$_p" ] || continue
        _k=$_st/${_p##*/}
        if [ -f "$_p/cpuinfo_max_freq" ] && [ ! -s "$_k.top" ]; then
            cat "$_p/cpuinfo_max_freq" > "$_k.top" 2>/dev/null
        fi
    done

    # Turbo / boost: Intel intel_pstate/no_turbo, AMD global cpufreq/boost, or Linux 6.11+ per-policy policy*/boost.
    _tf=$_cs/intel_pstate/no_turbo; _on=0; _off=1
    [ -f "$_tf" ] || { _tf=$_cf/boost; _on=1; _off=0; }
    if [ -f "$_tf" ]; then
        if [ "$_turbo" = off ]; then
            if [ "$(cat "$_tf" 2>/dev/null)" != "$_off" ]; then
                : > "$_st/turbo"
                gbos_cpu_put "$_tf" "$_off"
            fi
            [ "$(cat "$_tf" 2>/dev/null)" = "$_off" ] && _said="turbo off" || _said="turbo off refused"
        elif [ -f "$_st/turbo" ]; then
            gbos_cpu_put "$_tf" "$_on"
            rm -f "$_st/turbo"
            _said="turbo on again"
        fi
    else
        _pp_boost=0; _pp_ok=0; _pp_fail=0; _pp_restored=0
        for _p in "$_cf"/policy*; do
            [ -f "$_p/boost" ] || continue
            _pp_boost=1
            _k=$_st/${_p##*/}
            if [ "$_turbo" = off ]; then
                if [ "$(cat "$_p/boost" 2>/dev/null)" != 0 ]; then
                    : > "$_k.turbo"
                    gbos_cpu_put "$_p/boost" 0
                fi
                if [ "$(cat "$_p/boost" 2>/dev/null)" = 0 ]; then _pp_ok=1; else _pp_fail=1; fi
            elif [ -f "$_k.turbo" ]; then
                gbos_cpu_put "$_p/boost" 1
                rm -f "$_k.turbo"
                _pp_restored=1
            fi
        done
        if [ "$_pp_boost" = 0 ]; then
            [ "$_turbo" = off ] && _said="turbo: no switch on this CPU"
        elif [ "$_turbo" = off ]; then
            [ "$_pp_fail" = 0 ] && [ "$_pp_ok" = 1 ] && _said="turbo off" || _said="turbo off refused"
        elif [ "$_pp_restored" = 1 ]; then
            _said="turbo on again"
        fi
    fi

    _global_perf=$(getprop ro.gbos.cpu_performance 2>/dev/null)
    _epp_refused=0
    for _p in "$_cf"/policy*; do
        [ -d "$_p" ] || continue
        _k=$_st/${_p##*/}
        if [ -f "$_p/scaling_max_freq" ]; then
            _top=$(cat "$_k.top" 2>/dev/null)
            case "$_top" in ''|*[!0-9]*) _top= ;; esac
            if [ "$_max" != auto ] && [ -n "$_top" ]; then
                _to=$((_top / 100 * _max))
                _low=$(cat "$_p/cpuinfo_min_freq" 2>/dev/null)
                case "$_low" in ''|*[!0-9]*) _low= ;; esac
                [ -n "$_low" ] && [ "$_to" -lt "$_low" ] && _to=$_low
                : > "$_k.max"
                gbos_cpu_put "$_p/scaling_max_freq" "$_to"
            elif [ -f "$_k.max" ] && [ -n "$_top" ]; then
                gbos_cpu_put "$_p/scaling_max_freq" "$_top"
                rm -f "$_k.max"
            fi
        fi

        _e=$_p/energy_performance_preference
        [ -f "$_e" ] || continue
        if [ "$_pref" != auto ]; then
            [ -f "$_k.epp" ] || cat "$_e" > "$_k.epp" 2>/dev/null
            _gov=$(cat "$_p/scaling_governor" 2>/dev/null)
            if [ "$_pref" != performance ] && [ "$_gov" = performance ]; then
                if [ "$_global_perf" = 1 ]; then
                    # Respect explicit global CPU_PERFORMANCE=1 instead of fighting governor=performance (EBUSY).
                    _epp_refused=1
                else
                    [ -f "$_k.gov" ] || echo "$_gov" > "$_k.gov" 2>/dev/null
                    [ -f "$_p/scaling_governor" ] && echo powersave > "$_p/scaling_governor" 2>/dev/null
                    gbos_cpu_put "$_e" "$_pref"
                fi
            else
                gbos_cpu_put "$_e" "$_pref"
            fi
        elif [ -f "$_k.epp" ]; then
            _orig_epp=$(cat "$_k.epp" 2>/dev/null)
            _orig_gov=
            [ -f "$_k.gov" ] && _orig_gov=$(cat "$_k.gov" 2>/dev/null)
            if [ "$_orig_gov" = performance ] && [ "$_orig_epp" = performance ]; then
                [ -f "$_p/scaling_governor" ] && gbos_cpu_put "$_p/scaling_governor" performance
                [ -n "$_orig_epp" ] && gbos_cpu_put "$_e" "$_orig_epp"
            else
                [ -n "$_orig_epp" ] && gbos_cpu_put "$_e" "$_orig_epp"
                [ -n "$_orig_gov" ] && [ -f "$_p/scaling_governor" ] && gbos_cpu_put "$_p/scaling_governor" "$_orig_gov"
            fi
            rm -f "$_k.epp" "$_k.gov"
        fi
    done
    [ "$_epp_refused" = 1 ] && _said="${_said:+$_said, }EPP refused (CPU_PERFORMANCE=1)"

    # AMD amdgpu Adaptive Backlight Management (panel_power_savings, range 0-4) on eDP connectors only.
    # Never alters display modes, HDR/BT.2020/ST.2084, refresh rate, or amdgpu DPM clocks.
    _ptarget=$(gbos_panel_abm_target)
    if [ -n "$_ptarget" ]; then
        _pfound=0; _pfail=0
        for _pf in "$_drm"/card*-eDP-*/amdgpu/panel_power_savings; do
            [ -f "$_pf" ] || continue
            _pfound=1
            if [ "$(cat "$_pf" 2>/dev/null)" != "$_ptarget" ]; then
                echo "$_ptarget" > "$_pf" 2>/dev/null || _pfail=1
            fi
        done
        if [ "$_pfound" = 1 ]; then
            if [ "$_ptarget" != 0 ]; then
                : > "$_st/panel"
            else
                rm -f "$_st/panel"
            fi
            if [ "$_pfail" = 0 ]; then
                _said="${_said:+$_said, }panel ABM $_ptarget"
            else
                _said="${_said:+$_said, }panel ABM $_ptarget FAILED"
            fi
        else
            _said="${_said:+$_said, }panel ABM: no eDP sysfs"
        fi
    elif [ "$_panel" = 0 ] && [ -f "$_st/panel" ]; then
        for _pf in "$_drm"/card*-eDP-*/amdgpu/panel_power_savings; do
            [ -f "$_pf" ] || continue
            gbos_cpu_put "$_pf" 0
        done
        rm -f "$_st/panel"
        _said="${_said:+$_said, }panel ABM 0"
    fi

    setprop sys.gbos.cpu_limits "$_src" 2>/dev/null
    _all=$(for _p in "$_cf"/policy*; do
        [ -f "$_p/scaling_max_freq" ] && echo "$(cat "$_p/scaling_max_freq") kHz/$(cat "$_p/energy_performance_preference" 2>/dev/null || echo "no EPP")"
    done | sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    echo "gbos-cpu-limits: $_src: wanted max $_max, turbo $_turbo, EPP $_pref; now ${_all:-no cpufreq}${_said:+, $_said}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}

gbos_cpu_limits_epp() { # EPP: gbos_amd_powertool set an EPP; keep it as restore baseline and re-apply any active override
    [ -d "${CPUSTATE:-/dev/.gbos-cpu}" ] || return 0
    [ -n "$(getprop sys.gbos.cpu_limits 2>/dev/null)" ] || return 0
    for _f in "${CPUSTATE:-/dev/.gbos-cpu}"/*.epp; do
        [ -f "$_f" ] && echo "$1" > "$_f" 2>/dev/null
    done
    gbos_cpu_limits force
}

gbos_cpu_limits_watch() { # apply once now, then wait on kernel power_supply uevents (zero polling)
    gbos_cpu_limits force
    _bb="${BUSYBOX:-/postinstall/busybox}"
    if [ -x "$_bb" ] && "$_bb" --list 2>/dev/null | grep -qx uevent; then
        exec "$_bb" uevent /system/bin/sh -c '[ "$SUBSYSTEM" = power_supply ] && exec /system/bin/sh /postinstall/gbos/optimize.sh cpu-limits'
    fi
    echo "gbos-cpu-limits: busybox uevent unavailable; applied once (no watcher)" > "${KMSG:-/dev/kmsg}" 2>/dev/null
    return 0
}
# --- end cpu limits ---
# --- touchpad defaults (tested by tools/test_touchpad_defaults.sh) ---
# Two touchpad settings Android leaves off are what laptop users expect: tap dragging (tap, then tap and hold to drag) and a
# click in the bottom-right corner as a right click. Turned on for every user, only while the setting was never set ("null"),
# so a choice made in Settings > Touchpad always stays. Idea from Project Churro (features/touchpad-generic); our own code.
# TOUCHPAD_DEFAULTS=0 in gbos.cfg (hook.sh: ro.gbos.touchpad_defaults=0) leaves Google's defaults. KMSG= is only for tests.
gbos_touchpad_defaults() {
    [ "$(getprop ro.gbos.touchpad_defaults)" = 0 ] && return 0
    _set=
    for _u in $(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p'); do
        for _k in touchpad_tap_dragging touchpad_right_click_zone; do
            [ "$(settings get --user "$_u" system "$_k" 2>/dev/null)" = null ] || continue
            settings put --user "$_u" system "$_k" 1 2>/dev/null && _set="$_set $_u:$_k"
        done
    done
    echo "gbos-touchpad: defaults set:${_set:- none (already set)}" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end touchpad defaults ---
# --- device power saving (tested by tools/test_device_power.sh) ---
# DEVICE_POWER_SAVING=1 (ro.gbos.device_power_saving): what sits around the processor may sleep while nobody uses it. Until the next start.
#   PCI Express links   the kernel's deepest policy. Each link still only does what both of its ends say they can.
#   PCI devices         "auto": a device sleeps when its driver says that it is idle.
#   built-in USB        the same, for what the firmware calls "fixed". What you plug in stays awake.
# Left alone: ath11k and mt7921e Wi-Fi (including PCI 14c3:7961), which lose their connection then; graphics, USB controllers
# and bridges, for which the kernel or the driver has chosen already; keyboards, mice, touchscreens (the first touch would be
# lost), hubs/docks, disks, UVC webcams (including 13d3:5463), and MT7921 BT/Wi-Fi USB (13d3:3563, 14c3:7961).
# One line in the kernel log. DEVSYS= and KMSG= are for tests.
gbos_device_power() {
    _ds=${DEVSYS:-/sys}; _np=0; _nu=0
    _pol=$_ds/module/pcie_aspm/parameters/policy
    # (a BIOS can forbid it: then the kernel refuses)
    { echo powersupersave > "$_pol"; } 2>/dev/null
    _link=$(sed 's/.*\[\(.*\)\].*/\1/' "$_pol" 2>/dev/null)
    for _d in "$_ds"/bus/pci/devices/*; do
        [ -e "$_d/driver" ] || continue
        case "$(readlink "$_d/driver")" in */ath11k_pci|*/mt7921e) continue;; esac
        _vid=$(cat "$_d/vendor" 2>/dev/null | tr 'A-F' 'a-f')
        _did=$(cat "$_d/device" 2>/dev/null | tr 'A-F' 'a-f')
        case "${_vid#0x}:${_did#0x}" in 14c3:7961) continue;; esac
        case "$(cat "$_d/class" 2>/dev/null)" in 0x03*|0x06*|0x0c03*|'') continue;; esac
        [ "$(cat "$_d/power/control" 2>/dev/null)" = on ] || continue
        { echo auto > "$_d/power/control"; } 2>/dev/null && _np=$((_np + 1))
    done
    for _d in "$_ds"/bus/usb/devices/*; do
        [ "$(cat "$_d/removable" 2>/dev/null)" = fixed ] || continue
        [ "$(cat "$_d/power/control" 2>/dev/null)" = on ] || continue
        _ext=0
        _rd=$(readlink -f "$_d" 2>/dev/null || echo "$_d")
        _p=${_rd%/*}
        while [ -f "$_p/removable" ]; do
            [ "$(cat "$_p/removable" 2>/dev/null)" = removable ] && { _ext=1; break; }
            _np2=${_p%/*}; [ "$_np2" = "$_p" ] && break; _p=$_np2
        done
        [ "$_ext" = 0 ] || continue
        _uv=$(cat "$_d/idVendor" 2>/dev/null | tr 'A-F' 'a-f')
        _up=$(cat "$_d/idProduct" 2>/dev/null | tr 'A-F' 'a-f')
        case "$_uv:$_up" in 13d3:5463|13d3:3563|14c3:7961) continue;; esac
        # 03 input/HID, 08 storage, 09 hub/dock, 0e UVC video
        case " $(cat "$_d/bDeviceClass" "$_d"/*:*/bInterfaceClass 2>/dev/null | tr '\n' ' ')" in *" 03 "*|*" 08 "*|*" 09 "*|*" 0e "*) continue;; esac
        { echo auto > "$_d/power/control"; } 2>/dev/null && _nu=$((_nu + 1))
    done
    echo "gbos-device-power: PCI Express links: ${_link:-no switch}; may sleep now: $_np PCI and $_nu built-in USB devices" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end device power saving ---
# --- App Cast and Phone Hub (tested by tools/test_appcast_hide.sh) ---
# Both are in one app of Google's. App Cast shows a phone's apps on the laptop, but the phone asks for a certificate that only Google's laptops
# have, so its three entries lead nowhere and are taken away (but for one, see below), unless HIDE_APPCAST=0. Phone Hub works, and stays, unless DISABLE_PHONEHUB=1: then
# the whole app goes. Android remembers what is switched off, also when gbos.cfg says otherwise later. So a marker is left for each of the
# two, and only what has a marker is switched on again. User 0 is the system's, user 10 the person's.
PHONE_APP=com.google.ambient.streaming
gbos_phone_app() {   # enable|disable-user: the whole app
    _pa_failed=0
    for _pa_user in 0 10; do pm "$1" --user $_pa_user $PHONE_APP 2>/dev/null || _pa_failed=1; done
    return $_pa_failed
}
gbos_appcast_entries() {   # enable|disable: the entries of App Cast
    _pa_failed=0
    for _pa_entry in launcher.RemoteAppsLauncherActivity launcher.AppCastTrampolineActivity RemoteAppListActivity; do
        _pa_do=$1
        [ "$1" != disable ] || ! echo "${_pa_tap:-}" | grep -qx "$_pa_entry" || _pa_do=enable
        pm $_pa_do --user 10 $PHONE_APP/.multidevicesync.appcast.receiver.$_pa_entry 2>/dev/null || _pa_failed=1
    done
    return $_pa_failed
}
# A tap on a phone's notification goes to App Cast too, and with nobody there to answer it the whole app crashed, Phone Hub with it (Surface Pro 7,
# report a4e76ed7, 2026-12-29). So the entry that answers that stays, if it shows no icon. Which one it is, Android says (512: also those that are
# switched off); the app comes from the Play Store and may change.
gbos_appcast_tap() {   # prints that entry's name
    _pa_ask="query-activities --components --query-flags 512 --user 10"
    _pa_icons=$(cmd package $_pa_ask -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p $PHONE_APP 2>/dev/null)
    _pa_tb=$(cmd package $_pa_ask -a android.launcher.action.SHOW_REMOTE_APPS_OVERLAY -p $PHONE_APP 2>/dev/null)
    cmd package $_pa_ask -a $PHONE_APP.multidevicesync.appcast.ACTION_LAUNCH_APP_CAST -p $PHONE_APP 2>/dev/null | tr -d ' ' | grep "^$PHONE_APP/" | while read -r _pa_c; do
        case "$_pa_icons
$_pa_tb" in *"$_pa_c"*) ;; *) echo "$_pa_c" | sed 's/.*multidevicesync[.]appcast[.]receiver[.]//' ;; esac
    done
}
gbos_appcast() {
    _pa_marks=${APPCAST_MARKS:-/data/local/tmp/gbos-appcast}
    mkdir -p "$_pa_marks" 2>/dev/null || return 0
    if [ "$(getprop ro.gbos.disable_phonehub)" = 1 ]; then
        : > "$_pa_marks/phonehub-disabled"
        am force-stop $PHONE_APP 2>/dev/null
        gbos_phone_app disable-user
        return 0
    fi
    [ ! -f "$_pa_marks/phonehub-disabled" ] || ! gbos_phone_app enable || rm -f "$_pa_marks/phonehub-disabled"
    if [ "$(getprop ro.gbos.hide_appcast)" != 0 ]; then
        : > "$_pa_marks/appcast-hidden"
        _pa_tap=$(gbos_appcast_tap)
        gbos_appcast_entries disable
    elif [ -f "$_pa_marks/appcast-hidden" ] && gbos_appcast_entries enable; then
        rm -f "$_pa_marks/appcast-hidden"
    fi
    return 0
}
# --- end App Cast and Phone Hub ---
# --- AMD powertool handler (replaces Intel-only /vendor/bin/powertool via hook.sh) ---
gbos_amd_powertool() {
    _pt_cpufreq="${CPUFREQ:-/sys/devices/system/cpu/cpufreq}"
    _pt_psy="${PSY_ROOT:-/sys/class/power_supply}"
    _pt_pp_class="${PLATFORM_PROFILE_CLASS:-/sys/class/platform-profile}"
    _pt_pp_acpi="${PLATFORM_PROFILE_ACPI:-/sys/firmware/acpi}"
    _pt_perf_debounce="${PERF_DEBOUNCE_S:-3}"
    if [ -n "${POWERTOOL_STATE_DIR:-}" ]; then
        _pt_state="$POWERTOOL_STATE_DIR"
    elif [ -d /data/local/tmp ] && [ -w /data/local/tmp ]; then
        _pt_state="/data/local/tmp/.gbos_powertool"
    else
        _pt_state="${TMPDIR:-/tmp}/.gbos_powertool"
    fi
    _pt_locked=0
    _pt_saved_traps=
    _pt_pid=${BASHPID:-$$}

    _pt_unlock() {
        [ "$_pt_locked" = 1 ] || return 0
        _pt_locked=0
        _ul_pid=""
        read -r _ul_pid < "$_pt_state/lock/pid" 2>/dev/null || _ul_pid=""
        if [ "$_ul_pid" = "$_pt_pid" ]; then
            rm -f "$_pt_state/lock/pid" 2>/dev/null
            rmdir "$_pt_state/lock" 2>/dev/null || true
        fi
        trap - EXIT HUP INT TERM 2>/dev/null || true
        [ -n "$_pt_saved_traps" ] && eval "$_pt_saved_traps" 2>/dev/null || true
        _pt_saved_traps=
    }

    _pt_lock() {
        mkdir -p "$_pt_state" 2>/dev/null || return 1
        _pt_pid=${BASHPID:-$$}
        if [ -n "${BASHPID:-}" ] && [ "$BASHPID" != "$$" ]; then
            _pt_saved_traps=
        else
            _pt_saved_traps=$(trap)
        fi
        trap '_pt_unlock' EXIT
        trap '_pt_unlock; exit 129' HUP
        trap '_pt_unlock; exit 130' INT
        trap '_pt_unlock; exit 143' TERM
        _pt_tries=0
        _pt_init_wait=0
        while ! mkdir "$_pt_state/lock" 2>/dev/null; do
            _pt_tries=$((_pt_tries + 1))
            _lpid=""
            read -r _lpid < "$_pt_state/lock/pid" 2>/dev/null || _lpid=""
            case "$_lpid" in
                ''|*[!0-9]*)
                    # Lock holder may still be initializing lock/pid; wait before breaking.
                    _pt_init_wait=$((_pt_init_wait + 1))
                    if [ "$_pt_init_wait" -ge 20 ]; then
                        if [ ! -s "$_pt_state/lock/pid" ]; then
                            mv "$_pt_state/lock" "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null \
                                && rm -rf "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null
                        fi
                        _pt_init_wait=0
                        continue
                    fi
                    ;;
                *)
                    _pt_init_wait=0
                    if ! kill -0 "$_lpid" 2>/dev/null && [ ! -d "/proc/$_lpid" ]; then
                        _cur_lpid=""
                        read -r _cur_lpid < "$_pt_state/lock/pid" 2>/dev/null || _cur_lpid=""
                        if [ "$_cur_lpid" = "$_lpid" ]; then
                            mv "$_pt_state/lock" "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null \
                                && rm -rf "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null
                        fi
                        continue
                    fi
                    ;;
            esac
            if [ "$_pt_tries" -ge 100 ]; then
                mv "$_pt_state/lock" "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null \
                    && rm -rf "$_pt_state/lock.stale.$_pt_pid" 2>/dev/null
                _pt_tries=0
                _pt_init_wait=0
                continue
            fi
            sleep 0.05 2>/dev/null || sleep 1
        done
        _pt_locked=1
        printf '%s\n' "$_pt_pid" > "$_pt_state/lock/pid.tmp" 2>/dev/null \
            && mv -f "$_pt_state/lock/pid.tmp" "$_pt_state/lock/pid" 2>/dev/null \
            || printf '%s\n' "$_pt_pid" > "$_pt_state/lock/pid" 2>/dev/null
        return 0
    }

    _pt_cancel_perf() {
        if [ -f "$_pt_state/perf.pid" ]; then
            _old_ppid=""
            read -r _old_ppid < "$_pt_state/perf.pid" 2>/dev/null || _old_ppid=""
            rm -f "$_pt_state/perf.pid" 2>/dev/null
            case "$_old_ppid" in
                ''|*[!0-9]*) ;;
                *) [ "$_old_ppid" != "$_pt_pid" ] && kill "$_old_ppid" 2>/dev/null || true ;;
            esac
        fi
    }

    _pt_read_seq() {
        _cur_seq=""
        [ -f "$_pt_state/seq" ] && read -r _cur_seq < "$_pt_state/seq" 2>/dev/null || _cur_seq=""
        case "$_cur_seq" in
            ''|*[!0-9]*) _cur_seq=0 ;;
        esac
    }

    _pt_next_seq() {
        _pt_cancel_perf
        _pt_read_seq
        _pt_my_seq=$((_cur_seq + 1))
        printf '%s\n' "$_pt_my_seq" > "$_pt_state/seq.tmp.$$" 2>/dev/null \
            && mv -f "$_pt_state/seq.tmp.$$" "$_pt_state/seq" 2>/dev/null \
            || printf '%s\n' "$_pt_my_seq" > "$_pt_state/seq" 2>/dev/null
    }

    _pt_set_epp() {
        _epp_val="$1"
        # Preserve any active user CPU_EPP_* override while updating its restore baseline (zero forks when unset).
        if [ -d "${CPUSTATE:-/dev/.gbos-cpu}" ] && [ -n "$(getprop sys.gbos.cpu_limits 2>/dev/null)" ]; then
            for _pt_ef in "${CPUSTATE:-/dev/.gbos-cpu}"/*.epp; do
                [ -f "$_pt_ef" ] && printf '%s\n' "$_epp_val" > "$_pt_ef" 2>/dev/null
            done
            _pt_lim_epp=$(gbos_cpu_limits_active_epp 2>/dev/null || true)
            [ -n "$_pt_lim_epp" ] && _epp_val="$_pt_lim_epp"
        fi
        for _p in "$_pt_cpufreq"/policy*; do
            [ -f "$_p/energy_performance_preference" ] || continue
            _cur_epp=""
            read -r _cur_epp < "$_p/energy_performance_preference" 2>/dev/null || _cur_epp=""
            [ "$_cur_epp" = "$_epp_val" ] && continue
            _gov=""
            read -r _gov < "$_p/scaling_governor" 2>/dev/null || _gov=""
            # amd-pstate-epp rejects non-performance EPP while governor is "performance" (EBUSY).
            if [ "$_epp_val" != performance ] && [ "$_gov" = performance ]; then
                echo powersave > "$_p/scaling_governor" 2>/dev/null
            fi
            echo "$_epp_val" > "$_p/energy_performance_preference" 2>/dev/null
        done
    }

    _pt_write_profile() {
        _pf="$1"
        _choices="$2"
        _cands="$3"
        [ -f "$_pf" ] && [ -w "$_pf" ] && [ -r "$_choices" ] || return 1
        _ch=""
        read -r _ch < "$_choices" 2>/dev/null || return 1
        _want=""
        for _cand in $_cands; do
            case " $_ch " in
                *" $_cand "*) _want="$_cand"; break ;;
            esac
        done
        [ -n "$_want" ] || return 1
        _cur=""
        read -r _cur < "$_pf" 2>/dev/null || _cur=""
        [ "$_cur" = "$_want" ] && return 0
        echo "$_want" > "$_pf" 2>/dev/null
    }

    _pt_set_platform_profile() {
        case "$1" in
            quiet) _pp_cands="quiet low-power" ;;
            balanced) _pp_cands="balanced" ;;
            performance) _pp_cands="performance balanced-performance" ;;
            *) return 0 ;;
        esac
        _pp_done=0
        for _pp_pf in "$_pt_pp_class"/platform-profile-*/profile; do
            [ -f "$_pp_pf" ] || continue
            if _pt_write_profile "$_pp_pf" "${_pp_pf%/profile}/choices" "$_pp_cands"; then
                _pp_done=1
            fi
        done
        [ "$_pp_done" = 1 ] && return 0
        _pt_write_profile "$_pt_pp_acpi/platform_profile" "$_pt_pp_acpi/platform_profile_choices" "$_pp_cands" || true
        return 0
    }

    _pt_on_battery() {
        for _b in "$_pt_psy"/BAT*/status; do
            [ -f "$_b" ] || continue
            _bst=""
            read -r _bst < "$_b" 2>/dev/null || _bst=""
            [ "$_bst" = Discharging ] && return 0
        done
        return 1
    }

    case "$1" in
        set-default-power-preference)
            _pt_lock || return 0
            _pt_next_seq
            gbos_cpu_power balanced
            gbos_cpu_limits_epp balance_performance
            _pt_set_platform_profile balanced
            _pt_unlock
            ;;
        set-platform-profile)
            _pt_lock || return 0
            _pt_next_seq
            _pt_set_platform_profile "$2"
            _pt_unlock
            ;;
        set-soc-slider)
            # Keep amdgpu DPM at kernel "auto" — toggling manual/auto mid-scanout causes
            # Renoir/Cezanne DCN 2.1 FCLK/MCLK glittering on high-pixel-clock 2.8K 90 Hz eDP panels.
            _sl_rest="${2:-}${3:+ $3}${4:+ $4}"
            case "$_sl_rest" in
                performance)
                    _pt_lock || return 0
                    _pt_next_seq
                    _pt_set_epp performance
                    if [ "$_pt_perf_debounce" -gt 0 ] 2>/dev/null; then
                        printf '%s\n' "$_pt_pid" > "$_pt_state/perf.pid" 2>/dev/null || true
                    fi
                    _pt_unlock
                    # Debounce EC fan/TDP switch so transient 2s LAUNCH boosts do not slam the fan curve.
                    if [ "$_pt_perf_debounce" -gt 0 ] 2>/dev/null; then
                        sleep "$_pt_perf_debounce"
                    fi
                    _pt_lock || return 0
                    _pt_read_seq
                    if [ "$_cur_seq" = "$_pt_my_seq" ]; then
                        rm -f "$_pt_state/perf.pid" 2>/dev/null
                        if [ "$(getprop vendor.powerhal.socslider 2>/dev/null)" = performance ]; then
                            _pt_set_platform_profile performance
                        fi
                    fi
                    _pt_unlock
                    ;;
                low-power|"balanced 4 2"|"balanced 4"|"balanced 5")
                    _pt_lock || return 0
                    _pt_next_seq
                    _pt_set_epp power
                    _pt_set_platform_profile quiet
                    _pt_unlock
                    ;;
                "balanced 3")
                    _pt_lock || return 0
                    _pt_next_seq
                    _pt_set_epp balance_performance
                    _pt_set_platform_profile performance
                    _pt_unlock
                    ;;
                "balanced 1")
                    _pt_lock || return 0
                    _pt_next_seq
                    _pt_set_epp balance_performance
                    _pt_set_platform_profile balanced
                    _pt_unlock
                    ;;
                balanced|"balanced "*)
                    _pt_lock || return 0
                    _pt_next_seq
                    if _pt_on_battery; then
                        _pt_set_epp balance_power
                    else
                        _pt_set_epp balance_performance
                    fi
                    _pt_set_platform_profile balanced
                    _pt_unlock
                    ;;
            esac
            ;;
        set-epp)
            case "$2" in
                maximum)
                    _pt_lock || return 0
                    _pt_set_epp performance
                    _pt_unlock
                    ;;
                balance-performance)
                    _pt_lock || return 0
                    _pt_set_epp balance_performance
                    _pt_unlock
                    ;;
                balance-power)
                    _pt_lock || return 0
                    _pt_set_epp balance_power
                    _pt_unlock
                    ;;
                performance|power|default)
                    _pt_lock || return 0
                    _pt_set_epp "$2"
                    _pt_unlock
                    ;;
            esac
            ;;
        set-governor)
            case "$2" in
                performance|schedutil|powersave|ondemand)
                    _pt_lock || return 0
                    for _p in "$_pt_cpufreq"/policy*; do
                        [ -f "$_p/scaling_governor" ] || continue
                        echo "$2" > "$_p/scaling_governor" 2>/dev/null
                    done
                    _pt_unlock
                    ;;
            esac
            ;;
    esac
    return 0
}
# --- end AMD powertool handler ---
if [ "$1" = powertool ]; then
    shift
    gbos_amd_powertool "$@"
    exit 0
fi
# --- power save (tested by tools/test_power.sh) ---
# Opt-in (POWER_SAVE=1 in gbos.cfg -> ro.gbos.power_save=1): sets PCIe ASPM policy to powersupersave and enables PCI/USB runtime PM
# (power/control=auto), skipping ath11k_pci (hook.sh keeps it on). SYSFS= and KMSG= are only for tests.
gbos_power_save() {
    [ "${POWER_SAVE_FORCE:-$(getprop ro.gbos.power_save 2>/dev/null)}" = 1 ] || return 0
    _sys=${SYSFS:-/sys}
    _aspm=unchanged
    _ap="$_sys/module/pcie_aspm/parameters/policy"
    if [ -w "$_ap" ]; then
        if echo powersupersave > "$_ap" 2>/dev/null; then
            _aspm=powersupersave
        elif echo powersave > "$_ap" 2>/dev/null; then
            _aspm=powersave
        fi
    fi
    _pci=0; _usb=0; _skip=0
    for _d in "$_sys"/bus/pci/devices/*; do
        [ -w "$_d/power/control" ] || continue
        _drv=$(readlink "$_d/driver" 2>/dev/null)
        case "${_drv##*/}" in
            ath11k_pci) _skip=$((_skip + 1)); continue ;;
        esac
        echo auto > "$_d/power/control" 2>/dev/null && _pci=$((_pci + 1))
    done
    for _d in "$_sys"/bus/usb/devices/*; do
        [ -w "$_d/power/control" ] || continue
        echo auto > "$_d/power/control" 2>/dev/null && _usb=$((_usb + 1))
    done
    echo "gbos-power-save: aspm=$_aspm pci_auto=$_pci usb_auto=$_usb skipped=$_skip" > "${KMSG:-/dev/kmsg}" 2>/dev/null
}
# --- end power save ---
if [ "$1" = touchpad ]; then
    gbos_touchpad_defaults
    exit 0
fi
if [ "$1" = cpu ]; then
    gbos_cpu_power "${2:-balanced}"
    exit 0
fi
if [ "$1" = cpu-limits ]; then
    if [ "${2:-}" = watch ]; then
        gbos_cpu_limits_watch
    else
        gbos_cpu_limits "${2:-}"
    fi
    exit 0
fi
if [ "$1" = device-power ]; then
    gbos_device_power
    exit 0
fi
if [ "$1" = appcast ]; then
    gbos_appcast
    exit 0
fi

sleep 1

# CPU governor/EPP: see gbos_cpu_power above. powertool's boot-time exec sets vendor.powertool.init=1 when it is done; wait for it
# (at most 15 s more) so that this is applied after it, not overwritten by it.
_w=0
while [ "$(getprop vendor.powertool.init)" != 1 ] && [ $_w -lt 60 ]; do sleep 0.25 2>/dev/null || sleep 1; _w=$((_w + 1)); done
if [ "$(getprop ro.gbos.cpu_performance)" = 1 ]; then
    gbos_cpu_power performance
    gbos_amd_powertool set-platform-profile performance
else
    gbos_cpu_power guard
fi
[ -n "$(getprop ro.gbos.cpu_limits_battery)$(getprop ro.gbos.cpu_limits_ac)$(getprop ro.gbos.panel_power_saving)" ] && gbos_cpu_limits
[ "$(getprop ro.gbos.device_power_saving)" != 1 ] || gbos_device_power
gbos_touchpad_defaults
gbos_power_save

# ==============================================================================
# 1. LOGGING
# ==============================================================================
# Left out on purpose (2026-11-25, first time this script is shipped; it had never run on hardware): forcing the
# performance governor/EPP on every machine (battery, heat; now only in software rendering, gbos_cpu_power above), USB autosuspend off, rewriting every cpuset to all CPUs, and
# "stop touchpad-inhibitor" (hook.sh: it must keep running, it inhibits the touchpad when the keyboard is folded).
# Suppress drmhwc 60 FPS gamma log spam that causes SurfaceFlinger frame pacing jitter
setprop log.tag.drmhwc WARN
setprop persist.log.tag.drmhwc WARN

# ==============================================================================
# 2. DISABLE WINDOW BLURS & STREAMLINE ANIMATIONS
# ==============================================================================
# Only while the CPU composites (hook.sh sets ro.gbos.software_rendering=1 then). With a hardware GPU the animations and blur stay at
# Google's defaults: forcing them off on every boot (builds from 2026-11-04) made the UI look broken and overrode the user's settings.
if [ "$(getprop ro.gbos.software_rendering)" = 1 ]; then
    settings put global disable_window_blurs 1 2>/dev/null
    cmd window disable-blur 1 2>/dev/null
    setprop persist.sys.sf.disable_blurs 1 2>/dev/null
    settings put global window_animation_scale 0 2>/dev/null
    settings put global transition_animation_scale 0 2>/dev/null
    settings put global animator_duration_scale 0 2>/dev/null
elif [ "$(getprop persist.gbos.anim_restored)" != 1 ]; then
    # One-time repair for installs that already got the values above written into /data by the 2026-11-04 builds.
    settings put global disable_window_blurs 0 2>/dev/null
    cmd window disable-blur 0 2>/dev/null
    setprop persist.sys.sf.disable_blurs 0 2>/dev/null
    settings put global window_animation_scale 1 2>/dev/null
    settings put global transition_animation_scale 1 2>/dev/null
    settings put global animator_duration_scale 1 2>/dev/null
    setprop persist.gbos.anim_restored 1 2>/dev/null
fi
if [ "$(getprop persist.gbos.resizable_reset)" != 1 ]; then
    # One-time clear of the persisted force_resizable_activities=1 previously set by gbos_skip_setup.
    settings delete global force_resizable_activities 2>/dev/null
    setprop persist.gbos.resizable_reset 1 2>/dev/null
fi

# ==============================================================================
# 3. SWAP: left alone. Google's zram swap and vm sysctls stay; turning zram off would mean more lmkd kills on 8 GB.
# ==============================================================================

# ==============================================================================
# 4. OPTIMIZE HEADLESS USER 0 (Frees 2.5 - 3.0 GB of RAM)
# User 0 is headless (system only); User 10 is the interactive human user.
# Disable duplicate client apps & Google services in User 0 ONLY.
# User 10 remains 100% untouched so the user can run all apps normally.
# NOT TalkBack: gbos_talkback (ACCESSIBILITY=talkback) turns it on in user 0 too.
# NOT com.android.vending: Play Store in user 10 binds its MultiUserCoordinatorService in user 0 before every download, and with
# the user-0 copy disabled every update and "system services" update stayed "Pending" (HANDOFF.md 2026-11-17).
# ==============================================================================
# Installs that ran this script from 2026-11-04 on keep the user-0 disable in /data, so undo it (no-op when already enabled).
pm enable --user 0 com.android.vending >/dev/null 2>&1
USER0_BLOAT="
com.google.android.apps.messaging
com.google.android.apps.photos
com.google.android.youtube
com.google.android.keep
com.google.android.apps.recorder
com.google.android.apps.bard
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.aicore
com.google.android.googlequicksearchbox
com.android.chrome
"
for pkg in $USER0_BLOAT; do
    am force-stop --user 0 "$pkg" 2>/dev/null
    pm disable-user --user 0 "$pkg" 2>/dev/null
done

# ==============================================================================
# 5. DISABLE GLOBAL SYSTEM BLOATWARE & TELEMETRY (For All Users)
# Things that serve zero purpose on a laptop PC (retail demo, telemetry trackers)
# ==============================================================================
GLOBAL_BLOAT="
com.google.android.retaildemo
com.google.android.federatedcompute
com.google.android.ondevicepersonalization.services
com.google.android.snapshotservice
com.android.simappdialog
com.android.emergency
com.android.eyedropper
"
for pkg in $GLOBAL_BLOAT; do
    am force-stop "$pkg" 2>/dev/null
    pm disable-user --user 10 "$pkg" 2>/dev/null
done
if [ "$(getprop ro.gbos.perf_tuning)" = 1 ]; then
    am force-stop com.asus.chromebook.myasus 2>/dev/null
    pm disable-user --user 10 com.asus.chromebook.myasus 2>/dev/null
    pm disable-user --user 0 com.asus.chromebook.myasus 2>/dev/null
fi

# ==============================================================================
# 6. SUPPORT USER BACKGROUND PROCESSES & MULTITASKING (User 10)
# ==============================================================================
setprop persist.sys.max_cached_processes 64
setprop ro.sys.fw.bg_apps_limit 64
setprop sys.use_fifo_ui 1

# SKIP_SETUP=1 bypasses SetupWizard, so SettingsInitialize never receives SETUP_WIZARD_FINISHED
# and DeepLinkHomepageActivity stays disabled, causing SearchResultTrampoline to crash with
# ActivityNotFoundException on android.settings.SETTINGS_EMBED_DEEP_LINK_ACTIVITY when clicking
# Settings results from the Super-key launcher search bar.
_settings_users=$(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9]*\):.*/\1/p')
for _u in ${_settings_users:-0 10}; do
    pm enable --user "$_u" com.android.settings/com.android.settings.homepage.DeepLinkHomepageActivity >/dev/null 2>&1
    pm enable --user "$_u" com.android.settings/com.android.settings.search.SearchStateReceiver >/dev/null 2>&1
done

pm grant --user 10 com.google.ambient.streaming android.permission.ACCESS_LOCAL_NETWORK 2>/dev/null

# Lock native high refresh rate (e.g. 90 Hz OLED) so Android 17's normal=60 category never causes
# 60-on-90 Hz 2:1 pulldown judder on non-VRR panels.
if [ "$(getprop ro.gbos.perf_tuning)" = 1 ]; then
    _hz=$(dumpsys display 2>/dev/null | sed -n 's/.*DisplayDeviceInfo{.*renderFrameRate \([0-9]*\)[^0-9].*type INTERNAL.*/\1/p' | head -n 1)
    if [ -n "$_hz" ] && [ "$_hz" -ge 85 ]; then
        for _u in ${_settings_users:-0 10}; do
            _cur=$(settings get --user "$_u" system peak_refresh_rate 2>/dev/null)
            _cur_i=${_cur%%.*}
            case "$_cur_i" in
                ""|null)
                    settings put --user "$_u" system peak_refresh_rate "${_hz}.0" 2>/dev/null
                    ;;
                *[!0-9]*)
                    ;;
                *)
                    [ "$_cur_i" -lt "$_hz" ] && settings put --user "$_u" system peak_refresh_rate "${_hz}.0" 2>/dev/null
                    ;;
            esac
            _min=$(settings get --user "$_u" system min_refresh_rate 2>/dev/null)
            _min_i=${_min%%.*}
            case "$_min_i" in
                ""|*[!0-9]*)
                    ;;
                *)
                    [ "$_min_i" -ge 85 ] && settings delete --user "$_u" system min_refresh_rate 2>/dev/null
                    ;;
            esac
        done
    fi
fi

gbos_appcast

sync
