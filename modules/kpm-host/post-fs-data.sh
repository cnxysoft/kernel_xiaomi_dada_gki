#!/system/bin/sh
# Nothing to do this early: ksud is not running yet at post-fs-data, and the
# host module is only useful once the KPM ioctls can reach it.
true
