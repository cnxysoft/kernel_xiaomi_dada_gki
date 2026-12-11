#!/system/bin/sh
# late_start service: the manager and ksud are up by now.
MODDIR=${0%/*}
sh "$MODDIR/bin/kpm-host.sh" boot
