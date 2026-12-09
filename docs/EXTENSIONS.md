# KernelSU 扩展功能（Extension）框架与 handler

> 结论先行：厂商树自带的 KernelSU 只有一张**一个条目**的静态表（只有 KPM），
> 管理器（SukiSU-Nova 3.0.0）枚举这张表，所以整页扩展功能都显示「不支持」。
> `patches/vendor/0010-kernelsu-extension-handlers.patch` 把这张表换成
> SukiSU-Nova 的**注册表**，并注册了三个树里能兑现的 handler：
> **susfs**、**umount_paths**、**version_spoof**。cpu_spoof 与
> dynamic_manager 本次**不注册**，但框架保证以后只需加一行注册。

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
`name`（`KPM` / `susfs` / `umount_paths` / `version_spoof`），`forced` 恒为 0。

## 支持矩阵

| id | 名字 | caps | GET | SET | IO | WIPE | 本补丁 |
|---|---|---|---|---|---|---|---|
| 0 | `KPM` | 0 | ✅（就绪） | ❌ `-EOPNOTSUPP` | ✅ `do_kpm`（0008） | ❌ | 保持 0008 行为 |
| 1 | `cpu_spoof` | — | — | — | — | — | ❌ **未注册**（后续补丁） |
| 2 | `umount_paths` | 0 | ✅（`value=0`） | ❌ | ✅ 仅 `LIST` | ❌ | ✅ |
| 3 | `dynamic_manager` | — | — | — | — | — | ❌ **未注册**（后续补丁） |
| 4 | `susfs` | `REBOOT` | ✅（`value=0`） | ❌ | ❌ | ❌ | ✅ 存根 |
| 5 | `version_spoof` | 0 | ✅（`value=0`） | ❌ | ✅ `GET/SET/RESET` | ✅ | ✅ |

未注册的 id（1、3）对任何操作都返回 `-EOPNOTSUPP`，`ENUM` 不会列出它们 ——
这正是上游语义。管理器因此看到「4 个扩展（无 KPM 时 3 个）」，而不是
「全部不支持」。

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

## 如何新增一个扩展

以 `cpu_spoof` 为例，三步，**不用改 ABI、不用改 `ksu_extension_ioctl()`**：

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
| `cpu_spoof` / `dynamic_manager` | 已注册 | 未注册 | 两者都需要扩展层之外的工作，见下节 |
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

### 3. 用到的厂商符号（逐个 `rg` 确认存在）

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

### 4. 代码自查（无泄漏 / 无锁问题 / 无越界）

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

## 已知风险（只能在 CI / 真机上验证的部分）

1. **真正编译一遍**：本补丁在厂商树上 `git apply` / `patch` 全绿，但没有在
   本机跑 `make`（Windows + 没有内核工具链/生成头文件）。C 语法与符号已逐行
   核对，真正的编译验证要交给 CI（`kernel_source=vendor`）。
2. **`drivers/kernelsu/include/uapi` 是 symlink**：Linux 克隆上是
   `../../uapi`，所以 `#include "uapi/..."` 解析到 `drivers/uapi/`；
   Windows 克隆上它退化成文本文件（不影响补丁本身，只影响本机编译）。
3. **管理器 UI 行为**：`kernel-suki` 页面里 susfs/umount/version_spoof 三个
   扩展是否如预期显示「已支持」、version_spoof 改写的版本号管理器是否接受，
   只能在真机上看。
4. **KPM**：`KPM` handler 的 GET 仍然恒「支持」，实际调用依旧依赖设备上有
   KernelPatch（KP），没有 KP 时 `do_kpm` 返回 `-EOPNOTSUPP` —— 这是上游
   设计，不是本补丁的缺陷。
5. **`KSU_VERSION_FULL` 取值**：默认 `v32680-unknown@unknown`（CI 无 git），
   管理器若对版本串格式做严格解析，可能只显示不支持；可在 CI 里显式传
   `KSU_VERSION_FULL`。

## 下一步

### dynamic_manager（id 3）

- 需要 `STICKY | PERSIST`：`ops->set` 写状态，重启后要能读回来
  （上游用 `pkg_observer`/文件持久化，本树没有对应基础设施）；
- 风险：持久化路径、selinux 策略、与管理器加冕的先后顺序；
- 建议单独补丁 + 单独的 `CONFIG_` 开关，默认关。

### cpu_spoof（id 1）

- 只需要 `io_handler`：per-UID 的 cpufreq/sched 伪装，需要在
  `setuid` hook（`hook/setuid_hook.c`）与调度器之间插一层；
- 风险：与厂商 `perfmgr`/`cpufreq` 驱动抢控制权，可能触发频率锁；
- 建议先做「只读状态/空实现」的 handler（管理器不再显示不支持），
  真正生效的逻辑再单独补丁。

两者都不需要改 `drivers/uapi/extension.h` 的 id，也不需要改
`ksu_extension_ioctl()` —— 这正是本补丁把静态表换成注册表的目的。
