# 刷机指南（Xiaomi 15 / dada）

本文只讲**怎么把内核刷进去、怎么安全回退、以及刷完怎么确认模块加载是否恢复**。
排查记录见 [docs/KMI.md](KMI.md)，KPM 与管理器见 [docs/KPM.md](KPM.md)。

> ⚠️ **刷之前先看这一条**：2026-12 那次「卡第一屏 / 反复重启」用的是**纯 ACK 底座**
> （`kernel_source=ack`）。换成**厂商底座**（`kernel_source=vendor`，6.6.144）后，
> 忠实复刻与 V2 两个产物**都在真机上开机成功**。
>
> 所以：**请用 `kernel_source=vendor` 编出来的产物**，artifact 名字里带 `vendor`。
> ACK 底座在这台机器上起不来，只留作二分与对照。
>
> ⚠️ **一条被推翻的旧结论**（文档早期版本写在这里，现已更正）：
> 「底座缺厂商私有符号 → 原厂模块加载失败 → 卡第一屏」这条因果链**不成立**。
> 把**原厂内核自己**放进同一套符号分析，结果也是 160/395，和我们的 ACK 内核一模一样
> —— 那 235 个模块在原厂设备上同样加载不了，**缺符号是现象不是原因**。
> 真正的破坏者在 **ACK 底座一侧**。详见 [docs/KMI.md 第 7、8 节](KMI.md#sec-7)。

---

## 0. 先备份原厂 boot（必做，2 分钟）

设备变砖时唯一的救命稻草就是原厂 `boot` 镜像。

```bash
# 1) 手机进 fastboot（关机后按住 音量下 + 电源，或用 adb reboot bootloader）
fastboot devices                       # 期望输出：<序列号>	fastboot

# 2) 备份原厂 boot（如果设备是 A/B 分区，两个 slot 都备份）
fastboot fetch boot boot_stock.img
fastboot fetch --slot=b boot boot_stock_b.img

# 3) 顺便确认分区布局（关键：要确认 boot 分区里到底有没有 ramdisk / dtb）
fastboot getvar all 2>&1 | grep -Ei 'partition-size:(boot|init_boot|vendor_boot|vbmeta|system_dlkm|vendor_dlkm)|has-slot|slot-count'
```

**期望输出**（不同固件会有差异，重点看 `partition-size:init_boot` 是否 > 0）：

```
partition-size:boot:        0x0000000008000000
partition-size:init_boot:   0x0000000002000000
partition-size:vendor_boot: 0x0000000008000000
has-slot: yes
slot-count: 2
```

### 2 分钟看懂原厂 boot.img 里有什么

在电脑上（仓库根目录）：

```bash
python3 scripts/inspect_bootimg.py boot_stock.img
```

输出会告诉你：

| 字段 | 含义 | 为什么要看 |
|---|---|---|
| `header version` | 0/1/2/3/4 | v3+ 没有 load address 和 page size，v0–v2 有 |

> **本机型要求 v4。** 从零合成时如果写成 v3，fastboot 会正常写入、但引导器不认这个 boot 镜像，
> 约十秒后自己回到 fastboot（真机实测：CI 48203430774 的 v3 镜像刷完不启动；同一个内核用原厂
> v4 header 重打后正常启动）。`scripts/80_package.sh` 现在默认 `BOOT_HEADER_VERSION=4`，
> 断言里也检查 `header_version`；如果给了 `STOCK_BOOT`，则原封不动沿用原厂 header。
| `page size` | 2048 / 4096 | 决定 payload 怎么对齐 |
| `ramdisk size` | 通常 0 | **非 0 就说明 boot 分区里带 ramdisk**，从零合成的 boot.img 会缺东西 |
| `kernel address` / `ramdisk address` | v0–v2 才有 | bootloader 按这个地址加载 |
| `compression` | raw / gzip / lz4 / zstd | 原厂内核是不是压缩过的 |
| `appended DTB` | yes/no | 原厂内核后面是不是**拼了设备树**（`Image.gz-dtb` 这种） |
| `stock release` | 原厂 `uname -r` | 用来对齐内核 release 串 |

> **这是本仓库最重要的一次检查。**
> 之前我们默认「boot 分区只有内核、ramdisk 在 init_boot」，**这个假设从未在真机上验证过**；
> 从零合成的 boot.img 一旦缺 ramdisk 或缺设备树，现象就是「卡第一屏、连震动都没有」。

---

## 1. 可刷的镜像：只有一种形态

**流水线产出的所有 boot 镜像都是「完整分区镜像」**：大小恰好 100,663,296 字节
（= `boot_a` 分区大小），末尾 64 字节是 AVB footer（魔数 `AVBf`），footer 前面是带三个
build props 的未签名 vbmeta 块。区别只在 header：

| | `boot.img`（CI 产物） | `boot-stockheader.img`（用原厂 boot 重打包） |
|---|---|---|
| 大小 | **100,663,296**（= 分区大小） | **100,663,296**（= 分区大小） |
| header | v3，从零合成 | **原厂 v4 头**，逐字节保留（load address / page size / ramdisk / 附加设备树 / cmdline / os_version） |
| 内核载荷 | 同一个 `Image` | 同一个 `Image` |
| 分区尾部 | 补了**新的** AVB footer + vbmeta（描述这个内核） | 同左 |
| 怎么刷 | `fastboot flash boot_a boot.img` | `fastboot flash boot_a boot-stockheader.img` |

两个都**整分区写满**、都带 footer，刷哪个都能过 boot 的链式校验。区别只在 header：
`boot-stockheader.img` 用原厂头部，只有在原厂镜像里有 ramdisk / 附加设备树（用
`scripts/inspect_bootimg.py` 确认）时才有必要；本机实测原厂 boot 是 ramdisk=0 + dtb=0，
所以两种都可以。

> ⚠️ **不要再找「只写前 37 MB」的镜像，也不要刷不带 footer 的镜像。**
> boot 分区被 `vbmeta_a` 的 chain partition descriptor 校验：尾部没有 footer 时引导器
> 找不到子 vbmeta，**刷完 10 秒内退回 fastboot**（`slot-unbootable:a:yes`）。
> 根因、实测对照矩阵与证据见
> [docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](BOOT_FROM_PARTITION_ROOTCAUSE.md)。

### 1.1 立刻能刷的：`boot.img`

CI 产物里就有，**不需要原厂镜像**，直接：

```bash
fastboot flash boot_a boot.img
```

镜像由 `scripts/80_package.sh` 生成：mkbootimg → `scripts/add_avb_footer.sh` 补 footer →
`check_bootimg_size.py --exact` 与 `check_avb_footer.py --exact` 双重自检。任何一步失败
**构建即失败**，不会产出可刷的坏镜像；footer 的 salt 固定，同样的内核与 header
每次产出的字节完全一致。

### 1.2 用原厂 boot.img 重打包（想要原厂 header 时）

只有在你想要**原厂头部**（原厂镜像里可能有 ramdisk / 附加设备树）时才需要这一步。

```bash
# 1) 备份原厂 boot（见第 0 节）
fastboot fetch boot boot_stock.img
python3 scripts/inspect_bootimg.py boot_stock.img        # 看清楚里面有什么

# 2) 重打包 + 补 footer + 自检（脚本一次做完）
bash scripts/make_boot_stockheader.sh \
    boot_stock.img \
    Image-Mi15-Dada-6.6.144-android15-8-4k \
    boot-stockheader.img

# 3) 确认结果（脚本已经跑过，手工再确认也可以）
python3 scripts/inspect_bootimg.py      boot-stockheader.img
python3 scripts/check_bootimg_size.py   boot-stockheader.img --exact
python3 scripts/check_avb_footer.py     boot-stockheader.img --exact
```

> **这一种刷法在 2026-12-09 的真机验证里成功开过机**：设备 `boot_a` 上跑的就是这条
> 路径产出的镜像（sha256 `888320a5d348f58f8c7b74da015690aae5a84799d4f5b9f7dda55e8704b7c3dc`），
> `uname -r` = `6.6.144-android15-8-4k`，`ro.boot.verifiedbootstate` = `green`。

### 1.3 ⚠️ 镜像必须比分区小（这里踩过坑）

2026-12-09 出现过一个大一号的产物：**101,617,664 字节**，比 `boot_a` 分区
（100,663,296 字节）大了 **954,368 字节** —— 正好是一个内核的大小差。
原因是当时的重打包把原厂镜像里「新内核之后的整段尾部」原样拼在了新内核后面，
没有按新内核重新裁剪。

fastboot 会**把它传完**，然后 bootloader 拒绝写入：

```
fastboot flash boot_a boot-stockheader.img
Warning: skip copying boot_a image avb footer (boot_a partition size: 100663296, boot_a image size: 101617664)
Sending 'boot_a' (99236 KB)                        OKAY [  0.266s]
Writing 'boot_a'                                   FAILED (remote: 'Error flashing partition : 0000000B')
fastboot: error: Command failed
```

**`Sending ... OKAY` 只代表传输成功，不代表写入成功**；决定性的一行是
`Writing ... FAILED`。

现在这件事由流水线兜底：

- `scripts/mkbootimg.py --stock` 产出的镜像**总长恰好等于分区大小**
  （原厂 boot_a.img 就是从分区上 dump 的，所以它的文件大小**就是**分区大小，
  这是一条事实，不是假设）；
- `scripts/add_avb_footer.sh` 按 boot header 描述的长度截断（按 header 版本取 v3/v4
  或 v0–v2 的字段偏移）、4096 对齐，再调 avbtool 补 footer —— 顺带把旧尾部一起裁掉；
- `scripts/check_bootimg_size.py --exact` 与 `scripts/check_avb_footer.py --exact` 在
  打包时强制运行，**任何一项不过就让构建失败**；
- `scripts/selftest_bootimg.sh` 用合成的原厂镜像覆盖重打包与 footer 正负样本
  （CI 没有原厂镜像，没有这个自测这条路径就永远不会被执行）。

**尾部为什么不保留原厂那截、而要重新生成？** 原厂镜像的尾部是「填充 + vbmeta blob +
64 字节 AVB footer」，三样都描述**原厂内核**：vbmeta 里的哈希描述符覆盖的是原厂内容，
而 vbmeta 本身位于偏移 **36,888,576** 处，正好被更大的新内核盖住，连挪都挪不走。
保留一个过期的 footer 比没有 footer 更糟 —— bootloader 会找到它，然后拿它去校验一段
根本对不上的内容。所以尾部一律丢弃，由 `scripts/add_avb_footer.sh` 写入**描述新内核**的
footer + vbmeta。**不要**刷 `vbmeta_disabled.img`，也不要用 `--disable-verity`：
那会连原厂 boot 都起不来（见
[docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](BOOT_FROM_PARTITION_ROOTCAUSE.md) 第 4 节）。

---

## 2. 从零合成的 `boot.img`（CI 默认路径）

CI 产物里的 `boot.img` 走的就是这条路径（header v3、只有内核，末尾补 footer）。
**只有在 `inspect_bootimg.py` 确认原厂 boot 里 ramdisk=0 且没有附加设备树时才可用**；
本机实测原厂 boot 就是 ramdisk=0 + dtb=0，所以这个镜像可以直接用。不放心就用 §1.2 的
原厂 header 重打包 —— 两者都是 96 MiB 带 footer 的整分区镜像，都能过 boot 的链式校验。

---

## 3. 刷入步骤

### 3.1 进 fastboot 并确认当前 slot

```bash
adb reboot bootloader
fastboot getvar current-slot        # 期望：a 或 b
fastboot getvar unlocked             # 期望：yes
```

### 3.2 不要动 vbmeta

**这一节以前写的是「刷 vbmeta_disabled.img」，现已作废。** 解锁状态下 bootloader 接受
自编译镜像，是因为 boot 镜像自带了 footer + 未签名 vbmeta（`--algorithm NONE`），不是
因为改了 vbmeta。

`fastboot --disable-verity --disable-verification flash vbmeta` 会让**原厂 boot 也无法
启动**：fastboot 只在内存里改写 vbmeta，没有更新签名覆盖的 hash，破坏了 vbmeta 的
自洽性；恢复必须刷回原厂 `vbmeta_a.img`。实测记录见
[docs/BOOT_FROM_PARTITION_ROOTCAUSE.md](BOOT_FROM_PARTITION_ROOTCAUSE.md) 第 4 节。

**保持 `vbmeta_a` 原厂原样不动。** 不需要 `--disable-verity`，不需要
`--disable-verification`，产物里也不再提供 `vbmeta_disabled.img`。

### 3.3 刷内核

```bash
# 方案 A（默认）：CI 产物里的 boot.img
#   100,663,296 字节 = 分区大小，带 AVB footer + vbmeta，整分区刷入
fastboot flash boot_a boot.img

# 方案 B：第 1.2 节用原厂头部重打包出来的那个
#   同样 100,663,296 字节、带 footer，只是 header 用原厂的
fastboot flash boot_a boot-stockheader.img

# 方案 C：recovery / KernelSU / SukiSU 管理器刷 AnyKernel3 zip
#   zip 里是同一份 96 MiB 带 footer 的镜像，脚本整块写入并回读校验 sha256
```

> 分区名要带 slot 后缀：`boot_a` / `boot_b`。A/B 设备上用 `fastboot flash boot <img>`
> 会写到当前 slot，写全 `boot_a` 更明确。**不要**拿 37.8 MB 的裸内核（`Image-*`）去刷
> boot 分区 —— 那不是完整分区镜像，缺少 footer，刷完 10 秒内会退回 fastboot。
>
> ⚠️ **如果看到 `Writing 'boot_a' FAILED (remote: 'Error flashing partition : 0000000B')`**，
> 那就是**镜像比分区大了**（`Sending ... OKAY` 只说明传输成功）。用
> `python3 scripts/check_bootimg_size.py <镜像>` 查一下，别反复重刷同一个镜像。
> 详见第 1.3 节。

### 3.4 重启

```bash
fastboot reboot
```

---

## 4. 回退（起不来时）

**只要原厂 boot 还在原位，回退是一秒钟的事：**

```bash
adb reboot bootloader
fastboot flash boot boot_stock.img
fastboot reboot
```

如果之前误刷过 `vbmeta_disabled.img` 或用过 `--disable-verity`，把原厂 vbmeta 刷回去：

```bash
fastboot fetch vbmeta vbmeta_stock.img     # 备份过才用
fastboot flash vbmeta vbmeta_stock.img
```

**不要**动 `init_boot` / `vendor_boot` / `system_dlkm` / `vendor_dlkm` —— 本仓库只换 `boot`。

---

## 5. 刷完的验证清单

刷完开机后，用下面这组命令确认「原厂模块加载是否恢复」。
**每条都写了期望输出**，对照着看。

### 5.1 内核本身

```bash
adb shell uname -r
```
期望：`6.6.144-android15-8-4k`（厂商底座）。**必须是 `6.6.144` 开头** ——
ACK 底座是 `6.6.118-android15-8-4k`，但那个在这台机器上起不来。

```bash
adb shell cat /proc/version
```
期望：能看到 `clang version 18.0.0`、内核版本 `6.6.144`、以及 `#1 SMP PREEMPT`。

### 5.2 原厂模块是否加载（最关键）

```bash
adb shell cat /proc/modules | wc -l
```
期望：**几百条**（2026-12-08 的 V2 实测是 **609** 条）。如果是几十条，说明大部分原厂模块没加载 —— 显示/震动/WiFi 会跟着失效。

```bash
# 关键模块逐个确认（注意模块名用的是下划线，不是连字符）
for m in msm_drm msm_kgsl qcom_hv_haptics swr_haptics_dlkm xiaomi_touch cnss2 adsp_loader_dlkm mca_qcom_smem; do
  adb shell "grep -q \"^$m \" /proc/modules && echo LOADED:\$m || echo MISSING:\$m"
done
```
期望：`msm_drm`（显示）、`xiaomi_touch`（触摸）、`qcom_hv_haptics` / `swr_haptics_dlkm`（震动）
**都是 LOADED**。

```bash
# 有没有模块加载失败
adb shell su -c "dmesg | grep -Ei 'Failed to load module|Unknown symbol|version magic|disagrees|blacklisted'"
```
期望：**没有任何输出**。

### 5.2.1 lz4kd zram 是否真的在用

```bash
adb shell su -c "cat /sys/block/zram0/comp_algorithm"   # 需要 root，SELinux 可能拦 cat，用 dd
adb shell su -c "dd if=/sys/block/zram0/comp_algorithm bs=64 count=1 2>/dev/null"
```
期望：看到 `lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd`，**`[lz4kd]` 外面带方括号**（= 当前选中的压缩器）。

```bash
adb shell cat /proc/swaps
```
期望：`/dev/block/zram0` 在 swap 列表里并且 `Used` 非 0。

### 5.2.2 KPM / SUSFS / WSF 是否在内核里

```bash
adb shell su -c "grep -ci kpm /proc/kallsyms"           # KPM：应大于 0（注意 clkpm 也会匹配，看函数名）
adb shell su -c "grep -c lz4kd /proc/kallsyms"           # lz4kd
adb shell su -c "dmesg | grep -i wsf"                   # WSF 锁（如果编了）
```
SukiSU 的 SUSFS 默认会**隐藏自己的符号**（`CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y`），
所以 `grep susfs /proc/kallsyms` 为 0 是正常的，不代表 SUSFS 没编进去。

### 5.2.3 KPM 能不能用（管理器侧）

KPM 走的是 `KSU_IOCTL_EXTENSION`（`'K' 300`）这个 ioctl，内核侧要报对
**UAPI 版本**，管理器里的 `ksud` 才会认。

**第一步：看内核有没有把管理器「加冕」**（这是最常见的问题）：

```bash
adb shell su -c "dmesg | grep -E 'Crowning manager|crowning manager|Manager APK verified|Found manager base.apk'"
```

正常应该看到类似：

```
KernelSU: Manager APK verified with key: 947ae944f3de4ed4... (size: 0x35c)
KernelSU: crowning manager com.sukisu.nova (uid=10136) by signature
```

- 看到 `Crowning manager` / `crowning manager … by signature`
  ⇒ **内核已经认了这个管理器**，管理器 UI 不会再显示「未安装」；
- **一条都没有** ⇒ 内核没加冕。原因只有两个：
  **包名不对**（厂商树只加冕 `KSU_PACKAGE_NAME` 那个包名）或
  **签名不在已知签名表里**。本仓库的 `0009` 补丁把包名改成 `com.sukisu.nova`
  并加了「按签名加冕」的兜底，所以正常应该是上面那两行；
- `Manager APK signature verification failed for <path>`
  ⇒ 这个 APK 的 v2 证书不在签名表里。核对证书的办法见
  [docs/KPM.md](docs/KPM.md) 里的「管理器加冕的验证」。

**第二步：确认管理器版本和内核的 UAPI 对得上**

`ksud` 对 UAPI 版本做的是**精确相等**比较，`kernel=6, ksud=5` 会直接拒绝工作。
管理器里如果报 `UAPI version mismatch`，说明装的 SukiSU-Nova 管理器太老或太新，
换一个版本匹配的（包名 **`com.sukisu.nova`**）。

**第三步：跑一支探针把内核侧一次问清楚**（可选，但最直接）

仓库里带了一支 freestanding 的 arm64 探针，它绕过管理器直接调 supercall：

```bash
# 1) 编译（需要任何带 aarch64 目标的 clang）
./scripts/build_ksu_probe.sh

# 2) 推到设备上跑（要 root，因为 manager_only 的命令权限是 manager_or_root）
adb push ksu_probe /data/local/tmp/ksu_probe
adb shell su -c 'chmod 755 /data/local/tmp/ksu_probe'
adb shell su -c '/data/local/tmp/ksu_probe'
```

全对的话输出是这样（`manager_appid` 就是管理器被加冕后的 uid）：

```
fd=3
info.uapi_version=6
ext_abi.supported=1 ext_abi.api_version=2
enum.desc.id=0 enum.desc.name=KPM enum.desc.caps=1
ext_kpm_num_ret=0 ext_kpm_num_result=-95
lookup_ret=0 lookup_addr=0xffffffe19b933bcc
ext_kpm_get_ret=0 ext_kpm_get.supported=1
manager_appid=10136
```

- `manager_appid=4294967295`（也就是 `-1`）⇒ **管理器还是没被加冕**，
  回去看第一步的 dmesg；
- `ext_kpm_num_result=-95`（`EOPNOTSUPP`）⇒ KPM 的对端 **KernelPatch (KP)**
  没装。extension 通道本身是通的（`ext_abi` / `enum` / `lookup` 都成功），
  所以这不是内核移植的问题。

**第四步：看 KPM 页面**

- 管理器里能看到 **KPM 页面**、能列出已加载的 KPM 模块 ⇒ 这套内核的 KPM 是通的；
- KPM 页面是空的 / 报「不支持」
  ⇒ 检查设备上有没有 **KernelPatch (KP)**：KPM 的对端是 KP，
  没有 KP 时内核按设计返回 `-EOPNOTSUPP`（extension 通道本身是通的，
  见 [docs/KPM.md](docs/KPM.md)）。

> 注意：这棵树的用户态通道**不是 `/dev/ksu`**，而是
> `reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)` 拿到的 anon inode fd，
> 再对它 `ioctl(fd, KSU_IOCTL_*)`。所以 `/dev/ksu` 不存在是**正常的**，
> 不是「内核侧 root 没装上」。


### 5.3 失败时看内核拒绝模块的原因

```bash
adb shell dmesg | grep -Ei 'version magic|Unknown symbol|disagrees about version|invalid module format|module verification failed' | tail -40
```
- 出现 `version magic '...' should be '...'` → 内核 release 串对不上（见 KMI.md）
- 出现 `Unknown symbol: xxx` → 内核缺少原厂模块需要的导出符号（多为厂商私有符号）
- 出现 `disagrees about version of symbol` → 符号 CRC 不一致（本仓库已跳过该检查，出现即异常）
- 出现 `module verification failed` → 模块签名问题（本仓库默认 `CONFIG_MODULE_SIG_PROTECT=n`，不该出现）

### 5.4 系统是否真的起来了

```bash
adb shell getprop sys.boot_completed
```
期望：`1`。

```bash
adb shell dumpsys SurfaceFlinger --list 2>/dev/null | head
adb shell dumpsys display 2>/dev/null | grep -i 'mDisplayId\|device' | head
```
期望：能列出显示设备。

---

## 6. 起不来时的最小成本排查顺序

按这个顺序做，每一步只改一个变量：

0. **先确认产物是哪个底座编的**：artifact 名字里必须带 `vendor`。
   **纯 ACK 底座（artifact 名字里带 `ack`）在这台机器上起不来**，这是 2026-12 那次失败用的底座。
   > ⚠️ 不要把原因记成「ACK 底座缺厂商符号 → 原厂模块加载失败 → 卡第一屏」。
   > **这条因果链已被推翻**：厂商底座的「忠实复刻」内核导出的符号和原厂一样少
   > （162/395 vs 原厂 160/395），却能正常开机 —— 符号缺口只是**现象**，不是原因。
   > 真正的破坏者在 **ACK 底座一侧**（ACK 底座本身，或 ACK 底座 + 其余自研特性），
   > 正在用二分法定位（见 `docs/KMI.md` 第 10-11 节）。
1. **先确认是内核还是打包**：`fastboot flash boot boot_stock.img` 能开机 → 打包/内核问题；
   不能开机 → 与本仓库无关（分区或固件问题）。
2. **换成用原厂 boot 重打包的镜像**（第 1 节）。如果这样能开机 → 之前是 boot.img 缺
   ramdisk / 设备树，不是内核的问题。
3. **关掉所有自研特性再试**：CI 里把 `use_susfs`、`use_kpm`、`use_lz4kd`、`use_wsf`
   全部设为 false，只留最纯的内核。能开机 → 某个自研补丁的问题；
   仍不能开机 → 与自研补丁无关。
4. **换基线**：如果用的是 `kernel_source=ack`，换成 `kernel_source=vendor`
   （厂商树 6.6.144）。厂商树带 `CONFIG_APEX_RELAX_GKI_MODULE_KMI`，
   原厂模块可以原样加载。
5. **拿日志**：`adb shell dmesg`（如果能进系统）或从 ramoops 里取：

```bash
adb shell su -c 'ls -l /sys/fs/pstore/ 2>/dev/null'
adb shell su -c 'cat /sys/fs/pstore/console-ramoops-0 2>/dev/null | tail -100'
```
期望：能看到上一次启动的内核日志（panic / oops / 模块加载失败原因）。

---

## 6.1 二分对照刷法（当前主线）

基线是**厂商底座忠实复刻**，已经确认能开机。每个对照产物都只相对基线多一个变量，
用同一个方法刷（**原厂 header + 我们的内核**）：

```bash
# 用原厂 boot.img 的头部重打包，只换内核
python3 scripts/mkbootimg.py \
    --kernel  Image-Mi15-Dada-Vendor-<release> \
    --stock  /path/to/原厂/boot_a.img \
    --out    boot-stockheader.img

fastboot flash boot boot-stockheader.img
fastboot reboot
```

| 产物 | 相对基线多出的变量 | 期望得到的信息 |
|---|---|---|
| `V0-faithful-baseline.img` | 无（基线） | 已知可开机 |
| `V1-zstd-negative-level.img` | zstd 压缩等级补丁 | 若也能开机 → zstd 无罪 |
| `V2-lz4kd-with-blacklist.img` | zram 内建 + lz4kd + **模块黑名单** | 起不来 ⇒ 命中黑名单假设 |
| `V3-lz4kd-without-blacklist.img` | 同 V2，但**摘掉黑名单那一段** | 能开机 ⇒ **确认凶手就是黑名单** |
| `V4-zram-builtin-no-lz4kd.img` | 只把 zram 内建（压缩器仍是 lzo-rle） | 能开机 ⇒ zram 内建本身无害，问题在 lz4kd 压缩器或黑名单 |

**每次只刷一个，不要叠加**。刷完先看能不能进系统，再看
`dmesg | grep -Ei 'blacklisted|Unknown symbol|version magic'`
和 `/sys/module/zsmalloc`、`/sys/module/zram` 是否存在。

判读矩阵：

| V2 | V3 | V4 | 结论 |
|---|---|---|---|
| 失败 | 成功 | 成功 | **黑名单改动是凶手**（最可能） |
| 失败 | 失败 | 成功 | lz4kd 压缩器本身有問題 |
| 失败 | 失败 | 失败 | zram 内建本身就有問題 |
| 成功 | — | — | zram/lz4kd 全都无罪，破坏者在别处（KPM / SUSFS / WSF / ACK 底座） |

## 7. 模块符号体检（定位「Unknown symbol」）

仓库里带了工具，可以把原厂模块和我们的内核导出符号表对比：

```bash
# 1) 原厂模块（adb pull /vendor/lib/modules 或 /vendor_dlkm/lib/modules）
adb pull /vendor/lib/modules ./vendor_modules

# 2) 我们内核的完整符号表（CI 里加 build_modules=true，或本地 make modules）
#    Module.symvers = 所有模块的导出；vmlinux.symvers = 内建的导出
python3 scripts/check_module_symbols.py \
    --modules ./vendor_modules \
    --symvers out/Module.symvers out/vmlinux.symvers
```

输出会列出**我们内核没有导出、但原厂模块需要的符号**，并按「有多少模块依赖它」排序。
纯 ACK 树缺的大多是厂商私有符号（`altmode_*`、`ipc_log_*`、`mca_*`、`llcc_*`、
`drm_dp_atomic_get_mst_payload_state` …），这类符号只能由厂商自己的内核提供。

### 7.1 更有用的版本：能不能加载

`scripts/check_module_loadability.py` 不只列符号，它直接回答
「**这些原厂模块在我的内核上到底能不能加载**」：

```bash
# 把两个目录都拉下来（vendor + system_dlkm，少一个结论就不完整）
adb pull /vendor/lib/modules   ./vendor_modules
adb pull /system_dlkm/lib/modules ./system_dlkm_modules

# 我们内核的符号表（CI 里 BUILD_MODULES=true，或本地 make modules）
python3 scripts/check_module_loadability.py \
    ./vendor_modules \
    out/vmlinux.symvers out/Module.symvers
```

输出形如：

```
kernel exports        : 17116 symbols
OEM modules           : 395
total imported symbols: 4454
without __versions    : 0
loadable on our kernel: 160 / 395
refused by the vermagic check : 0
refused by missing symbols    : 235
...
  msm_drm.ko                   REFUSED | altmode_register_client, ...
  xiaomi_touch.ko              REFUSED | cdev_tevent_alloc, ...
  qcom-hv-haptics.ko           REFUSED | cdev_tevent_alloc, ...
```

三个数字的含义：

- `without __versions` = 0 → **vermagic 不是问题**（有 `__versions` 的模块，内核只比 release 串后面的 token）；
- `refused by missing symbols` = 235 → **这是符号面差距的度量，不是开机失败的原因**。
  早期文档把它写成「卡第一屏的根因」，**已被推翻**：把原厂内核自己放进同一套分析，
  结果同样是 160/395 —— 那 235 个模块在原厂设备上同样加载不了；
- `loadable` 这个数字是**换底座后要对比的指标**：厂商底座应该明显更高。
