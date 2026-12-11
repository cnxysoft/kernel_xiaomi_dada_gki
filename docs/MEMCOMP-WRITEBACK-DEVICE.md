# 真机 bring-up runbook：memcomp 真实回写（独立 swapfile）

> 本文只描述**怎么在有用户批准的前提下把回写搬到真机上试**，不描述怎么刷机。
> 代码与实现见 `docs/MEMCOMP-6.6-BACKPORT.md` §13，验收口径见
> `docs/MEMCOMP-WRITEBACK-PLAN.md`。QEMU 已证明的四类性质（分配去向、写失败
> 保数据、存活 token 下 swapoff、swapfile extent 映射）都在 §13.4.1 有 run id。

## 0. 前提与边界（先读这一节）

- **必须由用户明确批准**才在真机上开启回写；本文的每一步都可回滚，回滚见 §6。
- 内核必须是本分支（`feat/memcomp-wb`）构建的 `CONFIG_MEMCOMP=y` 镜像。注意本
  分支的 worktree 里 workflow 的 memcomp job 硬编码 `MEMCOMP_WITH_ZRAM=true`，
  所以 CI 参数要 `use_memcomp=true` + `use_lz4kd=true`（zram 与 memcomp 共存，
  Android 需要内建 `/dev/zram0`）。
- **回写目标是独立的 swap 设备**，不是 `/dev/block/loop46`（那是 Android「内存
  扩展」的 zram backing_dev，不接管它）。真机上是 `/data` 上的一个专用
  swapfile，由现有组件 `extm_file` 创建并 pin 住。
- **这台内核没有自动触发**：6.12 的 feedback 控制器 / gate / delayed drain
  worker / `vmscan` 高压判定都没有移植（§13.5）。所以第一阶段只验证两件事：
  **数据正确**、**手动触发可用**。**不承诺 OOM 救急**，也不要把它当成内存扩展
  方案上线。
- 默认零行为变化：不设 `memcomp.wb_type`（或写 `none`）时回写入口完全不生效，
  QEMU 的 `control` 场景（run 48402871430）证明计数恒 0。

## 1. swap 类型号：只能靠激活顺序，且要复查

`memcomp.wb_type` 指的是 swap 设备的**类型号**，类型号按 `swapon` 的激活顺序
分配（`swap_info[]` 的第一个空位）。实测这台设备上：

| 设备 | 激活者 | 类型号 |
| --- | --- | --- |
| `/dev/block/zram0` | Android `init`（早） | `-2`（负号是 prio，不是类型）→ **type 0** |
| `/data/swapfile`（本方案） | 我们的 late_start 脚本 | **type 1** |

也就是说：**zram0 必须先被激活，swapfile 其次**，swapfile 才会拿到 type 1。
如果顺序反了（swapfile 先 swapon），它会拿到 type 0，而 zram0 变成 type 1，
此时 `memcomp.wb_type=1` 指向的就是 zram —— 回写会写进 zram，等于把压缩页又
压一层，**必须避免**。

因此不推荐在 cmdline 里写死类型号，改用**运行期写 sysfs**（写入前内核会校验
目标设备存在且 `SWP_WRITEOK`）：

```bash
# 先确认谁是谁：第 1 列是设备，第 2 列是 type，第 3 列是 prio
cat /proc/swaps
# 假设输出顺序是 /dev/block/zram0 在前、swapfile 在后，swapfile 的 type 就是 1
echo 1 > /sys/kernel/mm/memcomp/wb_type
cat /sys/kernel/mm/memcomp/wb_type      # 读回确认
```

如果顺序和预期不同，按 `/proc/swaps` 的实际 type 值写入；**写错类型号的后果是
回写写到别的设备上，不会丢数据，但会污染那台设备**，所以每次开机都要复查。

## 2. `/data` 上 f2fs swapfile 的创建顺序（最容易踩的坑）

f2fs 上创建 swapfile 必须是这个顺序：

```bash
# 1) 先创建空文件
touch /data/local/tmp/memcomp-swap   # 或者用组件自己的路径

# 2) 立刻 pin 住（f2fs 的 pin 文件 ioctl）
#    F2FS_IOC_SET_PIN_FILE = 0x4004F50D（_IOW('f', 0x0d, __u32)）
printf '\x01\x00\x00\x00' | toybox dd of=/dev/null 2>/dev/null   # 占位说明
# 实际调用（C / 组件里）：
#   ioctl(fd, F2FS_IOC_SET_PIN_FILE, 0);

# 3) 再做 fallocate（2 MiB 对齐）
fallocate -l 2G /data/local/tmp/memcomp-swap
```

要点：

- **pin 必须在文件还是 0 block 时做**。先 `fallocate` 再 pin 会返回 `EFBIG`
  （`fs/f2fs/file.c:3530` 要求 pin 时文件为 0 block）。
- 不 pin 直接 `swapon` 会触发 `f2fs_migrate_blocks()`：实测 452 ms、168 个
  extent 跨 9.4 GiB，dmesg 还会报 `is not align to section`。pin 之后重建
  只要 14 ms，且无告警。
- `fallocate` 的长度建议 2 MiB 对齐（f2fs section 大小），否则同样会有
  `is not align to section` 的告警与迁移代价。

## 3. 开机骨架（late_start）

```sh
#!/system/bin/sh
# /system/etc/init/memcomp-wb.rc 里：
#   service memcomp-wb /system/bin/memcomp-wb.sh
#       class late_start
#       user root
#       oneshot

# 1) 等 zram0 就绪（Android 的 swapon 由 init 更早完成）
for i in $(seq 1 60); do
    grep -q ' /dev/block/zram0 ' /proc/swaps && break
    sleep 1
done
grep -q ' /dev/block/zram0 ' /proc/swaps || exit 0

SWAPFILE=/data/local/tmp/memcomp-swap
SIZE=2G

# 2) 已经存在就直接激活，不存在才创建（顺序见 §2）
if [ ! -f "$SWAPFILE" ]; then
    touch "$SWAPFILE" || exit 1
    # pin：调用组件提供的接口（或其 ioctl 封装），必须在 0 block 时做
    memcomp_pin_file "$SWAPFILE" || exit 1
    fallocate -l "$SIZE" "$SWAPFILE" || { rm -f "$SWAPFILE"; exit 1; }
    mkswap "$SWAPFILE" || { rm -f "$SWAPFILE"; exit 1; }
fi

# 3) 激活 swapfile（必须在 zram0 之后）
swapon "$SWAPFILE" || exit 1

# 4) 复查类型号后再打开回写
TYPE=$(awk '$1 ~ /memcomp-swap/ { print $2 }' /proc/swaps)
[ "$TYPE" = "1" ] || { echo "unexpected swap type $TYPE" > /dev/null; \
    swapoff "$SWAPFILE"; exit 1; }
echo "$TYPE" > /sys/kernel/mm/memcomp/wb_type || { \
    swapoff "$SWAPFILE"; exit 1; }

# 5) 自检：读一次三个观测文件，确认 state enabled
grep -q 'state enabled' /sys/kernel/mm/memcomp/writeback || { \
    echo none > /sys/kernel/mm/memcomp/wb_type; swapoff "$SWAPFILE"; exit 1; }
```

没有组件提供 pin 的封装时，退回"不 pin 直接 swapon"也能工作，只是每次开机多
几百毫秒的 `f2fs_migrate_blocks` 与一条 dmesg 告警；这属于体验问题，不是正确性
问题，可以接受但要在观测里记下来。

**卸载顺序必须是：先 `swapoff`，再删文件。**

```bash
echo none > /sys/kernel/mm/memcomp/wb_type   # 先关写侧
swapoff /data/local/tmp/memcomp-swap          # 走 swapoff walk，把条目迁回 zsmalloc
rm -f /data/local/tmp/memcomp-swap            # 顺序错了会在下次开机留下悬空 slot
```

`swapoff` 时 `memcomp_swapoff(type)` 会被 `try_to_unuse()` 调用，把每个仍编码该
设备的条目读回、重新压缩、改回 `MC16_STORED`（`swapoff_entries` 会增长）。若还有
条目引用没还完，`swapoff` 返回 `-EBUSY` —— 这是"有泄漏"的信号，见 §5。

## 4. 灰度观测点

每一档都记录"开回写前 / 开回写后"两组值：

```bash
cat /sys/kernel/mm/memcomp/stat          # stored/compressed/pool
cat /sys/kernel/mm/memcomp/user_events   # evictions/refaults/payload_reads 及年龄桶
cat /sys/kernel/mm/memcomp/writeback     # state/target_type/三个计量口径/各项计数
grep -E 'pswpin|pswpout|pgmajfault' /proc/vmstat
grep -E 'SwapCached|SwapFree|SwapTotal' /proc/meminfo
cat /proc/pressure/memory                # PSI
```

对照项：

| 观测 | 含义 | 我们的预期 |
| --- | --- | --- |
| `writeback: settled / migrated_payload_bytes / block_written_bytes` | 迁出条目数与两个口径的字节数 | 手动触发后增长；`block_written_bytes > migrated_payload_bytes`（有 header 与页对齐开销） |
| `writeback: pool_bytes_freed` | zsmalloc 池页净变化（观测窗口） | 受控触发时为正 |
| `writeback: read_io / read_cached` | 读回走设备 / 走 swap cache 的次数 | 触发后重新访问这些页会增长 |
| `writeback: write_errors / reverted / read_errors` | 失败路径 | 稳态应恒 0；非 0 必须留日志 |
| `pswpin/pswpout` | swap 核心自己的记账（独立于 memcomp） | 回写会带来 `pswpout` 增量 |
| `SwapCached` | packed 邻居页驻留 swap cache（R15） | 会升高，属预期 |
| 应用留存 / LMKD kill 次数 | 内存压力的体感 | 第一阶段不承诺改善 |
| 前台恢复 p95/p99 | 读回延迟 | 观察是否变差 |
| `/data` 写入量 | swapfile 的写入成本与寿命 | 需要按天统计，见 §7 |

## 5. 失败判据（出现任一条就回滚）

- 任何 oops / panic / `Call trace:`，或 `mismatches > 0` 类的数据校验失败。
- `writeback: write_errors` 或 `read_errors` 持续非 0。
- `swapoff` 目标文件返回 `-EBUSY`，且 `swapoff_entries == 0`（说明有引用没还）。
- 应用崩溃率、ANR 率、LMKD kill 次数明显高于基线（先确认基线波动区间再定阈值）。
- `/data` 每日写入量超出预算（swapfile 承载压缩页的写入成本）。

## 6. 回滚

```bash
echo none > /sys/kernel/mm/memcomp/wb_type
swapoff /data/local/tmp/memcomp-swap     # 必须在删文件之前
rm -f /data/local/tmp/memcomp-swap
# 或直接重启：/init 的启动脚本不存在即不会创建 swapfile，回到「无回写」状态
```

回滚后验证：`/proc/swaps` 里没有 memcomp-swap 文件、`cat
/sys/kernel/mm/memcomp/writeback` 的 `state` 不是 `enabled`、`target_type` 为
`-1`（或 `none`）。

## 7. 已知限制与风险（诚实标注）

- **没有自动触发**：只有写 `/sys/kernel/mm/memcomp/writeback` 才会搬运冷页。
  真机第一阶段只验证"数据正确 + 手动触发可用"，不接管内存压力，**不作为
  OOM 救急手段**。
- **写放大**：每个条目占一整页 swap 空间（packed 时最多 16 个成员共享一页），
  但 `/data` 上 f2fs 本身还有 GC 写放大，需要按天统计。
- **顺序敏感**：swap type 号由激活顺序决定（§1），每次开机都要复查；写错会
  把回写引到 zram 上。
- **packed 邻居驻留**：读回一个成员时，同页的其他成员可能留在 swap cache 里
  （`SwapCached` 升高），这是上游设计，不是泄漏。
- **swapfile 生命周期**：重建（删了再建）必须先 `swapoff`；否则旧 slot 可能
  悬空（R13）。
- 上游未移植：feedback/gate/预算控制器、delayed drain worker、`vmscan` 高压
  判定、defrag（§13.5）。因此**不要**期待它在真实内存压力下自动工作。

## 8. 首次真机 smoke（2026-12-11，`fastboot boot`，非破坏性）

镜像 `2f40061c6c…`（`1ae3b883@feat/memcomp-wb`，header v4 + AVB OK，memcomp 共存变体）。
三次跑，共 14 个静态 aarch64 校验器、约 12 GiB 匿名页：

| 跑 | 场景 | 结果 |
| --- | --- | --- |
| 1 | 10×1 GiB 有机压力，6 次 trigger | `settled +5867` 页、swapfile `Used 5,236 KB`；10/10 `OK`；teardown `swapoff` 读回 `read_io=5867` |
| 2 | 2×512 MiB 全量 pageout，verify 紧跟 | `settled +21955`、`payload_reads +260,013`、`read_io +31` ⇒ 校验读的是池（**时序竞态，负结果**） |
| 3 | 2×512 MiB，`PAGEOUT_AT=20` + 12 次 trigger 后再 verify | `settled +48870`、**`read_io +3528`（14 MB 从 swapfile 真实读回）**、2/2 `OK` |

三次全程 `write_errors=0`、`read_errors=0`、`bad_pages=0`；teardown 后 `/proc/swaps`
只剩 zram0。**读回路径**由跑 3 证明：缺页确实从 swapfile 取回且数据正确。

### 8.1 真机才能发现的坑

1. **`/data/local/tmp` 是 noexec**：脚本只能 `sh /data/local/tmp/xxx.sh` 调，
   直接执行会 `Permission denied`。
2. **`wb_type` 只能按行号推**：`/proc/swaps` 的 `$2` 对文件 swap 是 `file`，不是
   类型号。`/proc/swaps` 按 `swap_info[]` 序号列出，所以**取数据行行号 − 1**
   （header 是第 1 行）：zram0 = 0，swapfile = 1。写完必须复查 `state enabled`。
3. **`MADV_PAGEOUT` 是 21**（24 是 `MADV_DONTNEED_LOCKED`）——用错会变成"丢弃+重缺页"，
   校验大面积失配但 `pswpout` 不动。
4. `settled/staged/read_io/swapoff_entries` 都是**开机累计**计数，teardown 不归零，
   比较只能取区间增量；`swapoff_fail` 是 swapoff 走查被 `-EINTR` 打断的**重试次数**，
   不是坏页数（本次 15624→36710 全程零错误）。

### 8.2 关键 sysfs 观测（本轮实测）

- 写入成功：`block_written_bytes` 增长 + swapfile `Used` 增长 + dmesg
  `Adding 2097148k swap on /data/local/tmp/memcomp-swap … SS`。
- 读回成功：`read_io` 增长、`read_errors` 不动；`read_cached` 增长说明命中池缓存。
- 禁用：`echo none > wb_type` → `state disabled` → `swapoff` → `rm`，一次干净。

### 8.3 soak 命令（2 h，待窗口）

```sh
su -c 'WORKERS=8 MIB=1024 SLEEP=7500 TRIGGERS=120 CHUNK=4096 INTERVAL=60 \
       sh /data/local/tmp/wb-device-test.sh all'
```

判据：`RESULT: PASS`、`bad_pages=0`、`read_io` 增量 > 0、`write_errors/read_errors=0`、
teardown 后 `swapoff` 成功且 `/proc/swaps` 无残留。
