# KPM 与 SukiSU-Nova 的管理器接口

> 结论先行：**厂商底座不能整目录换成上游 SukiSU-Nova**，因为厂商树的内核代码
> 依赖树自带的 KernelSU 里的 SELinux 函数。KPM 是**移植进**树自带的实现里的，
> 同时补上 SukiSU-Nova 的统一 extension ioctl 和 UAPI 6。

## 为什么不能整目录替换

厂商树（`3aTup0k/android_kernel_qcom_sm8750 @ lineage-23.2`）的
`security/selinux/hooks.c` 和 `security/selinux/selinuxfs.c` 会调用：

```c
extern int security_context_to_sid_with_policy(struct selinux_policy *policy, ...);
extern int security_sid_to_context_with_policy(struct selinux_policy *policy, ...);
extern void security_compute_av_user_with_policy(struct selinux_policy *policy, ...);
```

这三个函数在**厂商树里已经不在** `security/selinux/ss/services.c` 里了 ——
它们被搬进了树自带的 `drivers/kernelsu/feature/selinux_hide.c`（小米定制的
「selinux hide」，让 root 能藏策略）。树自带实现是**全局符号**：

```c
int security_context_to_sid_with_policy(struct selinux_policy *policy, const char *scontext,
                                         u32 scontext_len, u32 *sid, u32 def_sid, gfp_t gfp_flags)
```

所以把 `drivers/kernelsu` 整个换成上游 SukiSU-Nova（它的 `selinux_hide.c`
里这三个函数是 `static` 的副本），链接就会断：

```
undefined symbol: security_context_to_sid_with_policy
```

这正是之前几次「整目录替换」CI 失败的根因。

## 移植了什么

补丁：`patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch`
（由 `scripts/20_apply_sukisu_susfs.sh` 在 `kernel_source=vendor` 且
`use_kpm=true` 时应用）。

### 1. KPM 实现本体

来自 `SukiSU-Nova/SukiSU-Nova` 的 `kernel/extension/kpm/`，改了三处 include，
让它用树自己的内部设施：

| 上游依赖 | 树里的对应物 |
|---|---|
| `find_kernel_symbol_exact()` | `drivers/kernelsu/infra/symbol_resolver.h` |
| `ksu_is_allow_uid_for_current()` | `drivers/kernelsu/policy/allowlist.h` |
| `ksu_uid_should_umount()` | `drivers/kernelsu/policy/allowlist.h` |
| `is_manager()` / `ksu_manager_appid` | `drivers/kernelsu/manager/manager_identity.h` |

入口是 `int do_kpm(void __user *arg)`，和上游一模一样。

### 2. 统一 extension ioctl

**这是 KPM 能不能被管理器用起来的关键。** 当前版本的 `ksud` 只有一条路能到 KPM：

```rust
// userspace/ksud/src/ksucalls.rs
pub unsafe fn kpm_io(cmd: *mut ksu_uapi::ksu_kpm_cmd) -> Result<i32> {
    unsafe { extension_io(ExtensionId::Kpm as u32, cmd) }
}
```

也就是 `ioctl(fd, KSU_IOCTL_EXTENSION, &struct ksu_extension_cmd)`，
其中 `id = KSU_EXTENSION_KPM (0)`、`op = KSU_EXTENSION_IO (3)`、
`user_ptr` 指向 `struct ksu_kpm_cmd`。

所以内核侧必须实现 `KSU_IOCTL_EXTENSION`（`_IOC(_IOC_READ|_IOC_WRITE, 'K', 300, sizeof(struct ksu_extension_cmd))`）。
补丁里带了完整的 extension ABI（`drivers/uapi/extension.h`）和一个分发器
（`drivers/kernelsu/extension/extension.c`），它实现了管理器会走到的四个操作：

| op | 名称 | 行为 |
|---|---|---|
| `KSU_EXTENSION_ABI` (5) | ABI 探测 | 回填 `api_version = 2` |
| `KSU_EXTENSION_ENUM` (6) | 处理器枚举 | 回填 `struct ksu_extension_desc`（本内核只注册了 KPM） |
| `KSU_EXTENSION_GET` (1) | 能力查询 | KPM 回 `KSU_FEATURE_FLAG_SUPPORTED` |
| `KSU_EXTENSION_IO` (3) | 实际调用 | `id == KPM` 时转发给 `do_kpm(user_ptr)` |

其它 extension id（CPU_SPOOF / UMOUNT_PATHS / DYNAMIC_MANAGER / SUSFS / VERSION_SPOOF）
一律回 `-EOPNOTSUPP` —— 这正是「没有这个处理器」该有的应答。

另外还保留了旧的 `KSU_IOCTL_KPM`（`'K' 200`），老版本管理器走的是它。

### 3. UAPI 版本 6

`ksud` 对 UAPI 版本做的是**精确相等**检查，不是「大于等于」：

```rust
// userspace/ksud/src/ksucalls.rs
pub fn ensure_uapi_version_matched() -> anyhow::Result<()> {
    let kernel_uapi = get_info().uapi_version;
    let userspace_uapi = uapi_version();      // 编译进 ksud 的常量
    if kernel_uapi != userspace_uapi {
        bail!("UAPI version mismatch: kernel={kernel_uapi}, ksud={userspace_uapi}. ...");
    }
    Ok(())
}
```

当前 `ksud` 编译进去的常量是 **6**。树自带实现原来报 **5**，所以直接换上
SukiSU-Nova 管理器会被 ksud 拒绝。

UAPI 6 相对 5 的新增内容只有两样：

- `KSU_IOCTL_LOOKUP_SYMBOLS`（`'K' 22`）—— 按名字查内核符号。树里本来就有
  符号解析器（`infra/symbol_resolver.c`），补丁里的实现就是它的薄封装；
- `KSU_GET_INFO_FLAG_PREINIT` 标志位 —— 树没有 preinit runner，所以不置位。

### 4. 管理器认证（这一步不做，KPM 一定用不了）

树自带实现只认**官方 KernelSU 管理器**：包名 `me.weishu.kernelsu`，
签名是写死的 `EXPECTED_SIZE` / `EXPECTED_HASH`。SukiSU-Nova 管理器的包名和签名
都不同，于是：

- 树的 `throne_tracker.c` 只会给 `KSU_PACKAGE_NAME` 那个包名加冕 → 加冕不到；
- `is_manager_apk()` 只认那一个写死的签名 → 验签不过；
- 于是 `is_manager()` 永远是 false，而 KPM 的 ioctl 权限是 `manager_or_root`
  → **管理器拿不到 KPM**。

补丁 `0008` 做了两件事：

1. `is_manager_apk()` 改成遍历一张**已知管理器签名表**（取自
   SukiSU-Nova 的 `kernel/manager/apk_sign.c`，共 7 个：SukiSU / RKSU / KSU /
   WKSU / KowSU / KSUN / MKSU），而不是只认一个写死的哈希；
2. `KSU_PACKAGE_NAME` 改成了 `com.sukisu.ultra`。

第 2 条**是错的**，而且它单独就能让管理器永远不被加冕：

| 东西 | 值 | 说明 |
|---|---|---|
| 树的加冕规则 | `maybe_manager_apk_dir()` 只看**包名**等于 `KSU_PACKAGE_NAME` 的目录 | 包名不对，那个目录连扫都不扫 |
| 树的加冕规则 | `crown_manager()` 在 `packages.list` 里按**包名**找 uid | 包名不对，uid 找不到 |
| 上游内核默认 | `KSU_PACKAGE_NAME ?= com.sukisu.ultra` | **陈旧的默认值**，不指向任何发布版 |
| 上游管理器实际包名 | `com.sukisu.nova` | 见上游 `manager/app/build.gradle.kts`：`defaultManagerPackageName = "com.sukisu.nova"` |
| 官方签名 | `0x35c` / `947ae944f3de4ed4…` | 就在 0008 引入的那张表里 |

也就是说：**签名是认的，包名不认**，于是 `ksu_manager_appid` 一直是
`KSU_INVALID_APPID`，`is_manager()` 一直是 false，管理器 UI 显示「未安装」。
上游自己也有这个问题，所以上游另外带了一份
`kernel/extension/dynamic_sig_fallback.c`：**再扫一遍 `/data/app`，把任何签名在
表里的 APK 加冕，不管它叫什么包名**。

补丁 `0009`（`patches/vendor/0009-kernelsu-manager-signature-fallback.patch`）
就是把这个兜底补进厂商树：

1. `KSU_PACKAGE_NAME` 改成 **`com.sukisu.nova`**（PR 版是 `com.sukisu.nova.pr`），
   也就是上游发布版管理器的真实 applicationId；
2. 加入**按签名加冕**的兜底：再扫一遍 `/data/app`，凡是 v2 签名在表里的 APK，
   按它所属的包名去 `packages.list` 里找 uid 并加冕。扫描逻辑照抄树自己的
   `search_manager()`，包括同样的 `s_magic` 校验（防止有人 bind-mount 一个
   伪造的 `/data/app` 目录骗过内核）。

> 兜底：即使管理器没被加冕，`ksud` 本身是 root 跑的，
> 而 KPM 的 ioctl 权限是 `manager_or_root`，所以**以 root 身份调用仍然可用**。
> 但管理器的 UI 会因为「没找到管理器」而灰掉，所以还是应该用签名在表里的那个版本。

### 5. WSF 解锁

`KSU_IOCTL_WSF_UNLOCK`（`'K' 201`），权限 `manager_or_root`，
用来在管理器里解掉防降级锁（内核命令行 `wsf.unlock=1` 仍然保留为兜底）。
见 [WSF.md](WSF.md)。

## 怎么用

1. 刷入本仓库「厂商底座 + 全特性」的产物；
2. 装**对应 UAPI 6 的 SukiSU-Nova 管理器**（`com.sukisu.nova`，
   上游发布版的 applicationId）。版本很关键：管理器里的 `ksud` 编译进的
   UAPI 常量必须和内核报的一致，否则会直接报 `UAPI version mismatch`；
3. 管理器里应该能看到 KPM 页面。

## 真机验证（2026-12-09，小米 15 / dada）

设备上跑的就是本仓库的厂商底座产物（`6.6.144-android15-8-4k`）。
用一个自写的 **freestanding arm64 探针**直接调 KernelSU 的 supercall，
绕开管理器，验证内核侧到底通到哪一步：

| 检查 | 结果 | 说明 |
|---|---|---|
| `reboot(0xDEADBEEF, 0xCAFEBABE, 0, &fd)` | `ret=0`，拿到 `fd=3` | 树的用户态通道**不是** `/dev/ksu`，而是 **reboot magic + anon inode fd** |
| `ioctl(fd, KSU_IOCTL_GET_INFO)` | `ret=0`，`uapi_version=6` | UAPI 6 生效（树原本是 5） |
| `ioctl(fd, KSU_IOCTL_EXTENSION, ABI 探测)` | `ret=0`，`api_version=2`，`supported=1` | extension ABI 通 |
| `ioctl(fd, KSU_IOCTL_EXTENSION, ENUM)` | `ret=0`，枚举出 `name="KPM"`，`caps=1` | **KPM 处理器已注册** |
| `ioctl(fd, KSU_IOCTL_EXTENSION, GET KPM)` | `ret=0`，`supported=1` | KPM 能力位已置 |
| `ioctl(fd, KSU_IOCTL_EXTENSION, IO KPM_NUM)` | `ret=0`，`result=-95`（`EOPNOTSUPP`） | 调用**到达了** KPM 实现 |
| `ioctl(fd, KSU_IOCTL_KPM)`（旧通道） | `ret=0`，`result=-95` | 旧 ioctl 同样通到实现 |
| `ioctl(fd, KSU_IOCTL_LOOKUP_SYMBOLS)` | `ret=0`，解析出 `do_kpm` 的内核地址 | 符号解析器可用 |
| `ioctl(fd, KSU_IOCTL_GET_MANAGER_APPID)` | `ret=0`，`appid=-1` | **当时没被加冕** → 这就是管理器显示「未安装」的原因 |

### 为什么 KPM 的操作返回 `-EOPNOTSUPP`

不是移植的问题。`do_kpm()` 最后要过一道 **KernelPatch (KP)** 的桥：

```c
// drivers/kernelsu/kpm/kpm.c
fn = find_kernel_symbol_exact("__arm64_sys_truncate");
...
if (fn(&regs) != SUKISU_KPM_ABI_VERSION) return -EOPNOTSUPP;
```

KP 是一个独立的内核补丁，它把 `__arm64_sys_truncate` 换成自己的 handler 来接
KPM 的调用。**设备上没有 KP**，所以桥探测失败，KPM 的实际动作（加载/卸载
`.kpm`）做不了 —— 这是上游的设计（上游的
`kernel/extension/kpm/bridge.h` 开头就写着 "Kernel-only ABI v2, mirrored in
KernelPatch patch/sukisu/supercall.h"），不是本仓库移植的缺陷。

也就是说：**extension 通道、ABI、处理器注册、符号解析全部打通**；
剩下的「装了 KP 之后能不能真的加载 `.kpm`」要等设备上有 KP 才能验证。

### 管理器加冕的验证

设备上装的是：

| 包 | 版本 | v2 证书长度 | v2 证书 sha256 | 在签名表里？ |
|---|---|---|---|---|
| `com.sukisu.nova` | v3.0.0 (35000) | `0x35c` | `947ae944f3de4ed4…` | ✅ 第 1 项（SukiSU） |
| `me.weishu.kernelsu` | v3.3.1 (32680) | `0x33b` | `c371061b19d8c7d7…` | ✅ 第 3 项（KSU） |

两个都是**官方签名**，都在 0008 引入的签名表里 —— 签名这一关本来就能过，
卡住的是**包名**。补丁 `0009` 修的就是这一关（见上文第 4 节）。

刷上带 `0009` 的内核后，用同一支探针复查：

```
manager_appid=10136     # com.sukisu.nova 的 uid
```

## 已知取舍

树自带实现的 `KSU_FEATURE_MAX` 是 7（feature id 0..6），上游 SukiSU-Nova 是 17
（多一个 `KSU_FEATURE_MOUNT_HIDE = 16`）。这个差值只影响管理器里多出来的
一个开关，与 KPM 无关（KPM 是 extension，不是 feature），所以没有动它。

### 动态管理器（dynamic_manager，id 3）

`0011` 之后这棵树**认** `/data/adb/ksu/.dynamic_managers`：二进制格式为
`magic=0x4d534b44`、`version=1`、`enabled`、`count`，后面跟最多 16 条
`{cert_size, uid, package[128], hash[65]}`，由 ksud 的
`ksud dynamic-manager ...` 子命令写入，内核在 `on_post_fs_data()` 读回
（详见 `docs/EXTENSIONS.md` 的 dynamic_manager 一节）。

注意两件事：

1. 设备上原来的 `/data/adb/ksu/dynamic_manager`（单数、`SKUM` 开头）**不是
   这条路径**读的 —— 那是别的 build 的管理器写的文件，本仓库不解析它；
   本仓库只认 `.dynamic_managers`（复数、`DMKS`/0x4d534b44 开头）。
2. 静态加冕（`0009` 的签名兜底）与动态管理器是两条独立的路：`0009` 让
   **签名表里已有的**管理器（改包名也行）被加冕；dynamic_manager 让管理器把
   **新的**（包名、证书长度、sha256、uid）记到内核里。前者不写 `/data`，
   后者写 `/data/adb/ksu/.dynamic_managers`，重启后由内核读回。

### KPM 真可用的路径

结论：**没有 KernelPatch（KP）就加载不了 `.kpm`**，这不是移植缺陷，详见
`docs/EXTENSIONS.md` 的「KPM 真可用的路径」一节（三条路线的工程量与风险都在
那里）。本仓库对 KPM 的能力边界是「通道全通、语义诚实」：管理器能看见 KPM、
能发命令、内核收到后如实返回 `-EOPNOTSUPP`。

## 让 KPM 真正可用：集成 KernelPatch（2026-12-09 起）

### 结论先行

KPM 前端（`do_kpm()`）已经移植好了，缺的是**对端**：KernelPatch（KP）。KP 不是
内核模块，而是**静态修补内核镜像**——它把一小段 arm64 payload（`kpimg`）注进
Image，payload 在启动时接管，把 `__arm64_sys_truncate` 换成自己的 inline hook，
从而成为 SukiSU KPM 桥的内核侧。KP 官方文档也明确：*「仍需将 KP 修补到 boot；
单独安装 SukiSU LKM 不会产生 KPM 加载器。」*

我们用的是 SukiSU-Nova 维护的 fork：
`SukiSU-Nova/SukiSU_KernelPatch_patch`，pin 在 commit
`1c5b608916357ac86a94cc736e235db1fac4a29d`（`kernel/patch/sukisu/supercall.h`
就是 ABI v2 的定义）。

### ABI v2 协议（来自该 fork 的 `supercall.h`）

SukiSU 侧解析原生 `__arm64_sys_truncate`（依次尝试普通名、`.cfi_jt`、`.cfi`），
用保存模式为 EL1h 的合成 `pt_regs` **直接调用**；KP 在同一个入口 inline hook，
所以不经过 EL0 syscall dispatcher，LKM 何时加载不影响桥接安装。

| 寄存器 | 含义 |
|---|---|
| `x0` | `0x53554b504d000002`（协议标识，公开、不是密钥） |
| `x1` | 操作号：0 探测（ABI），1 LOAD，2 UNLOAD，3 NUM，4 LIST，5 INFO，6 CONTROL，7 VERSION，8 LOAD_EVENT（可选） |
| `x2`–`x5` | 操作参数 |
| `x6` | `0x4b504d4252494447`（magic2，"KPMBRIDG"） |
| `x7` | `0x53554b494e544552`（magic3，"SUKINTER"） |
| `x8` | ABI 版本 = **2** |
| `x9`–`x30` | 保留，必须为零 |

探测返回 1；其它操作返回结果或负 errno。魔数不全、版本不对或保留寄存器非零时
KP 返回 `EPROTO` 且不解引用参数；保存模式不是 EL1h 时原样透传给真实 syscall。
没有魔数的普通 `truncate` 行为不变。字符串/列表/信息输出走 4096 字节内核缓冲区。

### 集成方式（本仓库）

- 脚本：`scripts/15_build_kernelpatch.sh`（构建 KP 的 arm64 payload + host patch
  tool，然后把 `arch/arm64/boot/Image` 换成 patch 过的副本，原文件留 `.kp-original`）。
- CI：`Build_Kernel.yml` 新增 `use_kernelpatch` 输入（默认 false，需与 `use_kpm`
  同时为真），在「Verify the kernel」之后、「Package the artifacts」之前执行。
  依赖：`cmake`、`g++`、`xxd`、`gcc-aarch64-linux-gnu`（脚本会按需 apt 安装）。
- 打包不变：KP 之后再走 `mkbootimg.py`（header v4）与 `add_avb_footer.sh`，
  AVB footer 按新 Image 重算，产物仍是完整的 100663296 字节 `boot_a` 镜像。

### 里程碑

1. **构建级**：CI 里 KP 构建并 patch Image 成功，日志出现 `Image patched: X -> Y bytes`。
2. **刷机级**：刷入后 `ksud extension list` 的 KPM 仍显示 NOT_SUPPORTED（那是
   SukiSU 侧 GET 的语义，只有真正 probe 成功才算 AVAILABLE）；真正判据是
   `ksud kpm list` 不再返回 `-95`。
3. **功能级**：加载一个测试 `.kpm` 成功并在管理器里可见。

### 已知风险

- KP 依赖 `CONFIG_KALLSYMS=y`（我们已开 `KALLSYMS_ALL`），但 patch 工具要识别
  vendor Image 的布局；不认识的布局会直接失败（脚本会 die，不会静默产出坏镜像）。
- KP 自带 hook 引擎与 syscall table hook，需在 `CFI_CLANG=y` + `ARM64_BTI=y`
  下验证；与 SUSFS/树自带 KernelSU 是否冲突要上机看 dmesg。
- KP 的 KPM 加载器接受的是它自己的 `.kpm` ABI；管理器侧 `ksud kpm` 的 1–7 操作
  号与 KP 一致（这是 SukiSU-Nova 与 KP 约定好的），但版本不匹配时 KP 会回退/报错。
