#!/system/bin/sh
# customize.sh — install time setup.
#
# The persistent configuration lives in /data/adb/mem_control, outside the
# module directory, so an update of the module keeps the user's choices.

MODDIR=${MODPATH:-/data/adb/modules/mem_control}
STATE_DIR=/data/adb/mem_control
CFG="$STATE_DIR/config.env"

ui_print "- 安装 内核控制模块 (Mem Control) v2.0.0"

mkdir -p "$STATE_DIR" 2>/dev/null

if [ ! -f "$CFG" ]; then
	cat >"$CFG" <<'EOF'
ENABLED=1
WSF=150
SWAPPINESS_ENABLED=1
SWAPPINESS=150
SWAPPINESS_LOCK=0
APPLY_ON_BOOT=1
ZRAM_ALGO=
ZRAM_ALGO_ON_BOOT=0
ZSTD_LEVEL=
ZSTD_ON_BOOT=0
EOF
	ui_print "- 已写入默认配置 (WSF=150, swappiness=150)"
else
	ui_print "- 已保留原有配置 $CFG"
fi

chmod 755 "$MODDIR/service.sh" 2>/dev/null
chmod 755 "$MODDIR/uninstall.sh" 2>/dev/null
chmod 755 "$MODDIR/bin/memctl.sh" 2>/dev/null
chmod 644 "$MODDIR/module.prop" 2>/dev/null
chmod 644 "$MODDIR/webroot/index.html" 2>/dev/null
chmod 644 "$CFG" 2>/dev/null

ui_print "- 安装完成！重启生效，或打开 KSU WebUI 随时调节"
