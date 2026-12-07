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
| **WSF 防降级（内建锁）** | ✅ 内置 | 本仓库自研实现，语义与用法见 [docs/WSF.md](docs/WSF.md) |
| 内存/压缩调优 | ✅ | 内存规整、KSM、LRU_GEN、THP、zram writeback 等常规项 |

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
| `use_wsf` | `true` | 是否编译 WSF 防降级锁 |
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
| `boot.img` | 直接刷 `boot` 分区（内核分区，header v4，只含 kernel） |
| `AnyKernel3-Mi15-Dada-6.6.118-android15-8-4k.zip` | Recovery / SukiSU / KernelSU 管理器里直接刷 |
| `Image-Mi15-Dada-6.6.118-android15-8-4k` | 裸内核镜像，自己重新打包用 |
| `vbmeta_disabled.img` | 可选，让已解锁的 bootloader 接受未签名的 boot 镜像 |
| `build-info.txt` | 本次编译的版本信息 |

---

## 刷入方法

> **先备份原厂 `boot.img`**（`fastboot flash backup` 或从原厂固件里提取）。
> 刷坏变砖的責任自负；本仓库的内核只做本地编译验证，**没有在真机上做过完整测试**。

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

### 方式二：Recovery / 管理器刷 AnyKernel3

用 SukiSU / KernelSU 管理器自带的「刷入内核」功能，或者在任意 TWRP/OrangeFox recovery 里刷
`AnyKernel3-*.zip`（脚本只改 `boot`，不动 `init_boot` 和 `vendor_boot`）。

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
```

---

## 仓库结构

```
.github/workflows/Build_Kernel.yml   云编译流水线
config/dada.config                   本地配置片段（追加到 gki_defconfig）
patches/0001-...crc-compare.patch    跳过 OEM 模块的符号 CRC 比对
patches/0002-...zstd-negative.patch  zstd 负压缩等级
patches/0003-...wsf-antidowngrade.patch  WSF 防降级锁（驱动 + Kconfig）
scripts/00_fetch_kernel.sh           下载并校验内核源码（6.6.118 / KMI android15-8）
scripts/10_toolchain.sh              下载官方 clang r510928
scripts/20_apply_sukisu_susfs.sh     集成 SukiSU + SUSFS
scripts/30_apply_lz4kd.sh            集成 lz4kd
scripts/40_apply_patches.sh          应用本仓库的补丁
scripts/50_config.sh                 应用本地配置
scripts/60_build.sh                  make gki_defconfig && make Image
scripts/70_verify.sh                 校验产物里的特性
scripts/80_package.sh                生成 boot.img / AnyKernel3 / Image
scripts/mkbootimg.py                 自己实现的 boot image v4 打包器
docs/KMI.md                          模块兼容性与 KMI 说明
docs/WSF.md                          WSF 防降级锁说明
```

---

## 已验证 / 未验证

**已验证（本地对真实的 6.6.118 源码树做过检查）**

- `android15-6.6-2026-01_r37 / r38 / r1` 三个 tag 的 `SUBLEVEL` 都是 **118**，`KMI_GENERATION` 是 **8**；
- SUSFS 补丁、lz4kd 补丁、本仓库三个补丁在 **6.6.118 真树上 patch 全部干净应用**（只有行号偏移/fuzz，无失败 hunk）；
- `crypto/zstd.c`、`kernel/module/version.c`、`kernel/module/gki_module.c`、`drivers/block/zram/Kconfig` 等关键文件已逐行核对；
- 模块加载路径（vermagic、`same_magic()`、`check_version()`、protected exports 机制）已对着源码确认。

**未验证**

- **没有在真机上刷过**：本轮没有 Xiaomi 15 设备可用，产物只做到「编译通过 + 静态校验通过」；
- AVB：`vbmeta_disabled.img` 能否被小米 15 的 ABL 接受未做实机验证（不同 ROM/解锁状态表现可能不同）；
- WSF 防降级锁默认是**关闭**的（没有指定锁分区），只有指定 `wsf.lock_dev=` 后才会生效，见 [docs/WSF.md](docs/WSF.md)；
- `memcomp`（6.12 → 6.6 回移）不在本轮范围内，见下面的说明。

---

## 关于 memcomp（下一轮）

`memcomp`（memory compaction 的「多级/可回收内存压缩」实现）目前只有 6.12 内核线的版本，
没有 6.6 的实现。回移到 6.6 的可行性评估：

- **可行性：中等偏高，但不是纯搬代码。** 6.12 的 memcomp 依赖 `mm/` 里一批较新的基础设施
  （新的 compaction 统计接口、`mm/page_alloc` 的新回收路径、`MTHP`/ folio 相关改动、新的
  `vmstat` 计数），6.6 上这些接口形态不同，需要逐个改写而不是直接 `git cherry-pick`。
- **难点：**
  1. `struct mm_struct` / `vm_area_struct` 字段变化会影响 KMI —— 好在 GKI 的
     `CONFIG_GKI_HACKS_TO_FIX` + ANDROID_KABI 保留槽机制可以把新增字段塞进保留区，
     不破坏 OEM 模块的 ABI；这需要人工核对保留槽用量。
  2. memcomp 会改写 `mm/` 的回收路径，属于高风险改动，容易引入 reclaim 卡死 / OOM 回归，
     需要专门的 stress 测试（`stress-ng --vm`、`mm-tests`），不能只看能编译。
  3. 与 `CONFIG_LRU_GEN`、`CONFIG_COMPACTION` 的交互要重新验证。
- **建议做法：** 下一轮先把 memcomp 拆成「纯配置项开关」（先不移植代码），
  然后按 `mm/compaction.c` → `mm/vmscan.c` → `mm/page_alloc.c` 的顺序分块回移，
  每一步都出可刷的增量版本。

---

## 上游与致谢

- [Android Common Kernel](https://android.googlesource.com/kernel/common) — 基线内核
- [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova) — root 方案（`builtin` 分支）
- [simonpunk/susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) — SUSFS root 隐藏
- [SukiSU-Nova/SukiSU_patch](https://github.com/SukiSU-Nova/SukiSU_patch) — lz4kd 压缩算法
- [osmosis0/AnyKernel3](https://github.com/osm0sis/AnyKernel3) — 刷机包模板
- [Re-s/Mi15-Droidspaces-Kernel](https://github.com/Re-s/Mi15-Droidspaces-Kernel) — 同机型（小米 15）KMI/模块兼容性研究，本仓库的 `check_version()` 处理方式参考了它的实测结论

## 许可证

内核相关补丁与脚本以 GPL-2.0/GPL-3.0 授权发布，详见 [LICENSE](LICENSE)。
