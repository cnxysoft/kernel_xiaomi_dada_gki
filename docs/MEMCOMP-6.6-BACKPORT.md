# memcomp 6.12 → 6.6 回移（阶段一报告）

> 本文是**阶段一（源码/接口/补丁骨架）**的交付物，不含编译结果，也没有任何真机数据。
> 文中每条结论都标注了依据类型：
> **【源码已核实】**＝在本机实际比对过源码（`artifacts/recon/memcomp/` 下的快照）；
> **【推断】**＝由源码结构推出来的预期，尚未验证；
> **【上游声明】**＝来自上游仓库 README / 移植笔记的作者自述。
>
> 阶段一没有编译过任何东西，所以本文不出现"已编译/已验证"这类说法。

## 0. 结论（先看这里）

| 问题 | 答案 |
|---|---|
| 6.6 上做得到吗？ | **能。** 6.6 适配层已经存在（walunt236/oppo_oplus_realme_sm8750 分支 `memcomp-6.6`），且与本仓库的 6.6.144 厂商树只差 **110 行**厂商私有代码，全部是机械合并 **【源码已核实】** |
| 最大的阻塞是什么？ | **不是 API**。6.12 用例所依赖的内核接口在 6.6.144 厂商树里**全部存在**（含 `set_ptes()`、`swap_pte_batch()`、`folio->swap`、6.6 形态的 `register_shrinker()`）**【源码已核实】**。真正的阻塞是**功能缺失 + 无人验证**：6.6 overlay 没有 swapoff 安全路径、没有 workingset 老化、没有真实回写、没有 zsmalloc 直接写入、主动回收缺失、async 在本树大概率自动降级 **【源码已核实 + 推断】** |
| 建议继续投入吗？ | **建议继续，但只投"到能出可比数据"为止（约 8～11 人日）**，先拿到真机 A/B，再决定要不要投功能补齐（再 10～15 人日）。理由见 §10、§11 |
| 能不能直接替代现在的 zram+lz4kd？ | **短期不能**。zram 有 writeback 这条"压缩页写回闪存"的退路，memcomp 没有：内存极端紧张时它只能 OOM。这是架构差异，不是调参能补的 **【源码已核实 + 推断】** |

**【2026-12-10 更新】** 上面「没有真实回写」这条已经不成立：`feat/memcomp-wb` 分支
把上游 0007 的回写按 6.6 形态移植完成（补丁 0018），并在 QEMU 里拿到端到端证据
（4096 页 ↔ 264 个 swap 页写入 brd、读回 0 字节损坏，见 §13.4）。但**自动触发**
（内存压力驱动）仍未移植，且没有真机数据，所以"短期不能替代 zram"的结论不变。

一句话版本：**API 不是问题，功能和验证才是。** 6.12 的补丁在 6.6.144 上"接口级"是通的，
但 6.6 这一版是"精简移植"——少了 6.12 的 swapoff/workingset/writeback/defrag 四块，
等于少了一层退化保护。要不要上车，取决于我们是否接受"没有 swap 设备、也没有回写"的前提。

---

## 1. 背景与动机

目标设备：小米 15（dada，SM8750），GKI 6.6.144 厂商底座，KMI `android15-8`。
现状内存方案：`zram` + `lz4kd`（`config/dada.config` 里 `CONFIG_ZRAM=y` /
`CONFIG_ZRAM_DEF_COMP_LZ4KD=y` / `CONFIG_CRYPTO_LZ4KD=y`，见 `config/vendor-lz4kd.config`）。

memcomp 的思路和 zram 不同，值得评估的地方在于：

1. **省掉块设备这一层。** zram 需要 `swapon /dev/zram0`、需要 swap 子系统记账、
   需要块层 I/O；memcomp 直接把压缩后的匿名页存进 zsmalloc，把句柄编码进
   PTE 的 swap entry 里，**不需要 swap 设备**（`CONFIG_ZRAM=n`、`CONFIG_ZSWAP=n` 是它的硬性前提）。
2. **省掉一次拷贝。** 页面换出时不再"压缩 → 写块设备 → 读回 → 解压"，而是
   "压缩 → zsmalloc 对象"，缺页时直接解压。
3. **代价是失去 writeback。** zram 在内存压力大时可以把压缩页写回闪存
   （`CONFIG_ZRAM_WRITEBACK`），memcomp 没有等价能力——这是它最大的架构风险。

所以这不是"换个压缩算法"，而是**换一种内存回收模型**，评估必须落在
"压力下的行为"而不是"压缩率"上。

---

## 2. 复核 `docs/MEMCOMP.md` 的结论

`docs/MEMCOMP.md` 在另一个分支（`feat/memcomp-experiment`），105 行，是阶段零的评估。
本次逐条复核，**有五处需要修正**：

| # | 原文结论 | 复核结果 | 依据 |
|---|---|---|---|
| 1 | "6.6 回移难度高，**swap 新 API 是最大障碍**" | **对厂商 6.6.144 不成立。** 6.12 用例依赖的接口在 6.6.144 里都有，包括 `set_ptes()`（`include/linux/pgtable.h:261`）、`clear_not_present_full_ptes()`（`:766`）、`swap_pte_batch()`（`mm/internal.h:267`）、`folio->swap`（`include/linux/mm_types.h:340`，本树已有 `union { void *private; swp_entry_t swap; }`）、`kmap_local_folio()`（`include/linux/highmem.h:99`）。6.6 侧走的是"少用新 API"的路线（详见 §5） | **【源码已核实】** |
| 2 | "全网有公开 6.6 移植，不含任何厂商私有代码" | **成立，但基线要说清。** 该移植是 walunt236/oppo_oplus_realme_sm8750 分支 `memcomp-6.6` 的 `other_patch/memcomp/memcomp-overlay.tar.gz`（52 文件），基线是 OnePlus 13 的 6.6.118 厂商树 + CodeLinaro msm 三方合并 → 自称 6.6.143；**不是纯 ACK**，也不含小米的私有 MM 补丁 | **【源码已核实】** |
| 3 | "在 ACK 6.6.118 上试编，22 个错误：7 处 `trace_android_vh_*`/`rvh_*` 未声明 + SUSFS 结构体字段缺失" | **这 22 个错误在我们厂商树上不复现。** 厂商 6.6.144 里这些 hook 全都有，而且 hook 调用次数与 overlay 完全一致（`mm/vmscan.c` 60、`mm/memory.c` 15、`mm/shmem.c` 7、`mm/rmap.c` 10、`mm/huge_memory.c` 5、`fs/proc/task_mmu.c` 5、`mm/migrate.c` 7、`mm/madvise.c` 18、`mm/swapfile.c` 6、`mm/swap_state.c` 2 处），SUSFS 字段也在（合并后的 `fs/proc/task_mmu.c` 保留 41 处 SUSFS 引用） | **【源码已核实】** |
| 4 | "memcomp 与 SUSFS 互斥" | **在源码层面不互斥。** overlay 的 `fs/proc/task_mmu.c` 之所以"删掉"SUSFS 代码，是因为它的基线没有 SUSFS；三方合并后 memcomp 的 20 行与 SUSFS 的 69 行可以共存（已实测合并、无冲突）。真正互斥的是 **memcomp ↔ zram/lz4kd** | **【源码已核实】** |
| 5 | "有 swap 时 p99 比 zram+lz4 差 4.8×（只有 KVM 数据）" | **无法复核，且引用方式要改。** 该数字不在 nakixii / ltcdz / walunt 的任何文档里，来源只有阶段零自己的 KVM 测试记录；6.6 overlay 的 README 只给了 QEMU 功能数据和一组 zstd vs lz4hc 的 PAGEOUT 时间（256MB：zstd ≈17.2s，lz4hc ≈50.5s），**没有任何 p99 数据**。因此"4.8×"只能作为"我们自己的 KVM 观测"，不能当作项目结论引用 | **【上游源码已核实：数据不存在】** |

**另外两处措辞需要更正**：

- 上游（语义基准）是 **nakixii/memcomp 的 6.12 补丁**，不是 ltcdz5/memcomp；
  ltcdz5 是第一个下游 6.1 移植。`docs/MEMCOMP.md` §2 把两者关系写反了。
- `docs/MEMCOMP.md` §2 表格里"相对 ACK 6.6.118 的差异"统计（`mm/vmscan.c +399`、
  `mm/userfaultfd.c +164`、`mm/task_mmu.c +176`、`mm/shmem.c +151`）里，
  `task_mmu.c +176` 有 156 行是 SUSFS 代码（因为 ACK 没有 SUSFS）；
  对**我们**的厂商树，同一文件的实际增量只有 **+20 行** **【源码已核实】**。

---

## 3. 参考源码

| 代号 | 仓库 | 版本 | 在本文中的角色 | 许可 |
|---|---|---|---|---|
| **upstream-6.12** | `nakixii/memcomp` | commit `27b3b92`（tag `memcomp-v1-rfc`），基线 6.12.23，16 个补丁 / 51897 行 / 134 文件 | **语义基准**：memcomp 应该有什么功能 | GPL-2.0 + CC-BY-4.0（文档） |
| **port-6.1** | `ltcdz5/memcomp` 分支 `port/6.1-sm8650` | commit `5e3c8c5`（tag `port-6.1-r90`），基线 6.1.157 | **换名/换语义的参考解**：没有 `set_ptes()`、没有 `folio->swap` 时怎么活；也是"主动回收 + 异步 + zsmalloc 直写"的唯一来源 | GPL-2.0 |
| **overlay-6.6** | `walunt236/oppo_oplus_realme_sm8750` 分支 `memcomp-6.6` | commit `aec6b9a`，`other_patch/memcomp/memcomp-overlay.tar.gz`，52 文件 / 2.0MB，自称基线 6.6.143 | **本次回移的直接基准**（补丁骨架由它派生） | GPL-2.0 |
| **ours** | `3aTup0k/android_kernel_qcom_sm8750` 分支 `lineage-23.2` | commit `aa8de852`，Makefile 6.6.144，KMI android15-8 | 移植目标；**本仓库默认底座** | GPL-2.0 |

取回方式、许可、删掉了什么（293MB 的 gt5pro 源码包、`lib/lz4/lz4hc.c`）都记在
`artifacts/recon/memcomp/SOURCES.md`，可重跑脚本也在那里。

### 3.1 三个版本的功能覆盖

| 能力 | upstream-6.12 | port-6.1 | overlay-6.6 |
|---|---|---|---|
| anon 页换出/换入（核心） | ✅ | ✅ | ✅ |
| shmem/tmpfs 支持 | ✅ | ✅（仅 order-0） | ✅（QEMU 400MB 验证过） |
| 异步压缩 | ✅ | ✅（私有 workqueue + 同步 crypto_comp） | ✅（`MEMCOMP_ASYNC_PAGES=32`，用 `crypto_alloc_acomp`） |
| 主动回收（proactive） | ✅ | ✅（r91 加 `MEMCOMP_RECLAIM_PROACTIVE`） | ❌ 只有 DIRECT/KSWAPD 两个来源 |
| zsmalloc 直接写入（跨页对象免 map） | ✅ | ✅（r95 `zs_obj_write()`） | ❌ 仍用 `zs_map_object()` |
| swapoff 安全路径 | ✅（`swapoff.h`/`swapoff_walk.h`） | ✅ | ❌ 无 `swapoff.h` |
| workingset 老化 | ✅（`workingset_load/store.h`） | ✅ | ❌ |
| 真实回写 | ✅（`writeback*.h`） | ✅ | **✅ 冷页回写/读回/swapoff（本分支 0018，S1；无自动压力触发）**，见 §13 |
| zsmalloc 碎片整理/回收 | ✅（`defrag.h`/`drain.h`） | ✅ | ❌ |
| KUnit / selftests | ✅ 完整 | ✅（44 pass / 2 skip） | 只有 `mm/memcomp/tests/{format,zero}_test.c` |

**【源码已核实】**：overlay 只有 27 个头文件（缺 `defrag/drain/swapoff/swapoff_walk/
workingset_load/workingset_store/writeback/writeback_batch`），`mm/memcomp.c` 4061 行里
`memcomp_writeback_zs_reclaimed`、`memcomp_writeback_lock` 仍是未使用的残留符号。

**【2026-12-10 更新】**：本分支 `feat/memcomp-wb` 已把 `writeback.h`、`writeback_batch.h`、
`drain.h`、`swapoff.h`、`swapoff_walk.h` 五个头文件按 6.6 形态移植进来（补丁 0018），
overlay 的头文件数变成 32，`MC16_SWAPPED` 状态第一次有真正的生产者与消费者。
仍未移植的是 `defrag.h`、`workingset_*.h` 以及 6.12 的 feedback/gate/budget 控制器
与 kswapd 侧高压判定（详见 §13.5）。

**这意味着**：overlay 是"能跑通 happy path 的精简版"，不是 6.12 的等价移植。
它的价值是**证明 6.6 的接口够用**，而不是"拿来就能当产品"。

---

## 4. overlay-6.6 与本仓库 6.6.144 的三方对比

### 4.1 差异总量

以 `ours` 为 ours、`overlay-6.6` 为 theirs 做逐文件对比 **【源码已核实】**：
**18 个文件重叠，合计 +1006 / −110 行**（原始 diff 见 `artifacts/recon/memcomp/vendor-vs-overlay.diff`）。

| 文件 | overlay 相对我们 6.6.144 | 性质 |
|---|---|---|
| `mm/vmscan.c` | +364 / −6 | memcomp 主战场（换出前压缩、MGLRU 交互、失败计数） |
| `mm/shmem.c` | +142 / −5 | shmem 换出；删除行是我们树上的 `MEMFD_ASHMEM_SHIM` ioctl 钩子 |
| `mm/Kconfig` | +59 / −10 | MEMCOMP 条目；删除行是我们树上的 `MEMFD_ASHMEM_SHIM` 条目 |
| `mm/mincore.c` | +94 / 0 | token 驻留查询（新增 `mincore` 语义） |
| `mm/userfaultfd.c` | +92 / −2 | `UFFDIO_MOVE` 搬运 memcomp entry（`move_memcomp_pte`） |
| `mm/internal.h` | +76 / 0 | `swap_pte_batch()` 之类内部辅助 |
| `mm/memory.c` | +37 / −13 | 缺页/`copy_pte_range` 对 memcomp entry 的处理 |
| `mm/rmap.c` | +42 / −2 | rmap 断言与 memcomp entry 共存 |
| `mm/huge_memory.c` | +23 / 0 | 大 folio 路径（未启用，见下） |
| `fs/proc/task_mmu.c` | +18 / −69 | memcomp 的 18 行；删除行全是 SUSFS（`SUS_KSTAT/SUS_MAP/OPEN_REDIRECT`） |
| `include/linux/swapops.h` | +19 / 0 | `is_memcomp_entry()` 等判定 |
| `include/linux/swap.h` | +10 / −2 | `SWP_MEMCOMP` 类型号、`MAX_SWAPFILES` 减一 |
| `mm/swapfile.c` | +11 / 0 | `swap_free` 路径的守卫（见 §5） |
| `mm/madvise.c` | +9 / −1 | `MADV_PAGEOUT` 批量换出 memcomp entry |
| `mm/swap_state.c` / `mm/migrate.c` / `mm/Makefile` | +5 / +4 / +3 | 小改 |
| `mm/hmm.c`、`mm/memcontrol.c` | **0** | 无需改动 |

### 4.2 那 110 行"删除"到底是什么

**没有一行是 memcomp 逻辑**——全是"overlay 的基线没有我们树上的东西"：
**【源码已核实】**

1. **SUSFS 集成**：`fs/proc/task_mmu.c` 的 69 行、`mm/memory.c` 的 SUSFS GUP 块
   （这正是 `docs/MEMCOMP.md` 把"SUSFS 结构体字段缺失"列为编译错误的原因：
   报错的是 overlay 那一侧，因为 overlay 的基线没有 SUSFS）。
2. **`MEMFD_ASHMEM_SHIM`**：`mm/Kconfig` 的条目 + `mm/shmem.c` 的 ioctl 钩子
   （本仓库的兼容特性，厂商树已经自带）。
3. **6.6.144 自己的 MGLRU 尾部逻辑**：`mm/vmscan.c` 里
   "scrape out the remaining pages of a deleted memcg" 那段、
   `min_seq[!can_swap] + MIN_NR_GENS < max_seq`、`!success && mem_cgroup_online(memcg)
   && lruvec_is_sizable`——这是厂商 6.6.144 的写法，overlay 的基线是另一种上游写法。
4. **零散 6.6.144 特有行**：`mm/userfaultfd.c` 的 `UFFDIO_MOVE` 源页检查
   （我们用 `vm_normal_folio` + `PageAnonExclusive(&folio->page)`，overlay 用老的
   `vm_normal_page` + `page_folio`）、`mm/rmap.c` 的 `folio_test_swapcache`、
   `include/linux/swap.h` 的 `SWP_DEVICE_NUM` 等。

结论：**这 110 行必须保留我们这一侧**，合并策略就是"取 overlay 的新增/改写，
保留我们的删除项"。这一步已经用脚本做了，见 §6.2。

### 4.3 各文件的合并判定（已执行）

`artifacts/recon/memcomp/merge.py` 按 opcode 分类处理（insert/delete/replace）：

| 策略 | 文件 | 理由 |
|---|---|---|
| `insert` → 取 overlay | `include/linux/swapops.h`、`mm/Makefile`、`mm/huge_memory.c`、`mm/internal.h`、`mm/mincore.c`、`mm/migrate.c`、`mm/swap_state.c`、`mm/swapfile.c` | 纯新增，无冲突 |
| `delete` → 保留我们 | 全部 | 删的是 SUSFS/ashmem/6.6.144 代码 |
| `replace` → 取 overlay | `mm/madvise.c`、`mm/memory.c`、`mm/rmap.c`、`include/linux/swap.h` | 改写区域全是 memcomp 逻辑 |
| `replace` → 保留我们 | `mm/userfaultfd.c`、`mm/vmscan.c` | 各自有一处基线漂移（UFFDIO_MOVE 源页检查 / MGLRU 尾部），不是 memcomp 逻辑 |

合并后校验（全部通过）**【源码已核实】**：

- 非 replace 文件里，我们树的每一行都还在（零丢失）；
- 10 个文件的 `trace_android_*` 调用次数：ours == overlay == merged；
- `fs/proc/task_mmu.c` 41 处 SUSFS 引用、`mm/memory.c` 6 处 SUSFS 引用都在；
- `mm/Kconfig` 仍有 `config MEMFD_ASHMEM_SHIM`，`mm/shmem.c` 仍有
  `memfd_ashmem_shim_ioctl`；
- 合并结果与 overlay 的差异 = 那 110 行 + 3 行，可逐条解释。

---

## 5. API 对照表：6.12 用法 → 6.6.144 现状

判定口径：**能直接用**＝6.6.144 里存在且语义一致；**需小改**＝存在但签名/语义有差；
**需替换**＝不存在或形态不同，6.6 侧另有做法。证据行号均来自 `vendor66-raw/` 快照。

| # | 能力 | 6.12 里的用法 | 6.6.144 现状 | 判定 | 处理 |
|---|---|---|---|---|---|
| 1 | folio 的 swap 句柄 | `folio->swap`（独立成员） | `union { void *private; swp_entry_t swap; }`，`include/linux/mm_types.h:340` | 能直接用 | 本树已有；6.1 侧才需要 compat 层用 `private` 顶替 |
| 2 | 批量装 PTE | `set_ptes(mm, addr, ptes, pfn, nr)` | `include/linux/pgtable.h:261` | 能直接用 | overlay `mm/memcomp/fault.h` 已用 |
| 3 | 批量清 PTE | `clear_not_present_full_ptes(mm, addr, ptes, nr, full)` | `include/linux/pgtable.h:766` | 能直接用 | overlay `mm/madvise.c` 已用 |
| 4 | swap entry → PTE 批量 | `swap_pte_batch()` | `mm/internal.h:267` | 能直接用 | |
| 5 | swap 缓存 | `swap_cache_get_folio()` / `__read_swap_cache_async()` | `mm/swap.h:42` / `:51` | 能直接用 | 名字未变（6.12 的 `swap_cache_*` 重构在 6.6 不存在，overlay 也没用） |
| 6 | 判断"这是不是 swapcache 页" | `folio_test_swapcache()` | 存在 | 能直接用 | overlay `mm/memcomp.c:2641`、`anon_folio.h:34` |
| 7 | 大页临时映射 | `kmap_local_folio(folio, 0)` | `include/linux/highmem.h:99` | 能直接用 | overlay 用它一次性读 `nr_pages*PAGE_SIZE` |
| 8 | shrinker 注册 | `shrinker_alloc()` + `shrinker_register()`（6.12 动态分配） | `register_shrinker(shrinker, fmt, ...)`（6.6 静态结构） | **需替换** | overlay 已经是 6.6 形态：`mm/memcomp.c:3267` `register_shrinker(memcomp_meta_shrinker, "memcomp-meta")` |
| 9 | zsmalloc 分配/映射 | `zs_malloc` / `zs_map_object` / `zs_obj_write`（6.12 直写） | `zs_malloc` / `zs_map_object` / `zs_free` 有；**`zs_obj_write()` 没有**（那是 ltcdz r95 自加） | **需替换** | 先用 `zs_map_object` 路径（功能正确，跨页对象多一次 per-CPU map，性能略差）；直写作为阶段 D 优化 |
| 10 | 压缩后端 | `crypto_alloc_acomp()`（异步 zstd） | 同步：`crypto_alloc_comp()` ✓（`crypto/zstd.c:236` 注册了 `crypto_comp`）；异步：**`crypto/zstd.c` 只注册 scomp，没有 acomp** | **需替换/需验证** | overlay 同步路径用 `crypto_alloc_comp`（`mm/memcomp.c:3185/3241`），本树可用；异步池用 `crypto_alloc_acomp`（`:3057`），失败时**静默降级为纯同步**（已核实错误路径）。⇒ 本树预期"异步不启用" **【推断】待构建后看 dmesg** |
| 11 | memcg 记账 | `mem_cgroup_charge()` / `mem_cgroup_swapin_charge_folio()` | `include/linux/memcontrol.h:703/706` | 能直接用 | overlay `fault.h:115`、`zero_load.h:24` |
| 12 | 等待锁住的 folio | `folio_put_wait_locked()` | **无** | **需替换** | overlay 没用它（6.1 侧才需要，并为此在 6.1 的 `mm/filemap.c` 导出）⇒ 我们也不用 |
| 13 | 锁 VMA 读 | `vma_start_read()` | `include/linux/mm.h:671` | 能直接用 | overlay `mm/memory.c` 在 `FAULT_FLAG_VMA_LOCK` 下用 |
| 14 | rmap 记账 | `folio_add_anon_rmap_ptes()` / `folio_add_file_rmap_ptes()` / `RMAP_LEVEL_PTE` | 本树已有（大 folio rmap 回移，`mm/rmap.c` 里 `trace_android_vh_folio_add_file_rmap` 等 hook 在位） | 能直接用 | 说明本树 rmap 比 6.6 mainline 新，overlay 正好对得上 |
| 15 | swap 设备查找 | `get_swap_device()` / `swap_info_get()` | 存在 | 需规避 | memcomp 的 entry **不是设备 swap**，overlay 在 `mm/swapfile.c` 加了 2 处 `is_memcomp_entry()` 守卫（`+11 行`），确保 `_swap_info_get()` 永远看不到 `SWP_MEMCOMP` |
| 16 | swap entry 类型号 | 6.12 用独立 `SWP_*` 保留区 | `MAX_SWAPFILES` 里扣一个给 `SWP_MEMCOMP`（`include/linux/swap.h` `+10/−2`） | **需替换（形态不同）** | 和 6.1 移植同思路：**不新增 `swap_info_struct` 字段**，避免导出 CRC 漂移 |

### 5.1 差异计数

- 阻断级（不存在且无替代）：**0**
- 需替换（形态/API 不同）：**3** —— shrinker 注册（#8）、zsmalloc 直写（#9）、压缩后端异步（#10）
- 需小改/需规避：**3** —— swap 设备守卫（#15）、swap entry 类型号（#16）、`folio_put_wait_locked`（#12）
- 能直接用：**10**

**这就是"API 差异数量 = 6 处（3 替换 + 3 微调），阻断 0 处"的出处。**

### 5.2 关键机制的源码细节（写补丁/评审时要对着看）

- **swap entry 编码**：`SWP_MEMCOMP_NUM = 1`，`SWP_MEMCOMP` 排在
  `MAX_SWAPFILES + SWP_HWPOISON_NUM + SWP_MIGRATION_NUM + SWP_DEVICE_NUM`，
  同时 `MAX_SWAPFILES` 减 1、`SWP_PTE_MARKER` 加 1。**不往
  `struct swap_info_struct` 里加字段**——这是 6.1 移植踩过的坑：加字段会让
  无关导出符号（如 `__i2c_transfer`）的 CRC 漂移，OEM 模块直接加载失败。
- **token 宽度约束**：`mm/Kconfig` 的 help 明确写了，swp_offset 只有
  `BITS_PER_XA_VALUE(31) − MAX_SWAPFILES_SHIFT(5) = 26 bit`，所以 token 不能超过 64M；
  memcomp 用 u32 存句柄，超出范围时放弃压缩（回退 OOM/落盘路径）。
- **`mm/swapfile.c` 守卫**（`+11 行`）：`swap_free` 等路径里先判
  `is_memcomp_entry(entry)`，是则走 `memcomp_invalidate_nr(offset, nr_pages)` 并 return，
  绝不进 `_swap_info_get()`/`get_swap_device()`。
- **`mm/memory.c` 的 `-EBUSY`**：`copy_pte_range`/`copy_present_pte` 遇到
  memcomp entry 时返回 `-EBUSY`（而不是 `-EIO`），避免 `add_swap_count_continuation`
  无限重试；`do_swap_page` 里走 `memcomp_load(vmf, NULL)`，
  `FAULT_FLAG_VMA_LOCK` 时先 `vma_end_read()` 再 `VM_FAULT_RETRY`。
- **`mm/vmscan.c` 的接入点**：`get_nr_to_scan()` 里 `if (memcomp_available()) return true;`
  （约 overlay 第 651 行区块），换出前压缩、失败计数
  `memcomp_count_unmap_fail()` / `memcomp_finish_fail()`。
- **`mm/madvise.c`**：`MADV_PAGEOUT` 遇到 memcomp entry 用
  `memcomp_pte_batch()` + `memcomp_invalidate_nr()` + `clear_not_present_full_ptes()`。
- **`mm/userfaultfd.c`**：`move_memcomp_pte()`（overlay `:1205`）与 entry 处理
  （`:1276–1479`），配合 `UFFDIO_MOVE`；这是 walunt 反复回滚后剩下的最小方案。

---

## 6. 补丁拆分与落地

### 6.1 六个补丁（已在 `patches/memcomp/`，git apply 验证通过）

| 补丁 | 内容 | 行数 | 覆盖文件 |
|---|---|---|---|
| `0001-mm-memcomp-add-the-in-memory-compression-core.patch` | 核心：`mm/memcomp.c`(4061) + `include/linux/memcomp.h`(452) + `mm/memcomp_rmap.h`(139) + 27 个头文件 + 2 个测试 + Kconfig/Makefile | +9481 | 32 个新文件 + `mm/Kconfig` + `mm/Makefile` |
| `0002-swap-encode-a-memcomp-swap-entry.patch` | swap entry 类型号、`is_memcomp_entry()`、swapfile 守卫、swap cache 小改、`internal.h` 辅助 | +136 / −2 | `include/linux/swap.h`、`swapops.h`、`mm/internal.h`、`mm/swapfile.c`、`mm/swap_state.c` |
| `0003-mm-vmscan-compress-folios-before-swapout.patch` | vmscan 接入（压缩、失败计数、MGLRU 交互） | +382 | `mm/vmscan.c` |
| `0004-mm-fault-and-rmap-support-for-memcomp-entries.patch` | 缺页/`copy_pte_range`/rmap/大 folio/迁移 | +113 / −3 | `mm/memory.c`、`mm/rmap.c`、`mm/migrate.c`、`mm/huge_memory.c` |
| `0005-shmem-and-mincore-support-memcomp-pageout.patch` | shmem 换出 + mincore 驻留查询 + `MADV_PAGEOUT` | +272 / −1 | `mm/shmem.c`、`mm/mincore.c`、`mm/madvise.c` |
| `0006-userfaultfd-move-memcomp-entries.patch` | `UFFDIO_MOVE` 搬运 memcomp entry + `/proc/pid/pagemap` 呈现 | +115 | `mm/userfaultfd.c`、`fs/proc/task_mmu.c` |
| **合计** | | **+10499 / −6** | 17 改 + 32 增 = 49 文件 |

新增文件里 **`lib/lz4/lz4hc.c` 被排除**：它是 walunt 的 LZ4 1.10 补丁集，不是 memcomp
（memcomp 默认压缩器是 zstd），且我们树 `lib/lz4/` 本来没有这个文件。
`mm/hmm.c` 与 `mm/memcontrol.c` 与 overlay 完全相同，无需进补丁。

### 6.1b 后续补丁（0007–0016，2026-12-10/11）

首版 0001–0006 是「能跑」的最小闭环；与上游 `nakixii/memcomp` 逐函数对照后
（`artifacts/recon/memcomp-parity.md`，11 项 ACCIDENTAL-DROP），又补了 10 个补丁：

| 补丁 | 修的什么 | 依据 / 证据 | 状态 |
|---|---|---|---|
| `0007` incompressible 回退 | 不可压缩页永不回退 zram0，形成回收活锁（真机 zram0 只用 69 MiB、UMMS 卡 zstd） | 上游 v1-0003 守卫；QEMU 前后对照 `zram_orig` 577 KiB vs 4 MB | 已合 main（`91d0417`） |
| `0008` zap COW 守卫 | `even_cows=false` 路径（tmpfs punch、O_DIRECT 覆盖）丢 COW 私有页 | QEMU 两臂：`PUNCHED_MISMATCH=512` → `0`（`48501075723`/`48501095297`） | 已合 main |
| `0009` MGLRU aging | `can_age_anon_pages()` 不认 memcomp 页，MGLRU 下不老化 | 上游 v1-0003 一行；编译 + 语义 | 已合 main |
| `0010` migration hook | 缺 `memcomp_migrate_folio()` 接线，压缩页被 compaction 迁移后丢 `folio->swap`、留下悬空 owner | `memcmp-parity` A5 可达性分析；QEMU 有/无 0010 两臂均 0 mismatch（防御性） | 已合 main |
| `0011` release_folio | `mapping == NULL` 时不释放 memcomp folio，直接回收失败 | QEMU 三臂：跳过 0011 时 `anon_finish_fail` 100%、evictions ×2.08 | 已合 main（`1cd6afb`） |
| `0012` 脏 swapcache 重压缩 | 脏页在 swapcache 里被跳过，stored=0、白落 zram | QEMU 三臂：跳过 0012 时 `stored_delta=0 pswpout_delta=499` | 已合 main |
| `0013` shmem retry（A10） | `shmem_writepage()` 换出失败后不重试 memcomp，memcomp-only 下无限 redirty | 上游 v1-0006 两处 retry；静态重建 + 脚本 gate | 分支 `fix/memcomp-remaining-parity@59d486b`，CI `48701590510` ✅ |
| `0014` UFFD 独占性（A7） | `move_pages_ptes()` 只查 head 的 `PageAnonExclusive`，PTE-mapped 大 folio 误报 `-EBUSY` | 上游 v1-0001 page 粒度检查 | 同上 |
| `0015` precheck（A9） | ctx 满时 reserve→rollback 空转 | 上游 v1-0003 precheck（行为等价） | 同上 |
| `0016` hmm fault（A11） | `hmm_vma_handle_pte()` 未把 memcomp entry 当 fault | 上游 v1-0003 3 行；`CONFIG_HMM_MIRROR` 未开，属 latent | 同上 |

注：`patches/vendor/0012`（arm64 `memcmp.S` 未保护 NEON）是**另一个系列**的编号，
与这里的 `patches/memcomp/0012` 无关，详见 `docs/STATUS.md` §5 与热重启报告附录 H。

### 6.2 补丁是怎么来的（可复现）

```bash
cd artifacts/recon/memcomp
./fetch_vendor66.sh     # 抓 6.6.144 厂商树的 50 个相关文件
python merge.py         # vendor66-raw + walunt/overlay -> merged/（三方合并）
python gen_patches.py   # merged/ vs vendor66-raw/ -> ../../patches/memcomp/*.patch
```

`gen_patches.py` 用 `difflib.unified_diff`（注意：MSYS 的 GNU `diff --label`
会生成 `@@ -1,3 +408,11 @@` 这类坏的 hunk 头，不要用它生成 git 补丁）。
新文件用 `--- /dev/null` 头，`git apply` 能自动建 `mm/memcomp/tests/` 目录；
**`patch -p1` 不能建多级新目录**，所以 `scripts/35_apply_memcomp.sh` 优先用 `git apply`，
非 git 树才 `mkdir -p` + `patch`。

**已验证的只有"能干净应用"**：在 `vendor66-raw/` 这份 6.6.144 快照上
（当作内核树根）`git apply --check` + `git apply`，6/6 全部成功，17 个文件被改、
49 个文件到位；`scripts/35_apply_memcomp.sh` 也在同一份重建树上端到端跑通
（6 个补丁全部应用 + 7 项 sanity 检查全过，21 个路径发生变化）。
**没有编译，也没有在任何完整内核树上试过。**

### 6.3 落地顺序与依赖

```
20_apply_sukisu_susfs.sh   # root + SUSFS 先落，memcomp 的 task_mmu/memory.c 要在它之后合并
35_apply_memcomp.sh        # 本阶段新增（要求 USE_LZ4KD=false）
40_apply_patches.sh        # 0001 CRC 跳过 / 0002 zstd 负等级 / 0003 WSF；均不碰 mm/，顺序不敏感
50_config.sh               # 追加 config/vendor-memcomp.config，并做互斥闸门
60_build.sh
```

为什么 35 要在 20 之后：memcomp 的 `fs/proc/task_mmu.c`、`mm/memory.c` 改动与
SUSFS 的改动在同一批文件里，先有 SUSFS 再叠 memcomp，补丁上下文才稳定。
为什么 40 可以后置：0001（`kernel/module/version.c`）、0002（`crypto/zstd.c`）、
0003（`drivers/misc/`）、vendor 的 0008/0009（`drivers/kernelsu/`）与 memcomp
的文件集合**零交集** **【源码已核实】**。

### 6.4 `docs/MEMCOMP.md` 里那 22 个编译错误，我们预计剩几个

【推断】按源码比对，ACK 上的 3 类错误在厂商树上分别变成：

1. **`trace_android_vh_*` 未声明（7 处）** → 不复现。厂商树有全部 hook，
   而且 overlay 新增代码里**没有**新调用 hook（hook 计数 ours==overlay==merged）。
2. **SUSFS 字段缺失** → 不复现。合并后 SUSFS 代码完整保留。
3. **其余（合 15 处）** → 主要是 `mm/Kconfig` 依赖、`mm/memcomp/*` 头文件顺序、
   `crypto_alloc_acomp` 的 `CRYPTO_NOLOAD` 之类，都属"配置/声明级"。

**保守估计首次编译仍会有 5～15 个错误**（`-Werror`、`ZSMALLOC_CHAIN_SIZE=16`
导致的 `BUILD_BUG_ON`、`memcomp_meta_shrinker` 结构初始化、`crash` 在
`CONFIG_MEMCOMP` 之外的声明可见性等）。这些是**编译期问题、不是设计问题**，
按 0.5h/个估，2～3 人日足够。**这是推断，必须靠 CI 证实。**

---

## 7. 配置与 KMI

### 7.1 `config/vendor-memcomp.config`（本分支新增）

```
CONFIG_SWAP=y
CONFIG_MEMCOMP=y
CONFIG_MEMCOMP_DEFAULT_COMPRESSOR="zstd"
CONFIG_ZSMALLOC=y + CONFIG_ZSMALLOC_STAT=y + CONFIG_ZSMALLOC_CHAIN_SIZE=16
CONFIG_ZPOOL=y / CONFIG_CRYPTO_ACOMP=y / CONFIG_CRYPTO_ZSTD=y
CONFIG_ZSTD_COMPRESS=y / CONFIG_ZSTD_DECOMPRESS=y / CONFIG_XXHASH=y
CONFIG_MEMCG=y / CONFIG_PSI=y / CONFIG_LRU_GEN=y / CONFIG_LRU_GEN_ENABLED=y
# CONFIG_ZRAM is not set（连带 ZRAM_WRITEBACK / ZRAM_MULTI_COMP / ZRAM_DEF_COMP_LZ4KD）
# CONFIG_ZSWAP is not set
# CONFIG_CRYPTO_LZ4KD is not set
```

要点：

- **`ZSMALLOC_CHAIN_SIZE=16` 是必须的**。厂商 `mm/Kconfig:222` 的默认值是 **8**
  （range 4..16），memcomp 用 u32 存句柄，8 不够。
- `LRU_GEN=y` + `LRU_GEN_ENABLED=y`、`MEMCG=y`、`PSI=y` 在本仓库的
  `config/dada.config` 里已有（ACK 底座），厂商底座由 `gki_defconfig` 提供，
  但片段里显式再写一遍，避免"换底座就丢"。
- zram 及其依赖的 4 个 `# ... is not set` 是有意为之：`50_config.sh` 只会从
  `gki_defconfig` 里剥掉**片段里出现过的符号**，只写 `# CONFIG_ZRAM is not set`
  而留着 `CONFIG_ZRAM_WRITEBACK=y` 会让 kconfig 报"依赖不满足"的警告并静默丢符号。

### 7.2 互斥闸门（两处，硬失败而不是警告）

- `scripts/50_config.sh`：`MEMCOMP=true` 且（`USE_LZ4KD=true` 或
  `VENDOR_ZRAM_BUILTIN=true`）→ `die`；`MEMCOMP=true` 且非厂商底座 → `die`。
- `scripts/35_apply_memcomp.sh`：同样的判断再拦一次（防止有人跳过 50 只跑 35）。

`CONFIG_MEMCOMP` 的 Kconfig 依赖是 `MMU && 64BIT && CRYPTO && SWAP && ZRAM=n && !ZSWAP`
（overlay `mm/Kconfig` 原文），所以我们显式关 zram 是"配合约束"，不是"额外发明"。

### 7.3 KMI / CRC 影响（这是本方案最值钱的地方）

| 担心 | 结论 | 依据 |
|---|---|---|
| 会不会改导出结构体布局？ | **不会。** 补丁不碰 `struct page`/`folio`/`mm_struct`/`swap_info_struct`/`mem_cgroup`；`include/linux/swap.h` 只加宏 | **【源码已核实】** |
| 会不会像 6.1 那样踩 CRC 漂移？ | **不会。** 6.1 移植加过 `swap_info_struct` 字段，导致 `__i2c_transfer` 之类无关符号 CRC 变化，只好改用 `swap_memcomp_maps[]` 数组；6.6 overlay 从一开始就用"类型号 + 宏"，没有加字段 | **【源码已核实】** |
| `MAX_SWAPFILES` 32→31 有影响吗？ | 宏值变化，**不产生导出符号**；`SWP_MEMCOMP` 不占 `swp_entry_t` 的 type 之外的全局状态 | **【推断】** |
| 关掉 zram/lz4kd 会缺 OEM 模块符号吗？ | **不会。** `config/vendor-symbols.txt`（22 行）与 `config/oem-module-symbols.txt`（1853 行）里**没有任何** zram/zsmalloc/lz4kd/memcomp 相关符号 | **【源码已核实】** |
| memcomp 会不会变成新模块？ | **不会。** `CONFIG_MEMCOMP` 是 bool（`=y` 内建），不产生 `.ko`、不新增模块 CRC | **【源码已核实】** |
| 唯一真风险 | 如果将来改 `memcomp` 为模块或加字段，CRC 立刻漂移——评审时要守住"bool + 不加结构体字段"两条线 | **【推断】** |

### 7.4 `CONFIG_SWAP=y` 与"没有 swap 设备"不矛盾

memcomp 需要 swap 子系统的**记账与 entry 编码基础设施**（`swp_entry_t`、
`swap_info[]` 的保留类型、`swp_offset`），但**不需要任何活动的 swap 设备**。
本树 `gki_defconfig` 本来就开了 `CONFIG_SWAP`，所以 §7.1 只显式写一遍防丢。

---

## 8. 风险清单

| # | 风险 | 影响 | 概率 | 缓解 |
|---|---|---|---|---|
| R1 | **没有 writeback**：zram 能把压缩页写回闪存，memcomp 不能 | 内存极端紧张时只能 OOM，**这是与 zram 的架构性差距** | 必然 | 明确"memcomp 机型不承诺低内存救急能力"；或在阶段 D 评估把 6.12 的 writeback 补进来（成本最高，+5～8 人日） |
| R2 | **没有 swapoff 安全路径** | `swapon`/`swapoff` 与 memcomp entry 的交互未定义；我们不开 swap 设备时可规避 | 低（只要不 swapon/swapoff） | 文档 + `70_verify.sh` 断言"无活动 swap 设备"；`swapoff` 场景标记不支持 |
| R3 | **没有 workingset 老化** | 冷热判断退化为 LRU，长跑可能抖动（反复压缩/解压同一批页） | 中 | 真机长跑观察 `pgmajfault`、`pswpin/pswpout`、CPU；阶段 D 可回移 `workingset_*.h` |
| R4 | **没有 defrag/drain** | zsmalloc 碎片随时间上升，压缩率与延迟劣化 | 中 | 观察 `/sys/kernel/debug/zsmalloc/*` 的 `%almost_empty`；阶段 D 优化 |
| R5 | **async 很可能不启用**（本树无 zstd acomp 驱动） | 换出延迟全压在同步路径上，MGLRU 扫描变慢 | 高 **【推断】** | 构建后看 dmesg 有没有 `async compression through ...`；没有就认账"同步版"，或给 zstd 加 acomp 包装（+2～3 人日） |
| R6 | **zsmalloc 无直写** | 跨页对象每次 map/unmap，per-CPU 缓冲争用 | 中 | 阶段 D 用 ltcdz r95 的 `zs_obj_write()` 补（+2 人日，需改 `mm/zsmalloc.c`） |
| R7 | 厂商 hook 被覆盖 | 厂商 MM 行为改变，可能影响 OEM 模块/功耗 | 低（计数一致） | 合并脚本已校验 hook 计数；评审时逐条看新增行里没有 hook 调用 |
| R8 | 大 folio/THP 路径未生效 | memcomp 只对 order-0 有效；THP 页走原路径 | 已知 | walunt QEMU 里 `MEMCOMP_MAX_COMPRESS_PAGES=16`（64KB）< 2MB PMD，本来就压不了 PMD；**不要**把"支持 THP 压缩"写进预期 |
| R9 | 上游无真机数据 | 所有 6.6 结论都只是 QEMU | 必然 | 一切以我们自己的真机 A/B 为准；阶段 C 前不写"性能收益"结论 |
| R10 | 测量方法 | 阶段零的"p99 4.8×"无法复核，容易误导决策 | 高 | 阶段 C 先固定测量口径（见 §9.3），再做结论 |
| R11 | SUSFS + memcomp + memfd-ashmem 三方同文件 | 合并顺序错就冲突 | 低 | 固定顺序 20→35→40；补丁上下文已按"厂商 6.6.144 + SUSFS"生成 |
| R12 | **回写只有显式触发**（`memcomp.wb_type=` + 写 sysfs），没有 vmscan/kswapd 高压判定与 feedback 控制器 | 内存压力上来时不会自动把冷页挪到 swap 设备，R1 的 OOM 风险只被**收窄**而未消除；与 zram writeback 的自动行为不同 | 必然（S1 范围内） | 上层可按需触发（sysfs N）；S2 与控制器一起接 vmscan 判定；文档不承诺"自动救急" |
| R13 | **swapfile 生命周期**：`/data` swapfile 由 `extm_file` 创建/重建，f2fs 必须 `creat → F2FS_IOC_SET_PIN_FILE → fallocate`（先 fallocate 会 EFBIG），未 pin 时 swapon 触发 `f2fs_migrate_blocks`（452ms/168 extent） | 重建 swapfile 时若未先 `swapoff`，旧 slot 里的 SWAPPED 条目会指向已释放的 swap 设备（读回 -EIO） | 中 | 组件层必须"先 swapoff 再重建"；真机脚本骨架已写进 `docs/MEMCOMP-WRITEBACK-PLAN.md` §1.1 |
| R14 | ~~写失败路径未做错误注入~~ **已关闭**：`blkdebug` 全量 EIO 注入（run 48407786314）证明失败批全部 `revert` 回 zsmalloc、`settled 0`、`pool 0`、4096 页逐字节完好、无 oops | 已用 QEMU 用例覆盖 | 低 | 已完成（§13.4.1） |
| R15 | **packed 邻居页长期驻留 swap cache**：`keep_cached` 在 slot 仍有 >2 个引用时把页留在 swap cache | 回写后内存里仍保有这些页，`pool_bytes_freed` 之外的净收益被部分抵消；长跑可能看到 `NR_SWAPCACHE` 上升 | 中 | 观察 `/proc/meminfo` 的 `SwapCached`；必要时收紧 `keep_cached` 条件或加周期性清理 |

---

## 9. 验证计划

### 9.1 阶段 A：能编译（目标 2～3 人日）

```bash
export KERNEL_SOURCE=vendor
./scripts/00_fetch_kernel.sh          # 厂商 6.6.144，KMI android15-8
./scripts/10_toolchain.sh
./scripts/20_apply_sukisu_susfs.sh    # SUSFS 先落
MEMCOMP=true USE_LZ4KD=false ./scripts/35_apply_memcomp.sh
./scripts/40_apply_patches.sh
MEMCOMP=true USE_LZ4KD=false ./scripts/50_config.sh
./scripts/60_build.sh
```

验收标准：

- 6 个补丁 `git apply --check` 全过（**本阶段已达成**）；
- 构建零错误；`.config` 里 `CONFIG_MEMCOMP=y`、`CONFIG_ZRAM` 未设置、
  `CONFIG_ZSMALLOC_CHAIN_SIZE=16`、`CONFIG_ZSWAP` 未设置；
- `System.map` 有 `memcomp_*` 符号；`drivers/block/zram/` 没有编进 `vmlinux`；
- `scripts/70_verify.sh` 原有用例不回归（SUSFS/KPM/lz4kd 关掉后对应跳过）。

CI 上要做的改动（约 0.5 人日）：`.github/workflows/Build_Kernel.yml` 增加
`memcomp: true` 输入，与 `use_lz4kd` 互斥校验，产物名带 `-memcomp`。

### 9.2 阶段 B：能启动 + 基本功能（目标 2～3 人日）

- 刷机后 `adb shell dmesg | grep -i memcomp`：注册成功、压缩器名称、是否 async；
- `ls /sys/kernel/mm/memcomp/`（overlay 的 stats 接口）能读，`available=1`；
- 功能冒烟（按 walunt 的 selftest 思路）：
  1. `memhog` 分配 1.4GB 不出 OOM（对照基线应 OOM）；
  2. 256MB 匿名页 `MADV_PAGEOUT` 后能正常换回（数据完整性）；
  3. `mincore` 对 memcomp 页返回驻留（新语义）；
  4. `fork()` 后父子写时复制不炸（`copy_pte_range` 的 `-EBUSY` 路径）；
  5. shmem 400MB 测试不 panic；
  6. `UFFDIO_MOVE`（ART MarkCompact 场景）不报 `Bad address`；
- **专项**：不 swapon/swapoff（R2），观测 `/proc/vmstat` 的
  `pswpin/pswpout` 应为 0、`pgmajfault` 正常增长。

### 9.3 阶段 C：真机性能 A/B（目标 3～5 人日）

对照组：当前 `zram+lz4kd` 主线产物（同版本、同 `LOCALVERSION` 之外一致）。
测量口径（固定下来再测，避免"p99 4.8×"那种无法复核的数据）：

1. **内存压力**：`memhog` 逐步加压到 2GB/4GB 落盘前，记录 OOM 触发点、可用内存、
   `MemAvailable` 曲线；
2. **换出/换入延迟**：自写 microbench 或 `mmap` + `MADV_PAGEOUT` + 重新读，
   取 p50/p95/p99，每档 N≥200 次；
3. **`memory.reclaim` 延迟**：cgroup v2 写 `memory.reclaim`，看返回时间与回收量；
4. **应用启动**：冷启动 20 次取 p50/p90（`am start -W`），比较微信/相机/浏览器；
5. **长跑**：8 小时混合负载，观测压缩率（`/sys/kernel/mm/memcomp/` 统计的
   压缩前/后字节）、zsmalloc 占用、CPU 时间（`top -H` 看 kswapd/kcompactd）；
6. **压力下的存活**：后台 30 应用 + 大游戏，看是否出现冻屏/被杀。

验收门槛（建议，非承诺）：p99 换出延迟不劣于 zram+lz4kd 的 1.2×，
且内存压力场景 OOM 点不早于 zram 路线。

### 9.4 阶段 D：功能补齐（10～15 人日，可选）

按性价比排序：① zstd acomp 包装让 async 真正生效（R5）；② `zs_obj_write()`
直写（R6）；③ `workingset_*.h` 老化（R3）；④ defrag/drain（R4）；
⑤ swapoff 安全路径（R2）；⑥ 真实 writeback（R1，最贵，且需要"往哪写"的产品决策）。

**【2026-12-10 更新】** ⑥ 已完成 S1：上游 0007 的回写按 6.6 形态移植（补丁 0018，
`memcomp.wb_type=` 定向到独立 swap 设备），QEMU 端到端通过（§13）；⑤ 的 swapoff
路径也随之接线（`try_to_unuse()` → `memcomp_swapoff()`），但仍缺 QEMU 用例与真机验证。
⑥ 剩下的部分（feedback/gate/budget 控制器、drain worker、defrag、vmscan 高压判定）
归入 S2，见 `docs/MEMCOMP-WRITEBACK-PLAN.md` §6。

---

## 10. 与 zram+lz4kd 路线对比

| 维度 | zram + lz4kd（现状） | memcomp（本方案） |
|---|---|---|
| 需要 swap 设备 | 需要（`swapon /dev/zram0`） | **不需要** |
| 压缩后端 | lz4kd（LZ4 系，快） | zstd（默认，压缩率高、慢）也可换 lz4/lz4hc |
| 存储 | zsmalloc（zram 内部） | zsmalloc（memcomp 直接用） |
| 缺页路径 | 块层 → 解压 → 映射，多层 | 直接解压 → 映射 PTE，少一层 |
| 内存极端紧张时的退路 | **writeback 到闪存** | **没有，只能 OOM** |
| 冷热老化（workingset） | swap 子系统自带 | **缺**（R3） |
| 碎片整理 | zsmalloc 自带 defrag | **缺**（R4） |
| 已有真机数据 | 我们主线长期使用 | **0**（上游只有 QEMU） |
| 配置复杂度 | 低（现有脚本全支持） | 高（互斥闸门、链长、Kconfig 依赖） |
| KMI/CRC 风险 | 已有产物验证过 | 源码级已规避，仍需编译验证 |

**性能预期（推断，不是结论）**：memcomp 省掉块层与一次数据拷贝，理论上
换出/换入延迟更低；但本树 async 很可能不启用、zstd 同步压缩比 lz4kd 慢，
**净收益方向不确定**。ltcdz 在 6.1 QEMU 上测到的 `memory.reclaim` 延迟
1.183s→0.939s（−20.6%）是"他自己的基线"，不能直接套到我们的骁龙 8 至尊上。

**关于阶段零的"p99 差 4.8×"**：该数据不可复核（§2 第 5 条），且它测的是
"有 swap 时的 p99"，而 memcomp 的设计前提正是"没有 swap"。引用它等于用
一个不满足前提的实验否定方案，**不能作为否决依据**。

---

## 11. 工作量预估

| 阶段 | 内容 | 人日 | 产出 |
|---|---|---|---|
| **阶段一（本次）** | 源码/接口/补丁骨架/文档 | 2（已完成） | 6 个补丁 + 本文 + 脚本/配置 |
| 阶段 A | 首次编译通过（修 5～15 个编译错误） | 2～3 | 可启动的 `Image` |
| 阶段 B | 启动 + 功能冒烟（§9.2 六项） | 2～3 | 功能结论：能用/不能用 |
| 阶段 C | 真机性能 A/B（§9.3） | 3～5 | 可决策的性能数据 |
| **小计（到能决策）** | | **7～11** | |
| 阶段 D | 功能补齐（async/直写/workingset/defrag/swapoff/writeback） | 10～15 | 可日常使用的版本 |
| **合计（到能发布）** | | **17～26** | |

不确定性主要来自阶段 A 的编译错误数与阶段 C 的真机行为，两者都必须靠 CI/真机
才能收敛——这也是为什么建议"先投 7～11 人日拿数据，再决定 D"。

---

## 12. 明确判断

**建议继续（有条件 Go），但只开到阶段 C 为止。**

支持继续的证据：

1. **接口层已通**：6.12 用例依赖的 API 在 6.6.144 里 **0 处阻断**（§5），
   `docs/MEMCOMP.md` 的"swap 新 API 是最大障碍"对**厂商树**不成立（§2 第 1 条）。
2. **合并已做完且可验证**：与厂商树的差异只有 110 行厂商私有代码，全部机械合并，
   10 个文件的厂商 hook 计数合并前后一致（§4.3）。
3. **补丁骨架已落地并验证可应用**：6 个补丁、+10499/−6 行、`git apply` 6/6 通过（§6）。
4. **KMI 风险已提前规避**：不加结构体字段、bool 内建、OEM 模块符号表无相关项（§7.3）。
5. **成本可控**：到"能决策"只要 7～11 人日，比从零重写一个 6.6 移植便宜得多。

不建议继续的部分（**明确否决**）：

- **不要**现在就把 memcomp 作为默认内存方案替换 zram+lz4kd：缺 writeback/workingset/
  defrag/swapoff 四层保护，且真机零数据（§3.1、§8）。
- **不要**把"6.12 全功能"当作阶段一～C 的目标：那是阶段 D，成本翻倍。
- **不要**用阶段零的"p99 4.8×"作为否决或支持依据：数据不可复核且前提不成立（§2 第 5 条）。

**Go/No-Go 检查点（阶段 C 结束）**：满足以下全部才继续投阶段 D，否则停：
① p99 换出/换入延迟不劣于 zram+lz4kd 的 1.2×；② 内存压力场景 OOM 点不早于 zram 路线；
③ 8 小时长跑无抖动性回归、无冻屏；④ 无 SUSFS/KMI 回归。

---

## 附录 A：文件级改动清单

**修改（17）**：`include/linux/swap.h`、`include/linux/swapops.h`、`mm/Kconfig`、
`mm/Makefile`、`mm/vmscan.c`、`mm/memory.c`、`mm/rmap.c`、`mm/madvise.c`、
`mm/shmem.c`、`mm/mincore.c`、`mm/migrate.c`、`mm/huge_memory.c`、`mm/internal.h`、
`mm/swapfile.c`、`mm/swap_state.c`、`mm/userfaultfd.c`、`fs/proc/task_mmu.c`。

**新增（32）**：`include/linux/memcomp.h`、`mm/memcomp.c`、`mm/memcomp_rmap.h`、
`mm/memcomp/{access,anon_folio,anon_store,api,cache_folio,cache_store,consumers,
fault,fault_alloc,fifo,folio,format,lifetime,load,migrate,mincore,owner,payload,
query,refs,resident,scan,span,storage,zero,zero_convert,zero_load}.h`（27 个）、
`mm/memcomp/tests/{format_test.c,zero_test.c}`。

## 附录 B：未解决 / 待验证清单

| 项 | 状态 |
|---|---|
| 首次编译错误数 | **待验证**（推断 5～15 个） |
| async 压缩是否生效（本树是否有 zstd acomp） | **待验证**（推断：不生效，静默降级同步） |
| `ZSMALLOC_CHAIN_SIZE=16` 是否会触发 `BUILD_BUG_ON` / 内存开销 | **待验证** |
| 真机启动 | **待验证** |
| 真机功能（§9.2 六项） | **待验证** |
| 真机性能（§9.3） | **待验证** |
| 大 folio/THP 是否真的不参与 | 源码层面：`MEMCOMP_MAX_COMPRESS_PAGES=16` → 只到 64KB；**待真机确认** |
| 上游是否处理过"无 swap 设备时的 `swapoff`" | 6.6 overlay 没有 `swapoff.h`，视为不支持 |
| memcomp 与 KSU/SUSFS 的运行时交互（不只是源码共存） | **待验证** |

## 附录 C：本次阶段一的实际产物

| 产物 | 位置 |
|---|---|
| 补丁序列（6 个） | `patches/memcomp/0001..0006-*.patch` |
| 配置片段 | `config/vendor-memcomp.config` |
| 集成脚本 | `scripts/35_apply_memcomp.sh` |
| 配置闸门 | `scripts/50_config.sh`（MEMCOMP 互斥 + 片段追加 + 摘要输出） |
| README 入口 | `README.md`（仓库结构表 + memcomp 小节链接） |
| 源码快照与合并工具 | `artifacts/recon/memcomp/`（gitignored） |
| 来源与许可 | `artifacts/recon/memcomp/SOURCES.md` |
| 本文件 | `docs/MEMCOMP-6.6-BACKPORT.md` |

## 上机验证清单（2026-12-09，离机审查后补）

离机审查结论：静态上没有必炸的缺陷，**可以上机验证，但不建议当日常主力**。
风险不在「会不会 panic」，而在「压缩后端没起来，整机没有 swap」——本内核
`CONFIG_ZRAM=n`、`CONFIG_ZSWAP=n`，memcomp 是唯一的匿名页回收手段，而它是在
`late_initcall` 里才 `crypto_alloc_comp()` 决定可不可用的（`mm/memcomp.c:889-893`、
`:3343-3387`）；失败时只打印一行 `disabled, no usable compressor`（`:3384`）继续
启动，表现为杀后台、卡死，很容易误判成别的毛病。

### 刷机后 30 秒内（不合格就别继续用）

```bash
adb shell 'su -c "cat /sys/kernel/mm/memcomp/compressor"'   # 必须是 zstd
adb shell 'su -c "dmesg | grep -i memcomp | tail -20"'       # 必须有 using zstd
adb shell 'su -c "grep -E "MemTotal|Swap" /proc/meminfo"'  # SwapTotal 应为 0
adb shell 'su -c "ls /dev/block/zram0"'                      # 应不存在（预期）
```

任何一项不符（尤其 compressor 不是 zstd）→ 立刻回滚到原 boot。

### 灰度顺序

1. **冒烟 10 分钟**：正常开/关十几个常用 app，看有没有卡顿与后台被杀。
2. **压力 30 分钟**：同时开相机、地图、微信、浏览器，反复切换；观察
   `/sys/kernel/mm/memcomp/` 下计数是否增长（压缩真的在干活）以及
   `dmesg` 有没有 soft lockup / RCU stall / kswapd 100%。
3. **8h soak**：放着不动 + 定时用几个 app，早上看 `dmesg` 与电量。

### 回滚

```bash
fastboot flash boot_a <原厂或主线 boot.img>   # 设备 slot 是 a
fastboot reboot
```

刷之前先 `sha256sum` 备份当前 boot（`scripts/ota-keep-kernel.sh status` 能看两个槽
当前的镜像哈希）。

### 首次真机测试（2026-12-09）：卡在第一屏

> **已推翻（2026-12-10）**：这次「卡第一屏」不是 memcomp 内核代码挂死。根因是内核配置
> `ZRAM=n`、厂商 `zram.ko` 又撞上内建同名符号而加载失败，导致 `/dev/block/zram0` 不存在，
> Android 在启动 adbd 之前就卡住。共存变体（本节之后的「真机：共存变体首次成功」）已
> `boot_completed=1`，下面的取证与「下次进机器前的准备」只作历史记录保留。

- 镜像：CI `48260684919`（head `71223dd`，`use_memcomp=true use_lz4kd=false`）产出的
  `boot.img`，100663296 B，sha256 `9bc3157495b1e2e72c569be27785e0d7cdd841263ca943375781660c533eca24`，
  header v4 / 1584，AVB footer 校验通过，`kernel.config` 里 `CONFIG_MEMCOMP=y`、`SWAP=y`、
  `ZSMALLOC_CHAIN_SIZE=16`、`CRYPTO_ZSTD=y`、`ZRAM=n`、`ZSWAP=n` 全部符合预期。
- 动作：`fastboot flash boot_a` 成功（Sending/Writing OKAY），`fastboot reboot` 后设备**停在第一屏**，
  没有开机动画、没有第一次正常启动的震动，`adb devices` 一直为空（内核起不到 adb 就挂了）。
  手动进入 fastboot 后刷回 `artifacts/zram-multicomp-v4-avbf.img`（sha256 `bbe054bd…`）恢复，
  恢复后 `boot_completed=1`、`[lz4kd]`、SwapTotal 16777212 kB，一切正常。
- 取证：`/proc/last_kmsg` 不存在；`/sys/fs/pstore` 为空（`CONFIG_PSTORE_RAM=y` 且 dmesg 有
  `qcom_dynamic_ramoops`，说明**没有捕捉到 panic**，更像启动早期真挂起而不是 oops）。
- 结论：这一步失败在「内核能不能起来」，与 30 秒清单无关；离机审查说「静态上没有必炸的缺陷」
  被真机推翻一次。尚未知道是 memcomp 核心、shrink_folio_list 挂钩、还是 6.6.144 厂商树的
  LRU/LRU_GEN/zsmalloc 交互。
- 下次进机器前的准备（按代价从低到高）：① 先做一个 `CONFIG_MEMCOMP=n` 但其余 memcomp 邻近配置
  照旧（`SWAP=y`、`ZRAM=n`、`ZSWAP=n`、`LRU_GEN=y`）的对照内核——如果它能启动，就把范围锁到
  memcomp 代码本身；② 再按补丁拆（只留 0001 核心，不带 0003 的 `shrink_folio_list` 挂钩）；
  ③ 若仍无日志，考虑 `earlycon`/UART 或 ramoops 显式注册后再试。每次真机试验都有变砖窗口，
  需要用户在场。

### 对照实验内核（`use_memcomp_control`，2026-12-09）

为了区分「挂起来自 memcomp 代码」还是「挂起来自周边配置（`ZRAM=n`+`ZSWAP=n`、`LRU_GEN=y`、
`ZSMALLOC_CHAIN_SIZE=16`）」，CI 增加了一个诊断输入：

```
gh workflow run Build_Kernel.yml --ref feat/memcomp-6.6 \
  -f use_memcomp=true -f use_memcomp_control=true \
  -f use_lz4kd=false -f kernel_name=Mi15-Dada-Memcomp-Control
```

`use_memcomp_control=true` 时：

- `scripts/35_apply_memcomp.sh` 故意不应用 `patches/memcomp/*`（日志
  `memcomp control build: the code series is skipped on purpose`）；
- `scripts/50_config.sh` 仍然追加 memcomp 的配置片段，但把 `CONFIG_MEMCOMP*` 全部剔除并写
  `# CONFIG_MEMCOMP is not set`，其余（`SWAP=y`、`ZRAM=n`、`ZSWAP=n`、`LRU_GEN`、
  `ZSMALLOC_CHAIN_SIZE=16`）照旧；
- `scripts/60_build.sh` 断言 `MEMCOMP=n` 且 `ZRAM/ZSWAP=n`，所以产出的镜像**没有任何匿名页
  交换后端**——它能启动就说明配置本身没问题，挂起在 memcomp 代码里；它同样挂起则说明范围在
  配置/平台交互。
- 这个模式只用于定位，不要当发行版；对照镜像即便能启动也会因为完全没有 swap 而大量杀后台。

### 已知必须在真机观察的点

- **P1-2 同步压缩在 direct reclaim 里执行**：0003 把压缩插进 `shrink_folio_list`
  （`mm/memcomp.c:2785/2913/2971`），6.6 厂商树 + 高通调度上没有真机数据，压力下
  可能出现 soft lockup、RCU stall、kswapd 100%。
- **P1-3 ROM 侧依赖被切断**：没有 `/dev/block/zram0`，`swapon_all` 会报失败（只要
  `boot_completed=1` 就不致命），lz4kd 的 7 个导出符号也不再存在。
- 配置不变量已加进 `scripts/60_build.sh`：`MEMCOMP=true` 时必须
  `MEMCOMP/SWAP/ZSMALLOC/CRYPTO_ZSTD=y` 且 `ZRAM/ZSWAP=n`；否则必须 `ZRAM=y`，
  不允许产出既无 memcomp 又无 zram 的内核。

## QEMU 串口复现（2026-12-09）

真机没有串口、没有 pstore/ramoops，卡在第一屏时不留下任何内核日志（见上一节）。
但内核产物是一个**普通 arm64 Image**，而 QEMU 的 `virt` 机器能引导同一个 `Image`：
于是把「真机上黑屏的那次构建」原样搬到 QEMU（纯 TCG，不需要 KVM、不需要真机、不需要
GPU/DTB 适配），用 `console=ttyAMA0 earlycon initcall_debug loglevel=8` 把早期日志从
PL011 串口抓出来。这就是本仓库的离线复现装置。

### 装置

- 脚本：`scripts/70_qemu_boot.sh`
  - 用交叉 gcc（`aarch64-linux-gnu-gcc`）编一个**完全 freestanding 的静态 `/init`**：
    没有任何 `#include`，自带 `_start` 与 aarch64 裸 syscall 封装（`write`/`openat`/
    `mount`/`dup3`/`mknodat`/`nanosleep`/`clone`/`wait4`/`exit_group`），编译参数
    `-O2 -static -nostdlib -ffreestanding -fno-builtin -fno-stack-protector -Wl,-e,_start`。
    这样做不是因为好看：ubuntu-24.04 的 `gcc-aarch64-linux-gnu` 不会拉进 arm64 的 glibc
    头（`libc6-dev-arm64-cross` 只是 Recommends），带 `<fcntl.h>` 的 `/init` 会去读宿主的
    `/usr/include` 并在 `bits/wordsize.h` 上炸掉（run 48288971044 就是这么失败的）。
    freestanding 之后 runner 只需要交叉 gcc 本身。
  - `/init` 建 `/dev/console`（char 5:1），把 fd 0/1/2 接上去，打印
    `=== QEMU-BOOT: INIT REACHED (userspace, pid 1) ===`，再 `mount("proc")`、打印
    `/proc/version`，然后睡进死循环。所有输出都用不带缓冲的 `write(2)`，不会被 stdio 缓冲吞掉。
  - 用 `find . | cpio -o -H newc | gzip -9` 打 `initramfs.cpio.gz`（几 KB），
    `-kernel $IMAGE -initrd initramfs.cpio.gz` 直接引导。
- QEMU 命令（脚本默认值）：

  ```
  timeout --signal=TERM --kill-after=15 $QEMU_TIMEOUT \
    qemu-system-aarch64 -M virt -cpu max -smp 4 -m 4096 \
      -kernel "$IMAGE" -initrd initramfs.cpio.gz \
      -append "console=ttyAMA0 earlycon initcall_debug loglevel=8 ignore_loglevel panic=-1 rdinit=/init" \
      -display none -serial stdio -monitor none -nic none -no-reboot </dev/null
  ```

  踩过的坑，写在这里免得下次再踩：
  - `-nographic` 与 `-serial mon:stdio` 互斥（同时给会出现两个 monitor 抢 stdio），要串口日志
    就用 `-display none -serial stdio -monitor none`。
  - `-nic none` 是必须的：从解包的 qemu 目录运行时（非 apt 安装）它找不到
    `efi-virtio.rom`，会直接 abort。
  - **`loglevel` 必须是 8**：`initcall_debug` 的 `calling/returned` 是 `KERN_DEBUG`（level 7），
    而 console 只显示低于 `console_loglevel` 的行，`loglevel=7` 会把每条 initcall 都过滤掉
    （第一次本地跑就是这么只拿到 316 行）。再加 `ignore_loglevel`，因为 GKI 的
    `CONFIG_CMDLINE` 会前置 `console=ttynull stack_depot_disable=on cgroup_disable=pressure
    kasan.stacktrace=off kvm-arm.mode=protected bootconfig ioremap_guard`；TCG 下
    `kvm-arm.mode=protected` 无影响，不需要关。
  - 不需要 `-dtb`/`highmem=off`/`-cpu cortex-a710`：`-M virt` 自带的 DTB 就够，`-cpu max`
    能用上 zstd 用得到的指令。
- 判定（脚本自动分类，写进 `artifacts/qemu/qemu-<label>.summary.txt` 与 GitHub step summary）：

  | verdict | 含义 |
  |---|---|
  | `reached-userspace` | 日志里出现 `INIT REACHED`：内核 initcall 全部完成，问题在 userspace 之上 |
  | `panic` | 日志里有 `Kernel panic` / `Unable to handle kernel` / `Call trace` |
  | `init-not-started` | 过了 `Freeing unused kernel memory`、但没有 `INIT REACHED`：内核起来了、`/init` 没跑（initramfs/`rdinit=` 问题） |
  | `hang-in-initcall` | 连 `Freeing unused kernel memory` 都没有：最后一条只有 `calling`、没有 `returned` 的 initcall 就是挂点 |

  脚本退出码只反映「装置本身是否工作」（qemu 跑不起来/Image 不像 arm64 才 1）；**挂住是结果，
  不是错误**。`QEMU_TIMEOUT` 默认 120 s，CI 里设为 420 s（TCG 上全量 Image 到 init 约需
  60 s 内核时间，慢的 runner 更久）。
- 额外开关：`QEMU_INIT_MODE=pressure` 让 `/init` 每 256 MiB 触碰一次匿名页（默认 6144 MiB），
  5 s 一次心跳，直到 OOM；这是唯一能在离机环境里把 `shrink_folio_list` 里的同步压缩
  （0003 的挂钩）压出来的办法。CI 里对应输入 `qemu_init_mode` / `qemu_pressure_mib`，
  默认 `idle`。

### CI 接法

`Build_Kernel.yml` 新增（默认全关，普通构建零影响）：

- `workflow_dispatch` 输入 `use_qemu_boot`（boolean，false）、`qemu_init_mode`（choice
  `idle`/`pressure`，默认 `idle`）、`qemu_pressure_mib`（string，默认 `6144`）；
- step「Boot the Image under QEMU」（`if: inputs.use_qemu_boot`）：
  `sudo apt-get install -y --no-install-recommends qemu-system-arm gcc-aarch64-linux-gnu cpio`
  之后对 `$WORK/out/arch/arm64/boot/Image` 跑脚本，位于「Check the vendor symbols」之后、
  「Package the artifacts」之前；
- step「Upload the QEMU boot log」（`if: always() && inputs.use_qemu_boot`）：
  artifact `qemu-boot-<kernel_source>-<kernel_tag>-<run_id>`，内含
  `qemu-<label>-<mode>.log`、`.summary.txt`、`init-<label>-<mode>.c`。

### 三次运行（2026-12-09，`feat/memcomp-qemu`，代码 `76413f2`）

命令形如：

```
gh workflow run Build_Kernel.yml --ref feat/memcomp-qemu \
  -f use_memcomp=true -f use_lz4kd=false -f use_qemu_boot=true -f kernel_name=...
```

| run | 变体 | 验证 | 结论 |
|---|---|---|---|
| [48294020226](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48294020226) | 全量 6 个补丁（1～6 全 applied） | 日志里 `memcomp: using zstd` | **reached-userspace**：脚本判 PASS |
| [48294026542](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48294026542) | `use_memcomp_control=true`（代码不应用，`CONFIG_MEMCOMP=n`） | 日志里没有 `memcomp_init`/`zs_init` | **reached-userspace**：对照组同样 PASS |
| [48294034493](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48294034493) | `use_memcomp_patch_skip=0005` | 日志里 `diagnostic: skipping 0005` | **reached-userspace**：同样 PASS |

三次都是 build 成功、QEMU step 成功、日志成功上传。关键数字：

| | 全量 (48294020226) | 对照 (48294026542) | skip 0005 (48294034493) |
|---|---|---|---|
| 进入的 initcall 数 | 1021 | 1018 | 1021 |
| `Freeing unused kernel memory` | `[3.960693]` 4288K | `[3.956098]` 4288K | `[3.104181]` 4288K |
| `Run /init as init process` | `[3.962642]` | `[3.957710]` | `[3.105426]` |
| `INIT REACHED` | 有 | 有 | 有 |
| panic / WARNING / BUG / Call trace | 0 | 0 | 0 |
| 返回非 0 的 initcall | 10（全是 -19/-38/-2/1 这类正常 defer/缺硬件） | 10 | 10 |

三者的差 3 个 initcall 正好是 memcomp 带进来的 `memcomp_sysfs_init`、`zs_init`、`memcomp_init`：

```
[    3.406131][    T1] calling  memcomp_init+0x0/0x58 @ 1
[    3.493136][    T1] memcomp: using zstd
[    3.493...][    T1] initcall memcomp_init+0x0/0x58 returned 0 after 87085 usecs
[    ...    ][    T1] initcall zs_init+0x0/0x5c returned 0 after 328 usecs
[    ...    ][    T1] initcall memcomp_sysfs_init+0x0/0x3c returned 0 after 0 usecs
[    ...    ][    T1] initcall swap_init_sysfs+0x0/0x84 returned 0 after 0 usecs
[    ...    ][    T1] initcall mem_cgroup_swap_init+0x0/0x64 returned 0 after 0 usecs
```

全量内核的日志尾部（最后 12 行，`INIT REACHED` 之后是 `/init` 自己的输出）：

```
[    3.963939][    T1]     HOME=/
[    3.964160][    T1]     TERM=linux

=== QEMU-BOOT: INIT REACHED (userspace, pid 1) ===
QEMU-BOOT: /proc/version: Linux version 6.6.144-android15-8-4k (cnxysoft@github-actions) ... #1 SMP PREEMPT Wed Dec  9 11:43:18 UTC 2026
QEMU-BOOT: /proc mounted
QEMU-BOOT: init is idle, everything above is complete
```

对照组的对应行（`INIT REACHED` 出现在 `Freeing unused kernel memory` 之后一行）：

```
[    3.956098][    T1] Freeing unused kernel memory: 4288K
[    3.957710][    T1] Run /init as init process
=== QEMU-BOOT: INIT REACHED (userspace, pid 1) ===
```

一个容易误判的基线噪音：三种内核里 `quirk_mmio_always_on` 都只有 `calling` 没有 `returned`
（串口行被后续输出合并/截断所致，内核随后照常继续），所以「called 但没有 returned」的差集
不能直接当挂点，必须配合 `Freeing unused kernel memory` 与 `INIT REACHED` 一起看——脚本的
`hang-in-initcall` 判定就是这么写的。

### 压力模式运行（全量 + `qemu_init_mode=pressure`）

`idle` 只能证明「内核走到了 userspace」；为了看 `shrink_folio_list` 里的同步压缩在压力下会不会
卡住，又跑了一次压力模式：

| run | 变体 | 结论 |
|---|---|---|
| [48298391324](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48298391324) | 全量补丁 + `qemu_init_mode=pressure`、`qemu_pressure_mib=6144` | **reached-userspace**，压力下持续前进、无 OOM 杀进程、无 panic/lockup |

- `/init` 的顺序：先 `INIT REACHED` + `Run /init`（`[4.049235]`），然后每 256 MiB 打印一次
  `PRESSURE: touched N MiB`，每 5 s 一次 `PRESSURE: heartbeat Ns`，每 30 s 一次
  `/proc/meminfo`。
- 420 s 墙钟（`QEMU_TIMEOUT=420`）内推进到 `touched 4864 MiB`，**心跳 0→415 s 连续无中断**
  （60 多行 `heartbeat`，每 5 s 一行），说明调度和串口都在工作，只是 TCG 下每回收一页都要
  模拟一次 zstd 压缩，吞吐被拖慢——这**不是**死锁信号。
- 没有出现 `Out of memory`/`oom-kill`/`Kernel panic`/`soft lockup`/`watchdog` 行（日志里
  唯一的 watchdog 行是 `watchdog: Hard watchdog permanently disabled`，因为 virt 上
  `lockup detector` 的 initcall 返回 `-19`）。
- memcomp 确实在工作（`/proc/meminfo` 三次采样）：`SwapTotal`/`SwapFree` 始终 **0 kB**，
  而 `AnonPages` 从 2 411 480 kB 降到 2 123 572 kB 再降到 1 817 212 kB，`MemFree` 从
  1 469 660 kB 升到 1 753 512 kB 再升到 2 053 912 kB——匿名页被压缩后释放了物理页，
  全程没有任何 swap 设备参与。
- 局限：TCG 太慢，420 s 内没压到 OOM，所以这条路径只证明了「不卡死、能前进」，不能给出
  真机上的延迟/吞吐数字；真机上的压力表现仍要在阶段 B 用真实的 `memcg`/回收压力去测。

### 结论（重要）

> **2026-12-10 更新**：下面四点推理的方向被真机证实并收窄到第 4 点——挂点是
> `/dev/block/zram0` 缺失（userspace `swapon_all` 之前就卡住），memcomp 代码本身没有挂。
> 共存变体（memcomp + 内置 zram）已 `boot_completed=1`，见文末「真机：共存变体首次成功」。

**全量 memcomp 内核在 QEMU 里能一路走到 userspace，built-in initcall 全部返回，没有 panic。**
所以真机「卡第一屏」**不是** memcomp 在 built-in 初始化阶段挂住，也**不是** swap/zsmalloc/
memcomp 的 late_initcall 挂住（`memcomp_init` 连 zstd 初始化都只用 87 ms 就返回 0）。
真机黑屏的挂点只可能落在 QEMU 根本不会执行的那部分：

1. **vendor ramdisk 的 Android userspace**：`/init`（Android init）→ `init.rc` → `insmod`
   `vendor_dlkm` 里的原厂模块。QEMU 用的是我们那个几 KB 的 `/init`，这条路径完全没被验证。
2. **原厂 `zram.ko` / `zsmalloc.ko`**：厂商 defconfig 里是 `CONFIG_ZRAM=m`/`ZSMALLOC=m`，
   设备 `vendor_dlkm` 里就有这两个 `.ko` 并由 vendor init insmod；而 memcomp 构建把它们编进
   了内核（`ZSMALLOC=y`、`ZRAM=n`），模块与内建同名符号/不同
   `CONFIG_ZSMALLOC_CHAIN_SIZE`（原厂 8 vs 我们 16）的关系是**启动时**才发生的事。
   再加上 `patches/0001-kernel-module-skip-symbol-crc-compare.patch` 也跳过了 CRC 比对，
   「ABI 对不上但模块照载」是最值得先排除的一种。
3. **设备专属的 built-in 驱动**：虽然它们的 initcall 在 QEMU 里也会跑，但如果 probe 依赖
   DT 节点/时钟/电源域，`virt` 上没有对应节点就根本不会 probe——真机上 probe 挂住在这里
   看不到。
4. **真机的内存布局/压力**：12 GB 机器在第一屏阶段未必有压力，但 vendor 的 `init` 会按
   `ro.config.*`、`zram` 配置去 `swapon_all`；没有 `/dev/block/zram0` 时失败路径的行为
   也只在真机上才走到。

### 建议的下一步（按代价排序）

1. **先把原厂模块的嫌疑排掉（不需要日志，一次刷机就能证伪）**：
   - 用 `use_lz4kd=true`（默认就是 `lz4kd_module_blacklist=true`）重新构建：lz4kd 补丁里的
     module blacklist 会在 `zram`/`zsmalloc` 已被编进内核时**按名拒绝**这两个 `.ko`，
     这正是它存在的理由（`scripts/30_apply_lz4kd.sh:59-63` 已经把它标成「真机不启动时的
     头号嫌疑」）。注意三次 QEMU 运行为了隔离变量都用了 `use_lz4kd=false`，所以
     **当前这个全量镜像里并没有这段黑名单**。
   - 或者不改内核，直接重打 `vendor_dlkm`/`vendor_boot`，把 `zram.ko`、`zsmalloc.ko` 拿掉。
2. 若 1 有效：真机就能进系统，再回来做阶段 B 的功能/性能验证（`/proc/meminfo` 的
   `SwapTotal=0`、`AnonPages` 下降、没有 `/dev/block/zram0`、`memcomp` 的 sysfs 统计）。
3. 若 1 无效：说明挂点在 vendor userspace 的其他 insmod 或设备驱动 probe。此时再考虑
   拿日志的手段（ramoops 显式注册 / 厂商 UART），或者用「能进系统的最小补丁子集 + 真机
   bisect」——但注意 QEMU 已经证明 `skip 0005` 与全量都正常，离机 bisect 到此为止，
   剩下的必须真机做。
4. 压力模式已经验证过一次（run 48298391324，见上）：全量内核在持续吃内存时能一直前进、
   没有 OOM/panic，`AnonPages` 下降而 `SwapTotal=0`。后续若要怀疑「压力下卡住」，再跑
   `-f use_qemu_boot=true -f qemu_init_mode=pressure`：心跳还在但 `touched` 不再前进才是
   卡在压缩/回收里；TCG 很慢（本地 6144 MiB 要几分钟），但比真机便宜得多。

## `zram0` 缺失就卡在 adbd 之前（2026-12-09，真机证据 + 共存变体）

上一节把「卡在第一屏」归因到 memcomp 的代码或配置，**这条新证据推翻了其中相当一部分**。

### 证据链

1. **对照内核本身能开机**（`use_memcomp_control=true`：`CONFIG_MEMCOMP=n`、`ZRAM=n`、
   `ZSWAP=n`，`ZSMALLOC` 也没有被任何东西选中），`fastboot boot` 正常进系统，
   `boot_completed=1`。而 Android 自己从 `/system_dlkm/flatten/lib/modules/` 加载了
   **预编译的** `zsmalloc.ko`、`zram.ko`，在 25.5 s 打出
   `Adding 16777212k swap on /dev/block/zram0`——也就是说 zram 后端是 userspace 事后绑起来的，
   不是内核配置里的。
2. **同一个能开机的内核，只加两个黑名单就黑屏**：把上面那个对照内核重新打包，只在
   boot header cmdline 里追加 `module_blacklist=zram,zsmalloc`，其余一字不改 → 同样卡在第一屏、
   无开机动画、无 adb。即：**没有 `zram0` 时，Android 会在启动 adbd 之前挂住**，跟内核有没有
   别的 swap 后端无关。
3. **memcomp 分支原来的配置正好落在那个坑里**：`ZRAM=n`、`ZSWAP=n`、`ZSMALLOC=y` 且内置
   （`CONFIG_ZSMALLOC_CHAIN_SIZE=16`）。厂商 `zsmalloc.ko`（`m`）撞上内核里内置的同名符号，
   加载失败；`zram.ko` 于是拿不到 zsmalloc，`/dev/block/zram0` 不出现。所以 memcomp 镜像的
   黑屏里至少有一部分是 **userspace 在等 zram0**，而不是内核挂住。
4. 这也解释了 QEMU 里全量补丁为什么能稳定跑到 `INIT REACHED`（上一节）：QEMU 的 initramfs
   不跑 Android init、不加载 `system_dlkm`，那条 userspace 路径根本没被走到。QEMU 只能证伪
   「内核 initcall 挂住」，证伪不了「userspace 缺 zram0」。

因此之前的结论要改成：**memcomp 代码有没有内核侧问题仍未判定**；而「真机黑屏」这一现象，
只要 `/dev/block/zram0` 不出现就可以独立复现。

### 共存变体：memcomp + 内置 zram（分支 `feat/memcomp-zram`）

目的：保留 memcomp 作为内核侧匿名页压缩后端，同时把 zram **内置**进内核，让
`system_dlkm` 的 `zram.ko` 不再是 `zram0` 的唯一来源，`/dev/zram0` 照常出现。这样
「内核能不能起来」和「userspace 有没有 zram0」两个变量被解耦，memcomp 代码本身才可能被
单独评判。

选用方式：`MEMCOMP=true` + `MEMCOMP_WITH_ZRAM=true` + `USE_LZ4KD=true`，配置片段是
`config/vendor-memcomp-zram.config`（`scripts/50_config.sh` 在该模式下不再追加
`config/vendor-lz4kd.config`，由这个片段提供同样的 zram 符号）。workflow 里 memcomp 的三个
步骤固定 `MEMCOMP_WITH_ZRAM: "true"`，所以复用现有 `use_memcomp` 输入，**没有新增输入**。

| 符号 | 值 | 说明 |
|---|---|---|
| `CONFIG_MEMCOMP` | `y` | memcomp 核心，默认压缩器 zstd |
| `CONFIG_SWAP` | `y` | memcomp 用 swap PTE 编码压缩页 |
| `CONFIG_ZSMALLOC` | `y` | 两者共用的分配器；`CHAIN_SIZE=16` 是 memcomp 的 token 要求 |
| `CONFIG_ZRAM` | `y` | 内置 zram，替代 `system_dlkm` 里的 `zram.ko` |
| `CONFIG_ZRAM_WRITEBACK` / `ZRAM_MULTI_COMP` / `ZRAM_TRACK_ENTRY_ACTIME` | `y` | 与 lz4kd 基线一致（冷页重压缩依赖 actime） |
| `CONFIG_ZRAM_DEF_COMP_LZ4KD` / `CONFIG_CRYPTO_LZ4KD` | `y` | zram 仍用 lz4kd，memcomp 自己用 zstd |
| `CONFIG_ZSWAP` | `n` | 保留 memcomp 唯一的硬约束（zswap 会重复压缩同一页） |
| `CONFIG_LRU_GEN` / `LRU_GEN_ENABLED` | `y` | memcomp mm 侧前置条件 |

为什么技术上可以共存：

- memcomp 把压缩页编码成**高于 `MAX_SWAPFILES`** 的 swap entry type（`SWP_MEMCOMP`），
  zram 设备仍是普通 swap 设备、type 落在 `MAX_SWAPFILES` 之内，两者不抢同一个编号；
- `MAX_SWAPFILES` 因为 `SWP_MEMCOMP_NUM=1` 从 32 降到 31，仍远大于 zram 需要的设备号；
- 唯一硬约束 `!ZSWAP` 保留。

为此对 `patches/memcomp/0001` 做了**一处最小改动**：`mm/Kconfig` 里 `config MEMCOMP` 的
`depends on ... && ZRAM=n && !ZSWAP` 去掉 `ZRAM=n`（保留 `!ZSWAP`），并在注释里写清原因。
默认 memcomp 构建（`config/vendor-memcomp.config`）仍然 `ZRAM=n`，行为不变；
`scripts/35_apply_memcomp.sh` 在共存模式下会额外检查应用后的 `mm/Kconfig` 不再含 `ZRAM=n`，
防止拿到的是没有这处改动的补丁。

断言（`scripts/60_build.sh`，共存分支）：`MEMCOMP=y`、`SWAP=y`、`ZSMALLOC=y`、
`ZSMALLOC_CHAIN_SIZE=16`、`CRYPTO_ZSTD=y`、`ZRAM=y`、`ZRAM_MULTI_COMP=y`、`ZSWAP=n`；
`USE_LZ4KD=true` 时再断言 `CRYPTO_LZ4KD=y`、`ZRAM_DEF_COMP_LZ4KD=y`、`ZRAM=y`。

CI（`use_qemu_boot=true` 先验；`QEMU_CHECK_ZRAM` 由 workflow 固定为 `true`）：

```
gh workflow run Build_Kernel.yml --ref feat/memcomp-zram \
  -f use_memcomp=true -f use_lz4kd=true -f use_qemu_boot=true \
  -f kernel_name=Mi15-Dada-Memcomp-Zram
```

guest `/init` 会挂 sysfs/devtmpfs，先看 `/sys/block/zram0/disksize` 是否已经存在
（厂商 zram 驱动的 `zram_init()` 里 `num_devices=1`，设备由内核自己创建），只有不存在时才
向 `/sys/class/zram-control/hot_add` 写 `1` 补一个；随后读 disksize、打开 `/dev/zram0`。
所以一次成功的 QEMU 日志里应同时出现：

```
[    2.687898][    T1] calling  zram_init+0x0/0x12c @ 1
[    2.696707][    T1] zram: Added device: zram0
[    2.697185][    T1] initcall zram_init+0x0/0x12c returned 0 after 8792 usecs
[    4.368944][    T1] memcomp: using zstd
QEMU-BOOT: ZRAM: zram0 was created by the built-in driver (no userspace needed)
QEMU-BOOT: ZRAM: /sys/block/zram0/disksize=0
QEMU-BOOT: ZRAM: /dev/zram0 is present and openable
=== QEMU-BOOT: ZRAM OK (zram0 usable, memcomp is the other backend) ===
```

`disksize=0` 是正常的：设备节点已经存在，但还没有 userspace 去设容量（真机上由 Android
init 的 `swapon_all` 之前那一步写 disksize）；这里要证明的只是「设备在、能打开」。

### 构建与 QEMU 结果

- 分支 `feat/memcomp-zram`，提交 `76a656a`（共存变体：配置片段、`MEMCOMP_WITH_ZRAM` 贯通
  三个脚本、patch 0001 去掉 `ZRAM=n`、workflow 传真实的 `use_lz4kd`）与 `00db6e8`
  （guest zram 检查先看内核自己创建的 `zram0`，`hot_add` 只作兜底）。
- 第一次运行 **48316023032**（`use_memcomp=true use_lz4kd=true use_qemu_boot=true`）：
  构建、配置断言、vendor 符号检查、打包、AVB 校验全部通过，QEMU 也
  `REACHED USERSPACE`（1023 条 initcall，`Run /init as init process` @ 4.905708 s，
  `memcomp: using zstd` @ 4.368944 s，无 panic/WARNING/BUG）；串口日志里明确有
  `zram: Added device: zram0`。但当时 guest 检查只认 `hot_add`，漏判成
  「zram is not built in」——那是检查脚本的 bug，`00db6e8` 修掉后本地用同一个 `Image`
  复跑得到 `ZRAM OK`。
- 修好后的正式镜像：run **48326394221**（同一条命令，含 `00db6e8`）：全绿。
  - `Image-Mi15-Dada-Memcomp-Zram-6.6.144-android15-8-4k`，sha256 `58255a330e40763da24788925750e8c88b623faeefd874334d2453c732c75d52`
  - `boot.img` 100663296 B，sha256 `0d260c0b83fb56686ec288d7e9c6c0939ad4addf30752ed4b8e6e4a198e6b065`，header v4 / `header_size` 1584 /
    page 4096 / `os_version` 0x1e0001a1，payload 到 0x2423000，AVB footer 1.0 + chained
    vbmeta 全部 `ok`（sha256，salt `ce29c2b6…35b0`，fingerprint
    `Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN:user/release-keys`，
    security patch 2026-10-01）。
  - 配置断言（CI 日志）：`CONFIG_MEMCOMP=y`、`MEMCOMP_DEFAULT_COMPRESSOR="zstd"`、
    `ZSMALLOC=y`/`STAT=y`/`CHAIN_SIZE=16`、`ZRAM=y`、`ZRAM_MULTI_COMP=y`、
    `ZRAM_TRACK_ENTRY_ACTIME=y`、`ZRAM_DEF_COMP_LZ4KD=y`、`CRYPTO_LZ4KD=y`、`ZSWAP=n`。
  - QEMU：verdict `REACHED USERSPACE`，`[    3.815892] initcall alsa_sound_last_init ... returned 0`（最后一条
    initcall）、`[    3.895658] Run /init as init process`、1023 条 initcall、无 panic/WARNING/BUG；
    `[    2.067773] zram: Added device: zram0`（`zram_init` 自己创建）、
    `[    3.447646] memcomp: using zstd`、guest 检查 `ZRAM OK`（`/dev/zram0` 可打开），
    日志 2386 行，产物 `qemu-vendor-android15-6.6-2026-01_r37-memcomp-zram-idle.log`。

结论：**同一份内核里 memcomp（zstd）和内置 zram 可以共存**，内核初始化阶段干净、
QEMU 能跑到 userspace，`zram0` 由内核自己创建，不再依赖 `system_dlkm` 的 `zram.ko`。
原来「memcomp 分支黑屏」至少有一部分可以解释成 `zram0` 缺失，这一版把该变量去掉了。

### 下一步建议（真机侧）

1. 先验共存镜像（本篇这一版）：`fastboot boot` 它，看能否过第一屏、`boot_completed=1`、
   `adb devices` 出现。
2. 若**仍然黑屏**：userspace 缺 zram0 这个理由已经排除，说明 memcomp 代码在真机内核路径上
   确有第二个问题——此时才有必要回到逐补丁 bisect（QEMU 已证明 0001–0006 的内核初始化
   阶段都干净，剩下的差异只能在真机触发）。
3. 若它**能启动**：说明之前那次黑屏是配置/模块层面的（zram0 缺失 + 厂商
   `zram.ko`/`zsmalloc.ko` 与内建同名符号冲突），memcomp 代码本身至少没把内核挂死；
   接下来才做压力/功能验证（`P1-2` 的 direct reclaim 同步压缩、`P1-3` 的 ROM `swapon_all`
   是否致命、`/sys/kernel/mm/memcomp/*` 是否出现、压缩统计是否增长）。
4. 无论哪条，都建议保留 QEMU 这一道门：它能在不碰设备的前提下把「内核 initcall 阶段挂住」
   这类问题直接否掉（或者定位到最后一条 `calling` 的 initcall）。

## 真机：共存变体首次成功（2026-12-10）

**结论先说**：`feat/memcomp-zram` 的共存变体（memcomp + 内置 zram）在真机上
`boot_completed=1`，memcomp 持续压缩、内建 zram 正常提供 `/dev/block/zram0`。因此
2026-12-09「memcomp 全量镜像卡在第一屏」的根因是 **`/dev/block/zram0` 不存在，Android 在
启动 adbd 之前就卡住**，不是 memcomp 内核代码挂死；旧结论「memcomp 真机必挂 / 内核侧问题
尚未判定」**已推翻**。

### 一、`fastboot boot` 先验（镜像来自 CI 48326394221）

- 镜像：`boot.img`，100663296 B，sha256
  `0d260c0b83fb56686ec288d7e9c6c0939ad4addf30752ed4b8e6e4a198e6b065`（header v4 /
  `header_size` 1584 / AVB footer + chained vbmeta 校验通过），内核 build
  `Wed Dec 9 14:40:41 UTC 2026`，`6.6.144-android15-8-4k`。
- 结果：**`boot_completed=1`**，正常进系统。
- memcomp 生效：`/sys/kernel/mm/memcomp/compressor` = **`zstd`**；
  `memcomp stat` = **`16293888 3246076 6623232`**（stored / compressed / pool，
  stored:compressed ≈ **5:1**，即压缩确实在跑、不是空转）。
- zram 侧：`/dev/block/zram0` 由**内建驱动自己创建**，`swap` 正常挂上 16777212 kB，
  `comp_algorithm` = **`[lz4kd]`**；`system_dlkm` 的预编译 `zram.ko` 被
  **`Module zram is blacklisted`** 拒绝（`use_lz4kd=true` 的 module blacklist 生效），
  内建 zram 成为唯一来源，不再有「同名符号冲突 → 模块加载失败 → 没有 zram0」的链条。

也就是说：**memcomp（zstd，管匿名页压缩）与内置 zram（lz4kd，给 userspace 一个 swap
设备）在同一台真机、同一份内核里同时工作**，这一版把「内核能不能起来」和「userspace
有没有 zram0」两个变量彻底解耦了。

### 二、刷入 `boot_a` 后的观察（用户批准后）

- 回滚资产：`artifacts/boot_a-backup-before-memcomp.img`，sha256
  `09529009934e0e7d105d34471968227f88d5d06e48385188ab46e316d5b52774`（刷入前备份）。
- `fastboot flash boot_a` + `fastboot reboot` → 正常开机，`boot_completed=1`，内核 build
  时间与 CI 一致（`Wed Dec 9 14:40:41 UTC 2026`，run 48326394221）。
- memcomp 持续压缩；direct reclaim 有真实活动（`pgsteal_direct` ≈ 1.55 M 页），
  开机后观察窗口内**没有 stall / 冻屏 / 看门狗**。
- 唯一噪音：开机 ~45.8 s 的
  `zram: Cannot change disksize for initialized device`——Android 在 25.6 s 已经初始化
  zram0（设过 disksize）之后，又有一个进程去写 `disksize`。疑为 mem-control early-boot
  或 vendor init 的二次配置；内核对已初始化设备返回 `-EBUSY`，swap 与压缩都不受影响，
  **良性**。若要定位写入者：`dmesg -w | grep -i zram` + 在写 `disksize` 的路径上开
  ftrace（`/sys/kernel/tracing`）抓调用者，属于阶段 C 的清理项，不影响本次结论。

### 三、QEMU 与真机对照

| 检查项 | QEMU（run 48326394221，`-M virt` TCG） | 真机（共存变体刷入 `boot_a`） |
|---|---|---|
| 内核 | `6.6.144-android15-8-4k` | 同一份 `Image`，build 时间一致 |
| 到 userspace | `Run /init as init process`、`INIT REACHED` | `boot_completed=1` |
| memcomp | `memcomp: using zstd`，initcall 返回 0 | `compressor=zstd`，`stat` 有增长，≈5:1 |
| zram0 | 内建 `zram_init` 自建（`zram: Added device: zram0`），`disksize=0` | 内建自建 + Android 设容量，`swap` 16777212 kB，`[lz4kd]` |
| vendor `zram.ko` | 不适用（QEMU 的 initramfs 不加载 `system_dlkm`） | 被 `Module zram is blacklisted` 拒绝 |
| 差异 | 无 DT 设备 probe、无 Android init/vendor insmod | 多出 vendor insmod、`swapon_all`、early-boot 二次配置 |

这张表也说明 QEMU 这一道门的边界：它能证明「内核 initcall 与到 userspace 的路径干净」，
但 `system_dlkm` 的模块加载、`swapon_all`、vendor init 这些只有真机能走到——上次的误判
正是把「真机黑屏」当成了「内核挂住」。

### 四、结论修正

| 旧判断（2026-12-09） | 现在（2026-12-10） |
|---|---|
| memcomp 全量镜像真机卡第一屏，挂点在 memcomp 代码 / `shrink_folio_list` 挂钩 / 厂商 LRU 交互，**原因未知** | **已推翻**：根因是配置 `ZRAM=n` + 厂商 `zram.ko` 与内建同名符号冲突 → 没有 `/dev/block/zram0` → Android 在 adbd 之前卡住；与 memcomp 代码无关 |
| 「内核能不能起来」这一步失败，需要逐补丁真机 bisect | 不需要为此 bisect：QEMU 已证 0001–0006（含 skip 0005）initcall 阶段干净，真机共存变体也直接 `boot_completed=1` |
| memcomp 内核路径「尚未判定」 | 已判定：**启动路径、initcall、匿名页压缩在真机上都正常**（压缩比 ≈5:1、direct reclaim 有活动、无 stall） |

仍然成立、且与「能不能开机」无关的风险（§0、§12 的功能层面判断不受影响）：

- 6.6 移植缺 writeback / workingset / defrag / swapoff 四层保护，内存极端紧张时只能 OOM；
- 短期不能替代 zram+lz4kd 作为默认方案，仍需阶段 C 的 A/B（p99 换出/换入延迟、OOM 点、
  长跑稳定性、SUSFS/KMI 回归）；
- 压力场景下的行为只在 QEMU 压力模式粗测过（run 48298391324，无 panic/OOM），真机长跑还没做。

### 五、证据留存

- QEMU 先验：CI **48326394221**（`use_memcomp=true use_lz4kd=true use_qemu_boot=true`），
  artifact `qemu-boot-vendor-android15-6.6-2026-01_r37-48326394221`，日志 2386 行，
  `zram: Added device: zram0`、`memcomp: using zstd`、`ZRAM OK`。
- 真机：同一 `boot.img`（sha256 `0d260c0b…b8e6b065`）`fastboot boot` 与 `fastboot flash boot_a`
  两次均 `boot_completed=1`；回滚镜像
  `artifacts/boot_a-backup-before-memcomp.img`（sha256 `09529009…b52774`）。
- 观测点（后续复测照这个顺序看）：`/sys/kernel/mm/memcomp/compressor`、
  `/sys/kernel/mm/memcomp/stat`（stored/compressed/pool）、`/proc/meminfo` 的
  `SwapTotal`/`AnonPages`、`/sys/block/zram0/comp_algorithm`、`pgsteal_direct`、
  `dmesg | grep -iE 'zram|memcomp'`。

---

## 13. 真实回写：已实现（`feat/memcomp-wb`，2026-12-10）

> 本节是 §9.4 阶段 D ⑥ 的落地记录。上游固定到 `nakixii/memcomp` main @
> `27b3b92`（6.12.23）的 `patches/v1/v1-0007-mm-memcomp-write-cold-pages-back-to-swap.patch`。
> 逐函数对表在 `artifacts/recon/memcomp-wb/V1-0007-6.6-DIFF.md`（该目录不入库），
> 里程碑、验收口径与未移植项在 `docs/MEMCOMP-WRITEBACK-PLAN.md`。

**状态（2026-12-10）**：S1 端到端已通过；四个性质各有带失败判据的 QEMU 用例并
全部为绿（run [48402854001](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402854001)、
[48402871430](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402871430)、
[48407786314](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48407786314)、
[48402906071](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402906071)、
[48407812481](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48407812481)，
见 §13.4.1）；S2 的并发 / 交错释放 / 泄漏 / ENOSPC 混合 / 设备隔离五个场景已实现并
接入 CI（§13.4.2）。**真机仍未验证**，runbook 在 `docs/MEMCOMP-WRITEBACK-DEVICE.md`。

### 13.1 产品形态：写到一个**独立 swap 设备**，不是裸块设备

- 目标设备是**独立 swap 设备**：真机为 `/data` 上的专用 swapfile（由现有组件
  `extm_file` 创建并 `F2FS_IOC_SET_PIN_FILE` 固定），QEMU 为内建 brd `/dev/ram0`。
- **不碰 `/dev/block/loop46`**：那是 Android「内存扩展」的 zram backing_dev，
  与 zram 共享会变成两套压缩存储互相踩盘（这是这次路线切换的直接原因，
  自研的「压缩页写裸块设备 + 自建块格式」原型已归档到分支
  `feat/memcomp-wb-bespoke` @ `7673fbe`，本分支不再扩写）。
- 页表不动：PTE 里始终是 `swp_entry(SWP_MEMCOMP, token)`，`token` 仍是
  `(cluster_id << 9) | index` 的 u32 句柄。**回写位置只进 `slot->word` 的 SWAPPED
  编码**（`mc16_swap_encode()`：type = swap 设备类型、offset = swap slot、
  byte_offset/length = packed 成员），所以 §5.2 那个「token/偏移 26 位不够」的问题
  在这个形态下不存在 —— 设备位置从来不需要进 PTE。

### 13.2 改了哪些东西

| 文件 | 补丁 | 内容 |
| --- | --- | --- |
| `mm/memcomp.c` | 0017 +118/−11、0018 +514/−24 | 观测计数器、`memcomp.wb_type=` 参数、slot 池与定向分配 glue、`memcomp_slot_dup/count/keep_cached`、`drop_swapcache_folio`、`swap_folio_alloc`、`read_swapped_page`、swapoff ops、显式触发 `memcomp_writeback_force()`、sysfs 扩展 |
| `mm/memcomp/writeback.h` | 0018 新增 132 行 | claim / revert / settle / finish 状态机 |
| `mm/memcomp/writeback_batch.h` | 0018 新增 392 行 | 成员打包、批量 `__swap_writepage()`、flush、resolve、错误回滚 |
| `mm/memcomp/drain.h` | 0018 新增 83 行 | `mc16_writeback_drain_queue()`（显式触发复用） |
| `mm/memcomp/swapoff.h` | 0018 新增 186 行 | SWAPPED 条目读回 → 重压缩 → 提交回 STORED/SAMEFILL |
| `mm/memcomp/swapoff_walk.h` | 0018 新增 122 行 | token 空间遍历（`mc16_scan_next()`） |
| `mm/memcomp/load.h` | 0017 +2、0018 +28 | 缺页读回的 `MC16_SWAPPED` 分支 |
| `mm/memcomp/storage.h` | 0017 +27 | cluster epoch（`reserved[8]` → `jiffies`），供载荷年龄分桶 |
| `mm/memcomp/access.h` | 0017 +3 | 载荷永久离开池时记年龄直方图 |
| `mm/swapfile.c` | 0018 +56 | `get_swap_page_type()`（按 type 定向取槽）+ `try_to_unuse()` 里的 `memcomp_swapoff()` |
| `include/linux/swap.h` | 0018 +8 | `get_swap_page_type()` 声明 + `!CONFIG_SWAP` stub |
| `include/linux/memcomp.h` | 0018 +8 | `memcomp_swapoff()` 声明 + stub |
| `scripts/70_qemu_boot.sh` | 本次改 | `QEMU_WRITEBACK` 写回测试（brd + swapon + MADV_PAGEOUT + 显式触发 + 逐页校验 + vmstat 证据）|
| `.github/workflows/Build_Kernel.yml` | 本次改 | 输入 `use_qemu_writeback`（默认 false）与 `QEMU_WRITEBACK/QEMU_WB_MIB/QEMU_WB_MB` |

两个补丁都是 6.6 厂商树基线（`patches/memcomp/0001..0006` 应用之后）的纯 unified diff，
`35_apply_memcomp.sh` 按序号自动收集，**改成了逐补丁 check+apply**（系列是累积的，
0002..0018 都改 0001 才创建的文件，先整体 `--check` 必然失败）。

### 13.3 关键语义

- 状态机：`MC16_STORED → MC16_WRITEBACK →（settle）→ MC16_SWAPPED`；写失败/校验失败
  走 `mc16_writeback_revert_locked()` 幂等退回 `MC16_STORED`，**payload 与 charge 不动**，
  所以**写失败不丢数据**。T（token 锁）从 claim 一直持有到 settle：槽不会停在半迁移状态。
- 打包：一页 swap page 最多 16 个成员（`MEMCOMP_WRITEBACK_PACK_MAX`），成员按压缩字节
  直接 `memcpy`；单成员压不动（length == PAGE_SIZE）时独占一页并整页解压写入。
  批量 `SWAP_CLUSTER_MAX` 页；提交前 `folio_set_reclaim()` + `__folio_mark_uptodate()`，
  flush 时 `swap_write_unplug()` → `folio_wait_writeback()`，**dirty 视为 I/O 失败**
  （`__end_swap_bio_write()` 失败会 `folio_mark_dirty()`）。
- 读回：T 下 `mc16_swap_decode()` + `memcomp_slot_dup()`（拿一个 swap slot 引用，
  防 swapoff/回收在读期间释放 backing）→ **解锁** → `__read_swap_cache_async()`
  （6.6 传 NULL vma 安全：`get_vma_policy(NULL)` 回落 `get_task_policy(current)`,
  `mm/mempolicy.c:1770-1791`/`:1996-2013`）+ `swap_readpage(page, false, NULL)` +
  `folio_lock()` → 解压 → `memcomp_slot_put()`。packed 且 slot 仍有 >2 个引用时把页留在
  swap cache（`keep_cached`），让一起变冷的邻居复用同一次设备读。
- 分配隔离：`get_swap_page_type()` 只向 `memcomp.wb_type=` 指定的设备要槽
  （`scan_swap_map_slots(si, SWAP_HAS_CACHE, n, entries, 0)`），绕过
  `get_swap_pages()` 的优先级遍历与厂商 bypass hook ——**普通分配路径零改动**，
  也不依赖 swap prio（toybox `swapon` 拒绝负数，prio 只能靠激活顺序）。
- 默认零行为变化：不传 `memcomp.wb_type=` 时 `memcomp_writeback_ready()` 为假，
  回写侧所有入口立即返回，`memcomp_slot_put*()` 保持原来的 `swap_free()`/
  `free_swap_and_cache()` 语义，计数器全 0。

### 13.4 端到端证据（QEMU，CI run 48386102744，commit `4317a01`）

装置：`-M virt` 4 vCPU / 4 GiB，内建 `brd`（不是 virtio-blk：本 defconfig 的
`CONFIG_VIRTIO_BLK=m`，QEMU 里没有用户态去 modprobe），cmdline 追加
`memcomp.wb_type=0 brd.rd_nr=1 brd.rd_size=65536`。`/init` 用裸 syscall：
写 swap header（version 1 / last_page / `SWAPSPACE2`）→ `swapon("/dev/ram0")` →
mmap 16 MiB 匿名页填确定性 pattern → `MADV_PAGEOUT` → 写
`/sys/kernel/mm/memcomp/writeback` = 4096 显式触发 → 逐页读回校验 → 打印
`/proc/vmstat` 的 `pswpout/pswpin`。

| 观测 | 值 | 读法 |
| --- | --- | --- |
| `swapon` | `Adding 65532k swap on /dev/ram0. Priority:-2 extents:1`，rc 0 | 独立 swap 设备可用 |
| 压实 | `evictions 4096`、`evicted_pages 4096` | 16 MiB 全部落进 memcomp |
| 回写 | `settled 4096`、`migrated_payload_bytes 102304`、`block_written_bytes 1081344` | 4096 个槽迁出，102 KB 压缩载荷，写在 264 个 swap 页（= 1081344/4096，每页 16 个成员） |
| 池回收 | `pool_bytes_freed 200704` | zsmalloc 净减 49 页 |
| 错误 | `write_errors 0 reverted 0 skipped 0 read_errors 0` | 无失败路径 |
| 读回 | `read_io 264`、`read_cached 3832`（合计 4096） | 264 次真设备读 + 3832 次 swap cache 命中，覆盖全部被回写页 |
| 数据 | `verified pages 4096 mismatches 0` | **逐字节一致，零损坏、无 panic** |
| 块层独立证据 | `/proc/vmstat: pswpout 0 → 264, pswpin 0 → 264` | swap 核心自己的记账，与 memcomp 计数互相独立 |
| 判据 | `writeback test: pass` | 作业为绿 |

备注：`/sys/block/ram0/stat` 恒为 0，不能当证据 —— brd 走 `submit_bh()` 不进分区统计，
所以证据改用 `/proc/vmstat`。

同一轮 S0 观测也生效：`payload_reads 4096`、`payload_releases 4096`，两者年龄桶
命中落在第 3 桶（4～8 秒，正是"压实完成 → 读回"的间隔），说明 cluster epoch 代理可用。

#### 13.4.1 四个性质各有带失败判据的用例（commit `4ab38b9` + `da05afa`）

`scripts/70_qemu_boot.sh` 现在有五个场景（`QEMU_WB_SCENARIO`），CI 输入
`use_qemu_writeback=true` + `qemu_wb_scenario=<scenario>`，每个场景都在
`writeback test:` 判 `pass` 后作业才绿（判据见
`docs/MEMCOMP-WRITEBACK-PLAN.md` §3.3.1）。全部在新内核上跑过：

| 性质 | run | 关键日志行 | 结论 |
| --- | --- | --- | --- |
| ① 普通换出不走专用设备 + 默认零变化（对照） | [48402854001](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402854001) | `pretrigger pswpout 0 pswpin 0 swaptotal 0 swapused 0`；`settled 4096 migrated 102304 written 1081344 pool 200704`；`vmstat pswpout 0 -> 264` | pass |
| ① 不指定 `memcomp.wb_type` → 入口完全不生效 | [48402871430](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402871430) | `target_type -1`；`trigger rc 19`（`-ENODEV`）；`enabled 0`；计数全 0；`mismatches 0` | pass |
| ② 写失败保数据（blkdebug 全量 EIO） | [48407786314](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48407786314) | `trigger rc 5`；`write_errors 32 reverted 497 settled 0 pool 0 readback 0`；`mismatches 0`；`pswpout 0 -> 32` | pass |
| ③ 存活 token 下 `swapoff` 目标设备 | [48402906071](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48402906071) | `swapoff rc 0`；`swapoff_entries 4096 swapoff_fail 0`；事后 `read_io` 不再增长；`swapoff used 0`；`mismatches 0` | pass |
| ④ ext4 文件 swapfile 的 extent 映射 | [48407812481](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48407812481) | `swapon rc 0`；`settled 4096`；`pswpout 0 -> 264`；`read_io 264 read_cached 3832`；`vda stat` 读 2178/写 67728 扇区；`mismatches 0` | pass |

读法：②的 `written 131072` 是"已提交给块层"的字节（提交即计），32 个请求全部
被 blkdebug 判 EIO，所以它不为 0 正是"I/O 真到了块层"的证据；数据完整性看
`settled 0` + `reverted 497` + `pool 0` + `readback 0` + `mismatches 0`。
①的 `read_io 264 + read_cached 3832 = 4096`：264 个 packed folio 走了设备读、
3832 个成员命中 swap cache。

#### 13.4.2 S2：并发、释放、泄漏、ENOSPC 与设备隔离（`QEMU_WB_SCENARIO` 扩展）

S2 又加五个场景，判据仍写在 `docs/MEMCOMP-WRITEBACK-PLAN.md` §3.3.1：

| 场景 | 证明了什么 | 判据要点 |
| --- | --- | --- |
| `release` | packed 页上一个成员被释放，不能把还活着的邻居一起拆掉 | `released members 2048`、另一半 2048 页 `mismatches 0`、`swapoff_entries 2048` |
| `race` | 回写与 fault 撞车时，页要么在 zsmalloc、要么在设备上，绝不出现空洞 | `settled>0`、`readback>0`、`mismatches 0` |
| `leak` | 进程退出与 `shmem` truncate 会把 SWAPPED 条目的引用全部还掉 | 两次 `swapoff rc 0` 且 walk 条目数为 0（漏引用会变 `-EBUSY`） |
| `mixed` | 目标设备不够大 + 部分写失败时，账要平 | `settled+reverted+skipped == 4096`、`settled+reverted == staged` |
| `isolate` | 普通换出不进专用设备；运行期改 `wb_type` 不影响已在设备上的条目 | 普通盘 `swapoff` 的 walk 条目数为 0、关闭写侧后全部页仍逐字节可读 |

内核侧为此补了 `staged` 计数器（领取成员的计数，`settled + reverted == staged`）、
`skipped` 的口径（ENOSPC 与无候选都计入，使三项之和等于请求数），以及可写的
`/sys/kernel/mm/memcomp/wb_type`（写 `none` 关闭写侧，写入前用 `get_swap_device()`
+ `SWP_WRITEOK` 校验目标设备）。

**验收（全部 `writeback test: pass`）**：
[release 48423972440](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48423972440)（`swapoff_entries 2048`、`mismatches 0`）、
[race 48419133661](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48419133661)（`settled 20461`、`read_cached 18763`、`mismatches 0`）、
[leak 48419165480](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48419165480)（两次 `swapoff` 的 walk 条目数均为 0）、
[mixed 48427058151](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48427058151)（`trigger rc 28` + `write_errors 1` + `settled 977/reverted 17/skipped 3102/staged 994`，账平）、
[isolate 48419229149](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/actions/runs/48419229149)（普通盘 `swapoff_entries 0`、关写侧后 `mismatches 0`）。
逐行日志回填在 `docs/MEMCOMP-WRITEBACK-PLAN.md` §3.4，这轮暴露的三个 harness 现象（两个根因）记在 §3.3.3。

### 13.5 仍未移植（显式记录，不静默降级）

- **没有自动触发**：6.12 的 feedback 控制器（`feedback_values/drain_next/budget_values/
  carry/level_floor`）、gate/per-node scope 节拍、delayed drain worker（200ms）、
  `mm/vmscan.c` 的高压判定（`memcomp_writeback_high_pressure()`，+85 行）都**未移植**。
  当前只有 `memcomp.wb_type=` + 写 sysfs 的显式触发，所以 **R1 的 OOM 风险只是收窄、
  没有消除**；不要对外承诺"低内存自动救急"。
- **defrag 未移植**（`defrag.h` 164 行 / `memcomp_pool_compact()`），zsmalloc 碎片仍不可整理。
- **真机未验证**：`/data` swapfile + f2fs pin + 实际回写/读回都需要真机，**需要用户批准**。

### 13.6 怎么复现

```bash
# 构建 + QEMU 写回测试（本分支 MEMCOMP_WITH_ZRAM 在 workflow 里硬编码 true，
# 所以 use_lz4kd 必须为 true）
gh workflow run Build_Kernel.yml --ref feat/memcomp-wb \
  -f use_memcomp=true -f use_lz4kd=true -f kernel_name=Mi15-Dada-Memcomp \
  -f use_qemu_boot=true -f qemu_init_mode=idle -f use_qemu_writeback=true

# 本地只跑脚本（需要 Image + qemu-system-aarch64 + aarch64 交叉 gcc）
QEMU_WRITEBACK=true QEMU_WB_MIB=16 QEMU_WB_MB=64 bash ./scripts/70_qemu_boot.sh
```

判据：`writeback test: pass`；日志里 `settled > 0`、`mismatches 0`、
`pswpout` 增长、`read_io + read_cached == settled`。

## A6 可达性判别实验（2026-12-10，QEMU `QEMU_INIT_MODE=zap_cows`）

parity 审计把 A6 列为「唯一 (a) 可达的数据正确性缺陷」：我们的 `0004` 在
`zap_pte_range()` 的 `is_memcomp_entry()` 分支漏了上游的
`if (!nr) nr = 1; if (!should_zap_cows(details)) continue;`。
`0008-mm-memcomp-keep-the-zap-cow-guard.patch` 修掉了它。本实验用来回答
「这个缺陷是否真的可达、是否真丢数据」，而不只是形状对齐。

### 触发路径

`even_cows=false` 的 `unmap_mapping_range()` 在 6.6 上有三条路：
`mm/memory-failure.c:1734`（要 hwpoison 注入）、`invalidate_inode_pages2_range()`
（`mm/truncate.c:698`，用户态经 O_DIRECT 写或 NFS/PNFS 失效）、以及
`shmem_fallocate()` 的挖洞分支（`mm/shmem.c:3093-3096`，
`unmap_mapping_range(mapping, unmap_start, ..., 0)`）。第三条不需要块设备，
在 initramfs 里挂一个 tmpfs 就能走到。

### 测试设计（分支 `feat/memcomp-zap-verify`，提交 `0a779e1`）

1. `mount tmpfs` → 4 MiB 文件 → `mmap(MAP_PRIVATE)` → 1024 页写低熵可压缩
   pattern（页头 `ver`/`guard` 唯一，64 B 模板重复；实测 51:1 压缩，不会
   `-E2BIG` 弹回 zram0）。
2. `madvise(MADV_PAGEOUT)` 把 1024 页压成 memcomp token，要求
   `stored_pages >= 256` 才算覆盖成立（实测一次 `MADV_PAGEOUT` 就 1024/1024）。
3. 对前 512 页 `fallocate(FALLOC_FL_PUNCH_HOLE|FALLOC_FL_KEEP_SIZE)`，后 512 页
   作对照。
4. 逐页读回校验；`PUNCHED_MISMATCH>0` 判 `BUG_REPRODUCED`，全 0 判
   `PASS_PRESERVED`，`UNPUNCHED_MISMATCH>0` 判 `INVALID`（测试自身坏了）。

### 两条 CI（同一提交，唯一变量 = 0008）

| run | 参数 | 结果 |
| --- | --- | --- |
| `48501075723` | 全修（含 0008） | `PUNCHED_MISMATCH=0 UNPUNCHED_MISMATCH=0 STORED=1024` → `VERDICT PASS_PRESERVED` |
| `48501095297` | `use_memcomp_patch_skip=0008` | `PUNCHED_MISMATCH=512 UNPUNCHED_MISMATCH=0 STORED=1024` → `VERDICT BUG_REPRODUCED` |

跳过 0008 时被 punch 的 512 页**全部丢失**（`first_off=3`：`ver` 最高字节 0x5a 变 0，
读回的是文件 hole 的零页），未 punch 的 512 页 0 失配；两臂 dmesg
`WARNING: CPU:|kernel BUG at |BUG: ` 计数均为 0。`AnonPages` 全修 4004 kB
vs 对照 1940 kB（对照少了约 512 页匿名页）。

### 结论

- **A6 可达，且是真正的私有数据丢失**，`0008` 是 bug 修复而不是防御性加固；
  它已随 main `91d0417` 合入。
- 该实验同时修掉一个既有 harness 潜伏 bug：`QEMU_SCUDO_ARM` 原来无条件校验，
  而 workflow 默认传 `both`，使任何非 `scudo_race` 的 QEMU dispatch
  （含 `idle`/`pressure`）在启动前就失败；现在只在 `scudo_race` 模式校验。
- 复现命令：

  ```bash
  gh workflow run Build_Kernel.yml --ref feat/memcomp-zap-verify \
    -f use_memcomp=true -f use_lz4kd=true -f use_qemu_boot=true \
    -f qemu_init_mode=zap_cows -f qemu_scudo_seconds=180
  # 对照臂再加 -f use_memcomp_patch_skip=0008
  ```
