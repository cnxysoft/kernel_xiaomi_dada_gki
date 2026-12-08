# memcomp 回移到 6.6：可行性与难点

> 状态：**实验分支 `feat/memcomp-experiment`**。产物不进 main。
> 本文记录的是 2026-12 的实测结果，不是设想。

## 1. 结论先行

**可行，但不是「打个补丁」那么简单。** 公开的 6.6 移植确实存在且**不含任何厂商私有代码**，
但它是针对**更新的 android15-6.6** 做的，和本仓库的基线（`android15-6.6-2026-01_r37` / 6.6.118）
之间有两处硬冲突，必须先解决才能编过。

## 2. 找到的公开 6.6 移植

| 项 | 值 |
|---|---|
| 仓库 | `walunt236/oppo_oplus_realme_sm8750` |
| 内容 | `other_patch/memcomp/memcomp-overlay.tar.gz`（52 个整文件） |
| 应用方式 | `scripts/features/memcomp.sh`：`tar --touch -xzf` 直接覆盖源码树 |
| 规模 | 与 ACK 6.6.118 逐文件 diff 后得到 `/root/gki-work/mc66-memcomp.patch`（约 470 KB） |

**与 ACK 6.6.118 逐文件 diff 的结论：零厂商代码。**
改动全部是 memcomp 本身：

| 文件 | 行数变化 |
|---|---|
| `mm/vmscan.c` | +399 |
| `mm/userfaultfd.c` | +164 |
| `mm/task_mmu.c` | +176 |
| `mm/shmem.c` | +151 |
| 其余 48 个文件 | 少量 |

上游 memcomp 源码是 `ltcdz5/memcomp`（分支 `port/6.1-sm8650`，`patches/6.1/*`），
即**先有 6.1 实现，再由别人回移到 6.6**。

## 3. 实测编译错误（本地跑出来的真实报错）

在 ACK 6.6.118 上应用 overlay 后编译，22 处错误，分三类：

### 3.1 vendor hook 缺失（占绝大多数）

```
mm/vmscan.c:2458: error: call to undeclared function 'trace_android_vh_handle_folio_writeback'
mm/vmscan.c:5751: error: call to undeclared function 'trace_android_vh_isolate_folio_type'
mm/vmscan.c:6014: error: call to undeclared function 'trace_android_rvh_mglru_shrink_spec_lru'
mm/vmscan.c:6951: error: call to undeclared function 'trace_android_rvh_shrink_spec_lru'
mm/vmscan.c:6957: error: call to undeclared function 'trace_android_vh_reclaim_before_kswapd'
mm/vmscan.c:8059: error: call to undeclared function 'trace_android_rvh_kswapd_shrink_node_bypass'
mm/vmscan.c:2458: error: call to undeclared function 'trace_android_vh_task_mem'
```

`trace_android_vh_*` / `trace_android_rvh_*` 是 GKI 的 **vendor hook**。
这些具体 hook（`task_mem`、`handle_folio_writeback`、`isolate_folio_type`、
`mglru_shrink_spec_lru`、`reclaim_before_kswapd`、`kswapd_shrink_node_bypass`）
是**后期 android15-6.6 才加的**，2026-01 的 r37（6.6.118）里没有。

### 3.2 SUSFS 的结构体字段缺失

```
fs/proc/task_mmu.c:139: error: no member named 'locked_vma' in 'struct proc_maps_private'
fs/proc/task_mmu.c:159: error: no member named 'mmap_locked' in 'struct proc_maps_private'
fs/proc/task_mmu.c:253: error: no member named 'last_pos' in 'struct proc_maps_private'
fs/proc/task_mmu.c:188: error: call to undeclared function 'lock_next_vma'
```

overlay 里的 `fs/proc/task_mmu.c` **本身就带着 SUSFS 的改动**
（`locked_vma` / `mmap_locked` / `last_pos` 是 SUSFS 给 `proc_maps_private` 加的字段）。
⇒ **那份 overlay 是从一棵「已经打好 SUSFS」的树上取的**，
直接 `tar --touch` 覆盖到没打 SUSFS 的树，结果就是这里报错；
反过来在打了 SUSFS 的树上覆盖，又会把 SUSFS 的其它修改一起覆盖掉。

### 3.3 小结

| 冲突 | 表现 | 方向 |
|---|---|---|
| vendor hook 版本 | 调用了本基线没有的 hook | 换更新的基线，或自己补 hook |
| SUSFS 结构体 | overlay 的 `task_mmu.c` 含 SUSFS 字段 | 手工合并，不能整文件覆盖 |

## 4. 三条可行路线

| 路线 | 做法 | 成本 | 风险 |
|---|---|---|---|
| **A. 换基线** | 基线升到 `android15-6.6-2026-07_r12`（6.6.139，KMI 仍是 android15-8），并带上本仓库的 ashmem 兼容层补丁（`patches/0004`） | 低 | 低（KMI 代际不变，vendor 模块照旧） |
| **B. 补 hook** | 在 6.6.118 上把 memcomp 用到的 `trace_android_vh_*` / `rvh_*` 自己在 `include/trace/hooks/vendor_hooks.h` 里声明并加调用点 | 中 | 中（hook 语义要自己对齐，写错了会影响回收路径） |
| **C. 从 6.1 重做** | 用 `ltcdz5/memcomp` 的 `patches/6.1/*` 重新回移到 6.6，而不是套 6.6 overlay | 高 | 高（memcomp 本身依赖 6.1 的内存回收细节） |

**推荐 A + 手工合并**：先升基线（这样 vendor hook 都在），
再把 overlay 里 `fs/proc/task_mmu.c` 的 SUSFS 部分和本仓库的 SUSFS 改动**手工三方合并**。

## 5. 另一个硬约束：与 SUSFS 互斥

上游那套配置里 **memcomp 和 SUSFS 是二选一**（`memcomp.sh` 会同时关掉 SUSFS，
并把 `ZRAM=n` / `ZSWAP=n`）。

而本仓库的默认特性里 SUSFS 是开的（root 隐藏），
所以「memcomp + SUSFS」不是开两个开关的事，
**必须先解决 `fs/proc/task_mmu.c` 的合并冲突**，再决定二者的取舍。
这也正好解释了为什么这轮只把它留在实验分支。

## 6. 当前状态

- 分支：`feat/memcomp-experiment`（与 `main` 同点，**零提交**，main 不含任何 memcomp 文件）
- 本地工作区：`/root/gki-work/mc66`（已应用 overlay 的树）、`/root/gki-work/mc66-out`（编译目录）、
  `/root/gki-work/mc66-memcomp.patch`（470 KB 差分）
- 编译状态：**失败**（22 处错误，见第 3 节），日志 `/root/gki-work/mc66_build2.log`
- 尚未做：路线 A 的基线升级 + `task_mmu.c` 手工合并
