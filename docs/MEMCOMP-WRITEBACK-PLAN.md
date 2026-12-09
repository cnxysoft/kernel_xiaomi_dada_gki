# MEMCOMP 真实回写（writeback）路线与里程碑

状态：S0 已实现（本分支 `feat/memcomp-wb`，补丁 `patches/memcomp/0007-memcomp-writeback-observability.patch`）；
S1/S2 尚未开始。本文是 S1 及之后工作的计划、验收口径与取舍记录，随实现推进更新。

参考：上游 `nakixii/memcomp` main @ `27b3b92`（6.12.23）的
`patches/v1/v1-0007-mm-memcomp-write-cold-pages-back-to-swap.patch`，逐函数对表见
`artifacts/recon/memcomp-wb/V1-0007-6.6-DIFF.md`（该目录不入库）。

## 1. 现状与目标

6.6.144 移植版（本仓库 `patches/memcomp/0001..0006`）具备 anon/shmem 压缩存储、
缺页读回、异步压缩，但**没有任何回写路径**：压缩载荷只能待在 zsmalloc 池里，
内存极端紧张时只能 OOM；`MC16_SWAPPED` 状态、`mc16_swap_encode()` 位布局、
`mc16_fifo_select()` 冷页选择器与 `memcomp_slot_put*()` 残桩都已存在，但无人使用，
`/sys/kernel/mm/memcomp/{user_events,stat}` 里 `refaults` 之外的 swap 相关统计也是空的。

目标：让冷压缩页按上游 0007 的形态迁到**独立 swap 设备**（专用 `/data` swapfile，
由现有组件 `extm_file` 创建与管理），读回走 swap 核心；**不使用、不修改
`/dev/block/loop46`**（那是 Android 内存扩展的 zram backing_dev，与 zram 共享会让
两套压缩存储互相踩盘）。

自研「压缩页写裸块设备 + 自建块格式」的原型已按 lead 决策归档到分支
`feat/memcomp-wb-bespoke` @ `7673fbe`（`docs/archive/memcomp-wb-bespoke/`），
本分支不再扩写。

### 1.1 swapfile 形态与激活顺序（swapfile-recon 实测，m00798）

目标设备是**独立的 `/data` swapfile**（由现有组件 `extm_file` 创建与管理），
不碰 `/dev/block/loop46`。真机创建顺序必须是
`creat()` -> `ioctl(F2FS_IOC_SET_PIN_FILE /* 0x4004F50D */, 0)` -> `fallocate()`
（2 MiB 对齐）：pin 时文件必须 0 block（先 fallocate 再 pin 会 `EFBIG`，
`fs/f2fs/file.c:3530`）；未 pin 的 swapfile 在 `swapon` 时会触发
`f2fs_migrate_blocks`（实测 452 ms、168 个 extent 跨 9.4 GiB + dmesg
"is not align to section"），pin 后 14 ms 无告警。QEMU 用 ext4 + virtio-blk
测不到这条路径，故只能写进真机开机脚本骨架，由 lead 在用户批准后验证。

优先级只能靠激活顺序：toybox `swapon` 拒绝负数，负 prio 由激活顺序自动分配
（实测 zram0 = -2、文件 = -3，文件必须在 zram0 **之后** swapon 才更低）；
`node_id == 0` 的设备会被插到 plist 前面。**隔离靠 type 过滤，不靠 prio。**

### 1.2 一条会影响测试设计的负结果

memcomp 会拦截全部匿名换出：256 MB `MADV_PAGEOUT` 只让 memcomp `evicted_pages`
增加 65536，zram 与文件 swap 的 Used 都不动。**因此回写不能靠内存压力驱动**，
QEMU 测试必须用一个确定性的显式触发（见 §2 S1 第 6 条、§3.1）。

## 2. 里程碑

### S0 观测（已完成，本次提交）

只加观测、不改行为，目的是在动写路径之前先建立基线：

| 内容 | 说明 |
| --- | --- |
| `payload_reads` / `payload_reads_age0..7` | 压缩载荷被解压回页面的次数，按载荷年龄分桶 |
| `payload_releases` / `payload_releases_age0..7` | 载荷永久离开池的次数，按载荷年龄分桶 |
| `writeback` sysfs 文件 | `state unavailable` + `migrated_payload_bytes` / `block_written_bytes` / `pool_bytes_freed`，S0 恒 0 |
| cluster epoch | `struct mc16_cluster` 未使用的 `reserved[8]` 存集群创建时刻（`jiffies`） |

验收：CI 全量构建通过（`MEMCOMP=y`，补丁被 apply）；QEMU `reached-userspace`；
三个 writeback 计数全 0；`user_events` 原有四个累计值字段仍存在且语义不变；
新字段在压力模式下有非零读回/释放计数。

### S1 最小可用写路径（下一步）

移植范围（详见 `V1-0007-6.6-DIFF.md` 的判定表）：

1. `mm/memcomp/{writeback.h,writeback_batch.h,drain.h}`：claim/stage/settle/revert
   三段式状态机 + 批量提交（不移植 6.12 的 feedback/gate/budget 控制器与
   defrag，见 §6）。
2. 写：`__swap_writepage(&folio->page, wbc)`（6.6 是 page 接口），
   `swap_write_unplug()`、`folio_wait_writeback()` 原样；dirty 视为 I/O 失败。
3. 读：`MC16_SWAPPED` 分支。T 下 `mc16_swap_decode()` 后
   `memcomp_slot_dup()` 保引用并解锁（swapoff 不能在读期间收走 backing），
   再走 swap cache 读回：`__read_swap_cache_async(swap, gfp, NULL, 0, &allocated)`
   + `swap_readpage(page, false, NULL)` + `folio_lock()`，读完
   `memcomp_slot_put()`。**6.6 没有 `swap_read_folio()`**，但传 `NULL` vma
   在 6.6 是安全的（`vma_alloc_folio()→get_vma_policy(NULL)` 回落
   `get_task_policy(current)`，见 `mm/mempolicy.c:1770-1791`、`:1996-2013`），
   所以不需要 M1 文档 §4.1 方案 A 的自建非 swapcache folio。
4. 分配：新增 `memcomp.wb_type=` 选择器 + `get_swap_page_type(type, n, entries)`
   （`mm/swapfile.c`，+56 行：`swap_avail_lock` 下 `nr_swap_pages` 记账、
   `swap_type_to_swap_info()`、`si->highest_bit && SWP_WRITEOK` 才
   `scan_swap_map_slots(si, SWAP_HAS_CACHE, n, entries, 0)`，差额回补）。
   **实现选择**：用自包含的按 type 取槽 helper，不注册厂商 bypass 钩子 ——
   钩子方案（`mm/swapfile.c:1313-1318`）需要额外注册点与参数语义，而 helper
   同样不改普通分配路径，且能顺便只向目标设备取槽。优先级顺序不可依赖（见 §1.1）。
5. `mm/swapfile.c` 的 `try_to_unuse()` 在 `shmem_unuse()` 之后插入
   `memcomp_swapoff(type)`（+5 行，位置与 0007 相同）。**S1 不接线 vmscan**：
   `memcomp_writeback_high_pressure()` 依赖本移植没有的高压控制器语义，接上只会
   产生不可控的 kswapd 侧回写；全部验收测试由第 6 条的显式触发驱动，vmscan
   判定推迟到 S2 与控制器一起做（见 §6）。
6. 显式触发：`/sys/kernel/mm/memcomp/writeback` 的**写侧**，语义「强制本批 N 个
   STORED 槽回写」（N=0 取消），同步在写入线程里跑一批；这是全部 QEMU 测试的驱动源
   （压力驱动不可用，见 §1.2）。

### S2 稳健性

并发（T/W 锁序、swapoff 与读回竞争）、I/O 错误注入、设备隔离（目标设备写失败
不影响 zram 与主 swap）、受控负载下的计量复测。

## 3. 验收测试（S1 起，每个都有明确失败判据）

所有测试都用 §3.1 的显式触发驱动，不用内存压力（memcomp 拦截全部匿名换出，§1.2）。

### 3.1 显式触发（测试的驱动源，S1 必须先实现）

写 `/sys/kernel/mm/memcomp/writeback`，值为要强制回写的 STORED 槽数 N（N=0 取消）。
内核在写入线程上下文同步跑一批（不走 shrinker），返回本次成功/失败/跳过数。
**这是 S1 的第一个验收项**：即使压力模式下 `evicted_pages` 不动，
写一次 N=64 也必须让 `migrated_payload_bytes` / `block_written_bytes` 同时增长。

### 3.2 真实 I/O 证据（每个测试都要附日志）

每次回写实验的日志里必须能直接看到：

- 目标设备读写扇区数：`/sys/block/<dev>/stat` 的读扇区（field 3）与写扇区
  （field 7）前后差值；QEMU 里 `<dev>` 就是 virtio-blk 后端文件；
- 每次 settle 的 `token / word / offset / length`（S1 用
  `CONFIG_MEMCOMP_DEBUG_STATS` 下的 `dev_info` 行，一次性开启）；
- 读回侧两条计数：swapcache hit（`refaults` 中命中 swap cache 的部分）与
  swapcache miss（真正触发设备读的部分，新增 `read_io` 计数）。

### 3.3 失败判据（汇总）


① **分配去向**：受控压力下所有 settle 后的条目编码 `type == wb_type`；出现任何
非目标 type 的 memcomp 条目即失败（新增按 type 的 debug 计数断言）。

② **异步写失败保数据**：用 `blkdebug`/dm-error 对目标设备注入写失败并强制一批
回写。失败判据：任一回写失败页后续 refault 返回 `-EIO`/`SIGBUS`、或页内容与写前
哈希不一致、或 `write_errors > 0` 时 zsmalloc 里的 `MC16_STORED` 副本已被释放
（错误路径必须先 `revert` 回 STORED 再放弃）。

③ **swapcache miss 读回 + 存活 token 下安全 swapoff**：制造 swapcache miss
（压力回收该 cache 页，或用 blkdebug 统计 read 次数）后断言读回字节级一致；再在
仍有存活 token 时 swapoff 目标设备，断言 swapoff 成功、
`swapoff_entries > 0`、`swapoff_fail == 0`，且之后没有任何条目仍编码该 type。
hang 或 oops 即失败。**补充判据（swapfile-recon 实测）**：内存条目还在时对目标
`/data` swapfile 直接 swapoff 会返回 `-EBUSY`；所以「swapoff 返回 `-EBUSY` 且
`swapoff_entries == 0`」或「swapoff 之后仍有条目编码目标 type」都判失败 ——
正确行为只能是先在 `memcomp_swapoff()` 里经 `swapoff_walk` 把条目迁回内存/重编码成
`MC16_STORED`，再让 swapoff 成功。

### 3.4 验收记录（每次 CI/QEMU 后回填）

| 里程碑 | CI run | 关键日志行 | 结论 |
| --- | --- | --- | --- |
| S0 | 48373123655 | 未进入构建（`MEMCOMP_WITH_ZRAM=true` 需 `USE_LZ4KD=true`，参数用错） | 失败（参数） |
| S0 | 48373676718 | 待填：编译通过、`MEMCOMP=y`、QEMU `reached-userspace`、`writeback` 三计数 0 | 进行中 |
| S1 测试① | — | 待填 | — |
| S1 测试② | — | 待填 | — |
| S1 测试③ | — | 待填 | — |

## 4. 计量口径

每次回写实验分别报告三个量，**不得混用**：

1. **成功迁出的压缩载荷字节**（`migrated_payload_bytes`）：拿到的压缩载荷长度之和，
   不含头与对齐开销。
2. **目标设备实际写入字节**（`block_written_bytes`）：提交给块层的字节数，
   含 packed 页整页写入与头部开销，可用于估算写放大。
3. **zsmalloc 池页净变化**（`pool_bytes_freed` / `zs_get_total_pages` 差值）：
   并发负载下只能报告"观测窗口净变化"，需要归因单批效果时用受控负载复测。

灰度阈值（初值，实测基线波动后调整）：数据错误、悬空引用、误写非目标设备
→ 直接判失败，不允许"先上后修"；写入成本、池页回收量等体验类指标 → 先测基线
噪声（同一负载重复 3 次取分布）再定阈值。

## 5. 观测接口（S0 已生效）

`/sys/kernel/mm/memcomp/user_events`：

```
evictions <N>                 写入压缩存储的页数（累计，语义不变）
evicted_pages <N>             同上，按 folio 页数计
refaults <N>                  memcomp 条目缺页读回次数（累计，已有）
refault_pages <N>             同上，按页数计
payload_reads <N>             压缩载荷被解压回页面的次数（含 shmem/文件回读路径）
payload_reads_age 8 个桶      载荷被读回时的年龄分布
payload_releases <N>          压缩载荷永久离开池的次数
payload_releases_age 8 个桶   载荷离开池时的年龄分布
```

年龄桶：第 i 桶覆盖 `[2^i s, 2^(i+1) s)`，第 8 桶为 ≥64 s。年龄 = 距该载荷所在
集群创建时刻的时长（集群粒度代理，见 §6）。

`/sys/kernel/mm/memcomp/writeback`（S1 起，`__ATTR_RW`）：

```
state <enabled|disabled>      是否配置了目标设备类型（memcomp.wb_type=）
target_type <N|-1>            目标 swap 设备类型
migrated_payload_bytes <N>    成功迁出的压缩载荷字节
block_written_bytes <N>       提交给设备的页字节
pool_bytes_freed <N>          本次触发后 zsmalloc 池页净减少字节
settled <N>  skipped <N>  reverted <N>  write_errors <N>
read_io <N>  read_cached <N>  read_errors <N>
```

写侧语义见 §3.1；`state disabled` 时读只报零，写返回 `-ENODEV`。

## 6. 未移植项与取舍（显式记录，不静默降级）

| 上游机制 | 本移植处理 | 理由 |
| --- | --- | --- |
| CONFIG_WORKINGSET 老化/shadow entries | 不移植，用集群 epoch 代理年龄 | 6.6 移植版没有 shadow entries 与老化链；页码级 LRU 年龄不可得 |
| `evictions` 按 age 分桶 | 不改 `evictions` 语义，新增载荷读/释放年龄桶 | 写入压缩存储时载荷年龄恒为 0；可得的等价信号是载荷读回/释放年龄 |
| defrag / `memcomp_pool_compact()` | S1 不做，S2 评估 | 影响回收效率不影响正确性；zsmalloc `zs_compact` 在 6.6 存在 |
| feedback / gate / budget / drain 控制器 | S1 用固定节奏的最小 drain，不移植控制器 | 控制器依赖 workingset 与 zswap 观测，先要正确性后要效率 |
| proactive reclaim | 不移植 | 需要 6.6 缺失的主动回收框架 |
| swapoff 完整安全路径 | S1 只做 `try_to_unuse` 挂钩 + 存活 token 测试 | 先验证单设备 swapoff 正确性，再补并发场景 |
| packed swap 多成员共享槽 | 移植（0007 原有） | 与 zsmalloc 直写无关，且减少写放大 |
| vmscan / kswapd 高压判定 | S1 不接线，推迟 S2 | 判定依赖未移植的反馈控制器；无控制器时 kswapd 侧回写不可控，且全部验收测试由显式 sysfs 触发驱动 |
| 以内存压力作回写触发 | 不用；只保留显式 sysfs 触发 | memcomp 拦截全部匿名换出，压力负载只让 `evicted_pages` 增长，不产生可复现的 STORED 存量 |

## 7. 风险

- **R1 与 zram 共享设备**：绝不写 `/dev/block/loop46`；目标只能是专用 `/data`
  swapfile，且需在真机上确认该文件不在 zram backing 区域内。
- **R2 swapoff 期间读回竞态**：读回依赖 slot 引用（dup/put），未验证前不要在
  有活跃 memcomp 条目的设备上 swapoff。
- **R3 写失败丢数据**：错误路径必须 `revert` 到 `MC16_STORED`，任何"先释放
  zsmalloc 副本再写盘"的顺序都是数据丢失。
- **R4 定向取槽绕过优先级**：`memcomp.wb_type` 指错设备（如指向 zram swap）会
  把压缩页写进 zram，需在 init 时校验目标 type 存在且非 zram。
- **R5 观测代理失真**：集群粒度年龄在小集群、长寿命集群下会高估或低估；
  只用于趋势判断，不用于自动决策。
- **R6 存量 Android 组件**：`extm_file` 管理 swapfile 的启停时机由用户态决定，
  内核侧不能在无设备时阻塞或 panic。
- **R7 真机引导风险**：任何涉及 swap 设备启用的验证都需要用户批准后刷机，
  本轮**不刷机**，只做 CI + QEMU。
- **R8 计量噪声**：并发负载下池页净变化不可归因，必须按 §4 标注。

## 8. 待决策

1. `memcomp.wb_type=` 默认值：不设（需显式开启）还是自动选最后一个非 zram swap？
2. 读回是否保留 swapcache：保留可让同槽后续读命中缓存，但会占页缓存。
3. defrag 是否进 S1（当前判定：不进）。
4. 年龄桶边界（当前 1/2/4/8/16/32/64 s）是否合适。
5. 是否把 `payload_reads` 的 shmem/文件回读路径与缺页路径分开计数。

## 9. 操作手册

- 补丁：`patches/memcomp/0007-memcomp-writeback-observability.patch`，由
  `scripts/35_apply_memcomp.sh` 按文件名顺序自动收集，无需改脚本。
- CI：`gh workflow run Build_Kernel.yml --ref <branch> -f use_memcomp=true
  -f use_lz4kd=false -f kernel_name=Mi15-Dada-Memcomp`，需要 QEMU 时加
  `-f use_qemu_boot=true -f qemu_init_mode=pressure`。
- 读观测：`cat /sys/kernel/mm/memcomp/user_events`、
  `cat /sys/kernel/mm/memcomp/writeback`。
