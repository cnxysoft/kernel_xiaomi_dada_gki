# memcomp 真实回写（block-device writeback）设计

- 分支：`feat/memcomp-wb`（基线 `origin/feat/memcomp-zram` = `c3d68c0`）
- 目标树：小米 15 dada / SM8750 / GKI 6.6.144 厂商树 + `patches/memcomp/0001..0006` overlay
- 参考实现：`nakixii/memcomp` main（6.12.23）、`ltcdz5/memcomp` `port/6.1-sm8650`（6.1）
- 本文只描述**本仓库 6.6 移植版**要做的事。凡上游有、这里不做的，§12 逐条列出，不做静默降级。

---

## 1. 目标与非目标

### 1.1 目标

1. 让 6.6 overlay 的 `MC16_SWAPPED`（目前是空壳状态）成为**真正可用的第二级存储**：把冷压缩页写到**块设备**，释放 zsmalloc 内存，缺页时从块设备读回并解压。
2. 存储目标是**块设备**，不依赖 swap 设备。默认取 Android「内存扩展」的 zram backing_dev（`/dev/block/loop46`），可用内核参数 / sysfs 改。
3. 失败**不丢数据**：任何 I/O 或校验失败都回退到内存副本（`MC16_STORED`），语义等同于"这次没回写"。
4. 默认零影响：memcomp 未编译（`MEMCOMP=n`）时不产生任何代码；memcomp 编译但回写设备不存在/打不开时整个子系统保持 inert，统计里明确显示 `unavailable`。

### 1.2 非目标（本文明确不做）

- 不移植上游的 feedback 控制器（`writeback_feedback`/`drain`/`budget`/`level_floor`/`gate`）、defrag/drain 工作线程、swap_iocb 批量 plugging、swapoff 安全路径、workingset 老化。理由与代价见 §12。
- 不做真实 swap 的 slot 分配/`swapcache`/`__swap_writepage`。本移植的 I/O 是**直连块设备**的 bio。
- 不做跨重启持久化：内存侧的 cluster/slot 表本身不持久，重启后设备区域直接作废重格式化（§5.3）。

---

## 2. 上游 6.12 / 6.1 回写机制（移植参考）

### 2.1 数据结构

| 结构 | 位置 | 作用 |
| --- | --- | --- |
| `struct mc16_writeback` | 6.12 `mm/memcomp/writeback.h:19` | 一个被 claim 的成员：`{ struct mc16_slot *slot; u64 word; u16 length; }` |
| `struct mc16_writeback_tail` | 6.12 `mm/memcomp/writeback.h:24` | settle 之后需要延后释放的东西：`{ u64 word; u32 charge; }` |
| `struct mc16_writeback_batch` / `mc16_writeback_slot` | 6.12 `mm/memcomp/writeback_batch.h` | 批量 staging：`MEMCOMP_WRITEBACK_BATCH` 个 slot、每个 `MC16_PACK_MAX` 个成员 |
| `mc16_writeback_drain_queue()` | 6.1 `mm/memcomp/drain.h:11` | 选择→claim→stage 的节拍 |

### 2.2 状态机与调用链

```
MC16_STORED --claim_locked()--> MC16_WRITEBACK --settle_locked()--> MC16_SWAPPED
      ^                                  |
      +------ revert_locked()（幂等）-----+
```

- `mc16_writeback_claim_locked()`（6.12 `writeback.h:24-44`）：要求 `state==STORED`、非 `MC16_F_RESIDENT`、`word` 非 0、`length` 可解码；随后把状态改成 `MC16_WRITEBACK` 并 `mc16_fifo_transition(ref, MC16_STORED, MC16_WRITEBACK)`。
- `mc16_writeback_settle_locked()`（6.12 `writeback.h:76-120`）：把 token 改写成**目标设备的编码**（上游是 swap：`mc16_swap_encode(type, swap_offset, byte_offset, length, packed, ...)`），状态改 `MC16_SWAPPED`，`payload_charge` 置 0。
- `mc16_writeback_finish()`：`memcomp_zs_free(0, tail->word)` + `memcomp_objcg_uncharge(objcg, tail->charge)` —— settle 成功后释放 zsmalloc 副本、退还 memcg charge。
- I/O 出口（6.12 `writeback_batch.h:58-62`）：`__swap_writepage(folio, wbc)`，folio 由 `memcomp_swap_folio_alloc()` 从 swap 子系统拿；批量刷出时 `swap_write_unplug()` + `folio_wait_writeback()`；dirty 视为 I/O 失败。
- 选择器：`mc16_fifo_select()`（**本仓库 6.6 已有**，`mm/memcomp/fifo.h:88`）从 per-node LRU 尾部（最冷 cluster）按 `cluster->wb_cursor` 轮转取 slot，`mc16_fifo_second_chance_locked()` 用 `MC16_F_REFERENCED` 做二次机会。

### 2.3 与 token / `swp_entry` 编码的关系

- PTE 里 memcomp 条目是 `swp_entry(SWP_MEMCOMP, token)`，token = `(cluster_id << 9) | index`（`mm/memcomp/storage.h:351` 的 `mc16_get()`，`token > U32_MAX` 直接拒绝）。
- 上游回写**不改 PTE、不改 token**，只把 `slot->word`（以及 `slot->length`）改写成目标设备的编码，状态位改成 `MC16_SWAPPED`。写入位置只存在于 slot，**从不进入 PTE**。

### 2.4 为什么不能直接移植

1. **上游的 I/O 完全寄生在 swap 子系统**：需要 `swap_info[]` 的 slot 分配、swapcache folio、`__swap_writepage`、`swap_free`/`free_swap_and_cache`、swapoff 安全路径。本设备 memcomp 变体是 `ZRAM=n` + `ZSWAP=n` 且**没有 swap 设备**（`SwapTotal=0`），这套基础设施一个都不成立。
2. **格式不同**：上游 packed slot 会把多个成员的压缩字节拼进同一个 4 KiB swap 页（`writeback_batch.h:190-267`），读回依赖 swapcache 与 slot 引用计数；块设备上我们没有 swap slot 的引用计数可用，拼包会让"释放一个成员=释放一个 slot"的记账失去载体。
3. **上游没有校验和**（6.12 与 6.1 的 `mm/memcomp*` 里 `xxh/crc32/checksum` 全为空）。块设备区域会被别的写者（zram 自己的回写、Android 内存扩展）复用，静默读到别人的页比报 EIO 更糟。
4. **控制器成本**：6.1 移植版把 feedback/gate/budget/defrag/drain 全搬了过来（`port61/mm/memcomp.c` 6886 行，其中回写相关约 900 行 + 4 个头文件），并依赖 `workingset` 老化、`zs_obj_write()` 等本移植没有的机制。

**结论：只复用「状态机 + FIFO 选择器 + claim/stage/settle 三段式」，I/O、块分配、pin/free、触发全部自己实现。**

---

## 3. token 编码方案（关键设计点）

### 3.1 问题

文档 §5.2 记录的上游约束是：`swp_offset` 只有 `BITS_PER_XA_VALUE - MAX_SWAPFILES_SHIFT = 26 bit`，token 不能超过 64M，否则不能经 PTE 往返。若把"设备块号"塞进 PTE，就必须挤进这个位宽。

### 3.2 本设计：位置只进 slot，PTE 一个 bit 都不动

```
PTE:  swp_entry(SWP_MEMCOMP, token)          token ≤ U32_MAX，与回写前完全一致
slot: word   = mc16_swap_encode(type=0, block_nr, byte_offset=0, bytes, packed=false)
      length = mc16_length_encode(bytes)     与 STORED 时的压缩长度编码一致
      flags  = ... | MC16_SWAPPED
```

- 复用 `mm/memcomp/format.h:212-282` 已有的 SWAPPED 位布局：`type` 5 bit = **0** 表示"本回写设备"（而不是 swap type），`swap_offset` 字段（`word >> 18`）存 **4 KiB 块号**，`byte_offset`=0，`packed`=0。
- 因此 PTE 与 token 语义、位宽、外层 xarray 索引全部不变；**26-bit 限制根本不进入本方案**（块号上限受 `MC16_SWAP_OFFSET_MASK` = 2^46 约束，实际由设备大小决定，远小于 2^46）。
- 好处：`access.h` / `payload.h` / `refs.h` 里既有的 SWAPPED 处理代码（解码 `struct mc16_swap_fields` → `memcomp_slot_put[_packed]`）**不用改结构**，只改 `memcomp_slot_put*` 的实现体（从 `swap_free` 变成本地块释放），`load.h` 加一条 SWAPPED 读回分支。
- 每成员固定独占一个 4 KiB 块，不拼包：块号 ↔ slot 一一对应，释放语义与上游 `swap_free` 等价，且不需要新的长度编码。

---

## 4. 目标形态

### 4.1 数据通路

```
reclaim → memcomp 压缩 → zsmalloc (MC16_STORED)
                                  │  wb drain: claim(ST→WB) → 拷出压缩字节 → bio WRITE → settle(WB→SW)
                                  ▼
                         块设备 4 KiB 块（header + payload）
                                  │  缺页: mc16_load_page() SWAPPED 分支 → bio READ → 校验 → 解压 → dst
                                  ▼
                              zsmalloc 副本已 zs_free、memcg charge 已 uncharge
```

### 4.2 目标设备的确定

| 优先级 | 来源 | 说明 |
| --- | --- | --- |
| 1 | `memcomp.wb_dev=/path` 内核参数 | `__setup`，必须已 device-mapper 就绪（`/dev/block/loop46` 由 Android 内存扩展创建） |
| 2 | 默认值 `/dev/block/loop46` | zram 的 backing_dev；无 ZRAM 的设备上不存在 → 子系统 inert |
| 3 | 打不开 | `state unavailable`，不进 shrinker 路径、不消耗任何资源 |

打开方式：`blkdev_get_by_path(path, FMODE_READ|FMODE_WRITE, NULL)`（6.6 接口）。因为 `/dev/block/loop46` 在启动早期可能还不存在，用 `delayed_work` 每 20 s 探测一次，直到打开成功；sysfs 写触发也会强制探测一次。

> **与 zram 共享设备的警告**：`/dev/block/loop46` 上已经有 zram 自己的回写数据。本设计在设备**尾部**切一段保留区（默认 128 MiB，`memcomp.wb_region_mb=`），region 内自带 header/magic，格式不符即拒绝使用（不会破坏 zram 数据，但 zram 也不知道这段被保留）。**安全用法**是专用块设备，或显式给出 `memcomp.wb_start_mb=` 避开 zram 正在增长的区域。见 §13 风险 R1。

### 4.3 区域与块布局

```
region = [start_sector, start_sector + nr_blocks * 8)
block 0 : region header（主）
block 1 : region header（副本）
block 2..nr_blocks-1 : 数据块（每块一个成员）
```

**region header（4 KiB，用 2 份，防格式化中断）**

| 偏移 | 字段 |
| --- | --- |
| 0x00 | magic `MCWB` (u32) |
| 0x04 | version = 1 (u16) |
| 0x06 | header_size = 32 (u16) |
| 0x08 | nr_blocks (u64) |
| 0x10 | generation (u64) |
| 0x18 | xxh32(header[0x00..0x18]) (u32) |
| 0x1c | flags (u32) |

**数据块 header（块内偏移 0，payload 从 32 开始，最大 4064 字节）**

| 偏移 | 字段 |
| --- | --- |
| 0x00 | magic `MCWD` (u32) |
| 0x04 | token (u32) |
| 0x08 | payload length (u16) |
| 0x0a | flags (u16) |
| 0x0c | xxh32(payload) (u32) |
| 0x10 | block_nr (u64) |
| 0x18 | reserved |

- 校验和用 `xxh32()`。选它而不是 CRC32 的原因：`config MEMCOMP` 已经 `select XXHASH`（`mm/Kconfig`），不引入新的库依赖。
- **payload 长度受 4064 限制**：`bytes > 4064` 的成员（含 `bytes == PAGE_SIZE` 的不可压 raw 页）不回写，计入 `skipped`。这不改变存储语义，只是"这类页留在内存里"。
- 读回校验：magic + token + length + `xxh32` 四者全对才解压；任一不符返回 `-EIO`（不 panic、不静默返回垃圾）。

### 4.4 内存侧簿记

```c
struct memcomp_wb {
    struct block_device *bdev;      /* NULL = inert；built-in 不卸载，故不做引用计数 */
    bool ready;
    char path[64];
    u64 start_sector, nr_blocks;
    unsigned long *bitmap;          /* 数据块占用位图（含 header 两块，恒置位） */
    spinlock_t bitmap_lock;         /* 原子上下文可释放，见 §6 */
    struct delayed_work probe_work;
    struct shrinker shrinker_storage;
    struct shrinker *shrinker;
    struct mutex trigger_lock;      /* 串行化 sysfs 触发的 drain */
    atomic_t inflight;              /* 并发 bio 数，限深防 reclaim 递归 */
    /* 统计（永远编译，不依赖 DEBUG_STATS） */
    atomic64_t blocks_used, written_bytes, written_entries;
    atomic64_t read_io, read_errors, write_errors, skipped, reverted;
};
```

位图在探测成功时 `bitmap_zalloc()`；块分配/释放在 `bitmap_lock` 下，**不睡眠**，因此 `mc16_release_resources()`（可能在 PTL / 原子上下文，`mm/memcomp/access.h:90`）可以直接释放。

---

## 5. 状态机（本移植的 claim/stage/settle/revert）

### 5.1 claim

在 `T = memcomp_lock_of(token)` 下（§6 的锁不变量）：

1. `mc16_view_owned()` + `mc16_flags_valid()`；
2. `state == MC16_STORED` 且 `!(flags & MC16_F_RERESIDENT)`（resident folio 不搬）；
3. `word != 0`；`mc16_payload_length_decode(STORED, length, &bytes)` 成功且 `bytes <= 4064`；
4. `memcomp_wb_alloc_block(&block)`（位图 spinlock，不睡眠）；失败 `-ENOSPC`，状态不变；
5. 状态改 `MC16_WRITEBACK`，`mc16_fifo_transition(ref, MC16_STORED, MC16_WRITEBACK)`（把 cluster 移出可选链表）；
6. 记录 `payload_handle/bytes/length/charge/objcg/token`，解锁 T。

**claim 不释放选择器给的引用**：`mc16_ref_put()` 在整个 stage 结束后才做，保证 slot 不被 retire、块不被别人复用。

### 5.2 stage（锁外）

1. `alloc_page(GFP_NOFS)`（T 外，见 §6）；失败 → revert；
2. `zs_map_object(memcomp_pools[0], payload_handle, ZS_MM_RO)` 拷出 `bytes` 到块页 payload 区，`zs_unmap_object()`；
3. 填 block header（token/length/xxh32）；
4. `memalloc_noio_save()` 作用域内 `bio WRITE` + `submit_bio_wait()`；
5. 失败 → revert；成功 → settle。

### 5.3 settle

回 T 下：校验 `state == MC16_WRITEBACK && *view.word == payload_handle`（防御性），然后

```c
mc16_swap_encode(0, block, 0, bytes, false, &word, &length);   /* 与 STORED 的 length 编码相同 */
*view.word = word;  *view.length = length;
*view.flags = (*view.flags & ~MC16_STATE_MASK) | MC16_SWAPPED;
if (view.member) view.member->payload_charge = 0;
mc16_fifo_transition(ref, MC16_WRITEBACK, MC16_SWAPPED);
```

解锁后（门外）：`memcomp_zs_free(0, payload_handle)`、`memcomp_objcg_uncharge(objcg, charge)`。**顺序**：先发布 SWAPPED（读者改走设备），再释放内存副本。压缩字节计数器 `memcomp_compressed_bytes` 不动 —— 与 `refs.h:60` 在 SWAPPED 释放时仍 `sub(bytes)` 的既约一致，计数含义保持"逻辑压缩字节"。

### 5.4 revert（幂等）

回 T 下：仅当 `state == MC16_WRITEBACK && word == payload_handle` 时改回 `MC16_STORED` + `mc16_fifo_transition(ref, MC16_WRITEBACK, MC16_STORED)`，然后（门外）释放块。payload、charge、backing 三者语义与 claim 前完全一致 —— **数据永不丢**，只是这次回写没成功。

### 5.5 读回

`mc16_load_page()`（`mm/memcomp/load.h`）新增 SWAPPED 分支，在**已持有 T** 的位置：

1. 取 `word`、`bytes`（既有解码）；
2. `memcomp_wb_read_page(token, word, bytes, bounce)`：解码块号 → 范围检查 → `bio READ` → 校验四元组；
3. 成功 `memcomp_decompress_payload(page_address(bounce) + 32, bytes, dst)`；失败返回 `-EIO`（缺页 → SIGBUS，与"swap 设备读失败"同级语义）；
4. `*view.flags |= MC16_F_REFERENCED`（既有代码已做，二次机会仍有效）。

`bounce` 页在**取 T 之前**用 `READ_ONCE(ref->slot->flags)` 探测 SWAPPED 预分配（racy peek 只用于决定要不要提前分配，真正的状态判定仍在 T 下），保留"T 下不做内存分配"的不变量；极端竞态下最多重试 2 次。

`mincore`（`mm/memcomp/mincore.h:58`）原先因为"没有回写后端"把 SWAPPED 当作不可读；现在改成 `present = true`：块设备上有副本，语义与 swapcache 命中一致，且**不去读设备**（mincore 不该产生 I/O）。

---

## 6. 锁不变量与死锁分析（本设计最核心的自我约束）

**不变量 W1：所有对 `slot->word/flags` 的读改都在 `T = memcomp_lock_of(token)` 下；读回的块 I/O 全程持有 T。**

由此得到的性质：

1. **块生命周期无锁可证**：块号只在 T 下被写入 slot；释放块发生在 (a) `mc16_release_resources()`（外部引用已归零）或 (b) `mc16_payload_finish()`（refresh 在 T 下替换了 word，门外释放旧 backing）。读回持有 T 且同时持有 `mc16_get()` 的引用，因此块不会在读的过程中被释放/复用。**不需要 pending-free 队列、不需要额外 pin。**
2. **refresh 与回写互斥**：`mc16_payload_commit_locked()`（`payload.h:76`）对 `old_state == MC16_WRITEBACK` 返回 `-EAGAIN`，所以 stage 期间不会有 refresh 改写 word；refresh 从 SWAPPED 换回 STORED 时由 `mc16_payload_finish()` 释放旧块（走我们改写的 `memcomp_slot_put*`）。
3. **T 下不做内存分配**（读回 bounce、写回 staging page 都在 T 外）：避免"持有 T → 分配 → 直接 reclaim → 本 shrinker → 取 T"的自锁。分配失败路径返回 `-ENOMEM`，状态不动。
4. **回写侧取 T 一律 `mutex_trylock`**（drain 的选择/claim 阶段）：shrink 在 reclaim 栈里可能被 `loop46`（文件在 f2fs 上）的写回内存分配递归调用，trylock 失败即跳过，永不形成环。settle/revert 用 `mutex_lock`（只做赋值、无 I/O、无分配，必能前进）。
5. **bio 并发限深** `memcomp_wb.inflight`（默认 8）：超过即 drain 放弃，限制"reclaim → shrinker → I/O → reclaim"的嵌套深度。
6. **bio 用 `GFP_NOIO` + `memalloc_noio_save()`**：I/O 路径不再触发 IO-reclaim 递归。

---

## 7. 触发策略

| 触发 | 何时 | 说明 |
| --- | --- | --- |
| sysfs `echo N > /sys/kernel/mm/memcomp/writeback` | 手动 / 测试 | 同步 drain 最多 N 条（上限 4096），返回写入条数；`trigger_lock` 串行化 |
| shrinker（`register_shrinker(&wb.shrinker_storage, "memcomp-wb")`） | 内存压力 | `count_objects()`：设备未就绪 / `wb_auto=0` / `sc->gfp_mask` 缺 `__GFP_IO|__GFP_FS` / 可用内存高于水位 → `SHRINK_EMPTY`；否则返回可选条目数。`scan_objects()`：drain 至多 64 条/turn，`SHRINK_STOP` 表示没进展 |
| 探测 delayed work | 启动后每 20 s | 只做"尝试打开设备"，不做回写 |

- 冷热判定完全复用已有 FIFO：per-node LRU 尾部最冷 cluster + `wb_cursor` 轮转 + `MC16_F_REFERENCED` 二次机会。**不新造策略。**
- 上游的"还在压缩就限流"（`compression_throttled`）、"批次预算"（`budget_granted`）、"gate 开关"本移植不做：本移植的回写是**机会式**的，不做闭环控制（§12）。

---

## 8. 与既有子系统的交互

| 子系统 | 交互 |
| --- | --- |
| zsmalloc | claim 后锁外 `zs_map_object(ZS_MM_RO)` 拷出压缩字节；settle 后 `zs_free`。不碰 zsmalloc 内部结构、不做直写（`zs_obj_write` 本移植没有） |
| memcg / objcg | claim 时记下 `objcg` 与 `payload_charge`（成员取 `record->objcg`，非成员取 `cluster->key->objcg`）；settle 后 `obj_cgroup_uncharge()`。SWAPPED 状态下 charge 为 0，与 `access.h:102-107` 的既约一致 |
| rmap / PTE | **完全不碰**。swap 类 PTE、`SWP_MEMCOMP` 类型、`arch_swap_restore/invalidate` 全走既有代码。回写只改 slot 内容 |
| swap 子系统 | 不再调用 `swap_free`/`free_swap_and_cache`（`memcomp_slot_put*` 实现体改为块释放）。SWAPPED 编码里 `type=0` 只是复用位布局，**不是**真的 swap type |
| vmscan | 不新增钩子；回写通过 shrinker 参与回收 |

---

## 9. 错误路径与数据安全

| 失败点 | 处理 | 用户体验 |
| --- | --- | --- |
| 设备打不开 / 不存在 | 子系统 inert，`state unavailable` | 功能等于不存在；日志一条 `pr_info`（debug 级别以下不刷屏） |
| `alloc_page` 失败 | revert | 无变化 |
| 块位图满 | claim 前 `-ENOSPC` | 无变化，`skipped`/`no_space` 计数 |
| payload > 4064 | claim 前跳过 | 该类页永不回写，`skipped` 计数 |
| bio 写失败 | revert + `write_errors++` | 数据仍在内存，下次可重试 |
| bio 读失败 / 校验失败 | `-EIO` + `read_errors++` | 缺页报 SIGBUS（与 swap 读失败同级） |
| settle 时 word 已变（理论不可达） | 释放块并保持原状 | 无变化 |
| 设备被别的东西写坏 | 校验失败 → `-EIO`，且 region header 不符时拒绝打开 | 不再静默用坏区域 |
| 重启 | 内存表丢失；下次打开**重新格式化** region（写 header + 清位图） | 与内存表一致，不会读到上一世的块 |

---

## 10. sysfs 接口

`/sys/kernel/mm/memcomp/writeback`（RW）

```
device /dev/block/loop46
state ready|unavailable|disabled
region_start_mb 3712
region_blocks 32768
blocks_used 1234
written_bytes 3123456
written_entries 1234
read_io 42
read_errors 0
write_errors 0
skipped 17
reverted 0
auto 1
inflight 0
```

- 写：`echo 512 > writeback` → 同步 drain 最多 512 条，返回 `<= 512`（实际写入条数）；`echo 0` 只强制探测设备（不发 I/O）。
- `stat` / `events` 里既有 `swapped_entries` / `swapped_read_io` / `swapped_read_error` 保持原样并开始真实增长（它们受 `CONFIG_MEMCOMP_DEBUG_STATS` 控制，新的 `writeback` 文件不受该开关影响）。

内核参数：

```
memcomp.wb_dev=/dev/block/loop46
memcomp.wb_region_mb=128      # region 大小
memcomp.wb_start_mb=-1        # -1 = 自动取设备尾部
memcomp.wb_auto=1             # 是否允许 shrinker 触发
memcomp.wb_auto_free_pct=20   # 可用内存低于该百分比才允许 shrinker 回写
```

---

## 11. 工作量分解（人日）

| 阶段 | 内容 | 估计 |
| --- | --- | --- |
| D0 | 侦察 6.12/6.1 回写、6.6 overlay 结构、构建/QEMU 环境 | 2 |
| D1 | 本文设计 + 格式定案 | 1 |
| D2 | `mm/memcomp/writeback.h`：设备探测/格式化/位图/bio/校验 | 2.5 |
| D3 | claim/stage/settle/revert + drain + shrinker + sysfs | 2.5 |
| D4 | `load.h` SWAPPED 读回 + `mincore.h` + `memcomp.c` 接线 | 1 |
| D5 | CI 编译验证与修补（每轮 12–20 分钟） | 1–2 |
| D6 | QEMU `virtio-blk` 端到端验证（扩展 `/init`） | 1.5 |
| D7 | 文档更新（`docs/MEMCOMP-6.6-BACKPORT.md`） | 0.5 |
| — | 真机验证（需用户批准） | 未计入 |
| 合计 | | **~12–13** |

---

## 12. 明确未移植的上游能力（不静默降级）

| 上游能力 | 本移植 | 影响 |
| --- | --- | --- |
| feedback 控制器（`writeback_feedback_values`/`drain_next`/`budget_values`/`level_floor`/`gate`） | 不做 | 没有"压缩速率 vs 回写速率"闭环；回写是机会式的，极端持续压力下压缩速率可能压过回写（但不会比现在更差，现在完全不回写） |
| defrag / drain worker（`memcomp_writeback_drain_work`） | 不做，改用 shrinker + 手动触发 | 没有后台整理/主动排水 |
| swap_iocb 批量 plugging | 不做，逐块同步 bio | 每条 I/O 一次 `submit_bio_wait`，吞吐低于上游；吞吐优化留待后续（本移植是状态机验证优先） |
| swapoff 安全路径 | 不需要（不占用 swap slot） | — |
| workingset 老化 / proactive reclaim | 不引入（6.6 overlay 本就没有） | 冷热只靠既有的 per-node FIFO + REFERENCED 二次机会 |
| packed slot（一页多成员） | 不做，一成员一块 | 空间利用率低一些，换来块号↔slot 的一一对应与简单释放 |
| `zs_obj_write()` 直写 | 不做（没有该 API） | 多一次 memcpy，可接受 |
| 校验和 | **新增**（上游没有） | 换取块设备上"读到坏数据必须报错" |

---

## 13. 风险清单

| 编号 | 风险 | 概率 | 影响 | 缓解 |
| --- | --- | --- | --- | --- |
| R1 | 与 zram 共享 `/dev/block/loop46`：zram 自己的回写增长进我们的保留区，或有僵尸块残留 | 中 | 数据互相覆盖（zram 侧数据损坏 / 我们读到别人的块） | region header magic + 每块 token+xxh32 校验，不一致即 `-EIO`；文档要求真机使用专用设备或显式 offset；真机试用前必须确认 zram `writeback` 上限 |
| R2 | loop 设备（文件在 f2fs 上）的回写路径与 reclaim 互相递归 | 中 | 极端情况下 reclaim 长时间不推进/卡顿 | 全部回写侧取 T 用 trylock；T 下无分配；bio `GFP_NOIO`；inflight 限深 8；QEMU 压力模式验证 |
| R3 | shrinker 里做同步 I/O 违反"回收应快速"的直觉 | 中 | 直接 reclaim 延迟上升 | `scan_objects` 每轮 ≤64 条、`gfp_mask` 必须含 `__GFP_IO|__GFP_FS`、可用内存水位门限、`wb_auto=0` 可关 |
| R4 | 逐块同步 I/O 吞吐低（无批量/plugging） | 高 | 回写慢，内存压力下回收效率低于 zram 方案 | 已知取舍（§12）；后续可用 `swap_iocb` 或批量 stage 优化 |
| R5 | payload > 4064 的页不回写（含不可压 raw 页） | 高 | 这部分页在极端压力下仍只能靠压缩/丢弃 | 语义不变；`skipped` 可见 |
| R6 | 6.6 overlay 无 shadow/`SWP_MEMCOMP` 之外的同步机制，`mc16_payload_commit_locked` 对 WRITEBACK 返回 -EAGAIN 会把 refresh 推后 | 中 | 高竞争下 refresh 失败率略升 | 与上游行为一致；`reverted`/refresh 失败计数可观测 |
| R7 | 设备热拔/删除（loop 设备被 Android 停用） | 低 | 后续 I/O 返回错误 | 读/写失败都走 revert/EIO；不 dereference 已释放设备（built-in 不卸载，bdev 指针在 init 成功后不再变） |
| R8 | 首次 format 与 zram 写者竞争 | 低 | region header 被踩 | 打开时校验失败则拒绝使用而不是强行格式化 |

---

## 14. 验证计划

1. **编译**：CI `use_memcomp=true use_lz4kd=false`，确认 `MEMCOMP=y`、`mm/memcomp/writeback.h` 被编进 `mm/memcomp.o`（符号 `memcomp_wb_drain` 存在）。
2. **QEMU**：`-drive if=none,file=wb.img,format=raw,id=wb -device virtio-blk-pci,drive=wb`，`memcomp.wb_dev=/dev/vda memcomp.wb_region_mb=8`；`/init` 走 `writeback` 模式：mmap 确定性 pattern → `MADV_PAGEOUT` 压实 → `echo N > writeback` → 校验统计增长 → 重新 touch 校验 pattern → 报告 `meminfo`。
3. **真机（需用户批准，本阶段不做）**：引导后确认 `state ready`、触发回写、校验读回、观察 `MemFree` 与 `swapped_entries`。
