#!/system/bin/sh
# uninstall.sh — remove the lock so the system gets the knobs back.
#
# The configuration in /data/adb/mem_control is kept on purpose: reinstalling
# the module then brings the user's choices back.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"

if [ -f "$CTL" ]; then
	# Stop the cold-page daemon first: nobody would restart it after the
	# module directory is gone, and it would keep writing to zram.
	sh "$CTL" stop >/dev/null 2>&1 || true
	sh "$CTL" unlock 70 >/dev/null 2>&1 || true
else
	if command -v nsenter >/dev/null 2>&1; then
		nsenter -t 1 -m -- umount /proc/sys/vm/watermark_scale_factor 2>/dev/null || true
		nsenter -t 1 -m -- umount /proc/sys/vm/swappiness 2>/dev/null || true
	else
		umount /proc/sys/vm/watermark_scale_factor 2>/dev/null || true
		umount /proc/sys/vm/swappiness 2>/dev/null || true
	fi
	rm -f /dev/wsf_sink /dev/swappiness_sink 2>/dev/null || true
fi

exit 0
