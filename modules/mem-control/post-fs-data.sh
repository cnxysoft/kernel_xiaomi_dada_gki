#!/system/bin/sh
# post-fs-data.sh — write the wanted zram compressor while the device is empty.
#
# The kernel only accepts a new primary compressor on an uninitialized zram
# device.  post-fs-data runs before the system sets the device up, which is
# the only reliable window for this; the service stage retries once in case
# the setup happened late.  Nothing here can reset zram.
#
# This stage is also the earliest point where the daemon can be kicked: the
# boot restore in service.sh can be killed or frozen by the framework, and a
# second, independent kicker shortens the window in which no daemon runs.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

[ -f "$CTL" ] || exit 0

sh "$CTL" early-boot >/dev/null 2>&1
( sh "$CTL" kick >/dev/null 2>&1 & )
exit 0
