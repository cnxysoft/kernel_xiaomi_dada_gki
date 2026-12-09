#!/system/bin/sh
# service.sh — boot time restore.
#
# Applying a setting is the persistent state, so whatever is saved in
# /data/adb/mem_control/config.env is restored here when ENABLED=1:
#   * the WSF lock and swappiness
#   * the zstd level
#   * the zram compressor - only while the device is still empty, because the
#     kernel refuses a compressor change on an initialized device.
#
# The zram device is NEVER reset at boot: a reset drops the whole zram
# content, and that must never happen behind the user's back.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

[ -f "$CTL" ] || exit 0

nohup sh "$CTL" boot >/dev/null 2>&1 &
exit 0
