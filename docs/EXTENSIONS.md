# KernelSU 扩展功能（Extension）框架与 handler

> 结论先行：厂商树自带的 KernelSU 只有一张**一个条目**的静态表（只有 KPM），
> 管理器（SukiSU-Nova 3.0.0）枚举这张表，所以整页扩展功能都显示「不支持」。
> `patches/vendor/0010-kernelsu-extension-handlers.patch` 把这张表换成
> SukiSU-Nova 的**注册表**并注册 **susfs**、**umount_paths**、
> **version_spoof**；
> `patches/vendor/0011-kernelsu-cpu-spoof-and-dynamic-manager.patch`
> 再补上 **cpu_spoof**（id 1）与 **dynamic_manager**（id 3）。
> 至此 `drivers/uapi/extension.h` 里的 6 个 id **全部**有 handler，
> 管理器看到的是「6 个扩展、6 个支持」；唯一仍有外部依赖的是 KPM 的实际
> 加载动作（需要设备上有 KernelPatch，见 `docs/KPM.md`）。

## 为什么需要这个补丁

`patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch` 把 KPM 和
统一 extension ioctl（`KSU_IOCTL_EXTENSION`，`'K' 300`，UAPI 6）移植进了
厂商树，但它的 `extension/extension.c` 只是一个静态表：

```c
static const struct ksu_extension_entry ksu_extension_entries[] = {
#ifdef CONFIG_KPM
    { KSU_EXTENSION_KPM, "KPM", KSU_FEATURE_FLAG_SUPPORTED, 0 },
#endif
};
```

后果（真机只读探针，2026-12-09，`6.6.144-android15-8-4k` 实测）：

| 探针 | 结果 | 含义 |
|---|---|---|
| `ksud extension list` | 六项全部 `supported=0` | ENUM 只能列出 KPM 一项，其它 id 不存在 |
| `ksud susfs status` | `true` | 内核 SUSFS **确实在工作**，只是没有 extension 入口 |
| `ksud kpm list` / `umount list` / `manager list` | `os error 95`（`-EOPNOTSUPP`） | 除 KPM 以外的 id 没有 handler |

也就是说：功能不是不存在，而是**没有告诉管理器的渠道**。

## 注册框架

补丁把 `drivers/kernelsu/extension/extension.{c,h}` 整体重写成上游
`kernel/extension/extension.c` 的精简版（去掉 `force_extension=` 等
本树用不到的部分，见「与上游差异」）。

```c
struct ksu_extension_handler_ops {
    int (*get)(u32 extension_id, u64 *value);
    int (*set)(u32 extension_id, u64 value);
};

struct ksu_extension_handler {
    u32 extension_id;                        /* uapi/extension.h 里的 id */
    const char *name;                        /* ENUM 上报的名字 */
    u32 caps;                                /* 0 / STICKY / REBOOT / ... */
    u32 min_api_version;
    const struct ksu_extension_handler_ops *ops;
    ksu_extension_io_fn io_handler;          /* KSU_EXTENSION_IO */
    ksu_extension_wipe_fn wipe;              /* KSU_EXTENSION_WIPE */
};
```

注册表是 `extension_handlers[KSU_EXTENSION_MAX]` + `extension_mutex`，
`ksu_register_extension_handler()` 会校验：

- `caps` 不允许带 `SUPPORTED`（bit 0，框架自己 OR 上去）和 `FORCED`；
- **声明 `STICKY` 就一定要有 `ops->set`**（反之亦然），`PERSIST` 必须有 `set`；
- `min_api_version <= KSU_EXTENSION_API_VERSION`；
- 既没有 `ops` 也没有 `io_handler` 的 handler 拒绝注册（否则它永远只会回答
  「支持」却什么都干不了）。

`ksu_extension_ioctl()` 对 ABI/ENUM/GET/SET/IO/WIPE 的处理与上游一致：

| op | 行为 |
|---|---|
| `GET` | 有 handler 时 `caps = SUPPORTED \| handler->caps`，有 `ops->get` 就调用；**未注册 id 返回 `-EOPNOTSUPP`** |
| `SET` | 无 handler / 无 `ops->set` → `-EOPNOTSUPP`；成功后回读一次状态并回填 |
| `IO` | 无 handler / 无 `io_handler` → `-EOPNOTSUPP`；否则 `io_handler(id, user_ptr)`，**成功不 copy_to_user**（与上游一致，handler 自己回写） |
| `WIPE` | 无 handler / 无 `wipe` → `-EOPNOTSUPP` |
| `ENUM` | 按 id 升序遍历**已注册**的 handler，第 `value` 个填 `ksu_extension_desc`；越界 `-ENOENT`；未注册 id 不列出 |
| `ABI` | `id` 必须是探针 id `0xFFFFFFFF`，回 `api_version=2` |

`ENUM` 的返回里 `caps = SUPPORTED | handler->caps`，`name` 就是 handler 的
`name`（`KPM` / `cpu_spoof` / `umount_paths` / `dynamic_manager` / `susfs` /
`version_spoof`，顺序就是 id 升序），`forced` 恒为 0。

## 支持矩阵

| id | 名字 | caps | GET | SET | IO | WIPE | 来源 |
|---|---|---|---|---|---|---|---|
| 0 | `KPM` | 0 | ✅（就绪） | ❌ `-EOPNOTSUPP` | ✅ `do_kpm` | ❌ | 0008 |
| 1 | `cpu_spoof` | 0 | ❌ | ❌ | ✅ `SET_SPOOF_CPU` | ❌ | 0011 |
| 2 | `umount_paths` | 0 | ✅（`value=0`） | ❌ | ✅ 仅 `LIST` | ❌ | 0010 |
| 3 | `dynamic_manager` | `STICKY\|PERSIST` | ✅（`enabled`） | ✅（`enabled`） | ✅ `GET/ADD/REMOVE/SET_ENABLED/CLEAR` | ❌ | 0011 |
| 4 | `susfs` | `REBOOT` | ✅（`value=0`） | ❌ | ❌ | ❌ | 0010 |
| 5 | `version_spoof` | 0 | ✅（`value=0`） | ❌ | ✅ `GET/SET/RESET` | ✅ | 0010 |

6 个 id 全部注册，`ENUM` 列出 6 项、每一项 `caps` 都带 `SUPPORTED`，
管理器的扩展页因此是「6/6 支持」。具体某个扩展能不能真的干活由**操作时的
返回值**表达（例如 cpu_spoof 解析不到 kallsyms 符号时返回 `-ENXIO`、KPM 没有
KernelPatch 时返回 `-EOPNOTSUPP`），不由 GUI 猜。

## 各扩展说明

### susfs（id 4，`caps=KSU_EXTENSION_FLAG_REBOOT`）

```c
static int ksu_extension_susfs_get(u32 id, u64 *value) { *value = 0; return 0; }
```

- 只有 `get`：告诉管理器「这个内核有 SUSFS」，`value` 恒为 0（树里没有需要
  用户态镜像的状态）。
- `SET`/`IO`/`WIPE` 没有回调，统一 `-EOPNOTSUPP`；
- `REBOOT` 表示「配置写入后要重启才生效」，与 SUSFS 的实际行为一致。
- **不碰** `include/linux/susfs.h` 和 `fs/` 下的 SUSFS 代码，所有配置继续走
  原来的 SUSFS 接口（`ksud susfs ...`）。

### umount_paths（id 2）

只实现 `KSU_EXTENSION_IO` 的 **`LIST`**，UAPI 在 `drivers/uapi/extension.h`：

```c
#define KSU_UMOUNT_IO_OP_ADD 1u
#define KSU_UMOUNT_IO_OP_DEL 2u
#define KSU_UMOUNT_IO_OP_LIST 3u

struct ksu_list_try_umount_cmd { __aligned_u64 arg; __u32 buf_size; };
struct ksu_extension_umount_cmd {
    __u32 op; __u32 reserved;
    union { struct ksu_add_try_umount_cmd add; struct ksu_list_try_umount_cmd list; } payload;
};
```

- `LIST` 在 `mount_list_lock` 读锁下遍历树里已有的
  `mount_list`（`struct mount_entry { char *umountable; unsigned int flags; ... }`），
  生成管理器会解析的文本：

  ```
  Mount Point	Flags
  ----------	-----
  /system	1
  ```

- **ADD / DEL 故意不实现，返回 `-EOPNOTSUPP`**：树里原有的
  `KSU_IOCTL_ADD_TRY_UMOUNT`（旧 ioctl）已经做了，重复实现就是两个写者。
  `WIPE` 同理不注册，管理器继续走旧 ioctl。
- 缓冲区严格按 `buf_size` 处理：`> 1 MiB` 或装不下表头 → `-EINVAL`；只写完整
  行，末尾显式 `'\0'`，装不下就截断（`pr_debug`），**修掉了上游按自己算的
  offset 拷贝、不看 `buf_size` 的越界问题**。
- 管理器侧用法（`userspace/ksud/src/ksucalls.rs::umount_list_list`）：
  `BUF_SIZE = 4096`，填 `op=LIST`、`payload.list.arg=buf`、`buf_size=4096`，
  然后取第一个 `'\0'` 之前的字符串。

### version_spoof（id 5）

`KSU_EXTENSION_IO` 的 `GET`/`SET`/`RESET`，外加 `KSU_EXTENSION_WIPE`：

| op | 行为 |
|---|---|
| `GET`（1） | 回填当前 `mask`/`working_version`/`uapi_version`/`full_version`，以及本 build 的默认值 `default_*`（`KERNEL_SU_VERSION` / `KERNEL_SU_UAPI_VERSION` / `KSU_VERSION_FULL`） |
| `SET`（2） | `mask` 只允许 `WORKING_VERSION | FULL_VERSION | UAPI_VERSION`；`full_version` 必须带 `'\0'`；`mask` **整体替换**（与上游一致：只报 working 的一次 SET 会清掉 full 的覆盖） |
| `RESET`（3） | 清空为「不覆盖」 |
| `WIPE` | 同 `RESET` |

覆盖值真正生效的地方：

- `do_get_info()` / `do_get_info_legacy()`（`KSU_IOCTL_GET_INFO` /
  `GET_INFO_LEGACY`）在 `copy_to_user()` 前调用
  `ksu_version_spoof_apply_info()` / `..._legacy()`；
- 新增的 `KSU_IOCTL_GET_FULL_VERSION`（`_IOC(_IOC_READ, 'K', 100, 0)`）返回
  `KSU_VERSION_FULL`，并同样被 `ksu_version_spoof_apply_full_version()` 覆盖。

`KSU_VERSION_FULL` 是编译期字符串，`Kbuild` 现在这样生成：

```make
KSU_VERSION_FULL ?= v$(KSU_VERSION)-unknown@unknown
ccflags-y += -DKSU_VERSION_FULL=\"$(KSU_VERSION_FULL)\"
```

`include/ksu.h` 里还有 `#ifndef KSU_VERSION_FULL` 兜底（非 git 构建也能链接）。
注意：默认形式与上游的 `v<ver>-<git sha>@<branch>` 不同（本树的 kleaf/CI
构建没有 git 元数据），CI 可以 `make KSU_VERSION_FULL=...` 覆盖。

状态只存在内存里：**重启（或 WIPE）即恢复**，这是它没有 `PERSIST` 的原因。

### cpu_spoof（id 1，`caps=0`，0011）

只有 `io_handler`，没有 `get`/`set`：管理器每下发一次就改一次，内核没有可回读
的状态，所以 caps 是 0（既没有 `STICKY` 也没有 `PERSIST`）。

`KSU_EXTENSION_IO` 的载荷是 `drivers/uapi/extension.h` 新增的：

```c
struct ksu_set_spoof_cpu_cmd {
    __u32 cpu_index;   /* 目标 CPU；>= num_possible_cpus() → -EINVAL */
    __u32 midr;        /* 新的 MIDR（/proc/cpuinfo 及所有 MIDR 读取者） */
    __u32 bogomips;    /* 新的 BogoMIPS（只对 cpu 0 生效） */
    __u64 hwcap;       /* 新的 HWCAP 位图（只对 cpu 0 生效） */
    __u64 hwcap2;      /* 新的 HWCAP2 位图（只对 cpu 0 生效） */
};
```

内核侧改写什么（与上游一致，全部经 `find_kernel_symbol_exact()`）：

| 目标 | 符号 | 作用 |
|---|---|---|
| `cpu_data[cpu].reg_midr` | `cpu_data` | `/proc/cpuinfo`、`MIDR_EL1` 的读者看到的新 CPU |
| `loops_per_jiffy` | `loops_per_jiffy` | BogoMIPS（`bogomips * 500000 / (100 * HZ)`，与校准同公式） |
| `elf_hwcap[0..1]` | `elf_hwcap` | ELF HWCAP/HWCAP2（即 `cpu_get_elf_hwcap(2)()` 的返回值） |
| `vdso_data[CS_HRES_COARSE/CS_RAW].clock_mode`、`curr_clocksource->vdso_clock_mode`、`vdso_default` | `vdso_data` / `curr_clocksource` / `vdso_default` | 让 vDSO 时钟语义跟着伪装的 SoC 走 |
| `system_cpucaps` 里的 `ARM64_WORKAROUND_1418040` | `system_cpucaps` | 6.6 没有 `cpu_hwcaps`，走回退路径清位 |

- **vDSO / erratum 那一段只在「伪装成非 N1、非 A76、非 Kryo-4xx-Gold」时做**：
  这三个 part 的 vDSO 时钟行为正是 `ARM64_WORKAROUND_1418040` 建模的对象，
  假装成它们要保留原样，假装成别的 SoC 才需要改。
- 符号全部经 kallsyms 解析，**数据符号需要 `CONFIG_KALLSYMS_ALL=y`**（厂商
  `gki_defconfig` 里就是 `y`）。任何一个符号解析失败都会
  `pr_warn("ksu: set_spoof_cpu failed to resolve '%s'")` 并返回 `-ENXIO`，
  不会「装作成功」。
- 语义边界：**只改调用之后读到的身份**，不改调度/频率/算力；`reg_midr` 是
  全局 per-CPU 数据，所以对**所有进程**同时生效（上游也是这个语义），
  不是 per-UID。
- 真机风险：改掉 `reg_midr`/`elf_hwcap` 之后，用户态（`bionic`、`perfmgr`、
  `hwcomposer`）会按新 CPU 选代码路径；伪装成差异大的 SoC 可能走进没测过的
  分支。上游把它做成「管理器显式下发」而不是开机自动做，原因就在这里。

### dynamic_manager（id 3，`caps=STICKY|PERSIST`，0011）

唯一同时带 `STICKY` 和 `PERSIST` 的 handler（框架要求有 `set` 才能声明
`STICKY`，`PERSIST` 也必须有 `set`）。

**它解决的是「管理器 APK 被改包名 / 重签名之后还能不能当管理器」**：树原本只认
`KSU_PACKAGE_NAME`（0009 之后是 `com.sukisu.nova`）或签名表里固定的那几把证书；
这个扩展允许管理器把额外的 **(包名, 证书长度, 证书 sha256, uid)** 记到内核里，
之后这些包名/uid 也被当成管理器。

- 状态在 `drivers/kernelsu/extension/dynamic_manager.c`：一个 `enabled` 开关 +
  最多 16 条 `{cert_size, uid, package[128], hash[65]}`；`uid` 存的是**去掉 user
  偏移后的 appid**（`uid % KSU_PER_USER_RANGE`），所以一条记录对所有 user 生效。
- 持久化：ksud 写 `/data/adb/ksu/.dynamic_managers`，二进制布局就是
  `uapi/manager.h` 的字段顺序：
  ```c
  struct dynamic_manager_state {   /* 与 uapi/manager.h 里的定义一致 */
      __u32 magic;    /* 0x4d534b44 ("DMKS") */
      __u32 version;  /* 1 */
      __u32 enabled;
      __u32 count;
      struct ksu_manager_entry entries[16];
  };
  ```
  内核在 `on_post_fs_data()`（`drivers/kernelsu/runtime/boot_event.c`，
  `ksu_load_allow_list()` 之后）把它读回来 —— 这时 `/data` 已挂载；`core/init.c`
  里不做，因为 `module_init` 跑得比 `/data` 早。magic/version/count/enabled 或
  任何一条 entry 不合法就整体丢弃（enabled=false、count=0）。
- `KSU_EXTENSION_IO` 的载荷是 `struct ksu_manager_cmd`，
  `operation` 取 `GET / ADD / REMOVE / SET_ENABLED / CLEAR`；`GET` 回填
  `enabled/count/entries[]`。`KSU_EXTENSION_GET`/`SET` 只暴露 `enabled`
  （`value` = 0/1），和文件里的 `enabled` 是同一个字段。
- ADD 时校验 `cert_size ∈ [1,1024]`、包名（首字符字母，之后
  `[A-Za-z0-9._]`，长度 <128）、hash（64 位十六进制）、`uid != KSU_INVALID_APPID`；
  签名核对走 `ksu_check_apk_signature()`（`manager/apk_sign.c` 里对
  `check_v2_signature()` 的薄封装，0009 的静态表不受影响）。
- **授权语义（与上游 c60f21b 逐字一致）**：`is_manager()` / `is_uid_manager()`
  现在走 `ksu_manager_uid_authorized()`，即「`ksu_manager_appid` 命中」**或**
  「`enabled` 且该 appid 在动态表里」。注意上游这一版**按 uid 认**：
  `ksu_dynamic_manager_package_authorized()`（要求过 `verified` 位）以及
  `verify_apk()/match()/uid_for_package()/package_registered()/reset_verification()`
  这组辅助函数在上游**没有任何调用者**，ksud 也不在写入前验签（它只从
  `packages.list` 查 uid，hash 由操作者填）。本仓库保持同样的语义，**没有私自
  增加调用点** —— 也就是说：信任边界是「谁能下发命令」（`KSU_IOCTL_EXTENSION`
  的 `perm_check = manager_or_root`，即 root 或已加冕的管理器）加上文件系统
  权限（`/data/adb/ksu/`）。
- 真实使用前提：管理器必须是 SukiSU-Nova 3.0.0 这一代（它才会用 extension
  通道下发并写上面那个文件）；老管理器不会碰这个通道，内核侧就是
  「enabled=false、表为空」，行为与 0010 之前完全一致。
- `CONFIG_KSU_DISABLE_MANAGER=y` 时整个 handler 不编译、不注册（`io` 直接
  `-EOPNOTSUPP`），和树里其它 manager 代码一致。
- 风险：这是**权限相关**的扩展。写进一条记录的（uid 或已验签的包）就能拿到
  管理器身份，所以「谁能写 `/data/adb/ksu/.dynamic_managers`」等于「谁能提权到
  管理器」；出厂/CI 产物里 `enabled=false`、表为空，需要显式开启。

## 如何新增一个扩展

以 `cpu_spoof`（0011 就是这么加的）为例，三步，**不用改 ABI、不用改
`ksu_extension_ioctl()`**：

1. 新建 `drivers/kernelsu/extension/cpu_spoof.c`，导出一个
   `const struct ksu_extension_handler`：

   ```c
   static int cpu_spoof_io(u32 id, void __user *arg) { /* ... */ return 0; }

   const struct ksu_extension_handler ksu_extension_cpu_spoof_handler = {
       .extension_id = KSU_EXTENSION_CPU_SPOOF,
       .name = "cpu_spoof",
       .caps = 0,
       .min_api_version = 0,
       .ops = NULL,
       .io_handler = cpu_spoof_io,
       .wipe = NULL,
   };
   ```

2. 在 `extension/extension.c` 的 `ksu_extension_register_all()` 里加一行：

   ```c
   ret = ksu_register_extension_handler(&ksu_extension_cpu_spoof_handler);
   ```

3. 在 `drivers/kernelsu/Kbuild` 里加 `kernelsu-objs += extension/cpu_spoof.o`。

id 已经在 `drivers/uapi/extension.h` 的 `enum ksu_extension_id` 里留好
（`CPU_SPOOF=1`、`DYNAMIC_MANAGER=3`），不需要移动任何已有 id。

> 注意：`STICKY`/`PERSIST` 的 handler 必须有 `ops->set`，否则注册会被拒绝
> （`-EINVAL`）；`dynamic_manager` 要 PERSIST 就必须自己实现持久化。

## 与上游 SukiSU-Nova 的差异

| 项 | 上游 | 本补丁 | 原因 |
|---|---|---|---|
| 未注册 id 的 `GET` | `return 0` + `caps/value=0` | `-EOPNOTSUPP` | 与 0008 的既有行为、任务验收口径一致；`ENUM` 语义相同 |
| `force_extension=` 内核参数 / `apply_forced` / `desc.forced` | 有 | 无（`forced` 恒 0） | 本树不需要「强制启用」调试开关 |
| `cpu_spoof` / `dynamic_manager` | 已注册 | 0011 注册，C 实体与上游逐行对齐 | 上游把 handler 定义写在 `extension.c` 里，本树沿用 0010 的「一个 handler 一个文件」布局 |
| `umount_paths` 的 ADD/DEL/WIPE | 自己再实现一遍 | 不实现，走旧 ioctl | 避免两个写者写 `mount_list` |
| `umount_paths` 的 LIST 缓冲 | 按自己算的 offset 拷贝，不看 `buf_size`（**越界**） | 按 `buf_size` 分配、只写完整行、显式 NUL、截断 | 安全 |
| `susfs` | 只有 get | 相同 | — |
| `KPM` 的 GET | 调 bridge 探针（`SUKISU_KPM_PROBE`） | 不探针，恒「支持」 | 保持 0008 行为，KPM 是否可用由 `do_kpm` 的返回值表达 |
| `KSU_VERSION_FULL` | `v<ver>-<sha>@<branch>` | `v<ver>-unknown@unknown`（可覆盖） | 本树 CI 无 git 元数据 |

## 验证

全部在**厂商树真实源码**上做，不是「应该能应用」。源码：

```bash
git clone --filter=blob:none --depth=1 --no-checkout \
    --branch lineage-23.2 \
    https://github.com/3aTup0k/android_kernel_qcom_sm8750.git artifacts/recon/vendor-src
git -C artifacts/recon/vendor-src sparse-checkout set drivers kernel include security fs mm
git -C artifacts/recon/vendor-src -c core.protectNTFS=false checkout lineage-23.2
```

（Windows 上 `drivers/.../aux.c` 这类名字要 `core.protectNTFS=false`；
`include/uapi/linux/netfilter/*` 有 8 个大小写碰撞文件，`core.ignorecase=true`
下永远显示 ` M`，属 git 的已知噪声，与本补丁无关。）

### 1. `git apply` 顺序应用（0008 → 0009 → 0010）

```bash
$ git apply --check --verbose .../0008-kernelsu-kpm-extension-and-uapi6.patch
  ... (16 个文件) ...
  exit 0
$ git apply --verbose .../0008-...patch
  Applied patch drivers/kernelsu/Kbuild cleanly.
  ...
  warning: 1 line adds whitespace errors.
  exit 0
$ git apply --verbose .../0009-kernelsu-manager-signature-fallback.patch
  Applied patch drivers/kernelsu/Kbuild cleanly.
  Applied patch drivers/kernelsu/manager/throne_tracker.c cleanly.
  exit 0
$ git apply --check --verbose .../0010-kernelsu-extension-handlers.patch
  Checking patch drivers/kernelsu/Kbuild...
  ... (14 个文件) ...
  exit 0
$ git apply --whitespace=error .../0010-...patch
  exit 0                      # 无空白错误、无 offset、无 fuzz
$ git apply --verbose .../0010-...patch
  Applied patch drivers/kernelsu/Kbuild cleanly.
  Applied patch drivers/kernelsu/core/init.c cleanly.
  Applied patch drivers/kernelsu/extension/extension.c cleanly.
  Applied patch drivers/kernelsu/extension/extension.h cleanly.
  Applied patch drivers/kernelsu/extension/susfs_extension.c cleanly.
  Applied patch drivers/kernelsu/extension/susfs_extension.h cleanly.
  Applied patch drivers/kernelsu/extension/umount_paths.c cleanly.
  Applied patch drivers/kernelsu/extension/umount_paths.h cleanly.
  Applied patch drivers/kernelsu/extension/version_spoof.c cleanly.
  Applied patch drivers/kernelsu/extension/version_spoof.h cleanly.
  Applied patch drivers/kernelsu/include/ksu.h cleanly.
  Applied patch drivers/kernelsu/supercall/dispatch.c cleanly.
  Applied patch drivers/uapi/extension.h cleanly.
  Applied patch drivers/uapi/supercall.h cleanly.
  exit 0
```

`git apply` 应用后的 `drivers/` 与本地开发树 **逐字节相同**
（`git diff --cached --quiet <dev-commit> -- drivers/kernelsu drivers/uapi` → exit 0），
反向也能干净回退（`git apply -R --check 0010-...patch` → exit 0）。

上面这串是在**从干净 clone 重新开始**的树里跑的最终一轮（`git reset --hard`
到厂商树 HEAD + `git clean -fdq drivers/`，确认 `git status` 里 `drivers/` 无残留，
再依次 0008 → 0009 → 0010）：

```bash
$ git apply --check --verbose 0008-...patch        → exit 0
$ git apply 0008-...patch                          → exit 0（唯一提示：1 line adds whitespace errors，是 0008 自身的空行，与本补丁无关）
$ git apply --check 0009-...patch                  → exit 0
$ git apply 0009-...patch                          → exit 0
$ git apply --check --whitespace=error 0010-...patch → exit 0
$ git apply --verbose 0010-...patch                → exit 0，14 个文件全部 "Applied patch ... cleanly."
```

即 **0010 本身零空白错误、零 offset、零 fuzz**。

### 2. `patch -p1 -F 3`（与 `scripts/20_apply_sukisu_susfs.sh` 一致）

```bash
$ patch -p1 --dry-run -F 3 < 0008-...patch   → exit 0，无 offset/fuzz
$ patch -p1 --no-backup-if-mismatch -F 3 < 0008-...patch   → exit 0
$ patch -p1 --dry-run -F 3 < 0009-...patch   → exit 0，无 offset/fuzz
$ patch -p1 --no-backup-if-mismatch -F 3 < 0009-...patch   → exit 0
$ patch -p1 --dry-run -F 3 < 0010-...patch   → exit 0，无 offset/fuzz
$ patch -p1 --no-backup-if-mismatch -F 3 < 0010-...patch   → exit 0
```

> 注意：本机（Windows/MSYS）的 `patch` 是 WinuxCmd 1.2.1，不会自动创建
> `drivers/kernelsu/extension/`、`drivers/kernelsu/kpm/` 这两个**新目录**，
> 会报 `cannot write to file ...`；先在树里 `mkdir -p` 这两个目录即可
> （Linux 上的 GNU patch 会自己创建，CI 不需要这一步）。这是工具差异，
> 不是补丁问题。

最后一轮同样是从干净树（`git reset --hard <厂商 HEAD>` + `git clean -fdq drivers/`）
开始，0008/0009/0010 依次 dry-run + apply，**每一步都 exit 0，输出里没有
`offset` / `fuzz` / `FAILED` / `Reversed` 任何一行**；三支补丁全部应用后
`drivers/kernelsu` + `drivers/uapi` 与开发树逐字节相同。

### 3. 顺序应用 0008 → 0009 → 0010 → 0011（0011 加入后重跑）

0011 加入后又从同样的干净树（厂商 `base`）重放了整串，用的是 CI 里那条
`patch -p1 -F 3`：

```bash
$ patch -p1 --dry-run -F 3 < 0008-...patch   → exit 0，无 offset/fuzz
$ patch -p1 --no-backup-if-mismatch -F 3 < 0008-...patch   → exit 0
$ 0009 → exit 0；0010 → exit 0；0011 → exit 0（都没有 offset / fuzz / FAILED）
```

四支补丁全部应用后，`drivers/kernelsu` 与 `drivers/uapi` 和开发树
**逐字节相同**（`diff -r` 无输出）；0011 也能干净反向回退
（`patch -p1 -R --dry-run -F 3 < 0011-...patch` → exit 0）。

### 4. 用到的厂商符号（逐个 `rg` 确认存在）

| 符号 | 位置（厂商树） |
|---|---|
| `int do_kpm(void __user *)` | `drivers/kernelsu/kpm/kpm.h:17`，定义在 `kpm/kpm.c:178` |
| `struct list_head mount_list` | `drivers/kernelsu/supercall/dispatch.c:737` |
| `DECLARE_RWSEM(mount_list_lock)` | `drivers/kernelsu/supercall/dispatch.c:738` |
| `struct mount_entry` | `drivers/kernelsu/feature/kernel_umount.h:15` |
| `struct ksu_add_try_umount_cmd` | `drivers/uapi/supercall.h:153` |
| `struct ksu_get_info_cmd` / `ksu_get_info_legacy_cmd` | `drivers/uapi/supercall.h`（0008 前后都在） |
| `KERNEL_SU_UAPI_VERSION` | `drivers/uapi/supercall.h:13`（0008 改成 6） |
| `KSU_FEATURE_FLAG_SUPPORTED` | `drivers/uapi/supercall.h:124` |
| `KSU_VERSION` | `drivers/kernelsu/Kbuild` 的 ccflag |
| `KERNEL_SU_VERSION` | `drivers/kernelsu/include/ksu.h` |
| `always_allow` / `struct ksu_ioctl_cmd_map` | `supercall/perm.c:22` / `supercall/supercall.h:13` |

内核通用符号：`kvmalloc`/`kvfree`（`include/linux/slab.h:736,766`）、
`strscpy`/`memchr`/`scnprintf`、`copy_to_user`/`copy_from_user`、
`u64_to_user_ptr`（`include/linux/uaccess.h`）。

0011 另外依赖这些（源码里确认存在；**能不能被 kallsyms 解析是运行时属性**，
解析不到时 handler 会在 `dmesg` 里点名并返回 `-ENXIO`）：

| 符号 | 位置（厂商树） |
|---|---|
| `struct cpuinfo_arm64` / `reg_midr` | `arch/arm64/include/asm/cpu.h` |
| `cpu_data`（per-CPU） | `arch/arm64/kernel/cpuinfo.c` |
| `loops_per_jiffy` | `init/calibrate.c` |
| `elf_hwcap` | `arch/arm64/kernel/cpufeature.c:96`（`DECLARE_BITMAP(elf_hwcap, MAX_CPU_FEATURES)`） |
| `system_cpucaps` | `arch/arm64/kernel/cpufeature.c:108` |
| `vdso_data` | `arch/arm64/kernel/vdso.c:76`（`struct vdso_data *`） |
| `vdso_default` | `drivers/clocksource/arm_arch_timer.c:91`（`static`，靠 `CONFIG_KALLSYMS_ALL` 可见） |
| `curr_clocksource` | `drivers/clocksource/clocksource.c` |
| `find_kernel_symbol_exact` | `drivers/kernelsu/infra/symbol_resolver.c`（0008 引入） |
| `check_v2_signature` | `drivers/kernelsu/manager/apk_sign.c`（0009 之后） |
| `track_throne` | `drivers/kernelsu/manager/throne_tracker.h` |
| `ksu_manager_appid` / `KSU_PER_USER_RANGE` / `KSU_INVALID_APPID` | `manager/throne_tracker.c:21` / `manager/manager_identity.h` |

### 5. 代码自查（无泄漏 / 无锁问题 / 无越界）

- **内存**：只有 `umount_paths` 的 LIST 路径有分配（`kvmalloc`），所有返回
  分支都会 `kvfree`；其余 handler 无分配。
- **锁**：`extension_mutex` 只在 `extension.c` 里出现；handler 内部再取的锁
  （`mount_list_lock` 读锁、`version_spoof_lock`）没有任何反向获取路径，
  无 ABBA 死锁。遍历 `mount_list` 全程持读锁，与
  `feature/kernel_umount.c:92` 的用法一致。
- **`copy_to_user` 边界**：
  - `ENUM`：只拷贝 `sizeof(struct ksu_extension_desc)`；
  - `cmd`：只拷贝 `sizeof(struct ksu_extension_cmd)`；
  - `umount LIST`：`buf_size` 上限 1 MiB，只写完整行 + 末尾 NUL，
    拷贝长度 `len + 1 <= buf_size`；
  - `version_spoof`：只拷贝 `sizeof(struct ksu_version_spoof_cmd)`。
- **引用计数**：没有 `get_task_struct`/`kref` 之类的引用操作。
- **0011 的分配**：只有 `dynamic_manager` 的 IO 路径 `kzalloc(sizeof(struct
  ksu_manager_cmd))`，`out:` 分支统一 `kfree`；`load()` 里 `kzalloc` 的 state
  与 `filp_open()` 的 file 在所有返回分支都释放（`IS_ERR` 也判断）。
- **0011 的锁**：`dynamic_manager_lock`（rwlock）在内核侧只保护「内存里的表 +
  enabled」，文件读写走 `dynamic_manager_update_lock`（mutex）；顺序恒为
  「先 mutex 后 rwlock」，不存在反向路径。`cpu_spoof` 不加锁：它只写 per-CPU
  数据和几个全局标量（与上游一致，管理器一次下发一路改）。
- **0011 的用户态边界**：`copy_from_user`/`copy_to_user` 都是
  `sizeof(struct ksu_manager_cmd)` / `sizeof(struct ksu_set_spoof_cpu_cmd)`
  的定长对象，没有按用户给的 offset/长度拷贝。

## 已知风险（只能在 CI / 真机上验证的部分）

1. **真正编译一遍**：补丁在厂商树上 `git apply` / `patch` 全绿，但没有在
   本机跑 `make`（Windows + 没有内核工具链/生成头文件）。C 语法与符号已逐行
   核对，真正的编译验证交给 CI（`kernel_source=vendor`）。
2. **`cpu_spoof` 依赖 `CONFIG_KALLSYMS_ALL=y`**：数据符号（`cpu_data`、
   `elf_hwcap`、`vdso_data`、`vdso_default` …）只有开了它才在 kallsyms 里。
   厂商 `gki_defconfig` 是 `y`，但如果 CI 的 `.config` 合并把这一项关掉，
   handler 会一直返回 `-ENXIO`（`dmesg` 里能看到具体是哪个符号没解析到），
   表现为「管理器显示 support、但是改不动」。
3. **`cpu_spoof` 改了全局 per-CPU 身份**：伪装成差异大的 SoC 之后，用户态
   （bionic 的 HWCAP 分支、perfmgr、hwcomposer）会走没测过的代码路径，可能
   掉性能或异常；这是上游把「改不改」交给管理器显式下发的原因，本仓库保持
   同语义（开机不自动改）。
4. **`dynamic_manager` 是权限相关的口子**：写进表里的 appid 会被当成管理器
   （与上游一致，按 uid 认，`verify_apk` 系列辅助函数上游这一版没有调用者）。
   `KSU_IOCTL_EXTENSION` 的权限是 `manager_or_root`，所以能下发的只有 root 或
   已加冕的管理器；但 `/data/adb/ksu/.dynamic_managers` 本身的文件权限同样
   重要，出厂/CI 产物默认 `enabled=false`、表为空。
2. **`drivers/kernelsu/include/uapi` 是 symlink**：Linux 克隆上是
   `../../uapi`，所以 `#include "uapi/..."` 解析到 `drivers/uapi/`；
   Windows 克隆上它退化成文本文件（不影响补丁本身，只影响本机编译）。
3. **管理器 UI 行为**：`kernel-suki` 页面里 6 个扩展是否都显示「已支持」、
   version_spoof 改写的版本号管理器是否接受、cpu_spoof / dynamic_manager 的
   面板能否正常下发，只能在真机上看。
5. **KPM**：`KPM` handler 的 GET 仍然恒「支持」，实际调用依旧依赖设备上有
   KernelPatch（KP），没有 KP 时 `do_kpm` 返回 `-EOPNOTSUPP` —— 这是上游
   设计，不是本补丁的缺陷，见下一节。
6. **`KSU_VERSION_FULL` 取值**：默认 `v32680-unknown@unknown`（CI 无 git），
   管理器若对版本串格式做严格解析，可能只显示不支持；可在 CI 里显式传
   `KSU_VERSION_FULL`。

## KPM 真可用的路径（评估结论）

extension 层已经全通：ABI/ENUM/GET/IO 都能到达 `do_kpm()`，KPM 的 id 0、
caps、`KSU_IOCTL_KPM` 旧通道都在。**卡点在 `do_kpm()` 末尾那道 KernelPatch
桥**：

```c
fn = find_kernel_symbol_exact("__arm64_sys_truncate");
...
if (!fn || fn(&regs) != SUKISU_KPM_ABI_VERSION)   /* ABI 2 */
    return -EOPNOTSUPP;
```

KernelPatch（KP）是一个**独立的内核 patching 框架**：它自带 arm64 指令改写、
内存 patch、自己的 syscall 入口和 superkey，并把 `__arm64_sys_truncate` 换成
自己的 handler 来转接 KPM 的调用。设备上没有 KP，所以桥探测失败，`.kpm` 的
加载/卸载做不了 —— 这是**上游的设计**（上游 `kpm/bridge.h` 开头写着
"Kernel-only ABI v2, mirrored in KernelPatch patch/sukisu/supercall.h"），
不是本仓库移植的缺陷。

三条路：

| 路径 | 工作量 | 风险 | 结论 |
|---|---|---|---|
| **A. 引入 KernelPatch** | XL：把 KP 本体（patch 引擎 + arm64 指令改写 + hook + superkey）适配到 6.6.144，再和本树已有的 syscall hook（`hook/arm64/syscall_hook.c`）、SUSFS 的 hook 共存 | 三者抢同一批 syscall；KP 是按内核版本逐版适配的，6.6.144 上要真机反复调；出问题就是开机不起来 | **不做**，属于独立立项，不是「加一个补丁」 |
| **B. 自研等价加载器** | XL：等于重写 KP 的 patch 引擎（ELF 解析 + 重定位 + 指令改写 + 与 KSU hook 的冲突处理） | 稳定性/安全性都要自己扛，且上游 `.kpm` 格式是按 KP 的 ABI 编的，要严格对齐 | **不做** |
| **C. 保持现状（本次采用）** | 0 | 管理器 KPM 页面显示「支持」，但操作返回 `-EOPNOTSUPP` | 通道打通 + 语义诚实：能不能干活由返回值表达 |

也就是说，本仓库对 KPM 的能力边界是：**管理器能看见 KPM、能发命令、内核
能收到并如实拒绝**；要真正加载 `.kpm`，唯一现实路径是 A，并且需要单独立项
（把 KP 按 6.6.144 适配，再解决它和 KSU/SUSFS hook 的共存）。

## 剩余工作

- 真机验收（由 Lead 决定何时刷机）：6 个扩展是否全部显示「已支持」、
  `cpu_spoof` 下发后 `/proc/cpuinfo` 的 CPU implementer/part 是否变化、
  `dynamic_manager` 开启并把一个自签管理器加进表之后它能否拿到管理器身份。
- 如果以后要真 KPM：按上一节路径 A 单独立项。
