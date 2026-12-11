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
#
# "boot" starts the daemon, and the daemon is started late: the framework may
# have already frozen the shell by then.  The following "kick" therefore checks
# the fresh heartbeat once more and restarts the daemon if it never came up.
# Both run in the same background chain, so the boot is not delayed.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

[ -f "$CTL" ] || exit 0

nohup sh -c 'sh "$0" boot >/dev/null 2>&1; sh "$0" kick >/dev/null 2>&1' "$CTL" >/dev/null 2>&1 &
exit 0
