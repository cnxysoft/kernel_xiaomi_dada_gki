#!/system/bin/sh
# Leave the KPM menu functional: dropping the host module also drops KPM.
rmmod KernelPatchModule 2>/dev/null || true
