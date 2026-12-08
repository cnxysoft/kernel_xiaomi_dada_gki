#!/system/bin/sh
# service.sh — boot time restore.
#
# Only what the user explicitly enabled is restored:
#   * the WSF lock, when "apply on boot" is on
#   * the zstd level, when "restore zstd level on boot" is on
#   * the zram compressor, when "restore zram compressor on boot" is on - and
#     only while the zram device is still empty, because the kernel refuses a
#     compressor change on an initialized device.
#
# The zram device is NEVER reset at boot: a reset drops the whole zram
# content, and that must never happen behind the user's back.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

[ -f "$CTL" ] || exit 0

nohup sh "$CTL" boot >/dev/null 2>&1 &
exit 0
