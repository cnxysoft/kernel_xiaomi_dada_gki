# KMI 与 OEM 模块兼容性说明

这份文档解释这个仓库在「让原厂 `vendor_dlkm` / `system_dlkm` 模块继续可用」这件事上
做了哪些改动，以及**为什么必须这么做**。改配置之前请先读这里。

> ## 📌 当前结论（2026-12-09）
>
> - **默认底座是厂商树**（`3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2`，6.6.144，
>   `kernel_source=vendor`）。**它在真机上开机成功**。
> - **纯 ACK 底座**（6.6.118，`kernel_source=ack`）只是留给二分与对照的可选项，
>   **在这台机器上起不来**。破坏者仍在 **ACK 侧**。
> - ⚠️ **「底座缺厂商符号 → 原厂模块加载失败 → 卡第一屏」这条因果链已被推翻**：
>   把原厂内核自己放进同一套符号分析，结果也是 160/395，和我们的 ACK 内核一模一样。
>   缺符号是**现象**，不是开机失败的原因。第 7 节保留的是当时的判断（已标注为历史记录）。
> - 两条底座的 root 实现、SUSFS、KPM 来源不同，见 [README 的特性对照表](../README.md#特性)。
>   KPM 与管理器的细节见 [KPM.md](KPM.md)。

## 背景

小米 15（dada）的出厂内核是小米基于 **MiCode** 自己代码树编译的，不是 AOSP tag 的代码。
设备上的模块（`vendor_dlkm`、`system_dlkm`）是针对那棵代码树编译的。

我们编译的内核有两条底座：

| 底座 | 源码 | 版本 | 定位 |
|---|---|---|---|
| `vendor`（**默认**） | `3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2`（Lineage/OGKI 风格完整厂商树） | 6.6.144 | **真机可开机**；树自带 `CONFIG_APEX_RELAX_GKI_MODULE_KMI`，原厂模块原样加载 |
| `ack` | AOSP 官方 tag `android15-6.6-2026-01_r37` | 6.6.118 | 对照组，**在这台机器上起不来** |

两边代码不同，会在三处产生冲突（下表说的是 **ACK 底座**；
厂商底座保留树自己的设置，只额外改版本串）：

| 冲突点 | 表现 | 本仓库的处理（ACK 底座） |
|---|---|---|
| **符号 CRC** | 模块加载时报 `disagrees about version of symbol xxx` | `patches/0001`：跳过 CRC 比对 |
| **vermagic** | 模块加载时报 `Invalid module format` | 保持 `CONFIG_MODVERSIONS=y` 等 token 与原厂一致 |
| **protected exports** | 模块加载报 `Protected symbol: xxx (err -13)`，WiFi/蓝牙全废 | 关掉 `CONFIG_MODULE_SIG_PROTECT` 并删除 protected exports 列表 |

## 1. 符号 CRC：为什么必须跳过

`CONFIG_MODVERSIONS=y` 时，内核会为每个导出符号算一个 CRC（genksyms 对**源码 token** 做哈希），
模块里记录了它期望的 CRC 值，加载时逐个比对。

实测（见 `Re-s/Mi15-Droidspaces-Kernel` 的研究记录）：把原厂 `boot.img` 的 CRC 表和
「用 AOSP tag 重新编译出来的内核」的 CRC 表对比，**87.8% 的导出符号 CRC 不一样**。
原因很直接：小米用的是自己的代码树，源码 token 不同 → 哈希不同。

这意味着**任何**基于 AOSP tag 自编译的 GKI 内核，都不可能通过 CRC 校验，
所有 `vendor_dlkm` 模块都会被拒绝，设备直接黑屏（显示、GPU、WiFi、触摸全部起不来）。

因此 `patches/0001-kernel-module-skip-symbol-crc-compare.patch` 把
`kernel/module/version.c` 里的 `check_version()` 改成直接返回 1，**只跳过 CRC 值的比对**。

保留的安全约束：

- `CONFIG_MODVERSIONS=y` **保持开启**：vermagic 里的 `modversions` token 必须存在，
  否则模块会因为 vermagic 不匹配而报 `Invalid module format`；
- `CONFIG_GKI_HACKS_TO_FIX=y` **保持开启**：ANDROID_KABI 保留槽机制保证导出符号的
  结构体布局、字段偏移与原厂一致，这才是模块真正依赖的东西；
- `CONFIG_TRIM_UNUSED_KSYMS` **保持关闭**：不裁剪导出符号，OEM 模块需要的符号全部还在；
- `CONFIG_RANDSTRUCT` **保持关闭**：它会在 vermagic 里加一个和编译相关的 token。

## 2. vermagic：token 必须对齐

`include/linux/vermagic.h` 里 vermagic 的组成是：

```
UTS_RELEASE " " SMP preempt mod_unload modversions ARM64
```

`kernel/module/version.c` 的 `same_magic()`：如果模块带 CRC（`has_crcs`），
会**跳过 UTS_RELEASE 这一段**再比较其余 token。所以：

- `6.6.118-android15-8-4k` 和原厂的 `6.6.118-android15-8-gb9cc6ec16bc8-abogki536571621-4k`
  不一致**没有关系**（对带 CRC 的模块来说）；
- 但 `SMP` / `preempt` / `mod_unload` / `modversions` / `ARM64` 这些 token **必须一致**。

对应到配置：

| 选项 | 值 | 原因 |
|---|---|---|
| `CONFIG_MODVERSIONS` | `y` | vermagic 需要 `modversions` token |
| `CONFIG_PREEMPT` | `y` | vermagic 需要 `preempt` token（原厂也是 PREEMPT） |
| `CONFIG_MODULE_UNLOAD` | `y` | vermagic 需要 `mod_unload` token |
| `CONFIG_SMP` | `y` | vermagic 需要 `SMP` token |
| `CONFIG_RANDSTRUCT` | `n` | 否则多一个随机 token |
| `CONFIG_LOCALVERSION` | `"-android15-8-4k"` | 保留 `-android15-8` KMI 尾巴 |

`CONFIG_LOCALVERSION` 这一项不是 vermagic 需要的，而是给**人**和**工具**看的：
SukiSU/KernelSU 管理器、avbroot 都靠 `uname -r` 里的 `-android15-8` 判断 KMI generation，
去掉尾巴会被当成「非 GKI android15-8 内核」。

## 3. protected exports：为什么必须关掉

Android GKI 对「受保护符号」有一套机制（`kernel/module/gki_module.c`）：

- 模块签名校验通过（`mod->sig_ok == 1`）的模块可以随便用符号；
- 签名没通过（`mod->sig_ok == 0`，也就是所谓的 *vendor module*）的模块，
  **只能用别的未签名模块导出的符号，或者 KMI 符号表里「未受保护」的符号**。

自编译内核只有自己生成的测试密钥，无法验证 OEM 签名的模块，
于是所有 `vendor_dlkm` 模块都变成了 "vendor module"，只能用受限制的符号集。
一旦某个模块需要的符号落在 protected exports 列表里，就会被拒绝：

```
<module>: exports protected symbol device_find_any_child
```

`device_find_any_child` 正是小米 WiFi/蓝牙链路需要的符号之一，于是 WiFi、蓝牙静默失效。

处理办法（本仓库采用）：

- `CONFIG_MODULE_SIG_PROTECT` → `n`：这样 `gki_module.o` 根本不编译，
  `kernel/module/internal.h` 里的 inline 兜底实现会把「未受保护符号表为空」
  解释成「什么都允许访问」，限制全部消失；
- 同时删除 `android/abi_gki_protected_exports_aarch64`，避免任何路径再去读它。

`CONFIG_MODULE_SIG=y` 保持开启（与原厂一致），`CONFIG_MODULE_SIG_ALL` 保持关闭。

> 顺带一提：如果 `CONFIG_UNUSED_KSYMS_WHITELIST` 被设置，KMI 符号表就不再是空的，
> 限制会重新生效。`scripts/50_config.sh` 会显式断言它没有被设置。

## 4. 其它必须保持一致的项

| 选项 | 值 | 原因 |
|---|---|---|
| `CONFIG_LTO_NONE`（默认） | 保持 | LTO 模式变了，代码生成和 CRC 都会变 |
| `CONFIG_CFI_CLANG` | `y` | 与原厂一致 |
| `CONFIG_ARM64_4K_PAGES` | `y`（默认） | 原厂是 4K 页 |
| `CONFIG_HZ_250` | `y` | 原厂 `CONFIG_HZ=250` |
| `CONFIG_GKI_HACKS_TO_FIX` | `y` | KABI 保留槽 |

## 5. 没做但值得知道的事

- **没有重新编译 `system_dlkm` / `vendor_dlkm`**：本仓库只产出 `Image`。
  由于 zram 是**编进内核**的（`CONFIG_ZRAM=y`），lz4kd 才能真正可用——
  设备上原厂的 `zram.ko` 并不认识 `lz4kd` 这个算法。lz4kd 补丁里也顺带把
  内建的 `zram`/`zsmalloc`/`lzo` 加进模块黑名单，避免原厂 `zram.ko` 与内建 zram 冲突。
- **没有改 `init_boot` / `vendor_boot`**：这两个分区保持原厂，所以
  Magisk / KernelSU 的 ramdisk 注入、vendor 服务都保持原样。

---

# 6. 2026-12 真机启动失败：排查记录

> 这一节记录 2026-12 那次「刷完起不来」的完整排查结论，
> **已确认的**和**仍待确认的**分开写，避免把推测当结论。

## 6.1 现象

| 刷法 | 现象 |
|---|---|
| AnyKernel3 包（保留原厂头部与 ramdisk，只换内核） | 连开机震动都没有，卡在第一屏，进不了系统 |
| `fastboot flash boot boot.img` | 反复重启 |

设备未变砖：刷回原厂 `boot.img` 可正常开机。
设备环境：HyperOS 4 / Android 17，已解锁，之前用第三方内核 img 直接刷 `boot_a` 可以开机，
**没动过 AVB / vbmeta**。

## 6.2 已排除的假设（有源码或实测依据）

| 假设 | 结论 | 依据 |
|---|---|---|
| 内核代际不匹配（设备是 6.12 / android16） | ❌ 排除 | 真机 `uname -r` = `6.6.118-android15-8-gf72a02f47f4b-abogki551678766-4k`，KMI 就是 android15-8、6.6.118、4K 页、clang r510928，与本仓库基线一致 |
| vermagic / release 串不匹配 | ❌ 排除 | `kernel/module/version.c` 的 `same_magic()` 在模块带 CRC 时**跳过 UTS_RELEASE 那一段**再比后面的 token；实测原厂模块 vermagic 是 `6.6.57-android15-8-4k`，跑在 6.6.118 内核上照样加载 |
| 模块签名 / AVB | ❌ 排除 | `kernel/module/signing.c` 有 Android GKI 补丁：`CONFIG_MODULE_SIG_PROTECT=n` 时，签名不可信只 `security_locked_down()`，不拒绝加载；且这台机器本来就接受未签名内核 |
| 符号 CRC 不一致 | ❌ 排除 | `patches/0001` 已经跳过 `check_version()` 的 CRC 比对 |
| boot.img 头部字段错 | ❓ 未排除 | 之前**从未在真机上验证过**原厂 boot 分区里有没有 ramdisk / 附加设备树；AnyKernel3 也失败说明问题不在头部，但两种刷法共用同一个内核镜像 |

## 6.3 已确认的事实

1. **设备原厂内核**：6.6.118 / KMI android15-8 / 4K 页 / clang r510928，
   构建于 2026-08-27，`kleaf` 构建（`+pgo +bolt +lto +mlgo`）。
2. **原厂 `vendor/lib/modules` 一共 395 个 `.ko`**（已拉到本地分析）。
   其中 279 个 vermagic 是 `6.6.57-android15-8-gac38060c57b2-4k`，
   103 个是 `6.6.57-android15-8-4k`，13 个是 `6.6.57-4k-gac38060c57b2`。
3. **符号缺口**：把 395 个模块的未定义符号和本内核的完整导出表
   （`vmlinux.symvers` + `Module.symvers`，共 17116 个符号）对比，
   **有 1834 个符号本内核没有导出**，其中被多个模块依赖的有：

   | 缺失符号 | 依赖模块数 | 性质 |
   |---|---|---|
   | `__mca_log_err` / `__mca_log_info` / `mca_*` | 44 / 39 / 26 | 厂商私有（高通 MCA 框架） |
   | `ipc_log_context_create` / `ipc_log_string` / `ipc_log_context_destroy` | 40 / 41 / 33 | 厂商私有（高通 IPC log） |
   | `qcom_register_ssr_notifier` / `qcom_unregister_ssr_notifier` | 19 / 17 | 厂商私有（高通 SSR） |
   | `cdev_tevent_*` | 16 | 厂商私有（充电/音频事件） |
   | `coresight_*` | 16 | 厂商私有 |
   | `qmi_handle_init` / `qmi_response_type_v01_ei` | 16 / 16 | 厂商私有（高通 QMI） |
   | `qcom_smem_get` | 15 | 厂商私有 |
   | `altmode_register_client` / `altmode_send_data` | — | 厂商私有（USB-C altmode） |
   | `drm_dp_atomic_get_mst_payload_state` / `drm_dp_mst_*` | — | 厂商私有（高通 DRM 扩展） |
   | `llcc_*` / `mmrm_*` / `synx_*` / `qtee_shmbridge_*` | — | 厂商私有 |
   | `walt_get_cpus_in_state1` | — | 厂商私有调度器 |
   | `__traceiter_*` / `__tracepoint_rmnet_*` | — | 厂商私有 tracepoint |

   **这些符号在 ACK 官方树里根本不存在**（逐个 grep 确认：`NOT-IN-ACK`），
   只存在于小米的私有内核代码树里。

   完整清单（1844 个，按依赖模块数排序）见
   [docs/vendor-module-symbol-audit.txt](vendor-module-symbol-audit.txt)，
   可以用 `scripts/check_module_symbols.py` 在自己的机器上复现。

   **受影响的、开机必需的原厂模块**：

   | 模块 | 作用 | 缺失的典型符号 |
   |---|---|---|
   | `msm_drm.ko` | **显示** | `altmode_*`、`drm_dp_mst_*`、`llcc_*`、`hdcp1_*`、`synx_*` …（上百个） |
   | `xiaomi_touch.ko` | **触摸** | `cdev_tevent_*`、`panel_event_notifier_*` |
   | `qcom-hv-haptics.ko` / `swr_haptics_dlkm.ko` | **震动/触感** | `cdev_tevent_*`、`qcom_register_ssr_notifier` |
   | `cnss2.ko` / `icnss2.ko` | **WiFi** | `mhi_*`、`qmi_*`、`wlfw_*`（上百个） |
   | `adsp_loader_dlkm.ko` / `frpc-adsprpc.ko` | **音频/ADSP** | `spf_core_is_apm_ready`、`pdr_*`、`qcom_scm_*` |
   | `rmnet_*.ko` | **移动网络** | `rmnet_module_hook_*`、`qmi_*`、`ipa_*` |

   ⇒ **「无震动 + 卡第一屏」与「显示 / 触摸 / 震动 / WiFi 全部起不来」完全吻合。**

4. **社区可用底座**：`zesshiru/android_kernel_xiaomi_sm8750` 是一棵**纯 ACK android15-6.6
   6.6.139**（KMI_GENERATION=8）加一段自己重写的 `memfd ashmem` 兼容层，
   据其 README 记录在 dada 上可开机。说明**纯 ACK 树本身是能起机的**，
   它并不提供上面那些厂商私有符号。

## 6.4 仍待确认的关键分歧

社区树（纯 ACK 6.6.139）能开机，我们（纯 ACK 6.6.118 + 自研补丁）不能。
两边都缺同一批厂商私有符号，所以**「缺符号」本身不足以解释失败** ——
差异只可能在这几处：

| 候选 | 说明 | 怎么验证 |
|---|---|---|
| A. 打包方式 | 从零合成的 boot.img 缺 ramdisk 或缺设备树；AnyKernel3 会把原厂内核整体换成我们的裸 `Image`，同样丢掉设备树 | `fastboot fetch boot` 拿到原厂镜像，用 `scripts/inspect_bootimg.py` 看里面到底有什么；再用 `scripts/mkbootimg.py --stock` 重打包后刷 |
| B. 基线太旧 | 原厂内核是 2026-08 构建的，我们是 2026-01 的 r37（6.6.118）；社区树用的是 6.6.139 | 把 `kernel_tag` 换成 2026-07 系列的 tag 重编 |
| C. 自研补丁 | SukiSU / SUSFS / KPM / lz4kd / zstd 负等级 / WSF 里有一个破坏了启动路径 | CI 里把 `use_susfs`、`use_kpm`、`use_lz4kd`、`use_wsf` 全关，只留最纯的内核再刷 |
| D. 设备 `/system_dlkm` 内容 | 如果原厂 GKI 模块在 `/system_dlkm/lib/modules`，它们可能提供 `drm_dp_*` 之类的新 KMI 符号 | `adb shell ls /system_dlkm/lib/modules` |

**验证顺序**：A → B → C，每步只改一个变量。
A 的成本最低（2 分钟抓一个原厂 boot.img），而且**无论 A 是不是根因，
用原厂镜像重打包都是更安全的做法**。

---

<a id="sec-7"></a>

# 7. 2026-12 排查记录：把底座从 ACK 换成厂商树

> ⚠️ **本节是历史记录。** 当时（只拿到「社区那个内核能开机」这条线索时）的判断是
> 「底座错了，不是补丁错了」，并且一度把「底座缺厂商私有符号 → 原厂模块加载失败 →
> 卡第一屏」当成根因。**这条因果链后来被对照实验推翻了**（第 8 节）：把原厂内核自己
> 放进同一套符号分析，结果也是 160/395，和我们的 ACK 内核一模一样 ——
> 说明那 235 个模块在原厂设备上同样加载不了，**缺符号不是开机失败的原因**。
>
> **当前结论见第 11 节**：厂商底座真机可开机，破坏者在 ACK 侧。

## 7.1 新情报

用户补充了一条决定性线索：

> `https://github.com/3aTup0k/kernel_qcom_sm8750_build` 这个仓库的 release 内核**可以进系统**。

查这个仓库后，事实链如下：

| 事实 | 出处 |
|---|---|
| 它的内核源不是 ACK，而是 `3aTup0k/android_kernel_qcom_sm8750` 分支 `lineage-23.2` | 该仓库 `.github/workflows/build.yml` 的 `KERNEL_REPO` / `KERNEL_REF` |
| 那是一棵 **Lineage/OGKI 风格的完整厂商树**（3.4 GB，含 `apex-patches/`、`Android.bp`、`drivers/kernelsu`），内核版本 **6.6.144** | `Makefile`（`SUBLEVEL = 144`）、仓库文件树 |
| 它用 `make O=out gki_defconfig && make Image` 构建，**用的是树自带的 `arch/arm64/configs/gki_defconfig`** | 该仓库 README「How it builds」 |
| 它的 `gki_defconfig` 里带着 `CONFIG_APEX_RELAX_GKI_MODULE_KMI=y`（= 它自称的 "KMI module restrictions lifted"）、`CONFIG_MODULE_SIG_PROTECT=y`、`CONFIG_TRIM_UNUSED_KSYMS` 未设置、`CONFIG_LTO_NONE=y`、`CONFIG_SECURITY_SELINUX_DEVELOP=y` | 该仓库的 `arch/arm64/configs/gki_defconfig` |
| 它的安装包是 AnyKernel3，`block=boot`、`split_boot` 后走 `flash_boot`/`write_boot` | 该仓库 `anykernel/anykernel.sh` |

也就是说：**用户能开机的那个内核，底座根本不是纯 ACK 树，而是一棵带高通厂商实现的树。**

## 7.2 当时的判断（部分已被推翻）

| 结论 | 状态 | 依据 |
|---|---|---|
| ~~**主因：底座缺少厂商私有实现，原厂模块大量加载失败**~~ | ❌ **结论已更正（见第 8 节）** | 用 `scripts/check_module_loadability.py` 量到「我们的 ACK 内核只有 160/395 个原厂模块能加载」，**看起来**是铁证。但把**原厂内核自己**放进同一套分析（从原厂 `boot.img` 的裸 Image 里提取 kallsyms 符号名），结果是 **160/395 —— 和我们一模一样**，而原厂设备开机一切正常。⇒ **缺符号不是开机失败的原因，这 235 个模块在原厂设备上同样加载不了。** |
| **打包方式（boot.img 头部 / ramdisk / 附加 DTB）** | ✅ **已排除** | 用户提供了原厂 `boot_a.img`，`scripts/inspect_bootimg.py` 解析结果：**header v4、page size 4096、ramdisk size = 0、dtb size = 0、signature size = 0、kernel 是未压缩的 raw Image、无附加 DTB**。⇒ **原厂 boot 分区确实只有内核**，我们「从零合成一个只有内核的 boot.img」的做法是对的（差别只在 header v3 vs v4）。这条次因彻底排除 |
| **底座换成厂商树后，厂商实现才在** | ✅ 已确认（源码级） | 厂商树里**有**高通实现源码：`kernel/trace/ipc_logging.c`（`ipc_log_string` / `ipc_log_context_create` / `ipc_log_context_destroy` 都是 `EXPORT_SYMBOL`）、`drivers/soc/qcom/altmode-glink.c`、`llcc-qcom.c`、`smem.c`（`qcom_smem_get`）、`qcom_glink_ssr.c` …；ACK 官方树里逐个 grep 都是 `NOT-IN-ACK`。**注意**：这些驱动在厂商树里是 `tristate`，编进内核还是编成模块取决于配置（厂商 `gki_defconfig` 里 `CONFIG_IPC_LOGGING` / `CONFIG_QCOM_SMEM` 并没有显式打开），所以「符号最终由谁提供」要看编译结果 —— 仓库里的 `scripts/72_check_vendor_symbols.sh` 会把导出表和 1844 个 OEM 符号做数量对比，报告写进产物 `vendor-symbol-report.txt` |
| 自研补丁（SukiSU/SUSFS/KPM/lz4kd/zstd/WSF） | ⚠️ 嫌疑已降低 | 代际 / vermagic / CRC / 签名 / 打包 / 符号缺口**全部排除**之后，剩下的差异只有两类：① 我们自己加的补丁与配置；② 我们和原厂内核的**配置差异**（原厂 `+pgo +bolt +lto +mlgo`，而我们 `LTO_NONE`；原厂 zram 是**模块**（`/system_dlkm` 里有 `zram.ko` + `zsmalloc.ko`），我们把 zram **编进内核**）。⇒ 下一步是**逐项二分**，不是继续查符号 |
| **E. SELinux 强制模式** | ⚠️ 次因嫌疑 | 能开机的那个内核 `gki_defconfig` 里带着 `CONFIG_SECURITY_SELINUX_DEVELOP=y`（**开机阶段先 permissive，之后才 enforce**），并在注释里写明「keep SELinux in permissive/develop mode after boot」。纯 ACK 树默认是 enforce。开机阶段 SELinux 处于 enforce 时，`vendor_dlkm` 里那些模块可能被策略拒绝加载 → 显示/震动模块起不来 → 同样是「卡第一屏无震动」。厂商底座自带这个设置，ACK 底座没有 |

### 为什么「社区纯 ACK 树能开机」不再是反证

`zesshiru/android_kernel_xiaomi_sm8750` 是纯 ACK 6.6.139，**同样没有**那些厂商私有符号。
它「能开机」只能说明它至少没有在**更早的阶段**挂掉；它是否真的把显示/触摸/震动全部带起来，
没有证据。而用户手里**确定能用**的那份内核，底座是厂商树 —— 这条证据的权重更高。

### 6.x → 7.x：模块可加载性的完整分析

`scripts/check_module_loadability.py`（仓库内，可复现）做了三件事：

1. **vermagic 检查**：读每个 `.ko` 有没有 `__versions` 段。
   **395 个模块全部有 `__versions`** → 内核的 `same_magic()` 会**跳过 release 串**，
   只比后面的 token → **vermagic 这一条彻底排除**（和前面的源码分析一致）。
2. **符号检查**：每个模块的未定义符号，逐一对照我们内核的 17116 个导出符号。
3. **不动点**：一个加载不了的模块也提供不了符号，所以要迭代到收敛为止。

结论：

| 指标 | 数值 |
|---|---|
| 原厂模块总数 | 395 |
| 导入符号总数（去重） | 4454 |
| 我们内核导出符号 | 17116 |
| **能在我们内核上加载** | **160 / 395** |
| **因为缺符号被拒** | **235 / 395** |
| 因为 vermagic 被拒 | **0** |

被拒模块的缺失符号就是那批高通平台符号：
`ipc_log_*`、`cdev_tevent_*`、`altmode_*`、`llcc_*`、`qcom_smem_*`、`mca_*`、
`qmi_*`、`gpr_*`、`pdr_*`、`spf_*`、`__traceiter_*` …

> ⚠️ **这份分析只覆盖 `/vendor/lib/modules`**。
> 设备上还有 `/system_dlkm/lib/modules`（原厂 GKI 模块），
> 它们在原厂内核里会提供其中一部分符号。
> **要拿到完整答案，需要把 `/system_dlkm/lib/modules` 也拉下来一起分析**（见 7.4）。

## 7.3 修复方案：底座换成厂商树（`kernel_source=vendor`）

CI 新增输入 `kernel_source`：

| 取值 | 底座 | 状态 |
|---|---|---|
| `ack` | 纯 AOSP common（`android15-6.6-*` tag） | 作为二分对照组保留，**不保证能开机** |
| `vendor` | `3aTup0k/android_kernel_qcom_sm8750` @ `lineage-23.2`（6.6.144，厂商树） | **新的主底座** |

`vendor` 模式下的行为：

- `00_fetch_kernel.sh`：克隆厂商树；树自带 git 仓库，release 串自动带上 `-g<hash>`；
- `20_apply_sukisu_susfs.sh`：**跳过** —— 厂商树自带 KernelSU(tiann) + SUSFS，重复 graft 会冲突；
- `40_apply_patches.sh`：**只应用 0001（跳过符号 CRC 比对）** —— 0001 改的是
  `kernel/module/version.c`，厂商树里这个函数和 ACK 一模一样，补丁能干净应用；
  0002/0003/0004 是按 ACK 树写的，另行移植；
- `50_config.sh`：`config/vendor.config` —— **只改版本串 + 打开高通平台驱动**，
  厂商自带的其它配置原样保留；
- `72_check_vendor_symbols.sh`：构建完把导出表和 1844 个 OEM 符号做数量对比，
  报告写进产物 `vendor-symbol-report.txt`。

### 7.3.1 关键：光换底座是不够的（实测）

第一次用厂商底座编译（CI run 47955488208，产物 `vendor-symbol-report.txt`）：

```
exported symbols in this kernel: 17269
OEM module symbols present: 15 / 1844
vendor private symbols    : 0 / 8 present
MISSING  ipc_log_string
MISSING  ipc_log_context_create
MISSING  ipc_log_context_destroy
MISSING  ipc_log_extract
MISSING  qcom_smem_get
...
```

⇒ **厂商底座本身仍然只导出 15/1844 个 OEM 需要的符号**，
和 ACK 底座一样，235 个模块照样加载不了。

原因：厂商树**有**这些驱动的源码
（`kernel/trace/ipc_logging.c`、`ipc_logging_cdev.c`、`drivers/soc/qcom/smem.c`、
`altmode-glink.c`、`llcc-qcom.c` …），
但它自己的 `gki_defconfig` **没有打开它们**：

| 符号 | Kconfig | 在厂商 defconfig 里 |
|---|---|---|
| `ipc_log_string` / `ipc_log_context_*` | `CONFIG_IPC_LOGGING` | 没开（tristate，默认 n） |
| `cdev_tevent_*` | `CONFIG_IPC_LOGGING_CDEV` | 没开 |
| `qcom_smem_get` | `CONFIG_QCOM_SMEM` | 没开 |
| `altmode_*` | `CONFIG_QTI_ALTMODE_GLINK` | 没开 |
| `llcc_*` | `CONFIG_QCOM_LLCC` | 没开 |
| `pmic_glink_*` | `CONFIG_QTI_PMIC_GLINK` | 没开 |
| `qmi_*` | `CONFIG_QCOM_QMI_HELPERS` | 没开 |

⇒ **修法**：`config/vendor.config` 里把这几个打开，
让我们的内核和原厂内核导出**同一批**符号。

### 7.3.2 为什么 3aTup0k 的内核能开机

他们的树对 `kernel/module/gki_module.c` 打了一个补丁（`CONFIG_APEX_RELAX_GKI_MODULE_KMI`）：

```c
 bool gki_is_module_unprotected_symbol(const char *name)
 {
 #ifdef CONFIG_APEX_RELAX_GKI_MODULE_KMI
+	/* Relaxed on purpose ...
+	 * The stock modules here are built for 6.6.118 and import symbols the
+	 * 6.6.139 KMI list no longer carries. Refusing them leaves a permanent
+	 * tail of modprobe failures in the boot log ... */
+	return true;
 #else
```

`gki_is_module_unprotected_symbol()` 是 Android GKI 里
**「未签名（vendor）模块能用哪些内核符号」**的闸门
（`kernel/module/main.c`：`is_vendor_module && !gki_is_module_unprotected_symbol(name)`
→ `-EACCES`）。
他们把这条闸门整个放开，所以原厂模块就算引用了 KMI 列表之外的符号也不会被拒。

我们这边**不需要**这个补丁：ACK 的 `kernel/module/Makefile` 在
`CONFIG_UNUSED_KSYMS_WHITELIST` 没设置时生成的 KMI 符号表是空的，
`gki_is_module_unprotected_symbol()` 直接返回 true（什么都能用），
`50_config.sh` 还会显式断言这一点。
**我们的问题不是「被闸门拦住」，而是「内核根本没有这个符号」。**

## 7.4 仍需真机确认

1. **原厂 `boot.img`**（`fastboot fetch boot boot_stock.img`）——
   用来核对 ramdisk / 附加 DTB / 压缩格式，并用 `mkbootimg.py --stock` 重打包，
   彻底排除次因「打包方式」。
2. **`adb shell ls /system_dlkm/lib/modules`** —— 确认 GKI 模块是否也提供 `drm_dp_*` 之类符号。
3. **刷 vendor 底座的产物后**，看 `dmesg | grep -i "unknown symbol"` 是否为空，
   以及 `lsmod` 里有没有 `msm_drm` / `xiaomi_touch`。

## 7.5 最终实测（CI run 47960720696，产物带真实符号表）

用产物里的 `vmlinux.symvers` + `Module.symvers` 跑 `scripts/check_module_loadability.py`：

| 指标 | ACK 底座 | 厂商底座（未开平台驱动） | **厂商底座 + 平台驱动** |
|---|---|---|---|
| 内核导出符号 | 17116 | 17269 | **17350** |
| OEM 需要的符号命中 | — | 15 / 1844 | **72 / 1844** |
| 厂商私有符号命中 | 0 / 8 | 0 / 8 | **8 / 8** |
| **能加载的原厂模块** | **160 / 395** | 160 / 395 | **214 / 395** |
| 因缺符号被拒 | 235 | 235 | **181** |
| 因 vermagic 被拒 | 0 | 0 | **0** |

**仍然加载不了的关键模块**（还差这些符号家族）：

| 模块 | 作用 | 还缺什么 |
|---|---|---|
| `msm_drm.ko` | 显示 | `cdev_tevent_*`、`crm_*` |
| `xiaomi_touch.ko` | 触摸 | `cdev_tevent_*` |
| `qcom-hv-haptics.ko` | 震动 | `cdev_tevent_*`、`register_hboost_event_notifier` |
| `swr_haptics_dlkm.ko` | 触感 | `register_hboost_event_notifier` |
| `cnss2.ko` / `icnss2.ko` | WiFi | `cmd_db_*`、`get_hw_*`、`mhi_*`、`qmp_*` |
| `pci-msm-drv.ko` | PCIe | `crm_*` |
| `frpc-adsprpc.ko` | ADSP | `mem_buf_*`、`qcom_scm_*` |

这些符号**在厂商树里也不存在**（`cdev_tevent` 在 ACK 树里连源码都没有，
在厂商树里也未落到任何已打开的驱动上），
所以它们极可能由**设备的 `/system_dlkm/lib/modules`（原厂 GKI 模块）**提供 ——
那正是目前还缺的那份数据。

⇒ **下一轮的正确做法**：把 `/system_dlkm/lib/modules` 拉下来，
和产物里的 `Module.symvers` 一起跑一次 `check_module_loadability.py`，
就能一次算准「还差哪些符号、由哪个模块提供」。

---

<a id="sec-8"></a>

# 8. 结论更正（2026-12-08，用户提供原厂 boot.img 与 system_dlkm 之后）

## 8.1 新拿到的两份数据

| 文件 | 是什么 |
|---|---|
| `E:\MyDoc\Downloads\boot_a.img` | 设备上**原厂**的 `boot_a` 分区镜像（96 MB） |
| `E:\MyDoc\Downloads\6.6.118-android15-8-gf72a02f47f4b-abogki551678766-4k.tar` | 设备的 **`/system_dlkm/lib/modules`**（原厂 GKI 模块，96 个 `.ko` + `modules.dep` 等） |

## 8.2 更正一：打包方式 —— **已排除**

`scripts/inspect_bootimg.py` 解析原厂 `boot_a.img`：

```
header version     : 4          page size   : 4096
kernel size        : 36866560   ramdisk size: 0
dtb size (header)  : 0          signature size: 0
compression        : raw        appended DTB: no
os version         : 0x00000000 cmdline     : (空)
stock release      : Linux version 6.6.118-android15-8-gf72a02f47f4b-abogki551678766-4k
                     (kleaf@build-host) (Android (11368308, +pgo, +bolt, +lto, +mlgo,
                     based on r510928) clang version 18.0.0) #1 SMP PREEMPT Thu Aug 27 01:49:35 UTC 2026
```

⇒ **原厂 boot 分区确实只有内核**（无 ramdisk、无附加 DTB、raw 未压缩）。
我们「从零合成一个只有内核的 boot.img」的做法是对的（唯一差别是 header v3 vs v4）。
**这条次因彻底排除。**

## 8.3 更正二：缺符号 —— **不是根因**

从原厂 `boot_a.img` 的裸 Image 里把 **kallsyms 的符号名**抽出来
（kallsyms 的名字表不压缩，`strings` 就能拿到），得到**原厂内核自己的符号集**，
再用同一套 `check_module_loadability.py` 跑一遍：

| 模块集 | 原厂内核 | 我们的 ACK 6.6.118 | 厂商底座 6.6.144（平台驱动开） | **厂商底座 6.6.144（忠实复刻）** |
|---|---|---|---|---|
| OEM vendor 模块（395） | **160 可加载 / 235 拒** | **160 / 235** | 214 / 181 | **162 / 233** |
| GKI `/system_dlkm` 模块（96） | 95 可加载 / 1 拒 | **96 / 0** | 96 / 0 | 96 / 0 |

⇒ **原厂内核同样有 235 个 OEM 模块加载不了，而原厂设备开机一切正常。**
⇒ **我们的内核在「模块可加载性」这一项上与原厂内核是等价的**（甚至 GKI 模块那 1 个差别也是我们更宽松）。
⇒ **「缺 1844 个符号 ⇒ 显示/触摸/震动加载不了 ⇒ 卡第一屏」这条推理不成立。**
⇒ **忠实复刻版（162/395）与原厂（160/395）行为一致** ⇒ 它就是二分的对照组。

同时纠正两处早先的误判：

- 之前「3aTup0k 的树带厂商实现，所以底座才是根因」——**不对**：
  原厂内核里 `ipc_log_*`、`cdev_tevent_*`、`walt_*`、`qmi_*`、`cmd_db_*`、`crm_*`、
  `mhi_*`、`qmp_*`、`qcom_scm_*`、`drm_dp_mst_*`、`hdcp1_*`、`synx_*` **一个都没有**
  （原厂符号表里这些前缀的命中数全是 0）。
  厂商树确实有其中一部分的源码，但**原厂内核自己也没开**，所以那不是差异项。
- 因此 `config/vendor.config` 里**默认不再打开**那些平台驱动
  （移到 `config/vendor-platform.config`，由 CI 的 `vendor_platform_drivers` 开关控制），
  默认的厂商底座构建 = **忠实复刻那个已知能开机的内核**。

## 8.4 现在还剩什么（已排除 vs 待查）

| 假设 | 状态 | 依据 |
|---|---|---|
| 内核代际不匹配 | ✅ 排除 | `uname -r` 与基线一致 |
| vermagic 不匹配 | ✅ 排除 | 395/395 模块都有 `__versions` → `same_magic()` 跳过 release 串；实测被拒 0 个 |
| 符号 CRC 不一致 | ✅ 排除 | `patches/0001` 跳过 `check_version()` |
| 模块签名 / AVB | ✅ 排除 | `CONFIG_MODULE_SIG_PROTECT=n` 时不拒加载；且用户之前直接刷 img 就能开机 |
| **打包方式 / boot.img 结构** | ✅ **排除** | 原厂 `boot_a.img` = header v4 + raw kernel + ramdisk 0 + dtb 0 |
| **缺符号** | ✅ **排除** | 原厂内核与我们的可加载数完全相同（160/395） |
| **自研补丁破坏了启动路径** | ⚠️ **现在的首要嫌疑** | SukiSU/SUSFS/KPM/lz4kd/zstd 负等级/WSF 里有一个导致内核 panic 或 init 卡住 → 「卡第一屏」+「看门狗重启」正好是这个表现 |
| **配置差异** | ⚠️ 嫌疑 | ① 原厂 `+pgo +bolt +lto +mlgo`，我们是 `LTO_NONE`；② 原厂 **zram 是模块**（`/system_dlkm` 里有 `zram.ko` + `zsmalloc.ko`），我们把 zram **编进内核**（`CONFIG_ZRAM=y`），设备开机时 init 仍会 modprobe `zram.ko`/`zsmalloc.ko` → 与内建符号撞车；③ 原厂 `CONFIG_MODULE_SIG_PROTECT=y`，我们是 `n`；④ 原厂 `CONFIG_SYSVIPC=y` |

## 8.5 下一步：二分，而不是继续查符号

1. **先刷「忠实复刻」**（CI 输入 `kernel_source=vendor`，其它开关全关，
   `vendor_platform_drivers=false`）——它等价于 3aTup0k 那个已知能进系统的内核。
   能开机 ⇒ 我们的流水线没问题，问题一定在自研特性里。
2. 然后**逐项加回**：`zram` 改回模块 → `lz4kd` → `zstd` 负等级 → `SukiSU/SUSFS` → `WSF`，
   每次只加一项，二分定位。
3. 抓日志：能进系统就 `adb shell dmesg | grep -Ei 'Unknown symbol|version magic|disagrees'`；
   起不来就从 ramoops 取
   (`adb shell su -c 'cat /sys/fs/pstore/console-ramoops-0'`)。

## 8.6 原厂内核的**真实配置**（从原厂 boot.img 里提取）

原厂内核带了 `CONFIG_IKCONFIG_PROC=y`，所以整份 `.config` 被压缩进 Image 里
（`IKCFG_ST` 魔数后面就是 gzip 流）。仓库里的 `scripts/extract_ikconfig.py`
把它提取了出来（6190 个符号）。**它和我们的配置只差 56 项**，
其中和启动直接相关的：

| 选项 | 原厂 | 我们的 ACK 底座 | 厂商底座（3aTup0k） | 说明 |
|---|---|---|---|---|
| `CONFIG_ZRAM` | **m** | **y** | **m** | ⚠️ **原厂 zram 是模块**，设备的 `/system_dlkm` 里就有 `zram.ko` + `zsmalloc.ko`。我们把它**编进内核**，开机时 init 仍会 modprobe 设备上那份 → 符号撞车 |
| `CONFIG_ZSMALLOC` | **m** | **y** | — | 同上 |
| `CONFIG_ZRAM_DEF_COMP` | `lzo-rle` | `lz4kd` | — | 我们的默认值不同 |
| `CONFIG_MODULE_SIG_PROTECT` | y | n | y | 我们更宽松，无害 |
| `CONFIG_TRIM_UNUSED_KSYMS` | y | n | 未设置 | 原厂裁剪导出符号 + `CONFIG_UNUSED_KSYMS_WHITELIST="abi_symbollist.raw"` 白名单；我们全导出，更宽松，无害 |
| `CONFIG_UNUSED_KSYMS_WHITELIST` | `abi_symbollist.raw` | (无) | — | 同上 |
| `CONFIG_SYSVIPC` | y | (同) | y | 一致 |
| `CONFIG_NUMA` | n | y | — | 原厂关了 NUMA，我们开了 |
| `CONFIG_KSM` | n | y | — | 原厂关了 KSM |
| `CONFIG_LOCALVERSION` | `-4k` | `-android15-8-4k` | `-4k-MaybeKernel` | vermagic 的 release 段会被跳过，无害 |
| `CONFIG_LTO_NONE` | 原厂是 `+lto +mlgo +pgo +bolt` | y | y | 代码生成不同，一般不影响启动 |
| `CONFIG_SECURITY_SELINUX_DEVELOP` | （原厂未开） | 未开 | **y** | 厂商底座开机阶段 permissive |
| `CONFIG_KSU` / `CONFIG_KSU_SUSFS` / `CONFIG_KPM` / `CONFIG_WSF_*` | 无 | 有 | 厂商树自带 KSU+SUSFS | 我们的自研项 |

⇒ **第一刀非常明确**：把 `zram`（和 `zsmalloc`）改回**模块**，与原厂一致。
`lz4kd` 依赖 zram 内建，所以这一刀和 `lz4kd` 要一起考虑：
要么 `zram` 和 lz4kd 一起做成模块，要么先不开 lz4kd。

> 原厂 `.config` 没有提交进公开仓库（那是小米的私有构建配置），
> 提取工具 `scripts/extract_ikconfig.py` 已经入库，拿到原厂 boot.img 的人可以自己跑。

---

# 9. 2026-12-08：厂商底座的「忠实复刻」内核真机启动成功

## 9.1 结果

用户没有走 fastboot 刷写，而是**直接把 `boot-stockheader.img` 作为 boot 分区镜像 boot 起来**，
**成功进入系统**，`uname -r` 显示：

```
6.6.144-android15-8-4k
```

这个镜像 = **原厂 `boot_a.img` 的头部逐字节保留** + 我们编出来的**厂商底座忠实复刻内核**
（`kernel_source=vendor`，高通平台驱动**关**，只应用 0001 跳过 CRC 比对）。

## 9.2 这条结果说明什么

| 结论 | 依据 |
|---|---|
| **打包方式没有问题** | 原厂 header v4 + 我们的内核，直接 boot 成功 |
| **我们的 CI 流水线没有问题** | 从 fetch → 打补丁 → 配置 → 编译 → 打包，一路通到真机 |
| **符号缺口不是问题** | 忠实复刻版与原厂一样是 162/395（对比原厂 160/395），照样正常开机 |
| **上一轮起不来的原因在 ACK 底座那一侧** | 即：纯 ACK 树 + 我们的自研补丁/配置（zram 内建、lz4kd、zstd 负等级、SukiSU/SUSFS/KPM、WSF），或者 ACK 底座本身的行为差异 |

⇒ 从这里开始，**二分基线已经确定**：
「厂商底座忠实复刻」= 已知可开机。
后续每个特性单独往上加，加一个刷一次。

## 9.3 已启动的两个单变量二分

| CI run | 相对基线只多了 | 目的 |
|---|---|---|
| `47972387067` | `zstd` 负等级补丁（0002，移植到厂商树） | 验证 `crypto/zstd.c` 改动是否安全 |
| `47972403990` | `lz4kd`（zram/lz4kd 补丁移植到厂商树） | 验证 zram/lz4kd 这条最重的改动是否安全 |

后续队列（按怀疑度排序）：`CONFIG_ZRAM` 内建 vs 模块 → `KPM` → `SukiSU/SUSFS` → `WSF`。

## 9.4 刷机方式（这次实测有效的）

```bash
# 直接用原厂 header + 我们的内核
fastboot flash boot boot-stockheader.img
# 或者把同一个文件当作 boot.img 交给设备
```

用户这次是**直接 boot 该镜像**成功的 —— 说明这个镜像本身是完整可引导的。

---

# 10. 二分：逐个把自研特性加回厂商底座

## 10.1 基线

| 编号 | 底座 | 状态 |
|---|---|---|
| **V0** | 厂商树 `3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2`，高通平台驱动**关**，只打 0001 | ✅ **真机开机成功**（run 47966851865） |

V0 就是「厂商底座忠实复刻」。它与原厂内核的 OEM 模块加载行为等价（162/395 vs 原厂 160/395），
且真机能进系统，所以后续每一步都以它为对照。

## 10.2 lz4kd 补丁到底改了什么（重点怀疑对象）

`SukiSU_patch/other/zram/zram_patch/6.6/lz4kd.patch` 共改动 6 个文件，
其中 **`kernel/module/main.c` 那一段是上一轮最可疑的地方**：

```c
 static char *custom_module_blacklist[] = {
 #if IS_BUILTIN(CONFIG_CRYPTO_LZO)
     "lzo", "lzo_rle",
 #endif
 #if IS_BUILTIN(CONFIG_ZRAM)
     "zram",
 #endif
 #if IS_BUILTIN(CONFIG_ZSMALLOC)
     "zsmalloc",
 #endif
 };
```

补丁同时把黑名单检查**从 `layout_and_allocate()` 之前挪到了 `early_mod_check()` 之后**。

后果链条：

1. 原厂内核里 `CONFIG_ZRAM` / `CONFIG_ZSMALLOC` 是 **m**（模块），所以原厂不会拉黑这两个名字。
2. 我们的 ACK 配置里它们是 **y**（内建），于是 `custom_module_blacklist` 生效。
3. 设备上 OEM 提供的 `zsmalloc.ko` / `zram.ko` 会在加载时被**直接拒绝**（`-EPERM`）。
4. `zsmalloc` 被拒绝 ⇒ 凡是依赖它的模块（zram、zswap、dm-zsmalloc 等）连锁失败。

这条链路能同时解释「多个 OEM 模块加载失败」和「模块失败后系统起不来」，
**而它完全落在「ACK 底座 + 自研配置」这一侧**，与之前被排除的
vermagic / 签名 / CRC / 打包 / 符号缺口全都无关。

⇒ 所以二分的第一刀就切在这里。

## 10.3 二分队列

| 编号 | 相对 V0 只多了 | 变量 | 判定 |
|---|---|---|---|
| **V1** | zstd 负等级补丁（0002） | `crypto/zstd.c` 的压缩等级改成可调参数 | 补丁**默认行为与原厂完全一致**（仍是 level 3），只是多了个 clamp 过的 module param，破坏概率很低 |
| **V2** | lz4kd 全套（zram 内建 + `CRYPTO_LZ4KD=y` + 默认压缩器 lz4kd + main.c 黑名单改动） | 上面 10.2 的整条链路 | 若 V2 起不来 ⇒ 破坏者在 zram/lz4kd 这一侧 |
| **V3** | 只把 `CONFIG_ZRAM` / `CONFIG_ZSMALLOC` 改成 **m**（与原厂一致），不引入 lz4kd | 单独验证「zram 内建」 | 若 V3 能开机、V2 不能 ⇒ 破坏者是 lz4kd 补丁本身（尤其 main.c 黑名单） |
| **V4** | KPM | | |
| **V5** | SukiSU / SUSFS | | |
| **V6** | WSF | | |

## 10.4 构建脚本的一个缺陷（已修）

第一轮「vendor + lz4kd」的 CI（run 47972403990）其实**没有真正启用 lz4kd**：

- `config/vendor.config` 只改版本串，不含任何 `ZRAM` / `CRYPTO_LZ4KD` 符号；
- `scripts/30_apply_lz4kd.sh` 只把源码复制进树并打补丁，**不写 defconfig**；
- 补丁里的 `config CRYPTO_LZ4KD` 没有 `default`，所以它在 `.config` 里是 `n`。

结果就是那个产物和基线 V0 一模一样，测了等于没测。

修法（commit `21637d4`）：

1. 新增 `config/vendor-lz4kd.config`，内容与 ACK 侧 `config/dada.config` 的 zram 段一致；
2. `scripts/50_config.sh` 在 vendor + lz4kd 时把它追加进 `gki_defconfig`；
3. `scripts/60_build.sh` 在 vendor + lz4kd 时**断言** `CONFIG_CRYPTO_LZ4KD=y`、
   `CONFIG_ZRAM_DEF_COMP_LZ4KD=y`、`CONFIG_ZRAM=y` —— 没真正开启就直接构建失败，
   不会再产出假对照；
4. `scripts/80_package.sh` 把生成的 `.config` 作为 `kernel.config` 放进产物，
   刷机前可以自己核对特性是否真的在里面。

修正后的构建：run **47973670625**。

## 10.5 厂商底座的配置与原厂几乎一致（CI 实测）

run 47972387067（vendor + zstd 负等级）的构建日志给出了厂商底座的生效配置：

```
CONFIG_MODVERSIONS=y
CONFIG_MODULE_SIG=y
CONFIG_MODULE_SIG_PROTECT=y      ← 原厂也是 y
CONFIG_ZRAM=m                    ← 原厂也是 m（模块），与我们的 ACK 版（y）相反
CONFIG_ZRAM_WRITEBACK=y
CONFIG_ZRAM_MULTI_COMP=y
CONFIG_KSU=y
CONFIG_KSU_SUSFS=y
CONFIG_LOCALVERSION="-android15-8-4k"
```

也就是说：**厂商底座默认就把 zram 做成模块，和原厂一模一样**；
上一轮出问题的 ACK 配置却把 `CONFIG_ZRAM` / `CONFIG_ZSMALLOC` 改成了内建（`y`）。
内建 zram 会让 lz4kd 补丁里的 `custom_module_blacklist` 生效，
从而在加载阶段直接拒绝设备自带的 `zram.ko` / `zsmalloc.ko` ——
这条链路同时满足「在 ACK 侧」「在原厂侧不触发」「能解释多个模块加载失败」三个条件。

⇒ 下一刀（run 47973670625）就是把 zram 内建 + lz4kd + 黑名单改动整套加到厂商底座上，
看它是否复现上一轮的失败；若失败，再用 `lz4kd_module_blacklist=false` 把黑名单那一段单独摘掉。

## 10.6 zstd 负等级：可以基本排除

run 47972387067 构建成功，verify 步骤确认镜像里：

```
zstd compression level parameter: present
```

补丁本身把原来写死的 level 3 换成一个带 clamp 的 module param，**默认行为与原厂完全一致**，
唯一的新东西是一个可调参数和 `READ_ONCE()` 读取。除非它引入了编译期之外的运行期问题
（可能性很低），它不是上一轮起不来的原因。产物曾放在 `artifacts/vendortrace-zstdneg/`，
清理时已随其余 vendortrace 目录一起删除，需要复现时重跑工作流即可。

> 厂商底座上这个补丁由工作流输入 `vendor_zstd_neg` 控制，**默认开**；
> 二分那一阵子曾经默认关过（用来隔离变量），主线底座定下来之后改回默认开。

## 10.7 找到直接证据：设备上确实有 `zsmalloc.ko` 和 `zram.ko`

在设备的 GKI 模块集（`system_dlkm`，96 个模块，来自
`6.6.118-android15-8-gf72a02f47f4b-abogki551678766-4k`）里：

```
zram.ko       85273
zsmalloc.ko   56217
```

而 OEM 的 395 个 `vendor/lib/modules` 模块里**没有**这两个。

把它们串起来：

| | 原厂内核 | 我们的 ACK + lz4kd 构建 |
|---|---|---|
| `CONFIG_ZRAM` | **m** | **y**（内建） |
| `CONFIG_ZSMALLOC` | **m** | **y**（内建） |
| `custom_module_blacklist` | 不触发（条件是 `IS_BUILTIN`） | **触发**，加入 `"zram"` 和 `"zsmalloc"` |
| `system_dlkm/zram.ko` | 加载成功 | **被拒绝**（`-EPERM`，`Module zsmalloc is blacklisted`） |
| `system_dlkm/zsmalloc.ko` | 加载成功 | **被拒绝** |

`zsmalloc` 被拒绝意味着**所有依赖它的模块都拿不到内存池**：
zram、zswap、`dm-zsmalloc`、以及大量用到 zsmalloc 的文件系统与 binder 相关模块会连锁失败。
这正好能解释「多个 OEM 模块加载失败」以及「模块失败之后系统根本起不来」。

而且它满足全部三个条件：

1. **只在我们这一侧出现** —— 原厂 `ZRAM=m`，`IS_BUILTIN(CONFIG_ZRAM)` 为假；
2. **与打包、签名、vermagic、符号全无关** —— 这些早就被排除干净了；
3. **能解释失败的整体现象** —— 不是某一个模块失败，而是内存子系统一垮，全盘皆输。

⇒ 上一轮起不来的**最可能根因**至此锁定为：
**「zram 内建」+「lz4kd 补丁按名字拉黑 `zram` / `zsmalloc` 模块」**，
而这两件事都是我们的 ACK 配置（`config/dada.config` 里的 `CONFIG_ZRAM=y`、`CONFIG_ZSMALLOC=y`）引入的。

### 验证方式

| 产物 | 相对基线多出的变量 | 判定 |
|---|---|---|
| `vendortrace-lz4kd`（run 47973670625） | zram 内建 + lz4kd + 黑名单改动 | 起不来 ⇒ 命中该假设 |
| `vendortrace-lz4kd-nobl`（run 47975847930） | 同上，但**摘掉**黑名单那一段（只回退 `kernel/module/main.c`） | 能开机 ⇒ **确认就是黑名单** |

第二个产物的黑名单回退已在本地验证过：把 lz4kd 补丁按文件拆开，
只把 `kernel/module/main.c` 那一段反向应用，回退后该文件与原厂树**逐字节一致**。

### 顺带的结论

厂商底座**默认就把 zram 做成模块**（`CONFIG_ZRAM=m`），与原厂一致；
是 ACK 侧的 `config/dada.config` 把它改成了 `y`。
⇒ 修法不是把 lz4kd 去掉，而是**别把 zram 内建**（或者至少别在内建时拉黑这两个模块）。

## 10.8 三个产物的符号面完全相同

用 `scripts/check_module_loadability.py` 对三个产物各跑一遍
（395 个 OEM 模块 + 各自的 `vmlinux.symvers` / `Module.symvers`）：

| 产物 | 被拒的模块与缺符号 |
|---|---|
| `vendortrace-faithful`（基线） | `msm_drm`(`altmode_*`,`cdev_tevent_*`)、`xiaomi_touch`(`cdev_tevent_*`)、`qcom-hv-haptics`、`swr_haptics_dlkm`、`cnss2`、`icnss2`、`adsp_loader_dlkm`、`mca_qcom_smem`、`mca_hwid`、`mca_charge_mievent`、`pci-msm-drv`、`frpc-adsprpc` |
| `vendortrace-lz4kd` | **完全相同** |
| `vendortrace-zstdneg` | **完全相同** |

内建 zram 并没有改变任何 OEM 模块的可加载性，
而且这份「被拒清单」与原厂内核的 160/395 处在同一量级（原厂同样缺 `cdev_tevent_*` 等符号）。

⇒ **破坏不在符号层**。三个变体之间唯一的差别是**运行时行为**
（模块加载器会不会按名字拒绝 `zram` / `zsmalloc`），
这正是 10.7 那条黑名单假设所预测的差别。

## 10.9 静态坐实：黑名单字面量确实进了内核

`custom_module_blacklist` 是个字符串数组，编译进内核后能在 `Image` 里找到这些字面量。
用 `strings` 对三个产物做精确匹配：

| 产物 | `zram` | `zsmalloc` | `lzo_rle` |
|---|---|---|---|
| `vendortrace-faithful`（基线） | 无 | 无 | 无 |
| `vendortrace-zstdneg` | 无 | 无 | 无 |
| `vendortrace-lz4kd` | **2 处** | **1 处** | **1 处** |

数量与补丁里的数组完全对应：

```c
#if IS_BUILTIN(CONFIG_CRYPTO_LZO)
    "lzo", "lzo_rle",
#endif
#if IS_BUILTIN(CONFIG_ZRAM)
    "zram",
#endif
#if IS_BUILTIN(CONFIG_ZSMALLOC)
    "zsmalloc",
#endif
```

⇒ 基线与 zstd 版本的模块加载器**根本没有这套黑名单**，
只有 lz4kd 版本有；而设备上确实存在 `zram.ko` 与 `zsmalloc.ko`（见 10.7）。
这两个事实合起来，等于「V2 产物会在启动时按名字拒绝这两个模块」已经成立，
剩下的就只是真机验证它是否致命。

## 10.10 五个对照产物都已就绪

| 产物 | CI run | 相对基线多出的变量 | `kernel.config` 实测 | Image 里的黑名单字面量 |
|---|---|---|---|---|
| V0 | 47966851865 | 无（基线） | `CONFIG_ZRAM=m` | 无 |
| V1 | 47972387067 | zstd 压缩等级补丁 | `CONFIG_ZRAM=m` | 无 |
| V2 | 47973670625 | zram 内建 + lz4kd + 黑名单 | `ZRAM=y` `ZSMALLOC=y` `CRYPTO_LZ4KD=y` `ZRAM_DEF_COMP="lz4kd"` | `zram`×2 `zsmalloc`×1 `lzo_rle`×1 |
| V3 | 47975847930 | 同 V2，**摘掉黑名单** | 同 V2 | `zram`×2（只剩 zram 驱动自己的） |
| V4 | 47976263749 | 只把 zram 内建（lzo-rle） | `ZRAM=y` `ZSMALLOC=y` `CRYPTO_LZO=y` `ZRAM_DEF_COMP="lzo-rle"` | `zram`×2 |

V3 的 `zsmalloc` 与 `lzo_rle` 字面量消失，就是黑名单被成功摘掉的直接证据；
`zram` 剩下的两处来自 zram 驱动自身（V4 同样有两处，但 V4 根本没有 lz4kd 补丁）。

五个可刷镜像曾放在
`.worktrees/bootfix/artifacts/bisect-2026-12-08/`，
全部是**原厂 header + 我们的内核**（用 `scripts/mkbootimg.py --stock` 重打包），
刷法与真机验证过的那次完全一致。bootfix 工作树清理时镜像已删除，只留下当时录下的
真机证据 `artifacts/evidence/bootfix/evidence-v2-device.txt`，需要重刷时按上面的方法重打包即可。

真正的判读要等真机结果，判读矩阵见 `docs/FLASHING.md` 第 6.1 节。

---

# 11. V2 真机结果：zram 内建 + lz4kd **完全正常**

2026-12-08，用户把 `V2-lz4kd-with-blacklist.img` 刷进设备，**开机成功**。
设备上的实测数据（`adb shell`，su 已授权）：

```
uname -r            6.6.144-android15-8-4k
编译时间             Tue Dec 8 02:48:54 UTC 2026   ← 与 V2 的构建时间完全一致
```

## 11.1 lz4kd 真的在工作

```
/sys/block/zram0/comp_algorithm:
    lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd
                            ^^^^^^^ 被选中的压缩器

/proc/swaps:
    /dev/block/zram0   partition   16777212   3165888   -2

/sys/block/zram0/mm_stat: 3242356736 1188209342 1249591296 0 1324089344 ...
```

zram0 已注册、已被 swap on（16 GB，已用约 3 GB），
压缩算法确实是 `lz4kd`（不是 lzo-rle、也不是其它）。

## 11.2 模块全部正常加载

```
已加载模块总数        609
msm_drm.ko            LOADED     （显示）
xiaomi_touch.ko       LOADED     （触摸）
swr_haptics_dlkm.ko   LOADED     （震动）
qcom_hv_haptics.ko    LOADED
mca_qcom_smem.ko      LOADED
mca_charge_mievent.ko LOADED
cnss2.ko              LOADED     （WiFi）
adsp_loader_dlkm.ko   LOADED     （音频）
dump_display.ko       LOADED
mac80211.ko           LOADED
```

`dmesg` 里**没有**任何 `Unknown symbol` / `version magic` / `disagrees` /
`Failed to load module`（只有一条无关的 `cnss: Failed to load Soft SKU License`）。

> 顺带更正一处旧结论：之前的静态符号分析说 `msm_drm` / `xiaomi_touch` 等模块
> 「缺 `cdev_tevent_*` 会被拒绝」，那是**分析方法的缺陷** ——
> `cdev_tevent_*` 由设备上的 `mem_hooks.ko` 之类 OEM 模块在运行时提供，
> 静态分析只看了内核导出的符号表。实测这些模块**全部加载成功**。

## 11.3 黑名单**从未被触发**

`/proc/modules` 里没有 `zsmalloc` / `zram` / `lzo` 这几个名字
（它们是**内建**的，内建模块不出现在 `/proc/modules`）；
`dmesg` 里也没有一条 `Module zsmalloc is blacklisted`。

原因很直接：`/system/etc/init/hw/init.rc` 直接操作 `/sys/block/zram0/idle`、
`/sys/block/zram0/writeback` 这些节点 —— 只有 **zram 已经内建**（或已被加载）时
这些节点才存在。系统因此**根本没有再去加载** OEM 的 `zram.ko` / `zsmalloc.ko`，
黑名单那套逻辑自然一次都没跑。

## 11.4 结论修正

| 假设 | 判定 |
|---|---|
| 「zram 内建 + lz4kd 黑名单会拒绝 `zram.ko`/`zsmalloc.ko` 并导致起不来」 | **被推翻**：黑名单从未触发，且 lz4kd 工作正常 |
| 「zram 内建本身有副作用」 | **被推翻**：609 个模块照常加载，swap 正常 |
| 「lz4kd 压缩器有副作用」 | **被推翻**：压缩器被选中并在真实负载下工作 |
| 「上一轮起不来是因为 ACK 底座 + 自研补丁」 | **收窄为**：破坏者在 **ACK 底座本身**（缺高通/小米私有实现），而不是 zram/lz4kd/zstd 这条线 |

⇒ 剩下的解释只有两个，二分已经排除了 zram/lz4kd：

- **A**：纯 ACK 底座本身就起不来（缺高通私有实现：`ipc_logging`、`smem`、
  `altmode`、`qmi`、SMI/SSR 等，文档第 7 节的符号表就是证据）；
- **B**：ACK 底座 + 其余自研特性（SukiSU / SUSFS / KPM / WSF）之一。

为了区分 A 和 B，构建了**纯 ACK 裸内核**（`plain=true`，零自研特性，
run **47989922994**，CI 里编译成功）。它刷上去若仍起不来 ⇒ **A**；若能开机 ⇒ **B**，
破坏者在 SukiSU / SUSFS / KPM / WSF 之中，再按同样方式二分。

## 11.5 V2 已经是可用的内核

V2 = 厂商底座忠实复刻 + lz4kd（zram 内建）+ zstd 压缩等级参数
（KMI 代际、KPM、WSF 见下一节），真机验证可用。

**用户已确认的方向**：把厂商树自带的官方 KernelSU 换成 **SukiSU-Nova**
—— 官方 KernelSU 没有 KPM 实现（`struct ksu_kpm_cmd` 只存在于 SukiSU 的
`supercall.h`），而管理器需要 KPM。

⇒ **但整目录替换不可行**：厂商树的内核代码
（`security/selinux/hooks.c`、`security/selinux/selinuxfs.c`）调用
`security_context_to_sid_with_policy()` 等三个函数，而这三个函数被小米从
`security/selinux/ss/services.c` 搬进了树自带 KernelSU 的
`feature/selinux_hide.c`；上游 SukiSU 带的是自己那份 `static` 副本，
所以一替换就 `undefined symbol: security_context_to_sid_with_policy`。
⇒ 改为**把 KPM 移植进树自带实现**
（`patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch`），
并补上 SukiSU-Nova 的统一 extension ioctl（`KSU_IOCTL_EXTENSION`）、
UAPI 6、以及对 SukiSU-Nova 管理器的识别（包名 + 签名表）。
完整说明见 [KPM.md](KPM.md)。

全特性构建：run **48058463474**（vendor + KPM 移植 + lz4kd + zstd 负等级 + WSF），
CI 编译成功；带管理器认证的最终构建：run **48151590738**。

---

# 12. 厂商底座的 root：不能整目录换，只能把 KPM 移植进去

> 这一节的最终结论写在 [docs/KPM.md](KPM.md)，这里是排查过程。

## 12.1 起点：官方 KernelSU 承载不了 KPM

厂商底座自带的是**官方 KernelSU（tiann）**，`drivers/kernelsu/` 的目录结构是
`core/ feature/ hook/ include/ manager/ policy/ runtime/ selinux/ supercall/ tools/` ——
**没有 `kpm/`**，也没有 KPM 的命令结构。

而 SukiSU 的 `supercall.h` 里才有 KPM 的命令结构：

```c
struct ksu_kpm_cmd {
	__aligned_u64 __user control_code;
	__aligned_u64 __user arg1;
	...
};
DECLARE(__u32, KSU_IOCTL_KPM, _IOC(_IOC_READ | _IOC_WRITE, 'K', 200, 0));
```

官方 KernelSU 里既没有这个结构，也没有 `KSU_IOCTL_KPM`，
所以**官方 KernelSU 根本没法承载 KPM** —— 管理器要 KPM，就必须换成 SukiSU-Nova。

## 12.2 换的过程中踩到的坑

### 坑一：整目录替换根本不链接

第一次换用仓库原来 pin 的 SukiSU `6c5603f0`，编译直接失败：

```
ld.lld: error: undefined symbol: ksu_handle_post_execveat_sucompat
```

原因：厂商树自带的 **SUSFS v2.3.0**（`include/linux/susfs.h` 里写着 `#define SUSFS_VERSION "v2.3.0"`）
在 `fs/exec.c` 里调用了 `ksu_handle_post_execveat_sucompat()`：

```c
// fs/exec.c:1939
extern int ksu_handle_post_execveat_sucompat(int *fd, struct filename **filename_ptr, ...);
// fs/exec.c:2040
(void)ksu_handle_post_execveat_sucompat(&fd, &filename, &argv, &envp, &flags, &retval);
```

这个 hook 是**官方 KernelSU** 提供的（树里 `drivers/kernelsu/feature/sucompat.c`），
而 SukiSU `6c5603f0` 还没有它 —— 仓库原来的 pin 是配 `susfs4ksu 8224c73` 的，
那个版本的 SUSFS 不需要这个 hook。

把 pin 换成更新的 SukiSU-Nova 之后，这个 hook 的问题解决了，
但**冒出了更硬的一个**：整目录替换会让厂商树自己的 SELinux 代码链接失败：

```
ld.lld: error: undefined symbol: security_context_to_sid_with_policy
```

厂商树的 `security/selinux/hooks.c` 和 `security/selinux/selinuxfs.c` 调用
`security_context_to_sid_with_policy()` / `security_sid_to_context_with_policy()` /
`security_compute_av_user_with_policy()`，而这三个函数在厂商树里**已经不在**
`security/selinux/ss/services.c` 里了 —— 小米把它们搬进了树自带 KernelSU 的
`feature/selinux_hide.c`（定制版 selinux hide）。上游 SukiSU 带的是自己那份
`static` 副本，于是链接断。

⇒ **整目录替换这条路走不通**，最终方案改成：保留树自带实现，
把 KPM **移植进**它 —— 见 [docs/KPM.md](KPM.md)。

### 坑二：管理器的 UAPI 版本是精确相等比较

移植时还发现 `ksud` 对 UAPI 版本做的是**精确相等**比较：

```rust
// userspace/ksud/src/ksucalls.rs
if kernel_uapi != userspace_uapi {
    bail!("UAPI version mismatch: kernel={kernel_uapi}, ksud={userspace_uapi}. ...");
}
```

树自带实现报的是 **UAPI 5**，而当前 `ksud` 编译进去的常量是 **6** ——
不把内核报的值提到 6，管理器直接拒绝工作。所以补丁里同时实现了
UAPI 6 带来的 `KSU_IOCTL_LOOKUP_SYMBOLS`。

### 现在两条底座的 root 实现

| 底座 | root 实现 | SUSFS | KPM |
|---|---|---|---|
| ACK | 上游 SukiSU-Nova `6c5603f0` | susfs4ksu `8224c73`（打进 ACK 树） | ✅ 上游自带 |
| vendor | 树自带 KernelSU + **我们的 KPM 移植**（`patches/vendor/0008-*.patch`） | 树自带 v2.3.0（**不重复打补丁**） | ✅ 移植进去的 |

## 12.3 WSF 的解锁改走 KSU supercall

需求确认：「内核侧不做新的防改写层，保留版本降级锁；解锁开关用 KSU supercall」。

实现分两半：

| 补丁 | 作用 |
|---|---|
| `patches/0006-misc-wsf-export-the-runtime-unlock.patch` | 给 `drivers/misc/wsf_antidowngrade.c` 追加 `wsf_antidowngrade_unlock()` 并 `EXPORT_SYMBOL_GPL`，可以**运行时**清掉锁记录 |
| `patches/sukisu/0005-sukisu-wsf-unlock-through-the-supercall.patch` | 给 **ACK 底座**的 SukiSU-Nova ioctl 表加 `KSU_IOCTL_WSF_UNLOCK`（`_IO('K', 201)`），权限检查 `manager_or_root` |
| `patches/vendor/0008-*.patch` | 同样的 `KSU_IOCTL_WSF_UNLOCK` 加在**厂商底座**树自带实现的 ioctl 表上 |

调用链：管理器 → supercall ioctl `0x4BC9` → `do_wsf_unlock()` →
`wsf_antidowngrade_unlock()` → 清零锁记录。
内核命令行 `wsf.unlock=1` 仍然保留，作为「内核进不去系统、没法调 supercall」时的兜底。

> SukiSU 补丁放在 `patches/sukisu/` 而不是 `patches/` 顶层：
> 顶层是 `0*.patch` 会被打进**内核树**，而这个补丁要打在 **SukiSU 源码**上。
