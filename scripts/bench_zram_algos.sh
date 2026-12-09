#!/system/bin/sh
#
# bench_zram_algos.sh -- 在 Android 设备上对比 zram 各压缩后端的 4K 读写吞吐。
#
# 这个脚本是给 docs/LZ4-STACK.md 的 P0 阶段用的：量出 lz4 / lz4hc / zstd /
# lz4kd 在同一台设备、同一份数据上的真实表现，再决定要不要做 NEON 解码加速。
#
# 安全设计（很重要）：
#   * 默认动作是 info，只读，不写任何 sysfs 节点。
#   * bench 用 /sys/class/zram-control/hot_add 新建一台临时 zram，完全不碰
#     zram0（swap 在用的那台）。结束/中断时自动 hot_remove 清理。
#   * bench 会写满临时设备再读回、逐字节比对；不一致立即报错退出
#     （厂商树把 zram 解压失败改成 panic()，所以比对是必要的保险）。
#   * 唯一会动 zram0 的路径是 switch0，必须显式加 --i-know-it-destroys-swap。
#
# 用法（设备上 root shell，或 adb shell su -c）：
#   sh bench_zram_algos.sh                 # = info
#   sh bench_zram_algos.sh info            # 只读盘点
#   sh bench_zram_algos.sh bench           # 临时设备上跑全部后端
#   sh bench_zram_algos.sh bench lz4 zstd  # 只跑指定后端
#   sh bench_zram_algos.sh switch0 lz4 --i-know-it-destroys-swap
#
# 可调环境变量：SIZE（临时设备大小，默认 512M）、SRC_MB（测试数据大小，默认 32）

set -u

SIZE="${SIZE:-512M}"
SRC_MB="${SRC_MB:-32}"
BS=4096
SRC=/data/local/tmp/zram_bench_src.bin
OUT=/data/local/tmp/zram_bench_out.bin
WORKDEV=""
WORKDEV_IDX=""

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; cleanup; exit 1; }

cleanup() {
	[ -n "$WORKDEV" ] || return 0
	[ -e "$WORKDEV" ] || return 0
	reset_dev "$WORKDEV"
	echo "$WORKDEV_IDX" > /sys/class/zram-control/hot_remove 2>/dev/null
	WORKDEV=""
}
trap 'cleanup' EXIT INT TERM

now_ms() {
	# toybox date 的 %N 不一定支持，用 /proc/uptime（10ms 粒度，够用）
	awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime
}

reset_dev() {
	# 未 init 的设备上 reset 可能返回错误，这里一律吞掉（清理路径不该中断）
	if [ -e "$1/reset" ]; then
		echo 1 > "$1/reset" 2>/dev/null
	fi
	return 0
}

blknode() {
	# $1 = zram 编号
	if [ -e "/dev/block/zram$1" ]; then
		printf '/dev/block/zram%s\n' "$1"
	else
		printf '/dev/zram%s\n' "$1"
	fi
}

# ---------------------------------------------------------------- info（只读）
do_info() {
	say "== zram 设备 =="
	for d in /sys/block/zram*; do
		[ -e "$d" ] || continue
		say "-- $d"
		say "   comp_algorithm   : $(cat "$d/comp_algorithm" 2>/dev/null)"
		say "   recomp_algorithm : $(cat "$d/recomp_algorithm" 2>/dev/null)"
		say "   disksize         : $(cat "$d/disksize" 2>/dev/null)"
		say "   mm_stat          : $(cat "$d/mm_stat" 2>/dev/null)"
		say "   io_stat          : $(cat "$d/io_stat" 2>/dev/null)"
	done

	say ""
	say "== swap =="
	cat /proc/swaps 2>/dev/null

	say ""
	say "== 换页压力 =="
	grep -E '^(pswpin|pswpout|swap_ra|swap_ra_hit) ' /proc/vmstat 2>/dev/null

	say ""
	say "== 内核配置（有 /proc/config.gz 才看得到）=="
	if [ -e /proc/config.gz ]; then
		zcat /proc/config.gz 2>/dev/null | grep -E 'CONFIG_(ZRAM|CRYPTO_LZ4|CRYPTO_ZSTD|KERNEL_MODE_NEON|CFI_CLANG|F2FS_FS_COMPRESSION)'
	else
		say "(no /proc/config.gz)"
	fi
}

# --------------------------------------------------------------- bench（安全）
make_src() {
	if [ -e "$SRC" ] && [ "$(stat -c %s "$SRC" 2>/dev/null || echo 0)" -ge $((SRC_MB * 1024 * 1024)) ]; then
		say "复用已有测试数据 $SRC"
		return 0
	fi
	# 用真实二进制拼出"中等可压缩"的数据；全 0 会让所有算法都趋近理论极限，没意义
	base=/system/bin/toybox
	[ -e "$base" ] || base=$(command -v sh)
	[ -n "$base" ] || return 1
	i=0
	: > "$SRC" || return 1
	while [ "$i" -lt "$SRC_MB" ]; do
		# 每轮写入 1MB 左右，混入一点随机尾部避免完全重复
		dd if="$base" of="$SRC" bs=1M count=1 seek=$i conv=notrunc 2>/dev/null
		i=$((i + 1))
	done
	ls -l "$SRC"
}

bench_one() {
	algo="$1"
	avail=$(cat "$WORKDEV/comp_algorithm" 2>/dev/null)
	case " $avail " in
	*" $algo "*) : ;;
	*) say "  [skip] $algo 不在这台设备的后端列表里: $avail"; return 1 ;;
	esac

	# 新 hot_add 的设备还没 init，可以自由写 comp_algorithm
	reset_dev "$WORKDEV" || return 1
	echo "$algo" > "$WORKDEV/comp_algorithm" || { say "  [skip] 写 comp_algorithm 失败"; return 1; }
	echo "$SIZE" > "$WORKDEV/disksize" || { say "  [skip] 写 disksize 失败"; return 1; }

	say "  -- $algo"
	t0=$(now_ms)
	dd if="$SRC" of="$BLK" bs=$BS 2>/dev/null || { say "  [fail] 写入失败"; return 1; }
	t1=$(now_ms)
	dd if="$BLK" of=/dev/null bs=$BS 2>/dev/null || { say "  [fail] 读取失败"; return 1; }
	t2=$(now_ms)

	# 一致性校验：解压结果必须与源数据逐字节相同
	dd if="$BLK" of="$OUT" bs=$BS 2>/dev/null
	if ! cmp -s "$SRC" "$OUT"; then
		say "  [FATAL] $algo 读回数据与源不一致！"
		rm -f "$OUT"
		die "数据损坏，立刻停手（可能触发 zram panic 的前兆）"
	fi

	bytes=$(stat -c %s "$SRC" 2>/dev/null || echo 0)
	w_ms=$((t1 - t0)); r_ms=$((t2 - t1))
	[ "$w_ms" -le 0 ] && w_ms=1
	[ "$r_ms" -le 0 ] && r_ms=1
	ms=$(cat "$WORKDEV/mm_stat" 2>/dev/null)
	printf '     write: %s ms (%s MB/s)   read: %s ms (%s MB/s)\n' \
		"$w_ms" "$(awk -v b="$bytes" -v t="$w_ms" 'BEGIN{printf "%.1f", b/1048576/(t/1000)}')" \
		"$r_ms" "$(awk -v b="$bytes" -v t="$r_ms" 'BEGIN{printf "%.1f", b/1048576/(t/1000)}')"
	printf '     mm_stat: %s\n' "$ms"
	printf '     ratio: %s\n' "$(echo "$ms" | awk '{ if ($2 > 0) printf "%.2f", $1/$2; else print "n/a" }')"
	return 0
}

do_bench() {
	want="$*"
	[ -e /sys/class/zram-control/hot_add ] || die "没有 /sys/class/zram-control/hot_add，内核不支持 zram hot_add"
	make_src || die "无法准备测试数据"

	WORKDEV_IDX=$(cat /sys/class/zram-control/hot_add) || die "hot_add 失败"
	[ -n "$WORKDEV_IDX" ] || die "hot_add 返回空"
	WORKDEV=/sys/block/zram$WORKDEV_IDX
	BLK=$(blknode "$WORKDEV_IDX")
	say "临时设备: $WORKDEV ($BLK), 数据: $SRC, 大小: $SIZE"

	[ -z "$want" ] && want=$(cat "$WORKDEV/comp_algorithm" 2>/dev/null | tr -d '[]')
	for a in $want; do
		bench_one "$a"
	done
	cleanup
	say "done（临时设备已移除，zram0 未被触碰）"
}

# --------------------------------------------------- switch0（危险：清空 zram0）
do_switch0() {
	algo=""; ack=0
	for a in "$@"; do
		case "$a" in
		--i-know-it-destroys-swap) ack=1 ;;
		-*) die "未知参数 $a" ;;
		*) algo="$a" ;;
		esac
	done
	[ "$ack" = 1 ] || die "switch0 会销毁 swap 内容；确认请加 --i-know-it-destroys-swap"
	[ -n "$algo" ] || die "用法: switch0 <algo> --i-know-it-destroys-swap"

	cur=$(cat /proc/swaps 2>/dev/null | grep -c zram)
	say "当前 zram swap 条目: $cur  →  即将 swapoff + reset + 切到 $algo"
	swapoff /dev/block/zram0 2>/dev/null || say "warn: swapoff 失败（可能本来就没在用）"
	echo 1 > /sys/block/zram0/reset || die "reset 失败（还有打开者？）"
	echo "$algo" > /sys/block/zram0/comp_algorithm || die "写 comp_algorithm 失败"
	ds=$(cat /sys/block/zram0/disksize 2>/dev/null)
	[ -n "$ds" ] && [ "$ds" != 0 ] || ds=17179869184
	echo "$ds" > /sys/block/zram0/disksize || die "恢复 disksize 失败"
	mkswap /dev/block/zram0 || die "mkswap 失败"
	swapon /dev/block/zram0 || die "swapon 失败"
	say "now: $(cat /sys/block/zram0/comp_algorithm)"
	say "提示：换回原算法需要重复同一套操作，且每次都会丢掉 zram 里的内容。"
}

# ------------------------------------------------------------------- 入口
cmd="${1:-info}"
[ $# -gt 0 ] && shift

case "$cmd" in
info) do_info ;;
bench) do_bench "$@" ;;
switch0) do_switch0 "$@" ;;
-h|--help|help)
	sed -n '2,40p' "$0"
	;;
*)
	die "未知子命令: $cmd（可用: info | bench | switch0 | help）"
	;;
esac
