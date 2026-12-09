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
3. 读：`MC16_SWAPPED` 分支。**6.6 没有 `swap_read_folio()`**，且
   `__read_swap_cache_async()` 在 6.6 会通过 `vma_alloc_folio()` 取 vma 策略，
   传 `NULL` vma 在 NUMA 下不安全 —— 采用 M1 文档 §4.1 方案 A：T 下
   `memcomp_slot_dup()` 保引用后解锁，自建非 swapcache folio
   （显式 `folio->swap=swap; folio->index=swp_offset(swap);`）再
   `swap_readpage(page, true, NULL)` 同步读，读完 `memcomp_slot_put()`。
4. 分配：新增 `memcomp.wb_type=` 选择器与 `mm/swapfile.c` 内按 type 定向取槽
   的 helper（`spin_lock(&si->lock)` + `atomic_long` 记账回补 +
   `scan_swap_map_slots(si, SWAP_HAS_CACHE, n, entries, 0)`），绕过
   `get_swap_pages()` 的优先级遍历与厂商 bypass 钩子。
5. vmscan 接线：只移植 `memcomp_writeback_high_pressure()` 判定与
   `shrink_node()` 的 begin/end 钩子；`mm/swapfile.c` 的 `try_to_unuse()` 插入
   `memcomp_swapoff(type)`（+5 行，位置与 0007 相同）。

### S2 稳健性

并发（T/W 锁序、swapoff 与读回竞争）、I/O 错误注入、设备隔离（目标设备写失败
不影响 zram 与主 swap）、受控负载下的计量复测。

## 3. 验收测试（S1 起，每个都有明确失败判据）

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
hang 或 oops 即失败。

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

`/sys/kernel/mm/memcomp/writeback`：`state`（S0 固定 `unavailable`，S1 起
`ready`/`disabled`）+ 三个计数。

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
