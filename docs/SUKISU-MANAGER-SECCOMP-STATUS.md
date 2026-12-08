# 管理器首页的「Seccomp 状态」到底读的是什么

> 结论先行：**管理器首页那一行读的是管理器进程自己的一次
> `prctl(PR_GET_SECCOMP)`，不是内核能力探针。** 显示「未启用」（=0）只说明
> **管理器进程所在的那条线程当前没有处于 seccomp 模式**，与内核是否支持 seccomp
> 无关，也不是 SukiSU-Nova 自己的内核扩展位。**内核侧不需要为这个现象做任何改动，
> 对实际使用没有影响。**

起因：设备上装的是 SukiSU-Nova 管理器 v3.0.0（`com.sukisu.nova`，versionCode 35000），
首页信息区显示「Seccomp 状态：未启用」，看起来像是「内核没开 seccomp」。
本文把这件事查到底，并把证据留档。

相关文档：[docs/KPM.md](KPM.md)（管理器与内核的接口）、
[docs/FLASHING.md](FLASHING.md)（刷机与验证清单）、[docs/KMI.md](KMI.md)（底座与模块兼容性）。

---

## 1. 它读的是什么

**读的是进程自身的 seccomp 模式（标准系统调用）。不是文件、不是 ioctl、不是配置键、
不是 SukiSU 的内核接口。**

### 1.1 上游源码（`SukiSU-Nova/SukiSU-Nova`，tag `v3.0.0`，与 `main` 分支逐字一致）

`manager/app/src/main/java/com/sukisu/nova/ui/viewmodel/HomeViewModel.kt:335-337`：

```kotlin
seccompStatus = runCatching {
    Os.prctl(21 /* PR_GET_SECCOMP */, 0, 0, 0, 0)
}.getOrDefault(-1),
```

- `21` 就是 `PR_GET_SECCOMP`；
- `runCatching { ... }.getOrDefault(-1)`：抛异常（`EINVAL`）时记成 `-1`。

`manager/app/src/main/java/com/sukisu/nova/ui/screen/home/HomeUtils.kt:27` 里它是
`SystemInfo` 的一个普通字段：

```kotlin
val seccompStatus: Int,
```

`manager/app/src/main/java/com/sukisu/nova/ui/screen/home/HomeMiuix.kt:674-679` 是显示映射：

```kotlin
val seccompDisplay = when (systemInfo.seccompStatus) {
    -1 -> stringResource(R.string.seccomp_status_not_supported)
     0 -> stringResource(R.string.seccomp_status_disabled)
     1 -> stringResource(R.string.seccomp_status_strict)
     2 -> stringResource(R.string.seccomp_status_filter)
    else -> stringResource(R.string.seccomp_status_unknown)
}
```

`HomeMiuix.kt:711` 把它挂到首页的 `HOME_INFO_SECCOMP` 行上。

对应文案（`manager/app/src/main/res/values-zh-rCN/strings.xml`）：

| 资源名 | 中文 | 英文 |
|---|---|---|
| `home_seccomp_status` | Seccomp 状态 | Seccomp status |
| `seccomp_status_not_supported` | 内核未开启 | Not supported |
| `seccomp_status_disabled` | **未启用** | Disabled |
| `seccomp_status_strict` | 严格模式 | Strict |
| `seccomp_status_filter` | 过滤模式 | Filter |
| `seccomp_status_unknown` | 未知 | Unknown |

> ⚠️ 注意「**未启用**」和「**内核未开启**」是**两条不同的文案**，对应 `-1` 和 `0`。
> 设备上显示的是前者。这本身就说明内核的 `prctl` 通道是通的（见第 3 节）。

### 1.2 设备上那颗 APK 的反编译结果（完全对上）

从设备 `/data/app/~~U218Bqxz-ZUc9EGwQq8IXA==/com.sukisu.nova-KxnPSjy43yFctOryRmi3gQ==/base.apk`
拉下来（12,016,450 字节），用 jadx 反编译后：

| 证据 | 位置 |
|---|---|
| `eh4Var5 = new Integer(Os.prctl(21, 0L, 0L, 0L, 0L));`（异常时置 -1） | `defpackage/q72.java:558`、`:666`、`:811` |
| 整数 → 文案的映射（-1/0/1/2/else） | `defpackage/b41.java:3244-3261`、`defpackage/y62.java:171-188` |
| `HOME_INFO_SECCOMP` → `R.string.home_seccomp_status` | `defpackage/p31.java:120` |
| 资源 ID | `res/values/public.xml`：`home_seccomp_status=0x7f0c01c8`、`seccomp_status_disabled=0x7f0c0393`、`…_filter=0x7f0c0394`、`…_not_supported=0x7f0c0395`、`…_strict=0x7f0c0396`、`…_unknown=0x7f0c0397` |
| 中文文案 | `res/values-zh-rCN/strings.xml`（与上表一致） |
| 字符串命中 | `strings classes.dex` 命中 `HOME_INFO_SECCOMP`、`home.info_seccomp`、`, seccompStatus=` |

**反向排除**：在整个 dex（`classes.dex` 8,782,288 字节 + `classes2.dex` 330,280 字节）里检索
`/proc/sys/kernel/seccomp`、`actions_avail`、任何 seccomp 相关的 ioctl 名或配置键 ——
**全部零命中**。所以它不读 `/proc`，不读 `actions_avail`，也没有任何内核通道。

### 1.3 「未启用」在语义上等于什么

`prctl(PR_GET_SECCOMP)` 返回**调用线程**当前所处的 seccomp 模式（man7 `PR_GET_SECCOMP(2)`）：

| 返回值 | 含义 | 管理器显示 |
|---|---|---|
| `0` | 不在 secure-computing 模式 | 未启用 |
| `1` | strict 模式 | 严格模式 |
| `2` | filter 模式 | 过滤模式 |
| `-1`（`EINVAL`） | 内核没编 `CONFIG_SECCOMP` | **内核未开启** |

所以这一行的准确含义是：**「管理器进程当前这条线程有没有 seccomp 过滤器」**，
而不是「内核支不支持 seccomp」。

---

## 2. 为什么显示随 init_boot 变体变化（用户的新观察）

用 **SukiSU 自己的 init_boot 修补版**时，这一行显示「**过滤模式**」；
用**当前设备在用的 init_boot** 时显示「**未启用**」。

这条观察很关键，它把差异定位到了**启动链**上：

| 组合 | 显示 |
|---|---|
| SukiSU 自己的 init_boot（修补版） | 过滤模式（=2，进程有 seccomp filter） |
| 当前设备在用的 init_boot | 未启用（=0，进程没有 seccomp filter） |

即：**同一颗内核、同一个管理器，换 init_boot 就换显示**。所以差异落在
「init_boot / ramdisk 决定的启动过程」与「**应用进程是在哪一步拿到 seccomp filter 的**」
这条路径上，而不是内核是否编译了 seccomp、也不是内核能力差异。

符合这条链路的机制（按可能性排序）：

1. **zygote 启动时 SELinux 不是 enforcing**。AOSP `frameworks/base/core/jni/com_android_internal_os_Zygote.cpp`：
   - `:2813` `gIsSecurityEnforced = security_getenforce();`（zygote 启动时读一次，缓存住）；
   - `:646-650` `SetUpSeccompFilter()` 里 `if (!gIsSecurityEnforced) { ALOGI("seccomp disabled by setenforce 0"); return; }`
     → **整个系统所有 app 都不装 seccomp filter**，所有 app 的 `PR_GET_SECCOMP` 都是 0。
   - 注意管理器那一行的 SELinux 是**实时**读 `getenforce`（上游 `r33.getSELinuxStatusRaw()`），
     所以完全可能「SELinux 现在显示 Enforcing，但 seccomp 当初在 zygote 起来时没装」。
2. **filter 在装上之后又被清掉**。上游 SukiSU-Nova v3.0.0 的
   `kernel/policy/app_profile.c:82-125` `disable_seccomp()` 里直接
   `current->seccomp.mode = 0; current->seccomp.filter = NULL;`（`:104-105`），
   由 `escape_with_root_profile()` 在 `app_profile.c:209` 调用；入口是
   `kernel/supercall/dispatch.c:46`（`do_grant_root`）和 `kernel/feature/sucompat.c:222`
   （经典 `su`）。但这两条都作用于**执行提权的那条线程/进程** ——
   管理器自己不直接提权，它拉起 `ksud su` 子进程
   （`manager/app/src/main/java/com/sukisu/nova/ui/util/KsuCli.kt:88-108`），
   正常不应影响管理器自身的线程。
3. **进程启动路径绕过 `SetUpSeccompFilter`**。AOSP 里 `:2017` 的调用点在
   `SpecializeCommon()` 内，只覆盖 `nativeForkAndSpecialize`；
   `nativeForkApp`（`:2651-2663` → `zygote::forkApp`）不装。
   管理器 manifest 里确实有 `android:zygotePreloadName="com.sukisu.nova.magica.yvktictwehaPreload"`
   （`AndroidManifest.xml:56`）以及 `:magica_boot` 服务的 `android:isolatedProcess="true"` +
   `android:useAppZygote="true"`（`AndroidManifest.xml:272-274`），
   但那是附属服务进程，不承载主页 UI。

> **无论最终落在哪一条上，内核侧都不需要改**：这三种机制要么是**启动链（init_boot）**
> 的问题，要么是内核**主动**清掉提权线程的 seccomp（那是 root 逃逸的既定设计），
> 都不是「内核缺 seccomp 功能」。

---

## 3. 为什么不用改内核

### 3.1 上游内核没有「上报 seccomp 状态」的接口

上游 SukiSU-Nova v3.0.0 内核树里带 `seccomp` 字样的文件只有 7 个：

```
kernel/policy/app_profile.c
kernel/infra/seccomp_cache.c
kernel/infra/seccomp_cache.h
kernel/hook/setuid_hook.c
kernel/hook/x86_64/syscall_hook.c
kernel/extension/kpm/super_access.c
kernel/Kbuild
```

用途分别是：提权时清掉调用线程的 seccomp（`app_profile.c`）、
放宽 filter 缓存里 `__NR_reboot` 的权限（`seccomp_cache.c` + `setuid_hook.c`）、
KPM 的结构体成员转发表（`super_access.c`）。
**没有任何 ioctl / UAPI 命令用来查询或上报 seccomp 状态**，
管理器也不读它 —— 所以就算内核侧新增这样一个接口，**显示也不会变**。
唯一的改法在**管理器侧**（改上游 `HomeViewModel.kt` / `HomeMiuix.kt`），不在本仓库范围。

### 3.2 内核能力本身是齐的（实测记录）

| 检查 | 结果 |
|---|---|
| `CONFIG_SECCOMP` | `y` |
| `CONFIG_SECCOMP_FILTER` | `y` |
| `CONFIG_HAVE_ARCH_SECCOMP` / `CONFIG_HAVE_ARCH_SECCOMP_FILTER` | `y` |
| `CONFIG_IKCONFIG` / `CONFIG_IKCONFIG_PROC` | `y`（可读 `/proc/config.gz`） |
| `/proc/sys/kernel/seccomp/actions_avail` | `kill_process kill_thread trap errno user_notif trace log allow`（**八种动作齐全**） |
| 同一条路径非 root 读取 | `Permission denied`（SELinux 域限制，不是功能缺失） |

内核的 seccomp 能力**完整**，与这一行显示**无关**。

### 3.3 本仓库的现状：不需要新增补丁

| 检查 | 结果 |
|---|---|
| `patches/` 全部 9 个补丁里 `seccomp` 的唯一命中 | `patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch:821` → `DEFINE_MEMBER(task_struct, seccomp)`。这是 **KPM / KernelPatch 的结构体成员转发表**，给外部模块用的，**不改变任何进程的行为** |
| `patches/` 中 `disable_seccomp` / `escape_with_root` / `setuid_hook` / `PR_GET_SECCOMP` | 全部**零命中** |
| `config/` 下的 SECCOMP 相关配置项 | **无**（沿用底座默认，底座本身就是 `y`） |
| `init_boot` / `vendor_boot` | 本仓库**不动**这两个分区（见 [docs/KMI.md 第 5 节](KMI.md)） |

结论：**这一行是纯 UI 文案，不参与任何逻辑判定**。
内核 seccomp 能力、app 沙箱约束、root 提权链路都不依赖它；
`kernel/hook/setuid_hook.c:29-44` 对 `__NR_reboot` 的放行是另一条路径
（只放宽 filter 缓存里的 syscall 权限，不改 mode），也不受它影响。

---

## 4. 待闭环：手机回到 Android 后的对照实验

设备目前进 fastboot（`adb reboot bootloader`），adb 不在线，所以**运行时对照还没做**。
下面这组命令**全部是只读的**，等手机回到 Android 后跑一次就能把第 2 节的三个候选区分开。

> ⚠️ 这组命令**由另一个任务（刷入回 Fastboot 根因实测）统一执行** —— 同一台设备不能同时被两路任务占用。
> 本文档只负责记录需要观察什么、每条命令能区分哪些成因。

```bash
# 1) 当前 SELinux 模式（实时值）
adb shell getenforce

# 2) 管理器进程主线程的 seccomp 模式
adb shell 'cat /proc/$(pidof com.sukisu.nova)/status | grep Seccomp'

# 3) 对照组：一个普通第三方 app 的 seccomp 模式
adb shell 'cat /proc/$(pidof com.android.settings)/status | grep Seccomp'

# 4) zygote 启动时是否因为 SELinux 非 enforce 而跳过 filter
adb logcat -b all | grep -i 'seccomp disabled by setenforce'

# 5) 内核 seccomp 能力本身（应与第 3 节实测一致）
adb shell su -c 'cat /proc/sys/kernel/seccomp/actions_avail'
```

各条能区分什么：

| 命令 | 期望输出 | 能区分的成因 |
|---|---|---|
| 1) `getenforce` | `Enforcing` 或 `Permissive` | **实时**的 SELinux 状态；与 4) 对照可判断「zygote 启动时是不是 permissive」 |
| 2) 管理器进程 | `Seccomp: 2` / `Seccomp: 0` | 管理器自己的线程有没有 filter |
| 3) 对照 app 进程 | `Seccomp: 2` / `Seccomp: 0` | **决定性**：对照 app 也是 `0` ⇒ 全局现象（候选 1：zygote 启动时 permissive，**所有** app 都没有 filter），与 SukiSU 和本仓库内核都无关；对照 app 是 `2`、只有管理器是 `0` ⇒ 局部现象（候选 2/3） |
| 4) `logcat` | 出现 `seccomp disabled by setenforce 0` ⇒ 直接坐实候选 1 | 候选 1（zygote 启动时 SELinux 非 enforcing） |
| 5) `actions_avail` | 八种动作齐全 | 排除「内核 seccomp 能力缺失」这个假设本身 |

> 补充：`/proc/<pid>/status` 里的 `Seccomp:` 字段反映的是该进程**主线程**的状态，
> 与管理器在 `HomeViewModel` 里那次 `prctl` 的线程可能不完全一致（上游那段代码在
> ViewModel 的协程里执行）。所以第 2)、3) 两条是**强指示**而非绝对判据，
> 4)、5) 才是硬证据。

### 4.1 结论会怎么变

**无论这 5 条命令跑出什么结果，结论都是「内核侧不需要改动」**：

- 落在候选 1（zygote 启动时 SELinux permissive）⇒ 问题在 **init_boot / 启动链**，
  换个 init_boot 就有 filter（这正是用户已经观察到的现象），
  **内核一行都不用改**；
- 落在候选 2（提权线程被清 seccomp）⇒ 那是 root 逃逸的**既定设计**
  （`app_profile.c:104-105`），改它会破坏 root 功能，**更不该改**；
- 落在候选 3（进程启动路径不同）⇒ 同样是**启动链**的事，**内核不用改**。

---

## 5. 状态

| 项 | 状态 |
|---|---|
| 读取路径 | ✅ 已查清：`prctl(PR_GET_SECCOMP)`（`HomeViewModel.kt:335-337`），APK 反编译一致 |
| 内核侧是否需要改动 | ✅ **不需要**（无接口可改；管理器也不读；内核能力实测齐备） |
| 对使用的影响 | ✅ **无**（纯 UI 文案，不参与任何逻辑判定） |
| 内部成因（0 的具体来源） | ⏳ 待闭环：设备在 fastboot，对照实验由「刷入回 Fastboot 根因实测」任务执行（第 4 节） |
| 本仓库改动 | **无**（只新增本文档，未改任何代码 / 补丁 / 配置） |

## 附：本文的取证产物都在本地 `.work/` 下（未入库）

| 内容 | 路径 |
|---|---|
| 管理器 APK | `.work/suki/nova.apk` |
| 解出的 dex / so | `.work/suki/ext/classes.dex`、`.work/suki/ext/classes2.dex`、`.work/suki/ext/lib/arm64-v8a/*.so` |
| jadx 反编译产物 | `.work/suki/jadxres/sources/defpackage/{q72,b41,y62,p31}.java` |
| 反编译出的资源 | `.work/suki/jadxres/resources/res/values/{strings,public}.xml`、`values-zh-rCN/strings.xml` |
| 反编译出的 manifest | `.work/suki/jadxres/resources/AndroidManifest.xml` |
| 上游 manager 源码缓存 | `.work/suki/HomeViewModel.kt`、`.work/suki/HomeViewModel_v300.kt`、`.work/suki/HomeMiuix.kt`、`.work/suki/HomeUtils.kt` |
| 上游内核树（tag v3.0.0） | `.work/suki/up300x/SukiSU-Nova-SukiSU-Nova-c60f21b/` |
| AOSP 源码缓存 | `.work/suki/Zygote_android15.cpp`、`.work/suki/seccomp_policy_android15.cpp` |

复现用到的工具（本机既有，未安装新依赖）：`strings`（mingw64）、`jadx`、7z、`gh` CLI。
