# zram 双重压缩（multi-comp）

> 分支：`feat/zram-multicomp`。做的事只有一件：**lz4kd 做主压缩器、zstd 做二级压缩器**，
> 冷页（按访问时间判定 idle）在运行时被重新压缩一遍，换出更多可用内存。
> 内核配置改动在 `config/dada.config`（ACK 底座）和 `config/vendor-lz4kd.config`（厂商底座），
> 用户态由 `scripts/zram-multicomp.sh` 驱动（可装成 KernelSU / Magisk 模块，见第 5 节）。
>
> **与 memcomp 实验互斥**：memcomp 要求 `CONFIG_ZRAM=n`，本方案要求 `CONFIG_ZRAM=y`，
> 两者不能同内核，也不要同时合进 main（见第 8 节）。

## 0. 一句话结论

android15-6.6（ACK）和厂商 6.6.144 树里，zram 的 double compression 是**内核只给接口、策略全在用户态**：
内核提供 `/sys/block/zram0/recomp_algorithm` 注册二级压缩器、`/sys/block/zram0/idle` 按年龄标记冷页、
`/sys/block/zram0/recompress` 触发一遍重压缩，**它自己不会定时去压**。所以本分支 = 打开正确的 Kconfig +
一个保守的、失败就退回单压缩器的守护进程。

## 1. 为什么需要用户态守护进程

6.6 的 zram 没有“后台自动把冷页转成 zstd”的机制（6.12 也仍然由用户态写 `recompress` 触发，
只是 6.12 多了 `max_pages` 之类的限流参数，6.6 没有）。内核侧的三个 sysfs 节点分工是：

| 节点 | 谁写 | 作用 |
| --- | --- | --- |
| `recomp_algorithm` | 用户态 | 注册二级压缩器（`algo=zstd priority=1`）；**必须在 `disksize` 之前写**，否则 `-EBUSY` |
| `idle` | 用户态 | `all` 或秒数：把“最近 N 秒没被访问过”的 slot 打上 `ZRAM_IDLE` 标记；秒数形式只在 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME` 打开时可用 |
| `recompress` | 用户态 | 全表扫一遍，把带 `ZRAM_IDLE`（或 `ZRAM_HUGE`）的 slot 用二级压缩器重压 |

也就是说：**内核不决定“多久压一次、压哪些页”，这些都在我们的脚本里**。脚本的默认值刻意保守
（idle ≥ 1 小时、30 分钟一轮、只重压当前压缩后仍 ≥ 2 KiB 的页），见第 5 节。

## 2. 6.6 接口核实（不要拿 6.12 / 上游 vanilla 的经验硬套）

这一节是写代码前对着真实源码核过的结论，引用行号来自本仓库实际会构建的两个树。
**最容易踩的坑**：上游 vanilla `v6.6.0` 根本没有 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME` 这个符号，
而本仓库的两个底座（ACK android15-6.6 和厂商 6.6.144）都做了 backport —— 所以配置必须按**底座**写，
不能按 vanilla 写。

### 2.1 三个基线的差异

| 项 | 上游 `v6.6.0` | ACK `android15-6.6`（6.6.118） | 厂商 `lineage-23.2`（6.6.144） |
| --- | --- | --- | --- |
| 访问时间符号 | 没有；藏在 `CONFIG_ZRAM_MEMORY_TRACKING`（`depends on ZRAM && DEBUG_FS`） | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME`，`depends on ZRAM`（`drivers/block/zram/Kconfig:70-74`）；`ZRAM_MEMORY_TRACKING` 改成 `select` 它 | 同 ACK，符号在 `Kconfig:72-74`（`ZRAM_MULTI_COMP` 在 `Kconfig:91-98`） |
| `idle` 秒数可用条件 | `CONFIG_ZRAM_MEMORY_TRACKING` | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME`（`zram_drv.c:340-344`） | 同 ACK |
| per-slot 访问时间 | `ktime_t ac_time`（受 `ZRAM_MEMORY_TRACKING` 控制） | 同字段，受 `ZRAM_TRACK_ENTRY_ACTIME` 控制（`zram_drv.h`） | 同 ACK（`zram_accessed()` `zram_drv.c:178-182`） |
| `recomp_algorithm` / `recompress` 参数 | 6.6 形态 | 6.6 形态 | 6.6 形态（`zram_drv.c:1077`、`:1742`） |
| `max_pages` 限流 | 无 | 无 | 无（`recompress_store()` 里只有 `type` / `threshold` / `algo`） |
| 二级压缩器上限 | `ZRAM_MAX_COMPS=4`（1 主 + 3 次，`ZRAM_SECONDARY_COMP=1`） | 同 | 同（`zram_drv.h:96-105`） |

结论：**本仓库两个底座都用 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`**；`CONFIG_ZRAM_MEMORY_TRACKING` 不要开
（它只多出 debugfs 的 `block_state`，还要额外拉 `DEBUG_FS`）。

**这条结论的确认方法与适用边界**（换底座/换分支时请重做这一步）：

- 判据是**树里有没有这个 Kconfig 符号**，不是“6.6 有没有”。本仓库实际构建的厂商树
  `3aTup0k/android_kernel_qcom_sm8750@lineage-23.2`（6.6.144）里它真实存在：
  `Kconfig:72-74` 声明，`zram_drv.h` 的 `struct zram_table_entry.ac_time`、
  `zram_drv.c` 的 `zram_accessed()` / `mark_idle()` / `idle_store()` 都受它控制，
  所以 vendor 分支断言 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y` 是有效的（不是写了也白写）。
- 如果将来换到的树**没有**这个 backport（例如纯上游 `v6.6.0`）：config 里的
  `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y` 留着无害（kconfig 对未知符号只是忽略），
  但**必须同时删掉 `scripts/60_build.sh` 里对应的 `assert_config`**，否则构建会在断言处失败。
  同样地，那种树上要开访问时间得改用 `CONFIG_ZRAM_MEMORY_TRACKING=y`（代价是多拉 `DEBUG_FS`）。
- 反向也成立：断言存在的前提是“符号存在”，不是“符号被写进 fragment”。
  `scripts/60_build.sh` 的 vendor 分支断言在 `USE_LZ4KD=true` 块里，ACK 分支在 `else` 块里，
  两处都只断言本分支真正依赖的符号（`ZRAM` / `MULTI_COMP` / `TRACK_ENTRY_ACTIME` / `CRYPTO_ZSTD`）。

### 2.2 源码里的关键行为（决定了脚本必须怎么写）

1. **`recomp_algorithm` 必须早于 `disksize`。**
   `__comp_algorithm_store()`（厂商树 `zram_drv.c:1022-1035`）在 `down_write(&zram->init_lock)` 之后检查
   `if (init_done(zram)) { pr_info("Can't change algorithm for initialized device\n"); return -EBUSY; }`。
   `disksize_store()` 一旦写入，`init_done` 就是真，之后写 `recomp_algorithm` 只会得到 `EBUSY`
   （用户态看到 `write error: Device or resource busy`），**且已被 Android 初始化过的 zram 只能重建
   （swapoff → reset → 重设）才能再注册二级压缩器** —— 这正是守护进程要处理 `EBUSY` 的原因。

2. **二级压缩器必须在 `disksize` 之前注册，否则 `recompress` 是安全但无效的空转。**
   `disksize_store()` → `zram_init_device()` 里：
   `for (prio = 0; prio < ZRAM_MAX_COMPS; prio++) { if (!zram->comp_algs[prio]) continue; comp = zcomp_create(zram->comp_algs[prio]); ... num_active_comps++; }`
   也就是说压缩器的 `struct zcomp` 实例是在这里创建的。`zram_recompress()` 里
   `for (; prio < prio_max; prio++) { if (!zram->comps[prio]) continue; ... }`，
   所以“只注册了主压缩器”时写 `recompress` **不会崩，只会白扫一遍全表然后什么都不做。**

3. **`recompress` 是同步全表遍历，6.6 没有限流参数。**
   `for (index = 0; index < nr_pages; index++)`，逐 slot 加锁、必要时
   `cond_resched()`，全程持有 `init_lock` 的读锁。一遍的开销与 zram 大小成正比
   （12 GiB = 3,145,728 个 slot，16 GiB = 4,194,304 个），是“秒级”的操作，不适合放在前台/低电量时跑。

4. **`threshold` 是“当前压缩后大小”的水位，不是“页大小”，也不是年龄。**
   `if (comp_len_old < threshold) return 0;`（旧对象本来就小于水位就跳过）；
   重压之后 `if (threshold && comp_len_new >= threshold) continue;`（新对象没小于水位就保留旧的）。
   另外 `if (threshold >= huge_class_size) return -EINVAL;` 在校验阶段就会拒绝 ——
   默认 2048 远小于 `huge_class_size`（通常 4096 量级），是安全值。

5. **`idle` 的语义。**
   `idle_store()` 接受字面量 `all`，或一个秒数（仅当 `IS_ENABLED(CONFIG_ZRAM_TRACK_ENTRY_ACTIME)`，
   否则秒数返回 `-EINVAL`，`zram_drv.c:340-344`）。写秒数时内核 `mark_idle()` 扫全表：
   `is_idle = !cutoff || ktime_after(cutoff, zram->table[index].ac_time)`，`cutoff = now - N 秒`；
   `ac_time` 由每次访问（`zram_accessed()`）更新，`zram_free_page()` 清掉。
   注意：**`idle` 节点本身在 6.6 上一直存在**（`static DEVICE_ATTR_WO(idle);` 不在任何 `#ifdef` 里），
   “节点存在”不代表“秒数可用”——用户态唯一可靠的判断是**写一次秒数看返回值**。
   守护进程就是这么做的：写失败就退回 manual 模式并打印原因。

6. **页优先级。** `zram_set_priority()` 记录每个 slot 是用哪个压缩器压的；重压时
   `if (prio <= zram_get_priority(zram, index)) continue;`，所以同一个页不会被 zstd 反复压，
   只有“当前仍由低优先级压缩器压着”的页才会被尝试。

7. **`recompress` 要求设备已初始化**（`if (!init_done(zram)) return -EINVAL;`），
   即 `disksize` 已经写入。所以守护进程必须等 swap 起来之后再触发，不能更早。

### 2.3 `lz4kd` 补丁与 zstd 的关系

`scripts/30_apply_lz4kd.sh` 拉下来的 `lz4kd.patch`（SukiSU_patch，`other/zram/zram_patch/6.6/lz4kd.patch`）
只改 `lib/Kconfig`、`lib/Makefile`、`crypto/Kconfig`、`crypto/Makefile`、`drivers/block/zram/Kconfig`
（`ZRAM` 的 `depends`、默认压缩器选项 `ZRAM_DEF_COMP_LZ4K/LZ4KD/DEFLATE`）、`drivers/block/zram/zcomp.c`
（注册 `lz4k` / `lz4kd`）和 `kernel/module/main.c`（把树内 zram 模块拉黑）。
它**不碰 `zram_drv.c` / `zram_drv.h`**，所以 double compression 的逻辑完全来自底座树本身，补丁与它不冲突。

## 3. 配置改动

### 3.1 改了哪些文件和哪些符号

| 文件 | 改动 | 为什么 |
| --- | --- | --- |
| `config/dada.config` | 新加 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`；把 zstd 注释改成“二级压缩器” | ACK 底座的 fragment；`MULTI_COMP` 早就开着，缺的是访问时间与二级压缩器的 crypto 后端 |
| `config/vendor-lz4kd.config` | 新加 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`、`CONFIG_CRYPTO_ZSTD=y`、`CONFIG_ZSTD_COMPRESS=y`、`CONFIG_ZSTD_DECOMPRESS=y` | 默认 CI 走厂商底座；这个文件是 zram 相关符号真正生效的地方 |
| `config/vendor-zram-builtin.config` | 只加注释，**故意不加 ACTIME** | 这个变体不开二级压缩器（没有 zstd，也没有守护进程），开 ACTIME 只会白付每 slot 8 字节 |
| `scripts/60_build.sh` | vendor 分支的 `USE_LZ4KD` 断言块、ACK 分支各加 `CONFIG_ZRAM_MULTI_COMP=y` / `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y` / `CONFIG_CRYPTO_ZSTD=y` | fragment 里写了不等于 `olddefconfig` 之后还在（符号可能被 `depends` 静默丢掉），构建期断言才是真校验 |
| `scripts/zram-multicomp.sh` | 新增：用户态守护进程 + 模块安装（第 5 节） | 内核不会自己压冷页 |
| `scripts/selftest_zram_multicomp.sh` | 新增：本地静态自检（第 6.1 节） | 本机不编内核，用假 sysfs 跑行为测试 |

合并后的关键行（`config/dada.config` 与 `config/vendor-lz4kd.config` 一致）：

```diff
 CONFIG_ZRAM=y
 CONFIG_ZRAM_WRITEBACK=y
 CONFIG_ZRAM_MULTI_COMP=y
+CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y
 CONFIG_ZRAM_DEF_COMP_LZ4KD=y
 ...
 CONFIG_CRYPTO_LZ4KD=y
+CONFIG_CRYPTO_ZSTD=y
+CONFIG_ZSTD_COMPRESS=y
+CONFIG_ZSTD_DECOMPRESS=y
```

`CONFIG_ZRAM_DEF_COMP_ZSTD` **保持 off**：zstd 只是二级压缩器，默认压缩器必须还是 lz4kd，
否则新写入的页会直接进 zstd，等于把“热页用快压缩器”这个前提丢掉了。

### 3.2 `scripts/50_config.sh` 的合并方式（为什么不会出现重复键）

它**不是** `merge_config.sh` 那种“后出现的覆盖前面”的叠加器，而是：

1. 把选中的 fragment 拼起来，抽出所有 `CONFIG_*` 符号名
   （`scripts/50_config.sh:69`，`sed -n -E 's/^(# )?(CONFIG_[A-Za-z0-9_]+)(=.*| is not set).*/\2/p' | sort -u`）；
2. 用内联 python3 把上游 `gki_defconfig` 里**这些符号的所有行删掉**（`scripts/50_config.sh:73`）；
3. 再把 fragment 原样 `cat` 到末尾（`scripts/50_config.sh:100`）。

结果是“fragment 里的行说了算”，上游同名行不可能残留成重复键。
所以新增符号只要写进 fragment 就行，不需要改 `gki_defconfig`；反过来说，
**如果某个符号没写进 fragment，上游的值会原样保留**（例如 `ZRAM_MEMORY_TRACKING` 保持上游值）。
厂商路径下真正的 fragment 是 `config/vendor.config` 加上按开关追加的 `vendor-lz4kd.config` 等
（`scripts/50_config.sh:41-65`）。

### 3.3 zstd 的负压缩等级（可选调优）

`patches/0002-crypto-zstd-negative-compression-level.patch` 把 zstd 的等级做成了模块参数：

```sh
cat /sys/module/zstd/parameters/comp_level     # 默认 3
echo -1 > /sys/module/zstd/parameters/comp_level
```

负值是 zstd 的 “fast mode”（`-1` 最快），等级会被 clamp 到 `[zstd_min_clevel(), zstd_max_clevel()]`。
`zstd_params()` 在**每次压缩**时读取（`crypto/zstd.c` 的 `__zstd_compress()`），所以改完对后续压缩立即生效；
但 zstd 的 workspace 是在 `zstd_comp_init()` 里按**当时**的等级分配的 ——
**不要在上电后把等级调到比初始化时更大**，负等级只会让 workspace 更小，是安全方向。
冷页用 `-1`/`-2` 可以明显省 CPU，压缩比略降；想省内存就保持 3。
（这条调优不改配置、不写脚本，默认不动。）

## 4. 代价

### 4.1 内存：`CONFIG_ZRAM_TRACK_ENTRY_ACTIME` 每 slot +8 字节

`struct zram_table_entry` 由 `{ union { handle; element; }（8B） + flags（8B） }` 变成再加一个 `ktime_t ac_time`（8B）
→ 16B 变 24B。表在写 `disksize` 时一次性分配（`kvcalloc(nr_pages, sizeof(*table))`），
所以是**开机就付**的固定开销：

| zram 大小 | slot 数（4 KiB 页） | 多付内存 |
| --- | --- | --- |
| 4 GiB | 1,048,576 | +8 MiB |
| 6 GiB | 1,572,864 | +12 MiB |
| 8 GiB | 2,097,152 | +16 MiB |
| 12 GiB | 3,145,728 | +24 MiB |
| 16 GiB | 4,194,304 | +32 MiB |

设备（16 GB 内存）上 zram 通常是 12 GiB 左右，即 +24 MiB 量级。
这 24 MiB 换来的是“能判断哪些页是冷的”，没有它 multi-comp 就只剩手动 `type=huge` 可用（见 4.4）。

### 4.2 CPU 与延迟

- **`recompress` 一遍 = 全表扫描 + 只对候选页做一次 zstd 压缩**。12 GiB 即 3.1M 个 slot 的遍历本身
  是毫秒级～几十毫秒级，真正耗时的是被选中的冷页（默认要求当前压缩后 ≥ 2 KiB）的 zstd 压缩。
  实测数据要真机测，这里不给假数字。
- **换入（swap-in）延迟**：被 zstd 压过的页解压比 lz4kd 慢。收益是同样内存能多存页，
  代价是这些冷页被换回时慢一点 —— 这正好符合“冷页”的定义，所以默认门槛（idle ≥ 3600s、
  压缩后 ≥ 2 KiB）才定得这么保守。
- **不建议**把 `INTERVAL_SECS` 调到几分钟级：每一轮都要扫全表，且会在 swap 上产生读写竞争。

### 4.3 已知的取舍

- `ZRAM_MULTI_COMP=y` 会让 `struct zram` 里多出 `comps[4]`、`comp_algs[4]`，每设备几十字节，可忽略。
- 6.6 没有 `max_pages`：一轮 `recompress` 是“能压多少压多少”，没有分批限流。真机上如果发现
  一轮明显卡顿，正确的做法是**调大 `IDLE_SECS` / 调大 `THRESHOLD_BYTES` / 拉长 `INTERVAL_SECS`**，
  而不是改内核（本仓库不改 `zram_drv.c`）。

### 4.4 不开 ACTIME 时的退化方案

如果没有 ACTIME（例如某个底座没 backport，或用户故意关掉），`recompress` 仍然可以用
`type=huge`（只处理内核判定的“不可压缩大页”）或干脆手动 `echo threshold=N > recompress`
（没有 `type=idle` 过滤，等于对全表所有页试一遍 zstd）。
守护进程检测到这种情况会进入 **manual** 模式：只注册二级压缩器，**不自动重压**，并打印手动命令。
这样即使内核不支持访问时间，也不会在用户不知情的情况下每 30 分钟扫一次全表。

## 5. 用户态守护进程 `scripts/zram-multicomp.sh`

### 5.1 为什么是 KernelSU / Magisk 模块，而不是 init service

- 加一个 `init.rc` 服务要改 ramdisk（`vendor_boot` / `init_boot`），意味着本仓库的产物
  （`boot.img` / `AnyKernel3`）之外还要重打包并刷另一个分区，回滚也麻烦；
- KSU/Magisk 模块是 `/data/adb/modules/...` 下一组脚本，**卸载 = 删目录 + 重启**，
  完全可逆，不需要重刷任何镜像；
- 时序上也能满足“在 zram 初始化之前/之后都能工作”（见 5.3）。

### 5.2 安装

```sh
# 方式 A：直接装成 KernelSU / Magisk 模块（推荐）
su -c 'sh /data/local/tmp/zram-multicomp.sh install'
reboot
# 装好的模块：/data/adb/modules/zram-multicomp/
#   module.prop  post-fs-data.sh  service.sh  uninstall.sh  zram-multicomp.sh
# 日志：/data/adb/modules/zram-multicomp/daemon.log
```

`install` 只写 `/data/adb/modules/zram-multicomp` 这一个目录（`ADB_ROOT` 可覆盖，自检脚本用它指向临时目录）；
`uninstall` 校验路径必须在 `*/adb/modules/*` 之下才肯删。

### 5.3 两个入口与竞态

Android 的 zram 由 init/fs_mgr 在 **post-fs-data** 阶段按 fstab 的 swap 条目初始化
（写 `disksize`、`mkswap`、`swapon`）。KSU/Magisk 模块的 `post-fs-data.sh` 也在同一阶段跑，
**顺序不保证**，所以 `early` 必须两种顺序都能处理：

| 情况 | `early` 的行为 |
| --- | --- |
| `disksize == 0`（我们跑在 fs_mgr 之前） | 直接注册 `algo=zstd priority=1`，之后 fs_mgr 写 `disksize` 时会把两个压缩器一起建好（**理想路径**） |
| `disksize > 0`（已被 fs_mgr 初始化） | 写 `recomp_algorithm` 会 `EBUSY`。若 `REINIT_ON_EBUSY=1` 且开机时间 ≤ `REINIT_MAX_UPTIME`（默认 120 s），就 `swapoff → reset=1 → 注册 zstd → 恢复 disksize → mkswap → swapon` 重建 zram；否则放弃（**mode=disabled**，并说明“太晚了”） |

`service.sh` 只是 `nohup` 跑 `daemon`：等 `/proc/swaps` 里出现 zram 才开工，所以不需要和 `early` 抢时序。

### 5.4 状态机（`/data/adb/zram-multicomp/state`）

| mode | 含义 | 谁写 |
| --- | --- | --- |
| `idle` | 二级压缩器已注册、`idle` 阈值可写 → `daemon` 会定时自动重压 | `early` |
| `manual` | 二级压缩器已注册，但 `idle` 不可用（内核拒绝秒数，或节点缺失）→ **不自动重压**，打印手动命令 | `early` / `daemon`（运行中降级） |
| `disabled` | 不具备条件（缺 `MULTI_COMP` 节点 / 缺 zstd / 重建失败 / 太晚）→ 完整原因在 `reason=` 里 | `early` |

任何失败路径都只写状态 + 打日志，**不改回单压缩器**：最坏情况就是“内核有 zstd 但没人用它”，
主压缩器（lz4kd）与 swap 完全不受影响。

### 5.5 默认参数（全部可用环境变量覆盖）

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `ZRAM_DEV` | `zram0` | sysfs `/sys/block/zram0`，swap 设备 `/dev/block/zram0` |
| `PRIMARY_ALGO` | `lz4kd` | 只用于日志/提示，内核默认压缩器由 `CONFIG_ZRAM_DEF_COMP_LZ4KD` 决定 |
| `SECONDARY_ALGO` | `zstd` | 二级压缩器，必须出现在 `comp_algorithm` 列表里 |
| `SECONDARY_PRIO` | `1` | `ZRAM_SECONDARY_COMP`，6.6 上从 1 开始 |
| `IDLE_SECS` | `3600` | 只重压 ≥1 小时没被访问的页；`0` = 全部（不建议） |
| `THRESHOLD_BYTES` | `2048` | 只处理**当前压缩后**仍 ≥2 KiB 的对象，且重压后必须 <2 KiB 才保留 |
| `INTERVAL_SECS` | `1800` | daemon 每 30 分钟一轮 |
| `REINIT_ON_EBUSY` | `1` | 允许在开机早期重建 zram |
| `REINIT_MAX_UPTIME` | `120` | 开机超过 120 秒就不再重建（避免用户态已换页后 reset） |
| `SWAP_WAIT_SECS` | `600` | daemon 等 zram 出现在 `/proc/swaps` 的上限 |
| `RUN_PASSES` | `0` | 0 = 一直循环；>0 = 跑这么多轮后退出（自检用） |
| `ADB_ROOT` | `/data/adb` | 模块目录与状态目录的根 |

命令行：

```sh
sh zram-multicomp.sh early      # post-fs-data：注册二级压缩器（处理 EBUSY 重建）
sh zram-multicomp.sh daemon     # late_start：定时 idle 标记 + recompress
sh zram-multicomp.sh status     # 只读：节点、算法、状态、mm_stat
sh zram-multicomp.sh stop       # 停 daemon（写 disable 标记）
sh zram-multicomp.sh install    # 装成 KSU/Magisk 模块
sh zram-multicomp.sh uninstall  # 卸载模块（只删 /data/adb/modules/zram-multicomp）
sh zram-multicomp.sh rollback   # 卸载 + 说明内核侧怎么回滚
```

`status` 输出的 `state=` 一行就是第 5.4 节的状态机；`daemon.log` 是每次 `early` / `daemon` 的动作流水。

## 6. 验证

### 6.1 本地静态自检（不需要内核树、不需要设备）

```sh
bash scripts/selftest_zram_multicomp.sh
```

它做四件事：

1. **配置片段 lint**：`config/dada.config`、`config/vendor-lz4kd.config` 里必须出现
   `ZRAM=y`、`ZRAM_MULTI_COMP=y`、`ZRAM_TRACK_ENTRY_ACTIME=y`、`ZRAM_DEF_COMP_LZ4KD=y`、
   `CRYPTO_LZ4KD=y`、`CRYPTO_ZSTD=y`、`ZSTD_COMPRESS=y`、`ZSTD_DECOMPRESS=y`；
   不许出现 `ZRAM_DEF_COMP_ZSTD=y`、`CONFIG_ZRAM=n`、`# CONFIG_ZRAM is not set`；不许重复符号；
   畸形行会打印 WARN（属于 zram/zstd 的畸形行直接失败）。
2. **真跑 `scripts/50_config.sh`**：拿两个假内核树（ACK / vendor 各一个，里面放一份带
   `# CONFIG_ZRAM_TRACK_ENTRY_ACTIME is not set` 的上游 `gki_defconfig`）跑真实合并脚本，
   断言合并结果里每个新符号**恰好出现一次**、上游的同名行没有残留。
3. **`sh -n` + bashism 检查**：守护进程必须是 POSIX sh（设备上只有 `/system/bin/sh`，没有 bash）。
4. **行为测试**（假 sysfs + stub 的 `swapoff`/`mkswap`/`swapon`）：无 `MULTI_COMP` 节点 → disabled 且
   原因指名缺失的 Kconfig；`disksize=0` → 写出 `algo=zstd priority=1`；`comp_algorithm` 里没有 zstd →
   disabled 且一个字都不写；`disksize>0` 且禁止重建 → disabled；开机 5 秒内 → 重建并恢复 swap；
   开机 5000 秒 → “太晚了”拒绝重建；没有 `idle` 节点 → manual；daemon 在 disabled 下拒跑；
   zram 没成 swap 时放弃；**完整跑一轮**（写出 `idle=0`、`type=idle threshold=2048`、记录 mm_stat 前后）；
   `status` 只读；`install`/`uninstall` 往返。

最近一次运行结果：`all zram multi-comp self tests passed`（退出码 0）。

### 6.2 真机验证（刷机后）

```sh
su
# 1) 压缩器与节点
cat /sys/block/zram0/disksize
cat /sys/block/zram0/comp_algorithm      # 期望 lz4kd 在方括号里：... [lz4kd] ...
cat /sys/block/zram0/recomp_algorithm    # 期望出现 zstd（形如 "#1: ... [zstd]"）
ls /sys/block/zram0/idle /sys/block/zram0/recompress

# 2) swap 真的在用 zram
cat /proc/swaps                          # /dev/block/zram0 那一行

# 3) 守护进程状态与日志
sh /data/adb/modules/zram-multicomp/zram-multicomp.sh status
cat /data/adb/modules/zram-multicomp/daemon.log

# 4) 手动跑一轮，看压缩前后差异（mm_stat 9 个字段，见下）
cat /sys/block/zram0/mm_stat
echo 3600 > /sys/block/zram0/idle
echo "type=idle threshold=2048" > /sys/block/zram0/recompress
cat /sys/block/zram0/mm_stat

# 5) 内核日志
dmesg | grep -i -E 'zram|zstd|recomp'
```

`/sys/block/zram0/mm_stat` 字段顺序（6.6）：

| # | 字段 | 说明 |
| --- | --- | --- |
| 1 | `orig_data_size` | 存进去的未压缩数据总量 |
| 2 | `compr_data_size` | 压缩后总量（**重压有效的直接证据：这个数应当下降**） |
| 3 | `mem_used` | zsmalloc 实际占用的物理内存（也应下降） |
| 4 | `mem_limit` | 内存上限（0 = 不限） |
| 5 | `mem_used_max` | 历史峰值 |
| 6 | `same_pages` | 内容相同的页数 |
| 7 | `pages_compacted` | 整理过的页数 |
| 8 | `huge_pages` | 当前被判为 huge 的页数 |
| 9 | `huge_pages_since` | 累计 huge 页数 |

判定标准：写 `recompress` 之后 **2 号（`compr_data_size`）或 3 号（`mem_used`）下降**，才算双压缩真正生效；
如果一动不动，先看 `daemon.log` 的 `state=` 与 `reason=`，再确认 `recomp_algorithm` 里确实有 zstd、
`idle` 秒数写入没有报错。

### 6.3 需要 CI（编译阶段）确认的

- `scripts/60_build.sh` 的三条新断言在 vendor 与 ACK 两个分支都要过
  （`CONFIG_ZRAM_MULTI_COMP=y`、`CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`、`CONFIG_CRYPTO_ZSTD=y`）；
- 产物不需要额外模块：zram/zstd 都是 built-in，`/proc/config.gz`（若开）里应能看到这些符号。

## 7. 回滚

### 7.1 只停用户态（不用重刷内核）

```sh
su -c 'sh /data/adb/modules/zram-multicomp/zram-multicomp.sh stop'   # 停 daemon
su -c 'sh /data/adb/modules/zram-multicomp/zram-multicomp.sh uninstall'  # 卸载模块
reboot
```

停掉之后：已注册的二级压缩器还在（重启前不会再被使用），冷页保持当前状态，
主压缩器 lz4kd 与 swap 完全不受影响。想立即清理当前内核里的 zram：
`swapoff /dev/block/zram0; echo 1 > /sys/block/zram0/reset`，然后重启（Android 会按 fstab 重建 swap）。

### 7.2 回滚内核（要重编 + 重刷 boot）

从 fragment 里去掉 `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`（ACTIME 的 +8 字节/slot 随之消失），
可选地去掉 `CONFIG_ZRAM_MULTI_COMP=y` / `CONFIG_CRYPTO_ZSTD=y` / `ZSTD_*`，
再重新构建刷机。**注意**：只删配置不回滚脚本的话，`early` 会发现 `recomp_algorithm` 节点消失，
自动进 `disabled` 模式并打印原因，不会报错刷屏。

## 8. 与 memcomp 实验互斥

memcomp（`feat/memcomp-experiment` 分支，见 README 第 71 行附近）要求 `CONFIG_ZRAM=n`，
用别的机制做内存压缩；本方案要求 `CONFIG_ZRAM=y` 且依赖 zram 的 multi-comp。
两者**不能进同一个内核**，`selftest_zram_multicomp.sh` 也会把 `CONFIG_ZRAM=n` 当作错误。
合 main 时只合其中一个。

## 9. 风险与未验证项（如实列出）

- **真机数据全都没有**：本分支只做配置 + 用户态脚本 + 静态自检，压缩率、swap-in 延迟、耗电、
  一轮 `recompress` 的实际耗时都还没在 dada 上测过。默认参数是“保守的合理值”，不是“实测最优值”。
- **6.6 无 `max_pages`**：如果真机上发现一轮重压造成可感知卡顿，只能调大 `IDLE_SECS` /
  `THRESHOLD_BYTES` / `INTERVAL_SECS`（三选一即可，推荐先调 `THRESHOLD_BYTES`）。
- **zstd 负等级与二级压缩的叠加**：`comp_level` 默认 3；改负值省 CPU，但压缩比下降，
  可能导致部分冷页重压后“反而不够小”而被跳过（`threshold` 判定），表现为重压页数变少。属预期。
- **`zram0` 上还有 writeback**（`CONFIG_ZRAM_WRITEBACK=y`，本机没配 `backing_dev`）：
  一旦将来开了 backing_dev，`recompress` 会跳过 `ZRAM_WB`/`UNDER_WB` 的页，
  冷页策略要重新评估（先回写还是先重压），不在本分支范围。
- **配置碎片与 main 的冲突点**（合并顺序要注意）：
  本分支改过的位置是 `config/dada.config` 的 zram 段、`config/vendor-lz4kd.config` 的整段、
  `scripts/60_build.sh` 里 vendor `USE_LZ4KD` 与 ACK `else` 两个断言块，都是“新增行”而不是重排。
  `config/dada.config` 里那行历史遗留的 `CONFIG_KSU=yCONFIG_KPM=y`（两个符号粘在一行）已由 main
  单独修掉，本分支 rebase 时会自然带上，**不要把那条修复混进 zram 的提交里**。

## 10. 参考

- 上游文档：`Documentation/admin-guide/blockdev/zram.rst`（v6.6 已经写了
  `recomp_algorithm` / `idle` / `recompress` 的用法与“idle 重压需要内存追踪”的说明）；
- 厂商树：`3aTup0k/android_kernel_qcom_sm8750`，分支 `lineage-23.2`（6.6.144），
  `drivers/block/zram/{zram_drv.c,zram_drv.h,Kconfig}`；
- ACK 树：`aosp-mirror/kernel_common`，分支 `android15-6.6`（6.6.118），同上路径；
- 本仓库：`scripts/zram-multicomp.sh`（守护进程）、`scripts/selftest_zram_multicomp.sh`（自检）、
  `scripts/50_config.sh`（fragment 合并）、`scripts/60_build.sh`（构建期断言）、
  `patches/0002-crypto-zstd-negative-compression-level.patch`（zstd 等级可调）。
