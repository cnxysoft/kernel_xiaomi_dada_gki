#!/system/bin/sh
# Magisk/KernelSU module installer hook.
SKIPUNZIP=1
unzip -o "$ZIPFILE" -x 'META-INF/*' -d "$MODPATH" >&2
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/bin/kpm-host.sh" 0 0 0755
