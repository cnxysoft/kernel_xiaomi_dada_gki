# MEMCOMP 真实回写（writeback）路线与里程碑

状态：**S0、S1、S2 已实现并验证**（本分支 `feat/memcomp-wb`，补丁
`patches/memcomp/0017-memcomp-writeback-observability.patch` 与
`patches/memcomp/0018-memcomp-writeback-swap-entries.patch`）。
编号说明：2026-12-11 合入 main 时这两个补丁从 `0007`/`0008` 重编号为
`0017`/`0018`（main 已占用 `0007`–`0016`），下文历史记录的编号已同步。S1 的端到端证据见
§3.4 的 CI run 48386102744；四个性质各有带失败判据的 QEMU 用例，五个场景
（basic / control / fail / swapoff / swapfile）在 run 48402854001 / 48402871430 /
48407786314 / 48402906071 / 48407812481 全部 `pass`。S2 的五个场景
（release / race / leak / mixed / isolate）在 run
48423972440 / 48419133661 / 48419165480 / 48427058151 / 48419229149 全部 `pass`。
仍然缺的是**压力驱动的自动回写**（vmscan 高压判定与 feedback/drain worker，§6）
和真机验证（runbook：`docs/MEMCOMP-WRITEBACK-DEVICE.md`）。
本文是计划、验收口径与取舍记录，随实现推进更新。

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

### S1 最小可用写路径（已实现，QEMU 验收通过）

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
   STORED 槽回写」（N=0 只报告不触发），同步在写入线程里跑一批；这是全部 QEMU
   测试的驱动源（压力驱动不可用，见 §1.2）。

以上 1～6 已全部落地（补丁 0018，`mm/memcomp.c` +514/−24、`mm/memcomp/load.h` +28、
`mm/swapfile.c` +56、`include/linux/swap.h` +8、`include/linux/memcomp.h` +8，新增
`mm/memcomp/{writeback.h,writeback_batch.h,drain.h,swapoff.h,swapoff_walk.h}` 共 915 行）。
`drain.h` 的 `mc16_writeback_drain_queue()` 被显式触发复用（同样走
claim→stage→settle→revert 状态机与批量提交），只是没有 S2 才需要的节拍控制器。
**默认行为零变化**：不传 `memcomp.wb_type=` 时 `memcomp_writeback_ready()` 为假，
`memcomp_slot_put*()` 之外没有任何代码路径被调用，所有计数保持 0。

### S2 稳健性（已实现，五个场景见 §3.3.1）

并发（T/W 锁序、swapoff 与读回竞争）、I/O 错误注入、设备隔离（目标设备写失败
不影响 zram 与主 swap）、受控负载下的计量复测。

内核侧为 S2 补了两样东西：

- **`staged` 计数器**（`atomic64_t memcomp_writeback_staged`）：每次
  `mc16_writeback_stage_locked()` 成功领取一个成员就 +1。于是
  `settled + reverted` 必须等于 `staged`——"领了就一定落账"，这是 `mixed`
  场景的核心自洽判据（此前只能看 `write_errors > 0`）。
- **`skipped` 的统计口径**：`memcomp_writeback_force()` 在 ENOSPC 提前停或
  没有候选槽时，把请求数里没被 `staged` 覆盖的部分记入 `skipped`。于是
  `settled + reverted + skipped == 请求的条数`，ENOSPC 不再表现为"凭空少了一截"。
- **`/sys/kernel/mm/memcomp/wb_type`（RW）**：运行期改回写目标设备类型，
  写 `none` 关闭；写入前用 `get_swap_device()` + `SWP_WRITEOK` 校验目标设备
  真实可用，类型号 ≥ `MAX_SWAPFILES` 直接拒绝。`isolate` 场景用它证明
  "关掉写侧后，已经在设备上的 SWAPPED 条目仍然可读"（条目的设备类型记在
  `slot->word` 里，与当前 `memcomp_writeback_type` 无关）。

## 3. 验收测试（S1 起，每个都有明确失败判据）

所有测试都用 §3.1 的显式触发驱动，不用内存压力（memcomp 拦截全部匿名换出，§1.2）。

### 3.1 显式触发（测试的驱动源，S1 必须先实现）

写 `/sys/kernel/mm/memcomp/writeback`，值为要强制回写的 STORED 槽数 N（N=0 取消）。
内核在写入线程上下文同步跑一批（不走 shrinker），返回本次成功/失败/跳过数。
**这是 S1 的第一个验收项**：即使压力模式下 `evicted_pages` 不动，
写一次 N=64 也必须让 `migrated_payload_bytes` / `block_written_bytes` 同时增长。

### 3.2 真实 I/O 证据（每个测试都要附日志）

每次回写实验的日志里必须能直接看到：

- **块层独立计数**：`/proc/vmstat` 的 `pswpout`/`pswpin` 前后差值（这是 swap 核心
  自己的换出/换入页数，与 memcomp 的计数器互相独立）；
- 设备视角的写入量：`block_written_bytes`（= 写出的 swap 页数 × 4096）与
  `migrated_payload_bytes`（迁出的压缩载荷字节）两个数必须同时增长；
- 读回侧两条计数：`read_cached`（命中 swap cache）与 `read_io`（真正发起设备读）；
  两者之和应当覆盖被回写的页数；
- **不要用 `/sys/block/<dev>/stat`**：QEMU 用的 brd 走 `submit_bh()`，不进入分区
  统计，该文件恒为 0（实测 run 48381604971/48386102744），拿它当证据会误判。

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

④ **读回路径必须真被走到**：`settled > 0` 但 `read_io + read_cached == 0` 判失败。
理由：回写成功但读回没走 SWAPPED 分支，等于只验证了写、没验证读；这一类"假的通过"
在早期实现里出现过（fault 前取计数快照，读到的是 0）。`70_qemu_boot.sh` 现在把该
判据实现为 `WB_VERDICT=no-readback` 并直接 `exit 1`。

### 3.3.1 场景与逐场景判据（`QEMU_WB_SCENARIO`）

上面 ①–④ 是性质，落地成五个 QEMU 场景，每个场景一条 boot、一个 `WB_VERDICT`。
任一判据不满足即 `WB_VERDICT` 取表中"失败值"，脚本以非 0 退出（这是 harness
"exit 0 = 只代表 harness 自身没坏"约定的唯一例外，注释写在脚本头部）。

| 场景 | 设备/注入 | 通过判据 | 失败值 |
| --- | --- | --- | --- |
| `basic` | brd `/dev/ram0`，`memcomp.wb_type=0` | `settled>0`、`mismatches==0`、`write_errors==0`、`readback==settled`、触发前 `pswpout==0 && SwapUsed==0`（普通换出没碰专用设备，性质①）、`enabled==1` | `no-writeback` / `corrupted` / `io-errors` / `no-readback` / `plain-swap-io` / `swap-used-before-writeback` |
| `control` | 同 `basic` 但 **cmdline 无 `memcomp.wb_type=`** | `target_type -1`（原样打印）、`enabled==0`、`trigger rc 19`（`-ENODEV`）、`settled/migrated/written/write_errors/reverted/readback` 全 0、页仍全对、`SwapUsed==0` | `control-writeback-enabled` / `control-trigger-accepted` / `control-leak` / `control-swap-used` / `corrupted` |
| `fail` | virtio-blk `/dev/vda`（宿主预写 swap header）+ `blkdebug` `inject-error` `event=write_aio` `errno=5`（**无 `once`，所有写都 EIO**） | `settled==0`、`write_errors>0`、`reverted>0`、`pool_bytes_freed==0`、`readback==0`（条目回到 STORED，从 zsmalloc 读回）、`mismatches==0`（性质②：写失败不丢数据） | `unexpected-settle` / `no-write-error` / `no-revert` / `pool-leak` / `device-read` / `corrupted` |
| `swapoff` | brd + `memcomp.wb_type=0`，settle 后、fault 前 `swapoff("/dev/ram0")` | `swapoff rc==0`、`swapoff_entries>0`、`swapoff_fail==0`、**事后 `readback` 不得大于 swapoff 返回时的样本**（walk 自己会把每个条目读回设备，「全部回 zsmalloc」表现为事后不再新增设备读）、`mismatches==0`、`settled>0`（性质③） | `swapoff-failed`（`-EBUSY` 且 walk 计数 0）/ `swapoff-walk-empty` / `swapoff-errors` / `still-on-device`（事后仍有新设备读）/ `corrupted` |
| `swapfile` | virtio-blk `/dev/vda` 上 ext4 根盘 → guest 建 `/mnt/swapfile`（`fallocate` + 写 swap header + 全量写零 + `fsync`，让 extent 变 written）→ `swapon` 该文件 | `settled>0`、`write_errors==0`、`pswpout` 增量 `>0`（写经过 `swap_page_sector()`/`offset_to_swap_extent()`，性质④）、`readback>0`、`mismatches==0` | `no-writeback` / `io-errors` / `no-swap-io` / `no-readback` / `corrupted` |
| `release` | brd + `memcomp.wb_type=0`；settle 后对**每两页中的一页** `madvise(MADV_DONTNEED)`（同一 packed swap 页上的成员先释放一半） | `released members==2048`、另一半 2048 页 `mismatches==0`（先释放者不得拆掉另一成员的载荷）、`swapoff_entries==2048`（释放真发生了）、`swapoff rc==0` | `release-short` / `release-walk-mismatch` / `release-swapoff-failed` / `corrupted` |
| `race` | brd；4 轮"`MADV_PAGEOUT` → 共享 mm 的 `clone()` 线程反复写 sysfs 触发 drain，同时父线程逐页 touch 全部页 → `wait4`"；最后再 pageout 一次并触发，逐页校验 | `settled>0`、`readback>0`（fault 与回写真的撞上了）、`mismatches==0` | `race-no-writeback` / `race-no-readback` / `corrupted` |
| `leak` | brd；phase 1 子进程 mmap→pageout→触发后直接 `SYS_exit`（父进程 `wait4`）；phase 2 重新 swapon、tmpfs 上建 16 MiB 文件、`MAP_SHARED` 填充→触发→`ftruncate(0)`；两次都 `swapoff` 作判据 | `child exit status==0`、phase 1 `swapoff rc==0` 且 `swapoff_entries==0`（引用全部释放，walk 无事可做）、phase 2 `truncate rc==0`、`truncate swapoff rc==0` 且 entries 不增长 | `leak-swapoff-failed`（漏引用 → `-EBUSY`）/ `leak-walk-nonzero` / `leak-truncate-swapoff-failed` / `leak-truncate-walk-nonzero` / `leak-child-failed` |
| `mixed` | virtio-blk 256 KiB 目标（63 个可用 swap 槽，远少于 4096）+ `blkdebug` 只拒绝**一次**写 `sector=400`（slot 第 50 页）：一趟里既耗尽 swap 页（`-ENOSPC` 提前收手）又丢一页 I/O（该批 flush 时 EIO） | `settled>0 && reverted>0 && skipped>0`、`settled+reverted+skipped==4096`、`settled+reverted==staged`、`write_errors>0`、`mismatches==0` | `mixed-incomplete` / `mixed-unbalanced` / `mixed-staged-mismatch` / `mixed-no-error` / `corrupted` |
| `isolate` | brd 两块盘：先 `swapon ram1`（先激活 → type 0），再 `swapon ram0`（type 1），`/sys/.../wb_type` 写 `1` 打开回写；应把回写全部落到 ram0 | `type store rc==0`、`settled>0`、`ordinary swapoff rc==0` 且 `swapoff_entries==0`（普通盘没被写进 memcomp 条目）、`disable rc==0`、`reenable rc==0`、全程 `mismatches==0`、ram0 最终 `swapoff rc==0` | `isolate-retarget-failed` / `isolate-no-writeback` / `isolate-ordinary-used` / `isolate-disable-failed` / `isolate-reenable-failed` / `corrupted` |

`fail`/`swapfile` 场景需要把 vendor defconfig 里的 `VIRTIO=m`、`VIRTIO_PCI=m`、
`VIRTIO_BLK=m` 变成 `=y`，由 `config/vendor-memcomp-qemu-wb.config` 承担，并且只在
`QEMU_WB_DEVICES=true`（workflow 里由 scenario 推导）时追加，默认构建不受影响。
ext4 不在该 fragment 里：vendor defconfig 本来就是 `CONFIG_EXT4_FS=y`，把它写进
fragment 反而会被 `50_config.sh` 先删掉上游行再追加，且删掉就会让
`drivers/kernelsu` 的 `nuke_ext4_sysfs()` 引用不到 `ext4_unregister_sysfs`
（run 48397349605/48397365741 的链接失败就是这么来的）。

### 3.5 怎么跑（本地与 CI）

```bash
# 单个场景，本地有 Image 时
QEMU_WRITEBACK=true QEMU_WB_SCENARIO=fail bash scripts/70_qemu_boot.sh

# CI：一个场景一条 run（并行跑，约 15-20 分钟）
gh workflow run Build_Kernel.yml --ref feat/memcomp-wb \
  -f use_memcomp=true -f use_lz4kd=true -f kernel_name=Mi15-Dada-WB-fail \
  -f use_qemu_boot=true -f qemu_init_mode=idle \
  -f use_qemu_writeback=true -f qemu_wb_scenario=fail
```

十个场景同理，把 `qemu_wb_scenario` 换成 `release`、`race`、`leak`、`mixed`、
`isolate` 之一即可（`mixed` 需要 `QEMU_WB_DEVICES=true`，workflow 会按场景自动推导）。

`QEMU_WRITEBACK=true` 不带 `QEMU_WB_SCENARIO` 等价于 `basic`。artifacts 里
`qemu-*.log` 的关键行以 `QEMU-BOOT: WB:` 开头，`qemu-*.summary.txt` 里有
`writeback test: <verdict>`。

### 3.3.2 第一轮五个场景暴露的 harness 缺陷（内核侧性质均成立）

第一轮（head `8d5e52f`，run 48397333271 basic / 48397342680 control /
48397349605 fail / 48397356325 swapoff / 48397365741 swapfile）的结论是
**内核行为全部符合预期、判据/构建脚本有四处问题**，修复提交 `4ab38b9`、`c55ac6c`：

| 现象 | 根因 | 证据 | 修复 |
| --- | --- | --- | --- |
| control 判成 `control-trigger-accepted` | `wb_err(unsigned long rc)` 里 `rc < 0` 永远为假，所有 `rc` 行都打印 0 | control 日志 `trigger rc 0`，而 `enabled 0`、全计数 0、`mismatches 0` | 参数改 `long`；control 另加 `control-trigger-unreadable`（行缺失不再算"被接受"） |
| control 日志 `target_type 0` 而非 -1 | `wb_value()` 只解析数字，负号被丢掉 | 同上 | 新增 `wb_print_token()` 原样打印该字段 |
| swapoff 判成 `still-on-device` | 判据要求事后 `readback==0`，但 walk 自己用 `read_io` 读回全部条目 | run 48397356325：`after-swapoff swapoff_entries 4096 swapoff_fail 0 read_io 4096`，事后 `read_io` 仍 4096（无新增）、`mismatches 0`、`swapoff used 0` | 改判据为"事后 readback 不大于 swapoff 样本" |
| fail/swapfile 构建失败（两次） | ①`config/vendor-memcomp-qemu-wb.config` 只进了 `FRAGMENTS`（只用于从 defconfig 删除符号）而没被 `cat` 追加；②补上追加后仍失败，因为 fragment 的**注释**里写了 `# CONFIG_EXT4_FS=y …`，而 `50_config.sh` 的符号提取正则 `^(# )?(CONFIG_[A-Za-z0-9_]+)(=.*\| is not set)` 把这种注释也当成符号定义 → vendor 的 `EXT4_FS=y` 又被删掉 | `ld.lld: error: undefined symbol: ext4_unregister_sysfs`（`drivers/kernelsu/runtime/boot_event.o` 的 `nuke_ext4_sysfs`） | 显式 `cat` 追加 fragment；fragment 的注释里不再让 `CONFIG_` 出现在行首；fragment 只留 `VIRTIO/VIRTIO_PCI/VIRTIO_BLK=y` |

这也解释了为什么 `basic` 一次就通过（run 48397333271）：它的判据不依赖任何 `rc`
值，而 control/swapoff 恰好依赖。

### 3.3.3 第二轮（S2 五场景）暴露的 harness 缺陷（内核侧性质仍全部成立）

| 现象 | 根因 | 证据 | 修复 |
| --- | --- | --- | --- |
| `release` 判成 `release-walk-mismatch`（run 48419097631，head `8f5259c`） | 场景先校验幸存的一半、再 `swapoff`；校验把每个 SWAPPED 条目 fault 回内存，walk 自然什么都找不到 | v1 日志 `after-swapoff ... swapoff_entries 0`，而 `verified pages 2048 mismatches 0` | 调换顺序：先 `swapoff`（walk 必须数到 2048），再校验幸存页；提交 `5b8b2aa`，run **48423972440** 通过（`swapoff_entries 2048`、`read_io 2048`） |
| `mixed` 连 QEMU 都没起来（run 48419197905） | `blkdebug` 的 `sector` 只接受**一个**扇区号，不是区间 | `qemu-system-aarch64: ... Parameter 'sector' expects a number` | 改成单扇区 + `once = "on"` |
| `mixed` v2（run 48422291413）判 pass 但没跑到 ENOSPC | 注入的 EIO 让整趟 drain 在第一个批 flush 就收手（`trigger rc 5`），`skipped 3599` 来自提前退出而不是空间耗尽 | `settled 496 reverted 1 skipped 3599 staged 497`、`device pages 128` | 设备缩到 256 KiB（63 槽）：ENOSPC 先打断 drain，随后最后一版批的 flush 撞上注入的 EIO —— run **48427058151** 一趟同时拿到 `trigger rc 28` 与 `write_errors 1` |

### 3.4 验收记录（每次 CI/QEMU 后回填）

| 里程碑 | CI run | 关键日志行 | 结论 |
| --- | --- | --- | --- |
| S0 | 48373123655 | 未进入构建（`MEMCOMP_WITH_ZRAM=true` 需 `USE_LZ4KD=true`，参数用错） | 失败（参数） |
| S0 | 48373676718 | `0017 ... does not apply`（`35_apply_memcomp.sh` 先整体 `--check`，而 0017 改的是 0001 才创建的文件） | 失败（脚本） |
| S0 | 48374721327 | `mm/memcomp.c:834: error: use of undeclared identifier 'MEMCOMP_AGE_UNIT_MS'`（0017 漏了宏定义） | 失败（补丁） |
| S0 | 48379177977 | `include/linux/swap.h:665: error: static declaration of 'get_swap_page_type' follows non-static declaration`（stub 落在 `#ifdef CONFIG_SWAP` 之外） | 失败（补丁） |
| S0 | 48379997042 | `mm/memcomp/writeback_batch.h:243: error: call to undeclared function 'memcomp_decompress_payload'`（缺前向声明） | 失败（补丁） |
| S0 + S1 写 | 48381604971 | `settled 4096`、`migrated 102304`、`written 1081344`、`verified pages 4096 mismatches 0`；但 `writeback test: corrupted` | 数据路径通过，harness 判据 bug（串口 CRLF 被吞进字段） |
| S0 + S1 写/读 | **48386102744** | 见下方"本次运行的关键行" | **pass** |
| 性质① basic（第一轮） | 48397333271 | `Adding 65532k swap on /dev/ram0`、`pretrigger pswpout 0 swapused 0`、`stats settled 4096 migrated 102304 written 1081344 pool 200704`、`after read_io 264 read_cached 3832`、`verified pages 4096 mismatches 0` | **pass** |
| 性质① control（第一轮） | 48397342680 | `enabled 0`、全计数 0、`verified pages 4096 mismatches 0`、`vmstat pswpout 0 -> 0` | 性质成立；`trigger rc`/`target_type` 判据 bug（§3.3.2），修后重跑 |
| 性质③ swapoff（第一轮） | 48397356325 | `swapoff rc 0`、`swapoff used 0`、`after-swapoff swapoff_entries 4096 swapoff_fail 0 read_io 4096`、事后 `read_io` 仍 4096、`verified pages 4096 mismatches 0` | 性质成立；判据 bug（§3.3.2），修后重跑 |
| 性质② fail（第一轮） | 48397349605 | 构建期链接失败（fragment 未追加，§3.3.2） | 失败（构建），修后重跑 |
| 性质④ swapfile（第一轮） | 48397365741 | 同上 | 失败（构建），修后重跑 |
| 性质① basic（最终） | **48402854001** | `pretrigger pswpout 0 pswpin 0 swaptotal 0 swapused 0`、`stats settled 4096 migrated 102304 written 1081344 pool 200704`、`after read_io 264 read_cached 3832`、`verified pages 4096 mismatches 0`、`vmstat pswpout 0 -> 264` | **pass** |
| 性质① 对照 control（最终） | **48402871430** | 无 `memcomp.wb_type=`：`target_type -1`、`trigger rc 19`（`-ENODEV` 拒绝）、`enabled 0`、`settled/migrated/written/write_errors/reverted/readback` 全 0、`mismatches 0`、`pswpout 0 -> 0` | **pass** |
| 性质② fail（最终） | **48407786314** | blkdebug 全量 EIO：`trigger rc 5`（EIO 上抛给写者）、`write_errors 32`、`reverted 497`、`settled 0`、`pool 0`、`readback 0`、`mismatches 0`、`pswpout 0 -> 32`（32 个 4 KiB 写请求，均被注入失败） | **pass** |
| 性质③ swapoff（最终） | **48402906071** | `swapoff rc 0`、`after-swapoff swapoff_entries 4096 swapoff_fail 0 read_io 4096`（walk 把每个条目读回）、事后 `read_io` 仍 4096（无新增设备读）、`swapoff used 0`、`mismatches 0`、`pswpout 0 -> 264, pswpin 0 -> 4096` | **pass** |
| 性质④ swapfile（最终） | **48407812481** | ext4 根盘 + `/mnt/swapfile`：`swapon rc 0`、`settled 4096`、`pswpout 0 -> 264`、`after read_io 264 read_cached 3832`、`mismatches 0`、`vda stat` 读 273 次/2178 扇区、写 297 次/67728 扇区（含建盘时写下的 32 MiB 零页） | **pass** |
| S1 测试② | — | 写失败注入（`blkdebug`/dm-error + `revert` 回 STORED） | 已完成，见 48407786314 |
| S1 测试③ | — | swapcache miss 读回由 `read_io 264` 覆盖；"存活 token 下 swapoff"由 S2 的 `swapoff`/`leak` 场景覆盖 | 已完成 |
| S2 release（packed 邻居交错释放） | **48423972440** | `stats settled 4096`、`released members 2048`、`swapoff rc 0`、`after-swapoff swapoff_entries 2048 swapoff_fail 0 read_io 2048`（walk 把幸存的一半从设备读回）、`verified pages 2048 mismatches 0`、`read_errors 0` | **pass** |
| S2 race（回写与 fault 撞车） | **48419133661** | `stats settled 20461 skipped 51`（4 轮 + 收尾同步，累计值）、`after read_io 1297 read_cached 18763`（fault 真的撞上了设备读）、`verified pages 4096 mismatches 0` | **pass** |
| S2 leak（进程退出 / shmem truncate） | **48419165480** | `child exit status 0`、phase 1 `after-swapoff swapoff_entries 0 swapoff_fail 0`（引用全释放）、`truncate rc 0`、`truncate swapoff rc 0`、`after-truncate-swapoff swapoff_entries 0`（truncate 后没有条目悬空）、`mismatches 0` | **pass** |
| S2 mixed（ENOSPC + 部分 I/O 失败） | **48427058151** | `device pages 64`、`trigger rc 28`（`-ENOSPC`）、`stats settled 977 migrated 24406 written 258048 pool 24576 write_errors 1 reverted 17 skipped 3102 staged 994`（977+17+3102=4096、977+17=994）、`written 258048` 恰好 63 页 = 设备槽数、`mismatches 0`、dmesg `I/O error, dev vda, sector 400 op 0x1:(WRITE)`、`swapoff rc 0` | **pass** |
| S2 isolate（普通盘隔离 + 运行期改 `wb_type`） | **48419229149** | `type store rc 0`、`settled 4096 target_type 1`、`ordinary swapoff rc 0` 且 `swapoff_entries 0`（ram1 从未被写入）、`disable rc 0`、`verified pages 4096 mismatches 0`（关掉写侧后旧条目仍逐字节可读）、`reenable rc 0`、ram0 最终 `swapoff rc 0` | **pass** |
| 真机 | — | `/data` swapfile + f2fs pin + 实际回写/读回（runbook：`docs/MEMCOMP-WRITEBACK-DEVICE.md`） | 待用户批准 |

读法：`fail` 场景的 `written 131072` 是"已经提交给块层的写"字节数（提交即计），
32 个请求全部被 blkdebug 判 EIO，所以它不为 0 反而是"I/O 真到了块层"的证据；
数据完整性的判据是 `settled 0` + `reverted 497` + `pool 0` + `readback 0` +
`mismatches 0`。`basic`/`swapfile` 的 `read_io 264`+`read_cached 3832` = 4096 页，
说明 264 个 packed folio 走了设备、3832 个成员命中 swap cache。
`mixed` 的 `written 258048`（= 63 × 4096）是"设备刚好被写满"的直接证据，
`skipped 3102` 则是 ENOSPC 之后没被领取的条目数。

**run 48386102744 的关键行**（`use_memcomp=true use_lz4kd=true use_qemu_writeback=true`，
commit `4317a01`，日志 `artifacts/recon/memcomp-wb/run-48386102744.log`）：

```
memcomp: using zstd
Adding 65532k swap on /dev/ram0.  Priority:-2 extents:1 across:65532k SS
QEMU-BOOT: WB: swapon rc 0
QEMU-BOOT: WB: before settled 0 target_type 0
QEMU-BOOT: WB: madvise rc 0                      (16 MiB 匿名页 -> memcomp)
QEMU-BOOT: WB: trigger rc 0                      (写 sysfs 4096)
QEMU-BOOT: WB: stats settled 4096 migrated 102304 written 1081344 \
                  read_io 0 read_cached 0 write_errors 0 read_errors 0 reverted 0 skipped 0
QEMU-BOOT: WB: verified pages 4096 mismatches 0
QEMU-BOOT: WB: after settled 4096 migrated 102304 written 1081344 \
                  read_io 264 read_cached 3832 write_errors 0 read_errors 0 reverted 0 skipped 0
QEMU-BOOT: WB: vmstat pswpout 0 -> 264, pswpin 0 -> 264
QEMU-BOOT: MEMCOMP after user_events: evictions 4096
evicted_pages 4096
refaults 4096
refault_pages 4096
payload_reads 4096
payload_reads_age 0 0 0 4096 0 0 0 0
payload_releases 4096
payload_releases_age 0 0 0 4096 0 0 0 0
QEMU-BOOT: MEMCOMP after writeback:
state enabled / target_type 0 / migrated_payload_bytes 102304 /
block_written_bytes 1081344 / pool_bytes_freed 200704 / settled 4096 /
write_errors 0 / read_io 264 / read_cached 3832 / read_errors 0
```

读法：`block_written_bytes 1081344 = 264 × 4096`，正好 264 个 swap 页（每页 pack 16
个成员）写进 brd；`pswpout 0 -> 264` 与块层记账一致；读回侧 264 次设备读 + 3832 次
swap cache 命中 = 4096，全部页都从设备回来且逐字节正确（`mismatches 0`）；
`pool_bytes_freed 200704` = 49 个 zsmalloc 页净减。S0 观测在本轮同时生效：
`payload_reads/releases` 各 4096，年龄桶 3（4～8 秒，正好是压实后到读回之间的时间）
命中 4096，说明 cluster epoch 代理可用。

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

S1 落地后仍然没有的部分（与 S0 时相比，`writeback.h`/`writeback_batch.h`/`drain.h`/
`swapoff.h`/`swapoff_walk.h` 已移植、写/读/swapoff 已接线）：

| 6.12 组件 | S1 状态 | 影响 | 计划 |
| --- | --- | --- | --- |
| feedback 控制器（`feedback_values`/`drain_next`/`budget_values`/`carry`/`level_floor`） | 未移植 | 回写速率无法按内存压力自适应 | S2（与 vmscan 判定一起） |
| gate / per-node scope / `matched` 节拍 | 未移植 | 无"何时开、开多大"的决策 | S2 |
| delayed drain worker（`DRAIN_DELAY` 200ms） | 未移植 | 只有显式触发，没有后台批处理 | S2 |
| vmscan 高压判定（`memcomp_writeback_high_pressure()` 等，`mm/vmscan.c` +85 行） | 未移植 | **内存压力不会自动触发回写**，§8 R1 只收窄未消除 | S2 |
| defrag（`memcomp_pool_compact()`/`defrag.h` 164 行） | 未移植 | zsmalloc 碎片不可主动整理 | S2/S3 |
| `swapoff` 的 QEMU 用例 | 代码已接线，未测 | 不知道"存活 token 下 swapoff"的实际行为 | S2 测试③ |
| 写失败注入 | 未测 | `revert` 路径只有代码审阅 | S2 测试② |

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

- 补丁：`patches/memcomp/0017-memcomp-writeback-observability.patch`，由
  `scripts/35_apply_memcomp.sh` 按文件名顺序自动收集，无需改脚本。
- CI：`gh workflow run Build_Kernel.yml --ref <branch> -f use_memcomp=true
  -f use_lz4kd=true -f kernel_name=Mi15-Dada-Memcomp`。**`use_lz4kd` 必须是
  `true`**：workflow 的 memcomp job 硬编码了 `MEMCOMP_WITH_ZRAM: "true"`（保留
  内建 zram 供 Android 的 `/dev/zram0`），而 `scripts/35_apply_memcomp.sh` 断言
  共存变体需要 `USE_LZ4KD=true`。QEMU 冒烟加 `-f use_qemu_boot=true
  -f qemu_init_mode=pressure`，写回性质测试加 `-f use_qemu_writeback=true
  -f qemu_wb_scenario=<basic|control|fail|swapoff|swapfile>`（见 §3.5）。
- 读观测：`cat /sys/kernel/mm/memcomp/user_events`、
  `cat /sys/kernel/mm/memcomp/writeback`。
