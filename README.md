# kernel_xiaomi_dada_gki

小米 15（代号 **dada**，SM8750）的 GKI 内核构建仓库，用 GitHub Actions 在云端编译，产出可直接刷入的内核。

| 项目 | 值 |
|---|---|
| 机型 | 小米 15 / dada / SM8750 |
| 基线 | Google 官方 ACK `android15-6.6` |
| 内核版本 | **6.6.118** |
| KMI | **android15-8**（`6.6.118-android15-8`） |
| 页面大小 | 4K（`CONFIG_ARM64_4K_PAGES`，与原厂一致） |
| 编译器 | AOSP 官方 clang `r510928`（与该 tag 发布时一致） |
| 源码 tag | `android15-6.6-2026-01_r37`（可切换，见下） |
| 构建方式 | 原生 `make`（不用 Bazel/Kleaf），几分钟出镜像 |

> 与原厂 `vendor_dlkm` / `system_dlkm` 模块的兼容性是这个仓库最核心的部分，
> 做法和原因都写在 [docs/KMI.md](docs/KMI.md)，**改动配置前请先读一遍**。

---

## 特性

| 特性 | 状态 | 说明 |
|---|---|---|
| **SukiSU**（root） | ✅ 内置 | `SukiSU-Nova/SukiSU-Nova` 的 `builtin` 分支，固定到 `6c5603f0` |
| **SUSFS**（root 隐藏） | ✅ 内置 | `gitlab.com/simonpunk/susfs4ksu`，分支 `gki-android15-6.6`，固定到 `8224c73`（与 SukiSU `6c5603f0` 配套） |
| **KPM** | ✅ 内置 | `CONFIG_KPM=y`，随 SukiSU `builtin` 分支提供 |
| **zstd 负压缩等级** | ✅ 内置 | `crypto/zstd.c` 增加 `comp_level` 模块参数，支持 `-1`、`-2` 等负等级 |
| **纯 lz4kd zram** | ✅ 内置 | zram 编进内核，默认压缩算法 `lz4kd`，不启用其它算法 |
| **WSF sysctl lock** | ✅ 内置 | 把 `vm.watermark_scale_factor` / `vm.swappiness` 锁在内核里：**写入静默成功、值不变**。见 [docs/WSF.md](docs/WSF.md) |
| 内存/压缩调优 | ✅ | 内存规整、KSM、LRU_GEN、THP、zram writeback 等常规项 |

> WSF sysctl lock 是**本仓库自研、没有公开上游**的实现，针对的是厂商固件反复改写
> 这两个 vm 可调项的行为。真机行为**尚未验证**。

---

## 触发编译

仓库只有一个手动工作流：**Actions → Build Xiaomi 15 (dada) GKI kernel → Run workflow**。

可选项：

| 输入 | 默认 | 说明 |
|---|---|---|
| `kernel_tag` | `android15-6.6-2026-01_r37` | 源码 tag。`r37`/`r38`/`r1` **都是 6.6.118**，只是回补的补丁数量不同；`r37` 的代码最接近原厂固件的构建日期 |
| `use_susfs` | `true` | 是否集成 SUSFS |
| `use_kpm` | `true` | 是否启用 KPM |
| `use_lz4kd` | `true` | 是否集成 lz4kd |
| `use_wsf` | `true` | WSF sysctl lock：锁定 `vm.watermark_scale_factor` / `vm.swappiness`（写入静默成功、值不变）。见 [docs/WSF.md](docs/WSF.md) |
| `kernel_name` | `Mi15-Dada` | 产物文件名 |
| `formats` | `bootimg,anykernel,image` | 产物格式 |
| `publish_release` | `false` | 是否同时发布一个 GitHub Release |

也可以在本地直接触发：

```bash
gh workflow run Build_Kernel.yml -R cnxysoft/kernel_xiaomi_dada_gki \
  -f kernel_tag=android15-6.6-2026-01_r37 -f publish_release=true
```

---

## 产物

编译成功后，在 **Actions → 本次运行 → Artifacts** 里下载 `Mi15-Dada-<tag>-susfs`（zip），解开后包含：

| 文件 | 用途 |
|---|---|
| `boot.img` | 直接刷 `boot` 分区（header **v3**，只含 kernel，ramdisk 在 init_boot） |
| `AnyKernel3-Mi15-Dada-6.6.118-android15-8-4k.zip` | Recovery / SukiSU / KernelSU 管理器里直接刷 |
| `Image-Mi15-Dada-6.6.118-android15-8-4k` | 裸内核镜像，自己重新打包用 |
| `vbmeta_disabled.img` | 可选，让已解锁的 bootloader 接受未签名的 boot 镜像 |
| `build-info.txt` | 本次编译的版本信息 |

---

## 刷入方法

> **先备份原厂 `boot.img`**（`fastboot flash backup` 或从原厂固件里提取）。
> 刷坏变砖责任自负；本仓库的内核只做本地编译验证，**没有在真机上做过完整测试**。

### 方式一：fastboot（推荐先试这个）

```bash
adb reboot bootloader
fastboot devices

# 小米 15 的 bootloader 会校验 boot 分区的 AVB 签名，自编译镜像没有 OEM 签名，
# 需要先刷一个关闭校验的 vbmeta（仅在已解锁的设备上有效）
fastboot flash --disable-verity --disable-verification vbmeta vbmeta_disabled.img

fastboot flash boot boot.img
fastboot reboot
```

如果 `fastboot flash boot boot.img` 后卡在开机画面或直接进 fastboot：

1. 先确认 `fastboot getvar unlocked` 输出 `unlocked`；
2. 用原厂 `boot.img` 先刷回去验证 bootloader 本身没问题；
3. 确认已按上面刷了关闭校验的 vbmeta。

### 方式二：Recovery / 管理器刷 AnyKernel3（更保守，推荐先用这个）

用 SukiSU / KernelSU 管理器自带的「刷入内核」功能，或者在任意 TWRP/OrangeFox recovery 里刷
`AnyKernel3-*.zip`（脚本只改 `boot`，不动 `init_boot` 和 `vendor_boot`）。

这条路径更稳的原因：AnyKernel3 是用 `magiskboot` **拆开原厂 `boot.img` 再把新内核塞回去**，
所以原厂的头部版本、加载地址、分区布局全部保留，只是 kernel 换掉了。而 `方式一` 的
`boot.img` 是从零合成的，格式对不对全看打包器。

> 关于 `boot.img` 的头部格式：Android 的 boot image 从 **v3** 开始就不再带加载地址、
> 页大小和产品名了（改成 `header_size` / `reserved` / `cmdline[1536]`），只有 v0~v2 才有
> `kernel_addr` / `page_size` / `name`。本仓库的 `scripts/mkbootimg.py` 严格按 AOSP
> `system/tools/mkbootimg/include/bootimg/bootimg.h` 的 **v3** 布局写（1580 字节），
> 并且**与 AOSP 官方 `mkbootimg.py` 的输出逐字节一致**。
>
> 选 v3 而不是 v4 的原因：v4 多了 `signature_size` 字段，本仓库不签 GKI 签名
> （`signature_size = 0`），而**没有签名的 v4 镜像是部分 ABL 会直接拒绝的**；
> v3 没有签名概念，未签名的内核反而是最容易被接受的。

---

## 上机后的可调项

```bash
# zstd 压缩等级（负数 = 快速模式，-1 / -2 都可以）
cat /sys/module/zstd/parameters/comp_level     # 查看
echo -1 > /sys/module/zstd/parameters/comp_level

# zram 使用的压缩算法（内核里编进了 lz4kd）
cat /sys/block/zram0/comp_algorithm
echo lz4kd > /sys/block/zram0/comp_algorithm

# 内核版本（确认 KMI 尾巴还在）
uname -r        # 期望 6.6.118-android15-8-4k

# WSF sysctl lock：看锁定状态
cat /sys/kernel/wsf_lock/state
# watermark_scale_factor: effective=125 locked=1 value=125
# swappiness: effective=150 locked=1 value=150

# 改锁定值 / 解锁（详见 docs/WSF.md）
echo "lock swappiness 200" > /sys/kernel/wsf_lock/control
echo "unlock swappiness"    > /sys/kernel/wsf_lock/control
```

---

## 仓库结构

```
.github/workflows/Build_Kernel.yml   云编译流水线
config/dada.config                   本地配置片段（追加到 gki_defconfig）
patches/0001-...crc-compare.patch    跳过 OEM 模块的符号 CRC 比对
patches/0002-...zstd-negative.patch  zstd 负压缩等级
patches/0003-...wsf-sysctl-lock.patch      WSF sysctl lock（内核侧锁定 vm 水线 / swappiness）
scripts/00_fetch_kernel.sh           下载并校验内核源码（6.6.118 / KMI android15-8）
scripts/10_toolchain.sh              下载官方 clang r510928
scripts/20_apply_sukisu_susfs.sh     集成 SukiSU + SUSFS
scripts/30_apply_lz4kd.sh            集成 lz4kd
scripts/40_apply_patches.sh          应用本仓库的补丁
scripts/50_config.sh                 应用本地配置
scripts/60_build.sh                  make gki_defconfig && make Image
scripts/70_verify.sh                 校验产物里的特性
scripts/80_package.sh                生成 boot.img / AnyKernel3 / Image
scripts/mkbootimg.py                 按 AOSP v3 布局写 boot image 的打包器
docs/KMI.md                          模块兼容性与 KMI 说明
docs/WSF.md                          WSF sysctl lock 说明（拦截点、开关、KMI 影响）
```

---

## 已验证 / 未验证

**已验证**

- `android15-6.6-2026-01_r37 / r38 / r1` 三个 tag 的 `SUBLEVEL` 都是 **118**，`KMI_GENERATION` 是 **8**；
- SUSFS 补丁、lz4kd 补丁、本仓库三个补丁在 **6.6.118 真树上 patch 全部干净应用**（只有行号偏移/fuzz，无失败 hunk）；
- 在 **WSL (Ubuntu 24.04) 上完整跑通 00→80 全流程**：源码拉取 → 工具链 → SukiSU/SUSFS/KPM →
  lz4kd → 本仓库补丁 → 配置 → 编译 → 校验 → 打包，产出 36MB 的 `Image`、`boot.img` 和
  `AnyKernel3-*.zip`；
- 编译产物的静态校验全绿：release 串是 `6.6.118-android15-8-4k`，vermagic 仍是
  `... mod_unload modversions`，SukiSU / SUSFS / lz4kd / zstd `comp_level` 都确认在镜像里；
- **`boot.img` 与 AOSP 官方 `mkbootimg.py --header_version 3` 的输出逐字节一致**，
  并且 AOSP 官方的 `unpack_bootimg.py` 能正确解析出 `kernel_size` / `os_version` /
  `header_version` 并提取出内核；打包脚本还会自己再校验一遍头部字段和内核负载；
- `AnyKernel3-*.zip` 里的 `Image` 与裸 `Image` 的 md5 一致，`anykernel.sh` 只改 `boot`；
- `vbmeta_disabled.img` 用 AOSP 官方 `avbtool` 生成，`avbtool info_image` 读回 `Flags: 3`
  （disable verity + disable verification）；
- `crypto/zstd.c`、`kernel/module/version.c`、`kernel/module/gki_module.c`、`drivers/block/zram/Kconfig` 等关键文件已逐行核对；
- 模块加载路径（vermagic、`same_magic()`、`check_version()`、protected exports 机制）已对着源码确认。

**未验证**

- **没有在真机上刷过**：本轮没有 Xiaomi 15 设备可用，产物只做到「编译通过 + 静态校验通过」；
- AVB：`vbmeta_disabled.img` 能否被小米 15 的 ABL 接受未做实机验证（不同 ROM/解锁状态表现可能不同）；
- 合成的 `boot.img` 未做实机验证（AnyKernel3 那条路径风险更低，因为它是拿原厂 `boot.img` 改的）；
- WSF sysctl lock 是本仓库自研、没有公开上游的实现，真机行为**尚未验证**；它会把
  `vm.watermark_scale_factor`（默认 125）和 `vm.swappiness`（默认 150）锁住，
  运行时可以用 `/sys/kernel/wsf_lock/control` 改值或解锁，见 [docs/WSF.md](docs/WSF.md)；
- `memcomp`（6.12 → 6.6 回移）不在本轮范围内，可行性评估见下面的「关于 memcomp」。

---

## 关于 memcomp（下一轮）

### 它到底是什么

`memcomp` = **in-memory compression of reclaimed pages**，是 nakixii 于 2026-11-16 发到
linux-mm 的 [RFC PATCH 00/16](https://lkml.iu.edu/2611.2/01051.html)，**作者明确声明
"This is a proof of concept... It is not meant for merging"**。

它的机制**不是**内存规整（compaction），而是：把回收下来的匿名页 / shmem 页用内核自带的
压缩器和 zsmalloc **压缩后留在内存里**，回收时用一个 swap-like token（指向 16 字节 slot）
替换 PTE 或 shmem 的 page cache entry，缺页时解压并重新映射；不需要块设备，
sysfs 接口在 `/sys/kernel/mm/memcomp`。

上游分支（均在 `github.com/nakixii/linux`）：

| 分支 | 内容 |
|---|---|
| `memcomp/series-v1` | 主线版，基于 Linux 6.12.23 + 8 个前置提交 |
| `memcomp/android16-6.12` | ACK 版，18 个 patch（16 + 2 个 ANDROID 的 vendor hooks / gki_defconfig 补丁），基于 9 个前置提交 |

规模：134 个文件、+46825 行；`mm/memcomp.c` 单文件 6181 行，另有约 30 个内部头和约 50 个
KUnit 测试头。作者报告 KUnit 492 个测试（arm64 ACK + MTE 下 487 通过 / 6 跳过）、
KVM 端到端 17 个用例通过、965 次冷启动的对比数据；**全部数据都来自 KVM 虚拟机，作者明说
没有手机上的测量结果**。

### 回移到 6.6 的可行性评估

**结论：难度「高」。这不是「回移 16 个 patch」，而是一次跨大版本的内存管理子系统移植，
外加 swap 子系统的前置改造。**

1. **最大障碍是 swap 新 API，不是代码量。**
   memcomp 引入了「新的 swap entry type」，依赖 6.12 之后落地的 swap-table / zpool 重构，
   而系列本身就声明「尚未移植到之后落地的 swap-table 和 zpool 改动上」。
   6.6 用的还是老的 `swp_entry` / `swap_info_struct` 模型，要回移就得把 8~9 个前置提交
   （swap table 抽象、zpool 接口）一起搬过来 —— 实际工作量远大于 16 个 patch。

2. **与本仓库的核心特性硬冲突。**
   作者原文：「memcomp cannot run together with zram or zswap」。
   本仓库的招牌特性之一就是**纯 lz4kd zram**（`CONFIG_ZRAM=y` 内建），二者只能二选一。
   想开 memcomp 就必须放弃 lz4kd zram，这是特性层面的取舍，绕不过去。

3. **6.6 与 6.12 的 mm 形态差异，要人工改写而非 cherry-pick。**
   改动面覆盖 `mm/vmscan.c`(+651)、`mm/shmem.c`(+251)、`mm/memory.c`、`mm/rmap.c`、
   `mm/workingset.c`、`mm/mincore.c`、`mm/page_io.c`、`mm/userfaultfd.c`、
   `mm/huge_memory.c`、`mm/swapfile.c`、`mm/migrate.c`、`mm/madvise.c`、
   `include/linux/swap.h` / `swapops.h` / `memcontrol.h`，外加新增
   `include/linux/memcomp.h`。这些文件 6.6 都有，但形态不同（folio 化的 swap 路径、
   shmem / 迁移路径、vmscan 重构），只能逐个改写。

4. **GKI / KMI 合规要重新核对。**
   memcomp 是内建的、不导出新符号给 vendor module，所以原则上不破坏 OEM 模块 ABI；
   但仍要核对 `android/abi_gki_aarch64` 符号表有无变化，以及 `gki_defconfig` 要按
   android15-6.6 重做一遍（android16-6.12 那版带的是给 6.12 写的 2 个 ANDROID 补丁）。

5. **质量与风险。**
   PoC、未上游、未合入主干；作者明说 hibernation、memory hot-remove、DAMON、khugepaged
   只做了静态审查。而且**有真实 swap 时 memcomp 明显更差**：单页 refault p99 是
   zram+lz4 的 4.8 倍；它相对 zram 的优势只出现在「无 swap」场景
   （refault p99 10.7µs vs zram+lz4 的 20.7µs），且这仍是 KVM 数字。

### 建议做法

1. **主线继续用 lz4kd zram。** 已经内建、已经过完整编译验证、风险远低于移植 PoC；
   memcomp 的性能优势目前只在 KVM 里成立，且与 zram 互斥。
2. 若一定要做：开一条**独立实验分支**，第一步就把 `CONFIG_ZRAM` / `CONFIG_ZSWAP` 关掉
   （否则连配置都会冲突），再从 `memcomp/android16-6.12` 按「9 个前置提交 → 18 个 patch」
   的顺序用 `git am -3` 逐个解冲突，每一步出一个可刷的增量版本。
3. 验收标准必须高于「能编译」：KUnit 全绿 + `tools/testing/selftests/mm/memcomp.c`
   端到端 + `stress-ng --vm` 压测 + 72 小时稳定性 + OEM 模块加载不回归。

---

## 上游与致谢

- [Android Common Kernel](https://android.googlesource.com/kernel/common) — 基线内核
- [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova) — root 方案（`builtin` 分支）
- [simonpunk/susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) — SUSFS root 隐藏
- [SukiSU-Nova/SukiSU_patch](https://github.com/SukiSU-Nova/SukiSU_patch) — lz4kd 压缩算法
- [osmosis0/AnyKernel3](https://github.com/osm0sis/AnyKernel3) — 刷机包模板
- [Re-s/Mi15-Droidspaces-Kernel](https://github.com/Re-s/Mi15-Droidspaces-Kernel) — 同机型（小米 15）KMI/模块兼容性研究，本仓库的 `check_version()` 处理方式参考了它的实测结论
- [nakixii/linux](https://github.com/nakixii/linux/tree/memcomp/android16-6.12) — memcomp 上游实现（仅本仓库的评估部分引用，未集成）
- [AOSP `system/tools/mkbootimg`](https://android.googlesource.com/platform/system/tools/mkbootimg) — boot image 头部格式的权威定义，本仓库的打包器与之逐字节一致
- [AOSP `external/avb`](https://android.googlesource.com/platform/external/avb) — `avbtool`，用来生成 `vbmeta_disabled.img`（它不在 PyPI 上）

## 许可证

内核相关补丁与脚本以 GPL-2.0/GPL-3.0 授权发布，详见 [LICENSE](LICENSE)。
