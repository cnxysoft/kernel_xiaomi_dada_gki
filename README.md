# kernel_xiaomi_dada_gki

小米 15（代号 **dada**，SM8750）的 GKI 内核构建仓库，用 GitHub Actions 在云端编译，产出可直接刷入的内核。

| 项目 | 值 |
|---|---|
| 机型 | 小米 15 / dada / SM8750 |
| 基线 | **厂商底座**（Lineage/OGKI 风格完整树，6.6.144）或纯 ACK `android15-6.6` |
| 内核版本 | **6.6.144**（厂商底座）/ 6.6.118（纯 ACK 对照组） |
| KMI | **android15-8** |
| 页面大小 | 4K（`CONFIG_ARM64_4K_PAGES`，与原厂一致） |
| 编译器 | AOSP 官方 clang `r510928`（与该 tag 发布时一致） |
| 底座切换 | CI 输入 `kernel_source`：`vendor`（主）/ `ack`（对照组） |
| 构建方式 | 原生 `make`（不用 Bazel/Kleaf），几分钟出镜像 |

> 与原厂 `vendor_dlkm` / `system_dlkm` 模块的兼容性是这个仓库最核心的部分，
> 做法和原因都写在 [docs/KMI.md](docs/KMI.md)，**改动配置前请先读一遍**。

> ### ✅ 2026-12-08 更新：厂商底座产物**已在真机上开机成功**
>
> 上一次「起不来」的产物是**纯 ACK 底座** + 自研特性。换成厂商底座
> （`kernel_source=vendor`，`3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2`）后：
>
> - **忠实复刻**（run 47966851865）→ 真机开机成功，`uname -r` = `6.6.144-android15-8-4k`；
> - **V2 = 忠实复刻 + zram 内建 + lz4kd**（run 47973670625）→ 真机开机成功，
>   `comp_algorithm` 显示 `[lz4kd]`，zram0 已 swap on（16 GB），609 个模块全部加载，
>   `dmesg` 无任何模块加载失败。
>
> **已排除**（源码 + 原厂数据 + 真机三重依据）：
>
> - 内核代际不匹配、vermagic/release 串、模块签名与 AVB、符号 CRC；
> - **打包方式**：原厂 `boot_a.img` = header v4 + raw kernel + **ramdisk 0 + dtb 0**；
> - **符号缺口**：原厂内核自己的符号集做同样分析也是 160/395，与我们一致。
>   ⚠️ 「底座缺厂商符号 → 原厂模块加载失败 → 卡第一屏」这条因果链**已被这个对照实验推翻**，
>   早期文档里的相关表述已改成历史记录，见 [docs/KMI.md 第 7、8 节](docs/KMI.md#sec-7)；
> - **zram 内建 / lz4kd 压缩器 / 模块黑名单**：V2 真机证明三者都无害
>   （黑名单那段代码从未被触发，因为 zram 内建后系统根本不再加载 OEM 的 `zram.ko`）。
>
> **当前结论**：**厂商底座在这台机器上能开机，纯 ACK 底座起不来**，
> 破坏者仍在 **ACK 侧**（ACK 底座本身，或 ACK 底座 + 其余自研特性）。
> 区分这两者的**纯 ACK 裸内核**已经编出来了（run 47989922994），待刷机验证。
> 完整记录见 [docs/KMI.md 第 9-11 节](docs/KMI.md)。
>
> ### ✅ 2026-12-08 更新：KPM 移植完成，厂商底座保留自带实现
>
> 用户反馈「KSU 管理器没有 KPM 支持」，要换成 SukiSU-Nova。
> 结论是**不能整目录换**：厂商树的内核代码
> （`security/selinux/hooks.c`、`selinuxfs.c`）调用
> `security_context_to_sid_with_policy()` 等三个函数，
> 而这三个函数在树自带 KernelSU 的 `feature/selinux_hide.c` 里
> （小米定制的 selinux hide 把它们从 `ss/services.c` 搬走了），
> 换掉就 `undefined symbol`。
>
> 所以改成**把 KPM 移植进树自带实现**，并补上 SukiSU-Nova 的
> 统一 extension ioctl（`KSU_IOCTL_EXTENSION`，`'K' 300`）
> 与 **UAPI 6** —— 当前 `ksud` 只有这一条路能访问 KPM，
> 而且它对 UAPI 版本做**精确相等**比较（`kernel=5, ksud=6` 直接拒绝）。
> 细节见 [docs/KPM.md](docs/KPM.md)。
>
> ### ✅ 2026-12-09 更新：主线底座定为厂商树
>
> `kernel_source` 的默认值从 `ack` 改成 **`vendor`**：
> **厂商底座是主线，纯 ACK 降为可选项**（留给二分与对照，方便回退）。
> 其它随之而来的变化：
>
> - 工作流默认输入 = 厂商树 + SUSFS + KPM + lz4kd + zstd 负等级，
>   **WSF 仍是实验性、默认不编译**；
> - 特性表改成**按底座分列**（两条底座的 root 实现、SUSFS、KPM 来源都不同）；
> - 文档里那条被推翻的因果链（「底座缺厂商符号 → 卡第一屏」）已统一改成历史记录；
> - `memcomp` **不进主线**（实验分支 `feat/memcomp-experiment`），
>   评估与难点见 [docs/MEMCOMP.md（实验分支）](https://github.com/cnxysoft/kernel_xiaomi_dada_gki/blob/feat/memcomp-experiment/docs/MEMCOMP.md)；
>   6.6 回移的具体路线、补丁骨架与结论见本分支的
>   [docs/MEMCOMP-6.6-BACKPORT.md](docs/MEMCOMP-6.6-BACKPORT.md)。
>
> ### ✅ 2026-12-09 更新：管理器加冕修好了，KPM 通道在真机上打通
>
> 用户反馈「SukiSU-Nova 和官方 KSU 管理器都显示未安装」。查下来**不是内核侧
> 缺功能，是「加冕」这一关没过**：
>
> - 厂商树只会加冕 `KSU_PACKAGE_NAME` 那**一个包名**（连目录都不扫）；
> - 而 `0008` 补丁把 `KSU_PACKAGE_NAME` 写成了 `com.sukisu.ultra` ——
>   那是上游内核的**陈旧默认值**，不指向任何发布版；上游管理器真实的
>   applicationId 是 **`com.sukisu.nova`**；
> - 于是 `ksu_manager_appid` 一直是 `-1`，`is_manager()` 一直是 false，
>   管理器 UI 报「未安装」。
>
> 真机上核对过：设备里的 `com.sukisu.nova` v3.0.0 签名是
> `0x35c` / `947ae944f3de4ed4…`，官方 `me.weishu.kernelsu` v3.3.1 是
> `0x33b` / `c371061b19d8c7d7…` —— **两个都是官方签名，都已经在签名表里**，
> 卡住的只是包名。
>
> `patches/vendor/0009-*.patch` 做两件事：把包名改成 `com.sukisu.nova`，
> 再补上**按签名加冕**的兜底（和上游
> `kernel/extension/dynamic_sig_fallback.c` 同一个思路：凡是签名在表里的 APK
> 都加冕，不管包名）。
>
> 同时用一支自写的 **freestanding arm64 探针**在真机上直接调 supercall 验证了
> KPM 通道：`uapi_version=6`、extension ABI 探针 `api_version=2`、
> 枚举出名为 **`KPM`** 的处理器、`do_kpm` 的内核地址可解析、
> KPM 调用**确实到达了实现**（返回 `-EOPNOTSUPP`，因为设备上没有
> **KernelPatch (KP)** —— 上游设计如此）。详见 [docs/KPM.md](docs/KPM.md)。
>
> 同一天还把管理器的「扩展功能」页打通了：`0008` 只给 extension 接口塞了
> 一张**一个条目**的静态表（只有 KPM），所以管理器枚举出来六项全是
> `supported=0`，整页显示「不支持」。`patches/vendor/0010-*.patch` 把这张表
> 换成 **SukiSU-Nova 的 handler 注册表**，注册了树里能兑现的三个扩展：
> **`susfs`**（存根，告诉管理器「SUSFS 在工作」）、**`umount_paths`**
> （只补管理器要的 `LIST`，增删仍走旧 ioctl）、**`version_spoof`**
> （`GET`/`SET`/`RESET`，并接上 `GET_INFO` 与新增的 `GET_FULL_VERSION`）；
> `patches/vendor/0011-*.patch` 再把剩下的两个补上：**`cpu_spoof`**
> （按管理器下发的 `cpu_index/midr/bogomips/hwcap/hwcap2` 改写
> `cpu_data[].reg_midr`、`loops_per_jiffy`、`elf_hwcap`、vDSO 时钟模式，
> 与 erratum `1418040` 的 cpucap 位）与 **`dynamic_manager`**
> （`STICKY|PERSIST`，管 `/data/adb/ksu/.dynamic_managers`，允许管理器把
> 额外的 (包名, 证书长度, sha256, uid) 记进内核当管理器）。
> 至此 `uapi/extension.h` 的 **6 个 id 全部有 handler**，管理器看到「6/6 支持」；
> 唯一仍有外部依赖的是 KPM 的实际加载（要设备上有 KernelPatch）。
> 支持矩阵、每个扩展的 caps/操作、怎么新增扩展、与上游差异、KPM 三条路线
> 的工程量评估，全部见 [docs/EXTENSIONS.md](docs/EXTENSIONS.md)。

---

## 特性

**两条底座支持的特性并不一样**，下表按底座分开列。默认底座是**厂商树**
（`kernel_source=vendor`），纯 ACK 只是留给二分与对照的可选项。

| 特性 | 厂商底座 `vendor`（6.6.144，**默认**） | 纯 ACK `ack`（6.6.118，可选） |
|---|---|---|
| **root 实现** | ✅ 树**自带**的 KernelSU（官方 KernelSU 内核 + SukiSU supercall 布局 + 小米 selinux hide） | ✅ 上游 `SukiSU-Nova/SukiSU-Nova` `builtin` 分支，固定 `6c5603f0` |
| **SUSFS**（root 隐藏） | ✅ 树自带的 **v2.3.0** | ✅ `gitlab.com/simonpunk/susfs4ksu` `gki-android15-6.6`，固定 `8224c73` |
| **KPM** | ✅ **移植**进树自带实现（`patches/vendor/0008-*.patch`），含 SukiSU-Nova 的统一 extension ioctl 与 UAPI 6 | ✅ 上游 SukiSU-Nova 自带 |
| **扩展功能**（管理器「扩展」页） | ✅ **注册表 + 六个 handler**（`0010` 注册 `susfs`/`umount_paths`/`version_spoof`，`0011` 补 `cpu_spoof`/`dynamic_manager`；KPM 沿用 `0008`）。见 [docs/EXTENSIONS.md](docs/EXTENSIONS.md) | ✅ 上游自带六个 handler |
| **纯 lz4kd zram** | ✅ 默认开（zram 编进内核，默认压缩器 `lz4kd`） | ✅ 默认开 |
| **zstd 负压缩等级** | ✅ 默认开（补丁 `0002` 只把写死的 level 3 换成带 clamp 的 module param，**默认行为与原厂一致**） | ✅ 默认开 |
| **WSF 防降级锁** | ⚠️ 实验性、默认关（见下表） | ⚠️ 实验性、默认关（见下表） |
| 内核 release | `6.6.144-android15-8-4k` | `6.6.118-android15-8-4k` |
| 原厂 OEM 模块 | ✅ 原样加载（树带 `CONFIG_APEX_RELAX_GKI_MODULE_KMI`） | ❌ 加载不了（缺厂商私有符号） |
| **真机结果** | ✅ **开机成功**（V2 实测，609 个模块全部加载） | ❌ **起不来**（2026-12 那次失败用的就是它） |

> 为什么厂商底座上的 root 不是「整目录换成上游 SukiSU-Nova」：厂商树的内核代码
> （`security/selinux/hooks.c`、`selinuxfs.c`）调用
> `security_context_to_sid_with_policy()` 等三个函数，而它们在树自带 KernelSU 的
> `feature/selinux_hide.c` 里（小米把 selinux hide 需要的函数从
> `ss/services.c` 搬了进去），换掉就 `undefined symbol`。
> 所以是把 **KPM 移植进树自带实现**，见 [docs/KPM.md](docs/KPM.md)。

### KPM 与管理器（KPM 只在 SukiSU-Nova 管理器下可用）

- 装**包名 `com.sukisu.nova`** 的 **SukiSU-Nova 管理器**
  （上游发布版的 applicationId，见上游 `manager/app/build.gradle.kts`）；
- 管理器里带的 `ksud` 编译进的 UAPI 常量必须和内核报的一致。
  当前 `ksud` 是 **UAPI 6**，而内核侧也是 6 —— `ksud` 对版本做的是**精确相等**
  比较（`kernel=5, ksud=6` 会直接报 `UAPI version mismatch` 拒绝工作），
  所以**管理器的版本必须和内核匹配**；
- 管理器只有通过 `KSU_IOCTL_EXTENSION`（`'K' 300`）这一个 ioctl 才能访问 KPM，
  本仓库在厂商底座上补齐了这套 extension ABI（ABI 探测 / 处理器枚举 / GET / IO）；
- 内核侧还认得 SukiSU-Nova 管理器的签名（一张已知管理器签名表），
  否则管理器不会被「加冕」，`manager_or_root` 权限的命令一律被拒；
- **「加冕」是按包名 + 签名两项做的**：厂商树原本只会加冕
  `KSU_PACKAGE_NAME` 那一个包名（连目录都不扫），所以
  `patches/vendor/0009-*.patch` 把它改成 `com.sukisu.nova`，并补上了
  **按签名加冕**的兜底（和上游 `kernel/extension/dynamic_sig_fallback.c` 同一个思路）：
  凡是 v2 签名在表里的 APK 都加冕，不管它叫什么包名。

> 树的用户态通道**不是 `/dev/ksu`**：厂商树走的是
> `reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)` 拿到一个 anon inode fd，
> 再对它 `ioctl(fd, KSU_IOCTL_*)`。所以 `/dev/ksu` 不存在是**正常的**。
>
> KPM 的实际动作（加载 `.kpm`）还要求设备上有 **KernelPatch (KP)**：
> 内核侧只提供 bridge，对端是 KP。没装 KP 时 KPM 操作返回 `-EOPNOTSUPP`，
> 这是上游的设计，不是移植的缺陷。详见 [docs/KPM.md](docs/KPM.md)。

### 实验性功能（默认关闭，不建议依赖）

| 功能 | 状态 | 说明 |
|---|---|---|
| **WSF 防降级锁** | ⚠️ **实验性、默认关闭** | 本仓库**自研**，**没有公开上游**；原始设计来自一个从未真正落地的 AI 设计提案，**没有真机验证**。使用者目前是用 KSU 模块实现防降级的。两条底座都支持，默认都不编。详见 [docs/WSF.md](docs/WSF.md) |

---

## 触发编译

仓库只有一个手动工作流：**Actions → Build Xiaomi 15 (dada) GKI kernel → Run workflow**。

可选项：

| 输入 | 默认 | 说明 |
|---|---|---|
| `kernel_source` | **`vendor`** | **底座**：`vendor` = 厂商树 6.6.144（**默认，真机可开机**）；`ack` = 纯 AOSP common 6.6.118（可选，**在这台机器上起不来**，只作二分/对照） |
| `kernel_tag` | `android15-6.6-2026-01_r37` | 源码 tag（**只在 `kernel_source=ack` 时才用**）。`r37`/`r38`/`r1` **都是 6.6.118**，只是回补的补丁数量不同；`r37` 的代码最接近原厂固件的构建日期。厂商底座固定用 `3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2` |
| `use_susfs` | `true` | 是否集成 SUSFS（`kernel_source=vendor` 时树里已自带） |
| `use_kpm` | `true` | 是否启用 KPM |
| `use_lz4kd` | `true` | 是否集成 lz4kd |
| `vendor_zstd_neg` | `true` | **只对厂商底座生效**：是否再打 zstd 负压缩等级补丁（`0002`）。该补丁只把写死的 level 3 换成带 clamp 的 module param，**默认行为与原厂一致**，已实测基本可排除嫌疑 |
| `vendor_zram_builtin` | `false` | **只对厂商底座生效**：把 zram/zsmalloc 编进内核。**与 `use_lz4kd=true` 互斥**（两者要的默认压缩器不同） |
| `vendor_platform_drivers` | `false` | **只对厂商底座生效**：是否打开高通平台驱动。原厂内核也不导出那些符号，忠实复刻时保持关闭 |
| `lz4kd_module_blacklist` | `true` | lz4kd 补丁里改写模块黑名单的那一段。真机实测**从未被触发**，保留是为了与原厂配置一致 |
| `use_wsf` | `false` | 实验性 WSF 防降级锁（自研、无上游、默认**不编译**）。见 [docs/WSF.md](docs/WSF.md) |
| `plain` | `false` | 裸 ACK 内核：零自研特性，用来二分启动失败 |
| `kernel_name` | `Mi15-Dada` | 产物文件名 |
| `formats` | `bootimg,anykernel,image` | 产物格式 |
| `publish_release` | `false` | 是否同时发布一个 GitHub Release |

也可以在本地直接触发：

```bash
# 厂商底座（推荐）
gh workflow run Build_Kernel.yml -R cnxysoft/kernel_xiaomi_dada_gki \
  -f kernel_source=vendor -f kernel_name=Mi15-Dada-Vendor -f publish_release=false
```

---

## 产物

编译成功后，在 **Actions → 本次运行 → Artifacts** 里下载 `Mi15-Dada-<tag>-susfs`（zip），解开后包含：

| 文件 | 大小 | 用途 |
|---|---|---|
| `boot.img` | 100,663,296 | 完整 `boot_a` 分区镜像（header **v3**，只含 kernel），**末尾带 AVB footer + vbmeta**；直接 `fastboot flash boot_a boot.img` |
| `AnyKernel3-Mi15-Dada-<release>.zip` | ~18 MB | Recovery / SukiSU / KernelSU 管理器里刷；zip 里装的就是上面那份 96 MiB 带 footer 的镜像 |
| `Image-Mi15-Dada-<release>` | 37,820,928 | 裸内核镜像，自己重新打包用（**不能**直接刷 boot 分区） |
| `kernel.config` | ~215 KB | 本次构建的完整内核配置 |
| `build-info.txt` | ~0.5 KB | 本次编译的版本信息（含 `boot sha256:`） |

> 厂商底座的产物文件名里带 `6.6.144-android15-8-4k`，ACK 底座带 `6.6.118-...`。
>
> **为什么每个 boot 镜像都是 96 MiB 的完整分区镜像？** 设备 `vbmeta_a` 对 `boot` 是
> chain partition descriptor：引导器从 boot 分区**尾部**读 `AVBf` footer、取出子 vbmeta，
> 再校验分区内容。尾部没有 footer（或 footer 描述的不是这次的 kernel）⇒ 链式校验失败
> ⇒ **刷完 10 秒内退回 fastboot**（`slot-unbootable:a:yes`）。所以 `boot.img` 由
> `scripts/80_package.sh` 在打包时统一补 footer（`scripts/add_avb_footer.sh` + vendored
> avbtool），并用 `check_bootimg_size.py --exact` / `check_avb_footer.py --exact` 双重
> 自检，失败即构建失败。根因与实机对照矩阵见
> [docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](docs/BOOT_FROM_PARTITION_ROOTCAUSE.md)。
>
> 两种镜像（CI 的 `boot.img` 与「方式零」重打包的 `boot-stockheader.img`）现在**都是
> 100,663,296 字节、都带 footer**，区别只在 header：后者用原厂 v4 头（原厂镜像里有
> ramdisk / 附加设备树时必须用它）。`Image-*` 只是裸内核，**不能**直接刷。
>
> ⚠️ **不要用 `--disable-verity` / `--disable-verification`，也不要刷
> `vbmeta_disabled.img`**（产物已不再提供）：那会改写 vbmeta、破坏签名自洽性，
> 连原厂 boot 都会起不来。
>
> ⚠️ **镜像大小必须恰好等于分区**。曾经出过一个大一号的产物（101,617,664 字节，比分区大
> 954,368 字节），fastboot 会把它传完，然后 bootloader 拒绝写入：
>
> ```
> fastboot flash boot_a boot-stockheader.img
> Warning: skip copying boot_a image avb footer (boot_a partition size: 100663296, boot_a image size: 101617664)
> Writing 'boot_a'   FAILED (remote: 'Error flashing partition : 0000000B')
> ```
>
> 现在打包脚本会强制检查这件事（`scripts/check_bootimg_size.py`），
> 超了直接让构建失败。

---

## 刷入方法

> **先备份原厂 `boot.img`**：`fastboot fetch boot boot_stock.img`（见 [docs/FLASHING.md](docs/FLASHING.md)）。
> 刷坏变砖责任自负。
>
> **刷之前请确认产物是 `kernel_source=vendor` 编出来的**（artifact 名字里带 `vendor`）。
> 厂商底座的产物（忠实复刻、以及加了 lz4kd 的 V2）**已在真机上验证开机成功**；
> 纯 ACK 底座的产物**在这台机器上起不来**，2026-12 那次失败用的就是它，
> 记录见 [docs/KMI.md 第 9-11 节](docs/KMI.md)。

### 方式零：用原厂 boot.img 重打包

原厂 `boot.img` 里到底有没有 ramdisk、有没有拼在后面的设备树，之前**从未验证过**。
从零合成的 boot.img 一旦缺东西，表现就是「卡第一屏、连震动都没有」。
所以先抓原厂镜像，再只换内核：

```bash
fastboot fetch boot boot_stock.img
python3 scripts/inspect_bootimg.py boot_stock.img        # 看清楚里面有什么

# 一条命令：重打包 + 补 AVB footer + 双重自检
bash scripts/make_boot_stockheader.sh \
    boot_stock.img \
    Image-Mi15-Dada-6.6.144-android15-8-4k \
    boot-stockheader.img

python3 scripts/check_bootimg_size.py boot-stockheader.img --exact
python3 scripts/check_avb_footer.py   boot-stockheader.img --exact
```

重打包**只替换内核 payload**，**头部版本、加载地址、page size、ramdisk、附加设备树、
cmdline、os_version 全部逐字节保留**；产物的总长**恰好等于 `boot_a` 分区大小
（100,663,296 字节）**，末尾是描述这个内核的 AVB footer，所以能直接刷。

> **尾部为什么要重新生成？** 原厂镜像的尾部是「填充 + vbmeta blob + 64 字节
> AVB footer」，三样都描述的是**原厂内核**：vbmeta 里的哈希描述符覆盖的是原厂内容，
> 而 vbmeta 本身位于偏移 36,888,576 处，正好被更大的新内核盖住，连挪都挪不走。
> 保留一个过期的 footer 比没有 footer 更糟 —— bootloader 会找到它，然后拿它去
> 校验一段根本对不上的内容。所以 `make_boot_stockheader.sh` 在重打包后固定调用
> `scripts/add_avb_footer.sh`，为**新内核**重新生成 footer + vbmeta。

### 方式一：fastboot

```bash
adb reboot bootloader
fastboot devices

# 不要加 --disable-verity / --disable-verification，也不要动 vbmeta
fastboot flash boot_a boot.img                 # 100,663,296 = 分区大小，带 AVB footer
# fastboot flash boot_a boot-stockheader.img   # 方式零的产物，同样 96 MiB、带 footer

fastboot reboot
```

如果刷完直接回 fastboot（通常在 10 秒内），按顺序排查：

1. 先确认 `fastboot getvar unlocked` 输出 `unlocked`；
2. 确认镜像是 100,663,296 字节，且 `python3 scripts/check_avb_footer.py boot.img`
   通过（footer、vbmeta、三个 build props 全对）；
3. 用原厂 `boot.img` 刷回去，验证 bootloader 本身没问题；
4. 仍失败就改用「方式零」重打包后再试，原因见
   [docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](docs/BOOT_FROM_PARTITION_ROOTCAUSE.md)。

### 方式二：Recovery / 管理器刷 AnyKernel3

用 SukiSU / KernelSU 管理器自带的「刷入内核」功能，或者在任意 TWRP/OrangeFox recovery 里刷
`AnyKernel3-*.zip`（脚本只改 `boot`，不动 `init_boot` 和 `vendor_boot`）。

zip 里装的是**完成态的 96 MiB 整分区镜像**（`boot.img`，带 footer），`anykernel.sh` 用
`flash_generic boot` 整块写入分区，**写完回读校验 sha256**（与打包时嵌进 `anykernel.sh`
的值比对），不一致直接 abort。不会在设备上拆开原厂镜像再塞内核 —— 那样会留下描述原厂
内核的旧 footer，或者干脆没有 footer，同样开不了机。

> 槽位语义沿用 AnyKernel3：recovery 里刷写当前 slot；从管理器刷（存在
> `/postinstall/tmp`）时写 inactive slot。想让新内核立即生效，用
> `fastboot --set-active=a` / `--set-active=b` 切到对应槽位，或者直接用「方式一」刷当前槽。
>
> 校验方法：刷完 `adb shell su -c 'sha256sum /dev/block/by-name/boot_a'`，应与
> `build-info.txt` 里的 `boot sha256:` 一致。

> 关于 `boot.img` 的头部格式：Android 的 boot image 从 **v3** 开始就不再带加载地址、
> 页大小和产品名了（改成 `header_size` / `reserved` / `cmdline[1536]`），只有 v0~v2 才有
> `kernel_addr` / `page_size` / `name`。本仓库的 `scripts/mkbootimg.py` 严格按 AOSP
> `system/tools/mkbootimg/include/bootimg/bootimg.h` 的 **v3** 布局写（1580 字节），
> 并且**与 AOSP 官方 `mkbootimg.py` 的输出逐字节一致**。
>
> 选 v3 而不是 v4 的原因：v4 多了 `signature_size` 字段，本仓库不签 GKI 签名
> （`signature_size = 0`），而**没有签名的 v4 镜像是部分 ABL 会直接拒绝的**；
> v3 没有签名概念，未签名的内核反而是最容易被接受的。
>
> 带 `--stock` 时，打包器会保留原厂镜像的**全部**头部字段（v0~v4 都支持），
> 只替换 kernel payload，因此不存在「头部猜错」的问题。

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
patches/0003-...wsf-antidowngrade.patch  WSF 防降级锁（实验性，默认不编译）
patches/vendor/0008-...kpm.patch     厂商底座：KPM + 统一 extension ioctl + UAPI 6
patches/vendor/0009-...manager.patch  厂商底座：按签名加冕管理器 + 正确的管理器包名
patches/vendor/0010-...extensions.patch 厂商底座：extension handler 注册表 + susfs / umount_paths / version_spoof
patches/vendor/0011-...cpu-spoof-dynamic-manager.patch 厂商底座：cpu_spoof + dynamic_manager handler（6/6 覆盖）
patches/memcomp/0001..0006-*.patch   memcomp 6.6 回移补丁骨架（实验，ZRAM=n 路线）
config/vendor*.config                厂商底座各特性的配置片段
config/vendor-memcomp.config         memcomp 片段（含 ZRAM=n / ZSWAP=n / 链长 16）
scripts/00_fetch_kernel.sh           下载并校验内核源码（厂商树 6.6.144 / ACK 6.6.118）
scripts/10_toolchain.sh              下载官方 clang r510928
scripts/20_apply_sukisu_susfs.sh     集成 root + SUSFS（厂商底座：移植 KPM）
scripts/30_apply_lz4kd.sh            集成 lz4kd
scripts/35_apply_memcomp.sh          集成 memcomp（与 lz4kd/zram 互斥）
scripts/40_apply_patches.sh          应用本仓库的补丁
scripts/50_config.sh                 应用本地配置
scripts/60_build.sh                  make gki_defconfig && make Image
scripts/70_verify.sh                 校验产物里的特性
scripts/80_package.sh                生成 96 MiB 带 AVB footer 的 boot.img / AnyKernel3 / Image
scripts/make_boot_stockheader.sh     用原厂 boot.img 的 header 重打包内核并补 footer
scripts/mkbootimg.py                 boot image 打包器（支持 --stock 用原厂镜像重打包）
scripts/add_avb_footer.sh            给 boot 镜像补 AVB footer + vbmeta（按 header 版本截断）
scripts/inspect_bootimg.py           boot image 解析器（头部、ramdisk、设备树、release 串）
scripts/check_bootimg_size.py        产物不得超过/必须等于 boot 分区大小
scripts/check_avb_footer.py          校验 footer、vbmeta、hash 与三个 build props
scripts/selftest_bootimg.sh          打包器与尺寸检查的自测（含 AVB footer 自测）
scripts/selftest_avb_footer.sh       AVB footer 正例/反例自测
scripts/vendor/avbtool.py            固定版本的 AOSP avbtool（不走 PyPI、不在 CI 里 clone）
scripts/check_module_symbols.py      原厂模块 vs 我们内核的导出符号体检
scripts/check_module_loadability.py  原厂模块在我们内核上到底能不能加载
scripts/ksu_supercall_probe.c        真机探针：直接调 KernelSU supercall 验证 UAPI/extension/KPM/管理器加冕
scripts/build_ksu_probe.sh           编译上面那支探针（freestanding arm64）
docs/KMI.md                          模块兼容性与 KMI 说明（含真机启动失败排查记录）
docs/KPM.md                          KPM 移植、统一 extension ioctl 与 UAPI 6 说明
docs/EXTENSIONS.md                   扩展功能框架与六个 handler（含 cpu_spoof / dynamic_manager / KPM 评估）说明
docs/FLASHING.md                     刷机、备份、回退与验证清单
docs/BOOT_FROM_PARTITION_ROOTCAUSE.md  boot 分区 AVB footer 根因、对照矩阵与刷入配方
docs/WSF.md                          WSF 防降级锁说明
docs/MEMCOMP-6.6-BACKPORT.md         memcomp 6.6 回移：源码、API 对照、补丁顺序、风险与结论
```

---

## 已验证 / 未验证

**已验证**

- `android15-6.6-2026-01_r37 / r38 / r1` 三个 tag 的 `SUBLEVEL` 都是 **118**，`KMI_GENERATION` 是 **8**；
- SUSFS 补丁、lz4kd 补丁、本仓库三个补丁在 **6.6.118 真树上 patch 全部干净应用**（只有行号偏移/fuzz，无失败 hunk）；
- 在 **WSL (Ubuntu 24.04) 上完整跑通 00→80 全流程**：源码拉取 → 工具链 → SukiSU/SUSFS/KPM →
  lz4kd → 本仓库补丁 → 配置 → 编译 → 校验 → 打包，产出 36MB 的 `Image`、`boot.img` 和
  `AnyKernel3-*.zip`；
- 补 AVB footer 之后，`scripts/80_package.sh` 在打包末段对 `boot.img` 做
  `check_bootimg_size.py --exact` + `check_avb_footer.py --exact` 双重自检；
  `add_avb_footer.sh` 对 v0–v4 各种 header 的截断行为由 `scripts/selftest_avb_footer.sh` 覆盖；
- 编译产物的静态校验全绿：厂商底座的 release 串是 `6.6.144-android15-8-4k`（ACK 底座是
  `6.6.118-android15-8-4k`），vermagic 仍是
  `... mod_unload modversions`，KPM / SUSFS / lz4kd / zstd `comp_level` 都确认在镜像里；
- **`scripts/mkbootimg.py` 从零合成的 boot 镜像与 AOSP 官方 `mkbootimg.py --header_version 3`
  的输出逐字节一致**（打包流水线随后再补 AVB footer），并且 AOSP 官方的
  `unpack_bootimg.py` 能正确解析出 `kernel_size` / `os_version` /
  `header_version` 并提取出内核；打包脚本还会自己再校验一遍头部字段和内核负载；
- `AnyKernel3-*.zip` 里的 `boot.img` 与产物 `boot.img` 的 sha256 一致，`anykernel.sh` 只改 `boot`；
- `boot.img` 尾部带 `AVBf` footer，`avbtool info_image` 能读出 `boot` 的 hash 描述符与三个
  build props；sha256 `888320a5…` 的那份已在真机上验证开机（`verifiedbootstate=green`）；
- `crypto/zstd.c`、`kernel/module/version.c`、`kernel/module/gki_module.c`、`drivers/block/zram/Kconfig` 等关键文件已逐行核对；
- 模块加载路径（vermagic、`same_magic()`、`check_version()`、protected exports 机制）已对着源码确认；
- **原厂 `vendor/lib/modules` 的 395 个模块已逐个解析**，与本内核的完整导出符号表
  （17116 个符号）比对，缺失符号清单见 [docs/KMI.md 第 6 节](docs/KMI.md#6-2026-12-真机启动失败排查记录)；
- `scripts/inspect_bootimg.py` / `mkbootimg.py --stock` / `check_module_symbols.py`
  已在 395 个真实模块和真实 boot image 上跑通；
- **KPM 移植在本地 WSL 上编译通过**，且补丁能从干净树复现：
  `patches/vendor/0008-*.patch` 应用后与编译时的树状态逐字节一致；
  新增的 handler 逐个在 `System.map` 里核对过
  （`ksu_extension_ioctl`、`do_kpm`、`do_lookup_symbols`、`do_wsf_unlock`、
  `sukisu_kpm_bridge`）；
- **扩展覆盖已到 6/6**：`0011` 之后 `ksu_extension_register_all()` 注册
  KPM / cpu_spoof / umount_paths / dynamic_manager / susfs / version_spoof；
  四支补丁（0008→0011）从干净厂商树顺序 `patch -p1 -F 3` 应用全绿、零
  offset/fuzz，应用结果与开发树逐字节相同（`diff -r` 无输出）；
- 管理器侧的 ABI 已对着 `SukiSU-Nova/SukiSU-Nova` 的源码逐条核对：
  `ksud` 的 KPM 入口只有 `extension_io(KSU_EXTENSION_KPM, ...)` 一条，
  ABI 探测用 `KSU_EXTENSION_ABI`、处理器枚举用 `KSU_EXTENSION_ENUM`，
  UAPI 版本是**精确相等**比较（kernel=5 / ksud=6 会直接拒绝）；
- **主线（`main`）上的 CI 已真实跑通**：run `48157280705`（厂商底座默认配置）
  构建成功，产物 `Mi15-Dada-vendor-android15-6.6-2026-01_r37-susfs`，
  CI 自检 7 项全绿（KernelSU 192 / zstd 101 / SUSFS 73 / extension ioctl 1 /
  KPM 4 / lz4kd 28 / zstd `comp_level` 在位），vermagic 正确；
- **真机验证（小米 15 / dada，跑的就是本仓库的厂商底座产物）**：
  `uname -r` = `6.6.144-android15-8-4k`，**609 个模块全部加载**，
  `dmesg` **没有一条 Unknown symbol / vermagic 不匹配**；
- **KPM 通道在真机上已逐条打通**（用一支自写的 freestanding arm64 探针直接调
  KernelSU supercall，不依赖管理器）：
  `uapi_version=6` → extension ABI 探针 `api_version=2` →
  枚举出名为 **`KPM`** 的处理器 → `do_kpm` 的内核地址可解析 →
  KPM 调用**确实到达实现**（返回 `-EOPNOTSUPP`，因为设备上没有 KernelPatch）。
  完整表格见 [docs/KPM.md](docs/KPM.md)；
- **管理器加冕的两个条件都核实过**：设备上的 `com.sukisu.nova` v3.0.0 与官方
  `me.weishu.kernelsu` v3.3.1 都是**官方签名**，
  v2 证书分别是 `0x35c`/`947ae944f3de4ed4…` 和 `0x33b`/`c371061b19d8c7d7…`，
  **都在签名表里**；卡住的只是包名，`0009` 补丁修的就是这一关。

**未验证**

- ⚠️ **纯 ACK 底座的产物在这台机器上起不来**：2026-12 那次失败用的就是它
  （AnyKernel3 与 `fastboot flash boot` 两种刷法都起不来）。
  厂商底座的产物已经验证开机成功，详见 [docs/KMI.md 第 9-11 节](docs/KMI.md)；
- **KPM 的实际加载（装 `.kpm`）还没验证**：内核侧到 `do_kpm()` 的整条路已经通了，
  但 KPM 的对端是 **KernelPatch (KP)**，设备上没有 KP，所以内核按设计返回
  `-EOPNOTSUPP`。装了 KP 之后能不能真的加载模块，要另外验；
- **扩展面板的真机行为还没验证**：`cpu_spoof` 下发后 CPU 身份是否真的变了、
  `dynamic_manager` 开启后自签管理器能否拿到管理器身份、6 个卡片是否都显示
  「已支持」，都要刷机后才能确认；
- **管理器 UI 侧还没验证**：`0009` 修的是「内核把管理器加冕」这一关，
  刷上之后要用同一支探针复查 `KSU_IOCTL_GET_MANAGER_APPID` 返回
  `10136`（`com.sukisu.nova` 的 uid），再确认管理器 UI 不再显示「未安装」；
- AVB：只有 `boot` 这条链做了实机验证 —— 96 MiB 整分区镜像 + 尾部 footer + 三个 build props
  就能开机（`verifiedbootstate=green`）；`vbmeta_a` 保持原厂不动，`--disable-verity` /
  `--disable-verification` 已实锤是作废路线（连原厂 boot 都起不来），见
  [docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](docs/BOOT_FROM_PARTITION_ROOTCAUSE.md)；
- WSF 防降级锁是**实验性功能，默认不编译**（工作流 `use_wsf=false`）。即使手动打开，它也是本仓库自研、无公开上游、没有真机验证的代码，见 [docs/WSF.md](docs/WSF.md)；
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
- [AOSP `external/avb`](https://android.googlesource.com/platform/external/avb) — `avbtool`，用来给 boot 镜像补 AVB footer；本仓库以 `scripts/vendor/avbtool.py` 形式固定版本内联（Apache-2.0，见 `scripts/vendor/README.md`）

## 许可证

内核相关补丁与脚本以 GPL-2.0/GPL-3.0 授权发布，详见 [LICENSE](LICENSE)。
