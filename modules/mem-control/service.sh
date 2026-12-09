#!/system/bin/sh
# service.sh — boot time restore.
#
# Applying a setting is the persistent state, so whatever is saved in
# /data/adb/mem_control/config.env is restored here when ENABLED=1:
#   * the WSF lock and swappiness
#   * the zstd level
#   * the zram compressors (primary and secondary) and the cold page
#     recompression daemon.
#
# The secondary compressor can only be registered while zram is empty, so the
# early stage (post-fs-data.sh) rebuilds zram once when the configuration asks
# for it - at boot, never while swap is in use.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

[ -f "$CTL" ] || exit 0

nohup sh "$CTL" boot >/dev/null 2>&1 &
exit 0
