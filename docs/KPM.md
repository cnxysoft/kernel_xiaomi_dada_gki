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
签名是写死的 `EXPECTED_SIZE` / `EXPECTED_HASH`。SukiSU-Nova 管理器
（`com.sukisu.ultra`）的包名和签名都不同，于是：

- 树的 `throne_tracker.c` 只会给 `KSU_PACKAGE_NAME` 那个包名加冕 → 加冕不到；
- `is_manager_apk()` 只认那一个写死的签名 → 验签不过；
- 于是 `is_manager()` 永远是 false，而 KPM 的 ioctl 权限是 `manager_or_root`
  → **管理器拿不到 KPM**。

补丁里做了两件事：

1. `KSU_PACKAGE_NAME` 改成 `com.sukisu.ultra`（加冕的是 SukiSU-Nova 管理器）；
2. `is_manager_apk()` 改成遍历一张**已知管理器签名表**（取自
   SukiSU-Nova 的 `kernel/manager/apk_sign.c`，共 7 个：SukiSU / RKSU / KSU /
   WKSU / KowSU / KSUN / MKSU），而不是只认一个写死的哈希。

> 兜底：即使管理器没被加冕，`ksud` 本身是 root 跑的，
> 而 KPM 的 ioctl 权限是 `manager_or_root`，所以**以 root 身份调用仍然可用**。
> 但管理器的 UI 会因为「没找到管理器」而灰掉，所以还是应该用签名在表里的那个版本。

### 5. WSF 解锁

`KSU_IOCTL_WSF_UNLOCK`（`'K' 201`），权限 `manager_or_root`，
用来在管理器里解掉防降级锁（内核命令行 `wsf.unlock=1` 仍然保留为兜底）。
见 [WSF.md](WSF.md)。

## 怎么用

1. 刷入本仓库「厂商底座 + 全特性」的产物；
2. 装**对应 UAPI 6 的 SukiSU-Nova 管理器**（`com.sukisu.ultra`）。
   版本很关键：管理器里的 `ksud` 编译进的 UAPI 常量必须和内核报的一致，
   否则会直接报 `UAPI version mismatch`；
3. 管理器里应该能看到 KPM 页面。

真机验证状态：**内核侧已编译通过并确认符号在位**（`ksu_extension_ioctl`、
`do_kpm`、`do_lookup_symbols`、`do_wsf_unlock` 都在 `System.map` 里），
**管理器侧尚未在真机上验证**。

## 已知取舍

树自带实现的 `KSU_FEATURE_MAX` 是 7（feature id 0..6），上游 SukiSU-Nova 是 17
（多一个 `KSU_FEATURE_MOUNT_HIDE = 16`）。这个差值只影响管理器里多出来的
一个开关，与 KPM 无关（KPM 是 extension，不是 feature），所以没有动它。
