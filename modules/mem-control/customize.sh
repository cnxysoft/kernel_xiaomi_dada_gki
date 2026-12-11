#!/system/bin/sh
# customize.sh — install time setup.
#
# The persistent configuration lives in /data/adb/mem_control, outside the
# module directory, so an update of the module keeps the user's choices.

MODDIR=${MODPATH:-/data/adb/modules/mem_control}
STATE_DIR=/data/adb/mem_control
CFG="$STATE_DIR/config.env"

ui_print "- 安装 内核控制模块 (Mem Control) v2.1.7"

mkdir -p "$STATE_DIR" 2>/dev/null

if [ ! -f "$CFG" ]; then
	# No boot switches: a saved configuration is restored on every boot.
	# ENABLED=0 by default: the WSF lock is only re-applied after the user
	# explicitly presses "应用并固定" (or "取消固定" resets it to 0 again).
	cat >"$CFG" <<'EOF'
ENABLED=0
WSF=150
SWAPPINESS_ENABLED=1
SWAPPINESS=150
SWAPPINESS_LOCK=0
ZRAM_ALGO=
ZRAM_ALGO2=
ZRAM_ALGO2_PRIO=1
ZSTD_LEVEL=
RECOMP_IDLE=3600
RECOMP_THRESH=2048
RECOMP_INTERVAL=1800
KERNEL_ID=
EOF
	ui_print "- 已写入默认配置 (WSF=150, swappiness=150, 单压缩器)"
else
	# Older configs still carry APPLY_ON_BOOT / *_ON_BOOT keys; memctl.sh
	# ignores them and rewrites the file on the next save.
	ui_print "- 已保留原有配置 $CFG"
fi

chmod 755 "$MODDIR/service.sh" 2>/dev/null
chmod 755 "$MODDIR/post-fs-data.sh" 2>/dev/null
chmod 755 "$MODDIR/uninstall.sh" 2>/dev/null
chmod 755 "$MODDIR/bin/memctl.sh" 2>/dev/null
chmod 644 "$MODDIR/module.prop" 2>/dev/null
chmod 644 "$MODDIR/webroot/index.html" 2>/dev/null
chmod 644 "$CFG" 2>/dev/null

ui_print "- 安装完成！重启生效，或打开 KSU WebUI 随时调节"
