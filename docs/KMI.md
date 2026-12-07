# KMI 与 OEM 模块兼容性说明

这份文档解释这个仓库在「让原厂 `vendor_dlkm` / `system_dlkm` 模块继续可用」这件事上
做了哪些改动，以及**为什么必须这么做**。改配置之前请先读这里。

## 背景

小米 15（dada）的出厂内核是小米基于 **MiCode** 自己代码树编译的，不是 AOSP tag 的代码。
设备上的模块（`vendor_dlkm`、`system_dlkm`）是针对那棵代码树编译的。

我们编译的内核来自 AOSP 官方 tag `android15-6.6-2026-01_r37`（6.6.118，KMI android15-8）。
两边代码不同，会在三处产生冲突：

| 冲突点 | 表现 | 本仓库的处理 |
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
