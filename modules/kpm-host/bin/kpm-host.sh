#!/system/bin/sh
# Load and query the KernelPatch KPM host module.
#
# The host module is a kernel module (KernelPatch LKM) that receives the KPM
# supercalls the kernel forwards from ksud.  Without it the kernel reports KPM
# as supported but every ksud kpm command fails with -EOPNOTSUPP.
#
# Usage: kpm-host.sh boot|status|load|unload

MODDIR=$(cd "$(dirname "$0")/.." && pwd)
KO=$(ls "$MODDIR"/kpm-*.ko 2>/dev/null | head -n 1)
MODNAME=KernelPatchModule
LOG_TAG=kpm_host

log() {
    echo "$LOG_TAG: $*"
    /system/bin/log -t "$LOG_TAG" "$*" 2>/dev/null
}

host_loaded() {
    grep -q "^${MODNAME} " /proc/modules 2>/dev/null
}

ksud_ready() {
    command -v ksud >/dev/null 2>&1 || [ -x /data/adb/ksu/bin/ksud ] || return 1
    ksud --version >/dev/null 2>&1 || ksud kpm version >/dev/null 2>&1
}

load_host() {
    if host_loaded; then
        log "$MODNAME is already loaded"
        return 0
    fi
    if [ -z "$KO" ] || [ ! -f "$KO" ]; then
        log "no kpm host module (*.ko) found in $MODDIR"
        return 1
    fi
    # ksud installs modules with the ignore-vermagic flags, so the host module
    # does not have to match the exact local kernel build string.
    if ksud insmod "$KO" >/dev/null 2>&1; then
        log "loaded $KO"
    else
        # Fall back to plain insmod; it works when vermagic matches.
        if insmod "$KO" >/dev/null 2>&1; then
            log "loaded $KO (plain insmod)"
        else
            log "failed to load $KO"
            return 1
        fi
    fi
    if host_loaded; then
        return 0
    fi
    log "$MODNAME is not in /proc/modules after insmod"
    return 1
}

cmd_boot() {
    # post-fs-data runs before ksud is up; wait for it and retry a few times.
    i=0
    while [ "$i" -lt 30 ]; do
        if ksud_ready; then
            break
        fi
        sleep 2
        i=$((i + 1))
    done
    load_host
}

cmd_status() {
    echo "ko: ${KO:-none}"
    if host_loaded; then
        echo "host: loaded"
        grep "^${MODNAME} " /proc/modules
    else
        echo "host: not loaded"
    fi
    echo "ksud: $(command -v ksud 2>/dev/null || echo /data/adb/ksu/bin/ksud)"
    if ksud_ready 2>/dev/null; then
        echo "kpm version: $(ksud kpm version 2>&1 | head -n 1)"
        echo "kpm list:"
        ksud kpm list 2>&1 | sed 's/^/  /'
    else
        echo "ksud: not reachable"
    fi
}

case "$1" in
    boot) cmd_boot ;;
    status) cmd_status ;;
    load) load_host ;;
    unload) rmmod "$MODNAME" 2>&1 && log "removed $MODNAME" ;;
    *) echo "usage: $0 boot|status|load|unload"; exit 2 ;;
esac
