# LZ4 栈调研：版本、NEON 解码加速与 zram 的关系

> 本文是**只读代码调研 + 方案设计**，没有在真机上跑过任何基准，也没有编译验证。
> 每条结论都标了来源等级，请按等级决定能不能当成事实用：
>
> - **【源码已核实】**——直接读过本仓库默认底座（厂商 `lineage-23.2` / 6.6.144）或对照底座（ACK `android15-6.6-2026-01_r37` / 6.6.118）的真实代码，或它们与 stable 逐字节比对的结果。
> - **【推断】**——由代码结构、硬件常识推出，**没有实测**。
> - **【上游声明】**——LZ4 上游 release notes / 内核 commit message 的说法，未在本机复现。
>
> 想改结论请先看第 8 节的证据清单，那里有全部比对命令和 sha256 前缀。

---

## 📌 一句话结论

**当前默认 swap 路径走的是 `lz4kd`（华为 LZ4K 自有格式），不是 LZ4 block 格式；把 `lib/lz4` 升到 1.10、加 ARM64 NEON 汇编解码，对默认配置的 zram 解压收益为 0。** 唯一真实存在的加速器是 NEON 汇编解码（可直接复用，约 300 行 asm + 两个 wrapper），但它只作用于 `lz4`/`lz4hc` 两个 zram 后端和 f2fs 压缩；而我们默认既不用 `lz4` 主算法，参考补丁也**没有**改 f2fs 调用点。所以正确顺序是：**先在设备上量出 lz4 后端解码到底占多少 CPU（P0），再决定要不要吃这个加速（P1），全量升 1.10 不做（P2）**。

---

## 1. 现状盘点

### 1.1 配置矩阵

| 符号 | 语义 | 厂商底座 6.6.144 | ACK 底座 6.6.118 | 出处 |
| --- | --- | --- | --- | --- |
| `CONFIG_ZRAM` | zram 本体 | `=m`（gki_defconfig:336），`config/dada.config` / `config/vendor-zram-builtin.config` 再改成 `=y` | `=m`（gki_defconfig:332） | 源码已核实 |
| `CONFIG_ZRAM_MULTI_COMP` | 多算法（主/副） | `=y`（:338） | 未开 | 源码已核实 |
| `CONFIG_ZRAM_DEF_COMP_LZ4KD` | 默认压缩器 | `=y`（`config/dada.config:50`，由 lz4kd 补丁新增 choice 项） | 不存在 | 源码已核实 |
| `CONFIG_CRYPTO_LZ4` | LZ4 crypto alg | `=y`（gki_defconfig:761） | `=y`（:741） | 源码已核实 |
| `CONFIG_CRYPTO_LZ4HC` | LZ4HC crypto alg | `=y`（:881，注释 "used by the zram/BORE setup"） | **未开** | 源码已核实 |
| `CONFIG_CRYPTO_LZ4KD` | LZ4KD crypto alg | `=y`（`config/dada.config:61`） | 不存在 | 源码已核实 |
| `CONFIG_CRYPTO_ZSTD` | zstd | `=y`（:762） | `=y` | 源码已核实 |
| `CONFIG_KERNEL_MODE_NEON` | 内核态 NEON | arm64 上 `def_bool y`（`arch/arm64/Kconfig:359-360`） | 同左，恒开 | 源码已核实 |
| `CONFIG_CFI_CLANG` | 间接调用 CFI | `=y`（:100） | `=y`（:98） | 源码已核实 |
| `CONFIG_MODVERSIONS` | 符号 CRC | `=y`（:103） | `=y`（:103） | 源码已核实 |
| `CONFIG_INCFS_*` | incfs | **未开**（gki_defconfig 无任何 INCFS 行） | 未开 | 源码已核实 |

要点：**`CRYPTO_LZ4`/`CRYPTO_LZ4HC`/`CRYPTO_ZSTD` 在后端层已经编进去了**，这点很重要——它意味着「运行期能不能切 lz4」的唯一障碍是 zram 自己的 init 状态，不是内核配置（见第 5 节）。

### 1.2 代码路径（zram 只走 comp API）

```
写：zram_bvec_write → zcomp_stream_get() → zcomp_compress()
      → crypto_comp_compress(tfm, src, PAGE_SIZE, buf, &dst_len)   [dst_len 初值 2*PAGE_SIZE]
      → crypto/lz4.c|zstd 的 coa_compress

读：zram_read_from_zspool(zram, index)
      → zcomp_stream_get(zram->comps[prio])            # 仅 size != PAGE_SIZE 时
      → zs_map_object(ZS_MM_RO) + kmap_atomic(page)
      → zcomp_decompress(zstrm, src, size, dst)         # dst_len 初值 PAGE_SIZE
      → crypto_comp_decompress() → crypto/lz4.c:__lz4_decompress_crypto()
      → LZ4_decompress_safe(src, dst, slen, *dlen)
```

- `crypto/lz4.c` 同时注册 **comp**（老接口 `cra_u.compress`，`"lz4"`/`"lz4-generic"`）和 **scomp**（`"lz4-scomp"`）两种 alg；**zram 用的是 comp 那一路**（`zcomp.c` 里 `crypto_alloc_comp()`），scomp/acomp 只是给别的内核用户准备的。【源码已核实】
- `zcomp_stream_get()` 用 `local_lock(&comp->stream->lock)` + `this_cpu_ptr()` 拿 per-CPU 上下文：**非 RT 内核下 local_lock 就是 `preempt_disable()`**。也就是说解压全程不允许迁移/抢占，但**不关中断**。这个细节决定了 NEON 能不能用（见 3.4）。【源码已核实】
- 后端白名单是 `zcomp.c` 里的 `backends[]` 数组，按 `IS_ENABLED(CONFIG_CRYPTO_*)` 逐项列入：`lzo`、`lzo-rle`、`lz4`、`lz4hc`、`842`、`zstd`，lz4kd 补丁在 `lz4hc` 之后追加了 `lz4k`、`lz4kd`、`deflate`。【源码已核实】
- 设备实测（`docs/FLASHING.md:305`，V2 真机）：`cat /sys/block/zram0/comp_algorithm` → `lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd`。**7 个后端全在，默认 lz4kd**。【源码已核实（实测记录）】

### 1.3 `lz4kd` / `lz4k` / `lz4hc` 到底是什么

| 名字 | 实现 | 格式 | 定位 |
| --- | --- | --- | --- |
| `lz4` | `lib/lz4` + `crypto/lz4.c` | LZ4 block 格式 | 快压快解，压缩比中等 |
| `lz4hc` | `lib/lz4/lz4hc_compress.c` + `crypto/lz4hc.c` | **与 lz4 同格式** | 压缩极慢、压缩比高；**解压路径和 lz4 完全相同**，所以它从来不是"解码加速对象" |
| `lz4k` | SukiSU 补丁 `lib/lz4k`（华为 2020 版权） | **LZ4K 自有格式** | 熵编码/delta 家族，压缩比优于 lz4、压缩更慢 |
| `lz4kd` | SukiSU 补丁 `lib/lz4kd`（华为 2022 版权） | **LZ4K + delta 家族** | 本仓库默认主算法 |

两条必须说清的事实：

1. **LZ4K 与 LZ4 block 格式不兼容**。`lib/lz4kd/lz4kd_decode.c` 自带 `REPEAT_MIN=4 / TAG_BYTES_MAX=3 / BLOCK_4KB_LOG2=12 / PATTERN_BYTES_MAX=8` 参数和私有 get_size() 变长长度编码，解码器是华为自研 C 实现，**不经过 `lib/lz4` 的任何函数**。所以给 `LZ4_decompress_safe` 加 NEON asm，对默认 zram **一行代码都跑不到**。【源码已核实】
2. **"lz4kd = 解码专用"这条说法在本仓库树里没有代码依据**。`crypto/lz4kd.c` 同时注册 `coa_compress=lz4kd_encode` 和 `coa_decompress=lz4kd_decode`，`lib/lz4kd/` 里也同时有 `lz4kd_encode.c`(12014 B) 与 `lz4kd_decode.c`(7271 B)。从命名和 `CONFIG_CRYPTO_DELTA` 分支看，`d` 更可能指 **delta**（LZ4K with delta compression），而不是 decode-only。`lz4k` 与 `lz4kd` 的 crypto wrapper 结构几乎逐行相同（连 `subsys_initcall`/`module_init` 的差异都只是初始化时机）。【源码已核实（文件清单 + 源码）】

> 结论：任务书里「lz4k=熵编码变体、lz4kd=解码专用、lz4hc=高压缩低速」这个三分法，**只有 lz4hc 那一条成立**。lz4k/lz4kd 是一对同族格式（新版本多了 delta 支持），都带完整编解码；两者都不吃 `lib/lz4` 的加速。

---

## 2. 版本差异：树内 LZ4 vs 上游 1.10

### 2.1 我们树里是什么版本

- 6.6 的 `lib/lz4` 是**内核自维护的拆分版**：`lz4_compress.c` + `lz4hc_compress.c` + `lz4_decompress.c` + `lz4defs.h` + `Makefile`，**没有**上游的 `lz4.c`/`lz4hc.c`/`lz4frame.c`。
- 与 stable `v6.6.118` 逐字节比对：`lz4_compress.c`/`lz4_decompress.c`/`lz4defs.h`/`Makefile`/`crypto/lz4.c`/`crypto/lz4hc.c` **全部相同**（sha256 见 §8）。厂商 6.6.144 相对 stable 只有一处差异：`lib/lz4/lz4hc_compress.c` 多了一行 `EXPORT_SYMBOL(LZ4_resetStreamHC);`（:624，19151 vs 19117 B）。【源码已核实】
- 那行导出的来源是上游 commit `751884743`（2024-09-02，Sergey Senozhatsky，"lib: lz4hc: export LZ4_resetStreamHC symbol — needed to enable lz4hc dictionary support"），**是 stable 回移，不是小米私有改动**。【源码已核实（commit message）】
- `include/linux/lz4.h`（648 行）是内核自维护的 API 头（`LZ4_MEM_COMPRESS`、`LZ4_STREAMHCSIZE` 等），**不是上游 `lib/lz4/lz4.h`，也没有 `LZ4_VERSION_*` 宏**。所以"6.6 主线是 1.9.4"只能算【推断】，可核实的是"与 stable 6.6.118 一致"。

### 2.2 上游 1.10 的真实内容【上游声明】

LZ4 v1.10.0 主打的是 **CLI 多线程 + async I/O**：release notes 里"5 GB 文件解压 5s → 3s（>+60%）"是**命令行工具用多线程把 I/O 和解压重叠**的结果，跟块级 API 无关。库级变化只有：

- HC 压缩 speed **+5%**（levels 3-9）；
- lz4frame 小数据压缩最高 +160%（1KB 量级）；
- 新增 level 2、dictionary API 转正；
- 解压器两处 codegen 微调（PR 1226 "Reduce usage of variable cpy"、PR 1312 "refine read_variable_length codegen layout"）。

**全文没有任何"块级解压更快"的量化声明。** 所以"升 1.10 能加速 zram 解压"这个假设在字面上就不成立；真正的加速来源是补丁里另加的 ARM64 NEON 汇编。

### 2.3 参考补丁（walunt236 `lz4_1.10_neon.patch`）实际做了三件事

补丁 355,277 B，IntelliJ 格式，`Index:`/`IDEA additional info:` 头 + `(revision ...)` 后缀。它做了：

1. **换实现**：新增上游 `lib/lz4/lz4.c`(3484 行)/`lz4.h`(991)/`lz4hc.c`(2805)/`lz4hc.h`，删掉内核拆分版 `lz4_compress.c`/`lz4_decompress.c`/`lz4defs.h`，把 `include/linux/lz4.h`（648 行）压成 17 行兼容壳：
   ```c
   #include "../../lib/lz4/lz4.h"
   #include "../../lib/lz4/lz4hc.h"
   #define LZ4_MEM_COMPRESS     LZ4_STREAM_MINSIZE     /* 16416 */
   #define LZ4HC_MEM_COMPRESS   LZ4_STREAMHC_MINSIZE    /* 262200 */
   ```
2. **移植 NEON 解码器**：把 f2fs 的 `fs/f2fs/lz4armv8/{lz4accel.c,lz4accel.h,lz4armv8.S}` rename 到 `lib/lz4/lz4armv8/`，`Makefile` 加 `obj-$(CONFIG_ARM64) += lz4armv8/lz4accel.o lz4armv8/lz4armv8.o` 和 `ccflags-y += -O3 -DLZ4_FREESTANDING=1 -DLZ4_FAST_DEC_LOOP=1`。
3. **加派发入口并改调用点**：在 `lz4.c` 里加 `LZ4_arm64_decompress_safe()`/`_partial()`——先让 asm 解到"距输出尾 128B"处，尾部 128B 交回标量 `__LZ4_decompress_generic` 收尾；asm 失败则返回 `-EIO`。然后把三个调用点改成条件编译：
   `crypto/lz4.c:__lz4_decompress_crypto`、`crypto/lz4hc.c:__lz4hc_decompress_crypto`、`fs/incfs/data_mgmt.c`。

   核心逻辑（补丁 :3993）：
   ```c
   #ifdef __ARCH_HAS_LZ4_ACCELERATOR
     if (outputSize > LZ4_FAST_MARGIN && inputSize > LZ4_FAST_MARGIN &&
         lz4_decompress_accel_enable()) {
         ret = lz4_decompress_asm(&dstPtr, dest, dest + outputSize - LZ4_FAST_MARGIN,
                                  &srcPtr, source + inputSize - LZ4_FAST_MARGIN, dip);
         if (ret) return -EIO;
     }
   #endif
     return __LZ4_decompress_generic(..., srcPtr, dstPtr, ...);   /* 标量收尾 */
   ```

**补丁自身的三个卫生问题（源码已核实）**：

| 问题 | 影响 |
| --- | --- |
| `fs/f2fs/compress.c` **不在补丁里**，而 1.10 的 `LZ4_decompress_safe()` 本身不派发 asm（只有 `LZ4_arm64_*` 派发） | **f2fs 完全不被加速**。要加速 f2fs 得自己再改 3 行 |
| 没有 `lib/lz4/lz4hc_compress.c` 的删除 hunk（:10454 只有陈旧 `Index:` 行） | 应用后该文件残留（只是不进 Makefile）。无害，但补丁不干净 |
| `lz4accel.c`/`lz4accel.h` 只是 rename，**实体内容不在补丁里** | 打不上（`git apply` 会报 missing source）。必须另外取实体文件——我们已从 `ananjaser1211/Apollo` 的 `lib/lz4/lz4armv8/` 找到同款，存于 `artifacts/recon/lz4/accel/` |
| IntelliJ 格式 + 基于另一棵树 | 直接 `git apply` 到 6.6.144 需要手工重做上下文 |

### 2.4 版本差异一览表

| 文件 | 厂商 6.6.144 | LZ4 1.10 参考补丁 | 对我们意味着什么 |
| --- | --- | --- | --- |
| `include/linux/lz4.h` | 648 行内核 API 头 | 17 行兼容壳 → 转 include `lib/lz4/lz4.h` | `LZ4_MEM_COMPRESS`(≈16KB) → `LZ4_STREAM_MINSIZE`(16416，**同值**)；`LZ4_STREAMHCSIZE` 262192 → `LZ4_STREAMHC_MINSIZE` **262200（+8B）** |
| `lib/lz4/lz4_compress.c` | 有 | 删 | 并入 `lz4.c` |
| `lib/lz4/lz4_decompress.c` | 有 | 删 | 并入 `lz4.c` |
| `lib/lz4/lz4hc_compress.c` | 有（多一行 `EXPORT_SYMBOL`） | 删（hunk 缺失→残留） | `LZ4_resetStreamHC` 导出**丢失**（见 §4.2） |
| `lib/lz4/lz4.c` / `lz4.h` | 无 | 新增（3484/991 行） | 上游 1.10 |
| `lib/lz4/lz4armv8/*` | 无 | 新增（asm 实体需外部取） | NEON 解码器 |
| `crypto/lz4.c` | `LZ4_decompress_safe` | 条件走 `LZ4_arm64_decompress_safe` | 加速入口之一 |
| `crypto/lz4hc.c` | `LZ4_decompress_safe` | 同上 | 加速入口之二 |
| `fs/incfs/data_mgmt.c` | `LZ4_decompress_safe` | 同上 | 我们不启用 incfs，**无意义** |
| `fs/f2fs/compress.c` | `LZ4_decompress_safe` | **未改** | 补丁作者漏了 / 故意的，总之 f2fs 不加速 |

### 2.5 NEON 解码器的实现约束（决定可用性）

- **`kernel_neon_begin()` 有 `BUG_ON(!may_use_simd())`**（`arch/arm64/kernel/fpsimd.c:1908`），而 `may_use_simd()`（`arch/arm64/include/asm/simd.h`）= `!in_hardirq() && !irqs_disabled() && !in_nmi() && !fpsimd_context_busy`。
- `kernel_neon_begin()` 内部会 `get_cpu_fpsimd_context()`（非 RT 下 = `local_bh_disable()`）→ `fpsimd_save()` → `fpsimd_flush_cpu_state()`；`kernel_neon_end()` 对应恢复。两个函数都是 `EXPORT_SYMBOL_GPL`。
- 加速器是 **per-CPU 函数指针数组** `lz4_decompress_asm_fn[NR_CPUS]`，初始指向 `lz4_decompress_asm_select`，按 `read_cpuid_part_number()` 选实现（Cortex-A53 走 `_noprfm` 变体）。
- **`CONFIG_CFI_CLANG=y` 时需要 `__cfi_lz4_decompress_asm` 包装**（`lz4accel.c` 里已处理）——我们两个底座都开了 CFI，这条不能省。
- 汇编入口约定：`x0`=dst 当前指针、`x1`=dst 起始、`x2`=dst 结束、`x3`=src 当前、`x4`=src 结束、`x5`=DIP 标志；返回 0 成功 / -1 失败。`lz4armv8.S` 7432 B，出自华为 EROFS 那套（`lz4_decompress_asm` 的 x86 版本在华为/荣耀树里流传很广）。
- **zram 读路径的上下文是安全的**：缺页 swap-in 发生在进程上下文，`zcomp_stream_get()` 只做了 `preempt_disable`（不是 `local_irq_save`），所以 `may_use_simd()` 通常为 true。极端情况（如 zram 页在 softirq/NMI 里被读——实际上不会）会走 `accel_enable()==0` 的标量分支，不会 BUG。【源码已核实（调用链）+ 推断（上下文）】

---

## 3. 收益与代价

### 3.1 谁会真的被加速：加速面矩阵

| 调用点 | 解码器 | 参考补丁是否加速 | 我们默认用它吗 |
| --- | --- | --- | --- |
| **zram 主算法 `lz4kd`（默认）** | `lib/lz4kd/lz4kd_decode.c` | ❌（不同格式） | ✅ 是 |
| zram 主算法 `lz4` | `LZ4_decompress_safe` | ✅（走 `LZ4_arm64_decompress_safe`） | ❌ 需手动切 |
| zram 主算法 `lz4hc` | 同 `lz4`（解压路径相同） | ✅ | ❌ 需手动切 |
| zram 二级算法 `zstd` | zstd 自己的解码器 | ❌ | ✅（`feat/zram-multicomp` 默认） |
| f2fs 压缩文件读 | `LZ4_decompress_safe` | ❌（补丁没改 f2fs） | 取决于 f2fs 压缩是否真在用 |
| incfs | `LZ4_decompress_safe` | ✅（补丁改了） | ❌ 内核没开 INCFS |

**右下角三行合起来就是结论：按当前默认配置，NEON 补丁的收益是 0。** 只有主动把 zram 主/二级算法换成 `lz4`（并接受压缩比下降），或者确认 f2fs 压缩在跑并补那 3 行，加速才有作用面。

### 3.2 4KB 小块的收益模型【推断，待 P0 实测】

先说清楚为什么不能拍脑袋写"提升 x%"：

- zram 每次只压/解 **一个 4KB 页**（`zcomp_compress(src, PAGE_SIZE, ...)`）。更准确地说：page 被压成 `size` 字节；**只有当 `size == PAGE_SIZE`（不可压缩）时才跳过解压**——其余情况一律走 crypto。
- 4KB 页的 LZ4 解压在手机 CPU 上量级 **2~4 µs**（标量 C，Cortex-A7xx 级）【推断】。
- `kernel_neon_begin()/end()` 的固定代价 = `local_bh_disable` + 保存 32×128bit FP 寄存器 + flush + 恢复，量级 **0.2~0.5 µs**（数百周期）【推断】。对 4KB 小块，这个固定开销占比 **5%~20%**，是 asm 收益的主要抵消项。
- asm 只解到"输出尾 128B"（`LZ4_FAST_MARGIN=128`），尾部标量收尾。4KB 页的压缩数据通常 1.5~2.5KB，124B 的 margin 不影响覆盖率。
- 端到端：swap-in 全链路（缺页 → zram 索引 → 解码 → 拷回页 → 映射）量级 **10~20 µs**【推断】。假设解码热循环真有 1.5~2×，端到端也只能省 1~2 µs，**也就是 5%~10% 的来源**，而且只在 `lz4` 后端下成立。
- 上游没给块级数字（§2.2），公开的 ARM64 asm 移植（华为 EROFS / ferstar 等）多为"解码吞吐 +50%~100%"的微基准，**不等于 4K 小块的端到端收益**。

**因此本文不写任何百分比结论。** P0 量出来之前，"NEON 能提升多少"这个问题没有答案；能确定的是"上限不会很大，且只在非默认算法下成立"。

### 3.3 三个算法各自的角色（写清楚，避免再混）

| 算法 | 压缩速度 | 压缩比 | 解压速度 | 在 zram 里该扮演什么 |
| --- | --- | --- | --- | --- |
| `lz4` | 极快 | 中 | 极快（NEON 可再快） | 主算法候选；比 lz4kd 省 CPU、费空间 |
| `lz4hc` | 很慢（比 lz4 慢一个量级以上） | 高（典型比 lz4 高 5%~15%，随数据而定【推断】） | **与 lz4 一样快**（同格式同解码器） | **只适合"写一次读多次"的 idle 页二级重压缩**，绝不适合做主算法（写放大） |
| `lz4k` | 慢（熵编码） | 高 | 中 | 未启用；格式私有 |
| `lz4kd` | 慢 | 高（当前默认） | 中 | 当前默认；比 lz4 更省空间、更费 CPU |
| `zstd` | 慢 | 更高 | 中 | 二级算法（`feat/zram-multicomp` 默认） |

`lz4hc` 的定位值得单独强调：因为**解压端和 lz4 完全相同**，"给 lz4hc 做解码加速"其实等于"给 lz4 做解码加速"，这俩共享同一条路径。它的价值在压缩端（用 CPU 换空间），而不是解码端。

### 3.4 代价清单

| 代价 | 量级 | 说明 |
| --- | --- | --- |
| 外来补丁体积 | ~355 KB / 5000+ 行 | 替换整个 `lib/lz4`，以后 stable 升级必然冲突 |
| KMI 面变化 | 1 个符号导出丢失 + 1 个类型尺寸 +8B | §4.2 详述；本仓库跳过 CRC 比对，实际风险低 |
| 首次适配成本 | 中 | 补丁格式/Apollo 的 accel 实体/CFI 包装/6.6.144 上下文 |
| 运行期风险 | 高（若 asm 有 bug） | 厂商树把解压失败改成 **`panic()`**（见 §4.1） |
| 维护成本 | 中 | 每次 stable 合并都要重放 5 个文件 |

---

## 4. 红线结论：安全 / 需验证 / 不可

### 4.1 安全（可以直接做）

- ✅ **设备上只读盘点**：`comp_algorithm` / `recomp_algorithm` / `mm_stat` / `io_stat` / `/proc/vmstat`（见 §5.2 第 0 组命令）。
- ✅ **用 `zram-control` 热加临时 zram 设备做基准**（`/sys/class/zram-control/hot_add` → `zramN`），完全不碰 `zram0`（swap 在用的那个）。这是本仓库最安全的基准姿势。
- ✅ **在 ACK 底座上补 `CONFIG_CRYPTO_LZ4HC=y`**（纯配置，不动代码）——让对照底座也能测 lz4hc 后端。
- ✅ **运行期把二级算法配成 lz4/lz4hc 并触发 recompress**（前提是设备 reset 后、init 之前写；在线 recompress 本身是安全操作，已有 `feat/zram-multicomp` 的成熟机制）。

### 4.2 需验证（可以做，但必须先拿数据）

- ⚠️ **全量 1.10 + NEON**：KMI 面、`panic()` 放大、CFI、f2fs 调用点，四条都要过。
- KMI 细节（这是本节最硬的证据）：
  - `android/abi_gki_aarch64.stg`（8,020,491 B）里有 **12 个 LZ4 符号**：`LZ4_compress_HC`、`LZ4_compress_HC_continue`、`LZ4_compress_default`、`LZ4_compress_fast`、`LZ4_compress_fast_continue`、`LZ4_decompress_safe`、`LZ4_decompress_safe_continue`、`LZ4_decompress_safe_partial`、`LZ4_loadDict`、`LZ4_loadDictHC`、**`LZ4_resetStreamHC`(crc 0xd25422cd)**、`LZ4_setStreamDecode`。不在表里的有 `LZ4_compress_destSize`/`LZ4_saveDict`/`LZ4_saveDictHC`/`LZ4_decompress_fast*`/`*_usingDict`。
  - **1.10 补丁不导出 `LZ4_resetStreamHC`**（它存在，`lz4hc.c` 里实现了，但没有 `EXPORT_SYMBOL`）→ 相对 6.6.144 的导出面**少一个符号**。这是"KMI 缺口"，虽然本仓库跳过 CRC 比对（`patches/0001`），但任何依赖它的第三方模块会 `Unknown symbol`。
  - 类型面：stg 记录 `LZ4_streamHC_t` 为 **UNION bytesize 262192**（1.9 的 `LZ4_STREAMHCSIZE`），1.10 是 `LZ4_STREAMHC_MINSIZE = 262200`（**+8B**）。`LZ4_stream_t` 两边都是 16416，不受影响。
  - **但实际风险很低**：`config/oem-module-symbols.txt`（51 KB，原厂预编译模块所需符号清单）里**没有任何 LZ4 符号**（已 grep + GitHub 代码搜索双向确认）；本仓库两个底座都打了 `patches/0001` 跳过符号 CRC 比对；`abi_gki_aarch64.stg.allowed_breaks` 里也没有 LZ4 条目。
  - 另外 `.stg` 里有 `__traceiter_android_vh_lz4_decompress_bypass` / `__tracepoint_android_vh_lz4_decompress_bypass` 两条记录，但在我们两份底座源码里 grep 不到定义（GitHub 代码搜索 vendor 仓也是 0）→ **本树没有这个 vendor hook**，不要照着它设计。
- ⚠️ **`panic()` 放大**：厂商树 `zram_bvec_read()` 在解压失败时是
  ```c
  WARN_ON(ret < 0);
  panic("Decompression failed! err=%d, page=%u\n", ret, index);
  ```
  （ACK 底座是 `pr_err`）。asm 解码路径任何边界 bug 都会直接黑屏重启 + 可能丢数据。这是「NEON 加速」这条路上**最大的单点风险**，也是必须先在临时 zram 上 fuzz 而不是直接上 swap 的原因。【源码已核实（两份 zram_drv.c diff）】
- ⚠️ **CFI**：两个底座都 `CONFIG_CFI_CLANG=y`，per-CPU 函数指针必须过 `__cfi_` 包装（参考 accel 已包含）。
- ⚠️ **冲突面已核实为"无"**：
  - `lz4kd.patch`（SukiSU）只改 `lib/{Kconfig,Makefile}`、`crypto/{Kconfig,Makefile}`、`drivers/block/zram/{Kconfig,zcomp.c}`、`kernel/module/main.c`——**不碰 `lib/lz4`、`include/linux/lz4.h`、`crypto/lz4.c`**，与 1.10 补丁零文本冲突。
  - `scripts/30_apply_lz4kd.sh` 只 `cp -r include/linux/.`，而那个目录里只有 `lz4k.h`/`lz4kd.h`，**不会覆盖 `lz4.h`**。
  - SUSFS 改 `fs/`、KPM 改 `kernel/`，都不引用 LZ4 符号 → 不冲突（推断充分，因为改动面不重叠）。

### 4.3 不可（别浪费时间）

- ❌ **指望用 NEON/1.10 加速默认的 `lz4kd` swap 路径**：格式不同，asm 拿不到 bitstream，C 解码器也没有可插的向量化点（变长 tag 逐条解析，天然串行）。
- ❌ **把 LZ4 block asm 直接接到 LZ4K 解码器上**：需要重写解析器，等于给 LZ4K 写一套新 asm，工作量远超价值。
- ❌ **运行中热切 `zram0` 主算法**：`__comp_algorithm_store()` 里 `init_done(zram)` 直接返回 `-EBUSY`（`pr_info("Can't change algorithm for initialized device")`）；要换只能 `reset`，而 `reset_store()` 要求 `!disk_openers() && !zram->claim`，也就是必须 `swapoff` 才能 reset——**swapoff 会把所有页换回内存，等于重启一遍换入风暴**。生产环境不要做。
- ❌ **在设备上直接 `echo lz4 > /sys/block/zram0/comp_algorithm`**：会被 `-EBUSY` 拒（好），但如果先 `swapoff` 再 reset，就会清空 swap，走 `mkswap` 重来——只在明确要测的时候做。
- ❌ **升级 1.10 只为一个"可能不存在"的解压提速**：上游没有任何块级解压声明（§2.2）。

---

## 5. 运行期切换与基准方法

### 5.1 机制（6.6 写法，源码已核实）

**主算法** `comp_algorithm`（写接口 `ZRAM_PRIMARY_COMP`）：

```
__comp_algorithm_store(zram, prio, buf):
   strip '\n' → 长度校验(CRYPTO_MAX_ALG_NAME/E2BIG)
   zcomp_available_algorithm(zram, comp)   /* crypto_has_comp()，不存在会触发 modprobe */
   down_write(&zram->init_lock)
   if (init_done(zram)) { pr_info("Can't change algorithm for initialized device"); return -EBUSY; }
   comp_algorithm_set(zram, prio, comp)    /* 只改字符串 */
```

- **真正的 `zcomp_create()` 发生在 `disksize_store()` 里**：遍历 `comp_algs[prio]` 逐个 `zcomp_create()`（`crypto_alloc_comp` + `vzalloc(2*PAGE_SIZE)`），`num_active_comps++`。
- 所以顺序必须是：`reset` → 写 `comp_algorithm`/`recomp_algorithm` → 写 `disksize` → `mkswap`/`swapon`。
- **「把 CRYPTO_LZ4/LZ4HC/ZSTD 编进内核就能运行期切换」这句话要加限定**：能切，但**只能在设备 init 之前**；对于已经在跑 swap 的 `zram0`，唯一的"切换"是 reset+重建（= 丢 swap 内容）。对"新建的临时 zram 设备"则完全成立，这就是 §5.2 的推荐姿势。

**二级算法** `recomp_algorithm`：`recomp_algorithm_store()` 限 `ZRAM_SECONDARY_COMP..ZRAM_MAX_COMPS-1`，末尾仍然调 `__comp_algorithm_store()` → **同样受 `init_done` 限制**。

**在线重压缩** `recompress`：`recompress_store()` 要求 `init_done == true`，参数 `type=idle|huge|huge_idle`、`threshold=<字节>`、`algo=<已配置的二级算法名>`（`algo` 查不到 `comp_algs` 就 `-EINVAL`）。对每页 `zram_slot_lock` → 过滤 `ZRAM_WB/UNDER_WB/SAME/INCOMPRESSIBLE` → `zram_recompress()` → `cond_resched()`。这是**唯一**能在有 swap 流量时"换算法"的途径，也是 `feat/zram-multicomp` 的地盘，本文不重复设计。【源码已核实】

**zstd 负等级**：`patches/vendor/0002` 已把 `zram` 里写死的 level 3 换成模块参数（默认等价 level 3），要测负等级改参数即可，不需要重编。

### 5.2 设备上可执行的命令清单（按顺序，只读优先）

> 全是 **adb shell / root shell** 里的命令。第 0 组只读；第 1 组安全（临时设备）；第 2 组**会清空 `zram0`**，只在明确要测主算法时做。

```sh
# ─── 0) 只读盘点（安全，随时可跑）────────────────────────────
cat /sys/block/zram0/comp_algorithm         # 期望: lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd
cat /sys/block/zram0/recomp_algorithm
cat /sys/block/zram0/mm_stat                # orig_data_size compr_data_size mem_used mem_limit ...
cat /sys/block/zram0/io_stat
cat /sys/block/zram0/disksize
grep -E 'pswpin|pswpout|swap' /proc/vmstat
cat /proc/swaps
zcat /proc/config.gz 2>/dev/null | grep -E 'LZ4|ZRAM|NEON|CFI'   # 没有 config.gz 就跳过

# ─── 1) 安全基准：热加临时 zram，不碰 zram0 ───────────────────
cat /sys/class/zram-control/hot_add         # 返回 N（如 3）
echo 512M > /sys/block/zram$N/disksize
# 1a. 不可压缩数据（ratio≈1，测纯吞吐）
dd if=/dev/urandom of=/dev/block/zram$N bs=1M count=64 oflag=direct
# 1b. 可压缩数据（用真实二进制/文本，别用白开水）
dd if=/system/bin/toybox of=/dev/block/zram$N bs=4K oflag=direct
# 1c. 读回（解压吞吐）
dd if=/dev/block/zram$N of=/dev/null bs=4K iflag=direct
cat /sys/block/zram$N/mm_stat               # 看 compr_data_size / orig_data_size
echo $N > /sys/class/zram-control/hot_remove

# ─── 2) 主算法切换（危险：清空 zram0，会丢 swap 内容）────────
# 只在明确要测、且能接受丢 swap 时执行
swapoff /dev/block/zram0
echo 1 > /sys/block/zram0/reset
echo lz4 > /sys/block/zram0/comp_algorithm   # 或 lz4hc / zstd / lz4kd
echo 16G > /sys/block/zram0/disksize
mkswap /dev/block/zram0
swapon /dev/block/zram0
```

配套脚本：`scripts/bench_zram_algos.sh`（**默认只 `info`，不写任何东西**；`bench` 用热加设备；`switch0` 必须显式带 `--i-know-it-destroys-swap`）。注意 6.6 内核的 hot_remove 是写 **编号**（`echo N > .../hot_remove`），不是写 `-1`。

### 5.3 基准要回答的三个问题（P0 的验收标准）

1. `lz4`/`lz4hc`/`zstd` 三者在同一份可压缩数据上的 **4K 写吞吐 / 读（解压）吞吐 / 压缩比 / CPU 时间**，与 `lz4kd` 对比（同一台设备、同一份数据、多次取中位数）。
2. `zram0` 的**换入换出压力画像**：`/proc/vmstat` 的 `pswpin/pswpout` 速率、`mm_stat` 的 `compr_data_size` 变化、是否有 `huge_idle` 类型可重压缩的页。
3. **f2fs 压缩是否真在用**（`mount | grep f2fs` 看 `compress_algorithm`、`/sys/fs/f2fs/<dev>/` 下的压缩统计）。如果没在用，那么"给 f2fs 补 3 行"这条支线直接划掉。

---

## 6. 建议路线（P0 / P1 / P2）

### P0 —— 现在就做，零风险（设备上量数据）

1. 跑 `scripts/bench_zram_algos.sh info` + `bench`（用热加设备），填出 §5.3 第 1 项的对比表。
2. 收集 `zram0` 的压力画像（§5.3 第 2 项）。
3. 确认 f2fs 压缩是否在用（§5.3 第 3 项）。

**产出**：一张表 + 一句话"lz4 后端解码是否值得优化"。**在拿到这张表之前，P1 不做任何代码动作。**

### P1 —— 条件触发（只在 P0 表支持时做）

如果（且只有如果）P0 显示 **`lz4` 后端的解压 CPU 占比可观**（比如 swap-in 路径里 >30%，或 `lz4` 的读吞吐比 `lz4kd` 高出对续航/卡顿有意义的幅度），再做：

- **只移植 NEON 快解 + 标量尾部收尾**，落在 6.6 现有 `lib/lz4/lz4_decompress.c` 上（不换 1.10、不动 `lz4hc_compress.c`、不替换 `include/linux/lz4.h` 的 API）。
- 在 `crypto/lz4.c` 的 comp 路径接入；若 f2fs 在用，再顺手改 `fs/f2fs/compress.c` 那 3 行。
- 保留一个 **`lz4_accel=0` 开关**（static key 或模块参数）以便一键回退。
- **先在临时 zram 上做 fuzz/对拍**（同一批压缩数据，asm 解码结果与标量逐字节比对，至少 10 万页），再考虑上 `zram0`。

### P2 —— 不做

- 全量替换成 LZ4 1.10（上游没有块级解压收益声明 + KMI 面 + 350KB 外来补丁 + 维护成本）。
- 给 LZ4K/LZ4KD 写 NEON asm（无上游、格式私有、变长 tag 串行、收益未知）。
- 换默认算法（那是 `feat/zram-multicomp` 的领域，不在本文范围）。

---

## 7. 风险表

| 风险 | 触发条件 | 影响 | 缓解 |
| --- | --- | --- | --- |
| asm 解码错误 → **`panic()`** | P1 上线后遇到 asm 边界 bug | 高：黑屏重启 + 可能丢数据 | 先在临时 zram fuzz 对拍；`lz4_accel=0` 开关；灰度只在小 zram 设备上试 |
| `may_use_simd()` 为 false 时误调 | 上下文非进程上下文 | 中：`BUG_ON` 崩溃 | 入口先查 `lz4_decompress_accel_enable()`（补丁已做），失败回标量 |
| KMI 符号/类型漂移 | 换 1.10 | 中（合规）/ 低（实际）：OEM 模块不用 LZ4；本仓库跳过 CRC | 补回 `EXPORT_SYMBOL(LZ4_resetStreamHC)`；不改 `LZ4_stream_t`；记录 stg 差异 |
| CFI 间接调用被拦 | 开 `CFI_CLANG`（两底座都开） | 中 | 沿用 `__cfi_lz4_decompress_asm` 包装 |
| 补丁打不上 | 直接 `git apply` IntelliJ 补丁 | 高 | 重排成标准 unified diff；accel 实体文件入库；分 3 个独立 patch |
| 收益低于预期 | 4K 小块固定开销 | 中 | P0 先量化；只在 `lz4` 后端下评估 |
| 与 stable 升级冲突 | 以后 rebase 内核 | 中 | P1 方案尽量小（只加 asm + 两个调用点），不换整棵 `lib/lz4` |
| 误切 `zram0` 主算法导致丢 swap | 手工执行 §5.2 第 2 组 | 中 | 脚本默认只读，`switch0` 需显式危险参数 |

---

## 8. 证据与复现

抓取物在 `artifacts/recon/lz4/`（**gitignored**，不进仓库）：`ack/`、`vendor/`、`stable/v6.6.118/`、`accel/`、`kd/`、`abi_gki_aarch64.stg`、`walunt_lz4_1.10_neon.patch`、`lz4kd.patch`。

### 8.1 等价性比对（sha256 前缀）

| 文件 | 6.6.144 vendor | stable v6.6.118 | 结论 |
| --- | --- | --- | --- |
| `lib/lz4/lz4_compress.c` | `e2ca698a48…` | `e2ca698a48…` | 相同 |
| `lib/lz4/lz4_decompress.c` | `06258a27da…` | `06258a27da…` | 相同 |
| `lib/lz4/lz4defs.h` | `0b3c4baa3c…` | `0b3c4baa3c…` | 相同 |
| `lib/lz4/Makefile` | `d6da54b482…` | `d6da54b482…` | 相同 |
| `crypto/lz4.c` | `7ca09d1a63…` | `7ca09d1a63…` | 相同 |
| `crypto/lz4hc.c` | `96a4f5f589…` | `96a4f5f589…` | 相同 |
| `lib/lz4/lz4hc_compress.c` | 19151 B | 19117 B | **差一行 `EXPORT_SYMBOL(LZ4_resetStreamHC)`** |

### 8.2 关键引用

- 默认底座：`scripts/00_fetch_kernel.sh:40-42`（`KERNEL_SOURCE=vendor` → `3aTup0k/android_kernel_qcom_sm8750@lineage-23.2`，6.6.144 / KMI gen 8）；ACK 标签 `android15-6.6-2026-01_r37`（6.6.118）只作对照，`docs/KMI.md` 记录其在本机起不来。
- 厂商树 `zram_drv.c` 的 `panic()`：`vendor/drivers/block/zram/zram_drv.c`（`zram_bvec_read()` 尾部）。
- NEON 上下文约束：`arch/arm64/include/asm/simd.h`、`arch/arm64/kernel/fpsimd.c:1908`（`kernel_neon_begin`）/`:1934`（`kernel_neon_end`）/`:239`（`get_cpu_fpsimd_context`）。
- KMI：`android/abi_gki_aarch64.stg`（8.0 MB，12 个 LZ4 符号 + 2 个 `LZ4_streamHC_t`/`LZ4_stream_t` 类型记录）；`android/abi_gki_aarch64.stg.allowed_breaks` 无 LZ4；`config/oem-module-symbols.txt` 无 LZ4。
- 参考补丁来源：`walunt236/oppo_oplus_realme_sm8750@memcomp-6.6` → `other_patch/lz4/lz4_1.10_neon.patch`（355,277 B）；accel 实体取自 `ananjaser1211/Apollo` → `lib/lz4/lz4armv8/{lz4accel.c,lz4accel.h,lz4armv8.S}`。
- LZ4 1.10 release notes：<https://github.com/lz4/lz4/releases/tag/v1.10.0>（§2.2 的引文均出此处）。
- 内核 `LZ4_resetStreamHC` 导出来源：torvalds commit `751884743`（2024-09-02）。

### 8.3 本文没有做的事（防止误读）

- 没有编译、没有在设备上跑任何基准、没有改任何已跟踪的源码/配置。
- `patches/candidate/` 下的候选片段**未接入构建脚本**，默认不生效。
- 没有评估 `feat/zram-multicomp`（另一 worktree）的任何设计——本问只做算法/加速/版本层。
