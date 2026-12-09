# KernelPatch 以 LKM 方式接入（M1：构建级）

> 一句话：静态 patch 路线（`scripts/15_build_kernelpatch.sh`）把 KP 打进
> `Image`，刷坏了要救砖；**LKM 路线**把 KernelPatch 编成 `kernelpatch.ko`，
> 由内核自己的 kbuild 在同一个树、同一份 `.config`、同一个编译器下产出，
> vermagic 天生一致，失败模式从「开不了机」降级为「`insmod` 失败」。
>
> 本文只描述 **LKM 路线**。静态 patch 的移植细节（KPM 前端、extension ioctl、
> UAPI 6）在 [docs/KPM.md](KPM.md)，那条路线保留为 fallback。

## 1. 为什么 LKM 优于静态 patch

| | 静态 patch（`scripts/15_build_kernelpatch.sh`） | LKM（本文件，`scripts/65_build_kp_lkm.sh`） |
|---|---|---|
| 产物 | 改写后的 `Image` + `Image.kp-original` | 独立的 `kernelpatch.ko` |
| 生效方式 | 随 `boot.img` 刷入 | 用户空间 `insmod` |
| 失败模式 | 引导失败 / 软砖，需要 fastboot 救 | `insmod` 返回 `-EINVAL`/`-ENOENT`，内核照常启动 |
| 回滚 | 重新刷回原 boot 镜像 | `rmmod` 或重启（不加载就没有） |
| vermagic | 与 Image 天然一致 | 必须与 Image 一致：本脚本用**同一次构建**的 `$KDIR`/`$KOUT`/clang 编，因此一致 |
| 内核侧改动 | 需要打 `kpimg` + 修 `Image` 的机器码 | 内核源码零改动（见第 4 节唯一的一处适配） |
| 迭代速度 | 每次都要重新打包刷机 | 只换 `.ko`，不刷 `boot` |
| 与 KMI / OEM 模块 | 不动 KMI，但 `Image` 结构变了 | 不动 KMI、不动 `Image` |

KP 的 `lkm/` 是上游维护的 out-of-tree 形态，里面就是完整实现，不是缩水版：
KPM loader（`lkm/kpm/`）、inline hook 引擎（`lkm/hook/`，直接 `#include`
`kernel/base/hook.c`，所以 `hook_wrap`/`hook_install` 都在 `.ko` 里）、
基于 `offsetof()` 的 `task_struct`/`pt_regs` 偏移、supercall（`sys_call_table[45]`
的 APatch 协议）。也就是说静态 patch 能做的事，LKM 形态一件不少。

## 2. 上游与 pin

- 仓库：`https://github.com/bmax121/KernelPatch.git`
- pin：`48c21d793958d9f026c85ef815283718fc5cacdd`（KP main，含完整 `lkm/`）
- 脚本**校验** pin：clone 后 `git rev-parse HEAD` 不是这个 sha 就直接 `die`；
  如果 main 已经往前走，用 `git fetch --depth=1 origin <sha>` + `checkout --detach`
  拿到 pin 再校验。换 pin 必须同时改脚本里的常量，避免「今天编出来的 ko 和
  昨天不是同一个 KP」。
- 只编 `lkm/`：不编 `kpimg`、不跑 `kptools`，也不要 host 端的 patch 工具。

## 3. 怎么编（`scripts/65_build_kp_lkm.sh`）

CI 里的调用顺序是：`60_build.sh`（编 `Image`）→ `70_verify.sh` → `72_check_vendor_symbols.sh`
→ **`65_build_kp_lkm.sh`** → `80_package.sh`。放在内核之后是必须的：脚本要用
`$KOUT/.config`、`$KOUT/include/config/kernel.release` 和 `$KOUT/Module.symvers`
（后者由 `60_build.sh` 的 `make modules` 产出；缺失时脚本会自己补一次
`make modules`）。

编译器参数照抄 `60_build.sh`，不猜：

```sh
export PATH="${CLANG_DIR}/bin:${PATH}"
export LIBCLANG_PATH="${CLANG_DIR}/lib"
export ARCH=arm64 LLVM=1 LLVM_IAS=1 CROSS_COMPILE=aarch64-linux-gnu-
export KBUILD_BUILD_TIMESTAMP KBUILD_BUILD_USER KBUILD_BUILD_HOST
```

**直接驱动 kbuild，而不是 `make -C $KP_SRC/lkm`**：上游 `lkm/Makefile` 里是

```make
all:
	$(MAKE) -C $(KDIR) M=$(ODIR) src=$(MDIR) modules
```

没有 `O=`。本仓库的内核是 **out-of-tree** 构建（`make -C $KDIR O=$WORK/out`），
少了 `O=` 就会去读一棵没配置的源码树。所以脚本等价地调：

```sh
make -C "${KDIR}" O="${KOUT}" ARCH=arm64 LLVM=1 LLVM_IAS=1 \
     M="${KP_SRC}/lkm" src="${KP_SRC}/lkm" CONFIG_KP_LKM=m -j"${BUILD_JOBS}" modules
```

`src=` 保证 `lkm/Kbuild` 里的相对 include（`../kernel/include` 等）能解析；
`CONFIG_KP_LKM=m` 选中 `lkm/Kbuild` 里唯一的 `kernelpatch.o` 对象列表。
`lkm/Kbuild` 里那些 per-object 的 `-fno-sanitize=cfi -mbranch-protection=bti`
原样生效：hook 引擎要直接调 KPM 回调和重定位后的内核代码，不能让 CFI 插桩。

编完还会（对应上游 `lkm/Makefile` 的收尾）用 `llvm-objcopy` 去掉
`.altinstructions` / `.rela.altinstructions`：模块里的 alternatives 用的是内核
的 cpufeature 编号，被当成无条件回调执行时会在模块代码还没可执行时跳进去。
脚本断言这两个 section 确实没了。

**对 clone 出来的 KernelPatch 打两个本地补丁**，顺序固定：

1. `patches/kernelpatch-lkm/sukisu_shim.patch` —— M2 的 SukiSU supercall 桥；
2. `patches/kernelpatch-lkm/0002-kpm-only-init.patch` —— M2.1 的 KPM-only 初始化
   （见第 10 节）。

第 2 个不是可选项。上游 `lkm/core/init.c` 的入口除了 KPM loader 之外，还会把
APatch 的 supercall 装到 `sys_call_table[45]`、把 `__NR_execve` 换成自己的
sucompat 处理器（把 `su` 重定向到 `/system/bin/kp`）、扫 `/data` 找 APatch 管理器、
hook `security_inode_rename`。在**内置 SukiSU** 的设备上这些钩子只会打架：真机
insmod 后 `su -c id` 立刻变成 `uid=2000(shell)`、`ksud` 不可达，
`rmmod` 也没权限，只能重启恢复。

## 4. 本仓库的适配：四个未导出的符号

`lkm/` 是按 **Android GKI（ACK）** 的导出面写的：ACK 为厂商模块导出了一大批内核
内部符号，`lkm/` 就直接调用它们（不是运行时 `kallsyms_lookup_name` 解析，是
**链接期**引用）。本仓库用的厂商树（`3aTup0k/android_kernel_qcom_sm8750 @
lineage-23.2`）导出面比 ACK 小，缺这四个：

| 符号 | 定义位置 | 谁在用 | 厂商树导出？ |
|---|---|---|---|
| `kallsyms_lookup_name` | `kernel/kallsyms.c:271` | `lkm/infra/symbol_resolver.c` 等全部符号解析 | ❌（只导出 `sprint_symbol*`） |
| `__set_fixmap` | `arch/arm64/mm/fixmap.c:113` | `lkm/infra/patch_memory.c` 的 rodata poke | ❌ |
| `copy_to_kernel_nofault` | `mm/maccess.c:58` | `patch_memory.c`、`lkm/kpm/module.c` | ❌ |
| `find_get_task_by_vpid` | `kernel/pid.c:473` | `lkm/supercall/accctl.c` | ❌ |

后果分两级：modpost 直接 `ERROR: modpost: "__set_fixmap" ... undefined!` 让链接
失败；就算强行放过去，`insmod` 也会 `Unknown symbol ...`。（CI 第一次跑就是
modpost 挂了，报的正是后三个 —— `kallsyms_lookup_name` 已经由下面这个补丁解决。）

两条路可选：

1. 给内核加 `EXPORT_SYMBOL_GPL(...)`（ACK 自己就是这么干的）。
   **但那要改内核 C 代码、还要扩大导出的 KMI 面**，而本路线的卖点就是「内核
   零改动、不动 KMI」，所以没有采用。
2. 在本仓库侧给 KP 打个构建期补丁：
   `patches/kernelpatch/0001-vendor-symbol-compat.patch`（新增两个文件 + 改
   `lkm/Kbuild` 三行）。**采用这条。**

补丁做的事：

- **`lkm/infra/kallsyms_compat.c`**：模块内**定义**
  `unsigned long kallsyms_lookup_name(const char *name)`。模块里的所有引用都
  解析到这个定义；定义内部用 `register_kprobe()`（`EXPORT_SYMBOL_GPL`，本树有
  导出，`CONFIG_KPROBES=y`）按名字探测 `kallsyms_lookup_name` 自己的地址，拿到
  真实函数后立刻 `unregister_kprobe()`，之后每次调用转发过去。
- **`lkm/infra/export_compat.c`**：三个同名转发函数
  （`__set_fixmap` / `copy_to_kernel_nofault` / `find_get_task_by_vpid`），函数
  原型从内核头文件里抄（`<asm/fixmap.h>`、`<linux/uaccess.h>`、`<linux/sched.h>`），
  编译器会校验一致性；真实地址同样在首次调用时经 `kallsyms_lookup_name` 解析并
  缓存。

**kCFI 安全**：内核开了 `CONFIG_CFI_CLANG=y`，所以转发调用不能触发类型哈希
检查。两个措施：一是转发用的函数指针类型与内核原型完全一致（不一致的话编译期
就报 conflicting types，而不是等到运行时 panic）；二是 `export_compat.o` 用
`-fno-sanitize=cfi` 编译（和上游给 `secpass.o`、`hook_engine.o` 的处理同理），
间接调用点不生成 kCFI 检查。

**脚本按需打补丁**：遍历 `$KOUT/Module.symvers`，四个符号里缺哪个记哪个；
有缺才 `git apply`，并断言 `CONFIG_KPROBES=y`、补丁确实改到了 `lkm/Kbuild`、
`nm` 里每个补上的符号都是**已定义**符号（`T`/`t`，不是 `U`）。换回 ACK 树
（四个都导出）时**不会**打补丁，走原生链接。构建元数据里记一行
`symbol compat:`。

这也是给上游的一个 issue 素材：「非 GKI 的厂商树导出面不同，`lkm/` 需要一条
非导出回退路径」。

## 5. CI 用法

`.github/workflows/Build_Kernel.yml` 新增 `workflow_dispatch` 输入：

```yaml
use_kpm_lkm:  # boolean, 默认 false
  description: "Also build KernelPatch as a loadable module (kernelpatch.ko) ..."
```

只有 `use_kpm=true` 才有意义（KPM 前端要在内核里，`use_kpm=false` 时编出来的
ko 没有对接的调用者），所以 step 的条件是：

```yaml
if: ${{ !inputs.plain && inputs.use_kpm && inputs.use_kpm_lkm }}
```

产物是**独立 artifact**，不与 `boot.img` 混在一起：

| artifact | 内容 |
|---|---|
| `Mi15-Dada-<source>-<tag>-<susfs/plain>` | 原来的 `boot.img` / `AnyKernel3-*.zip` / `Image` |
| `KernelPatch-ko-<source>-<tag>` | `kernelpatch.ko`、`kernelpatch.txt`（vermagic/sha256/符号清单）、`$GITHUB_STEP_SUMMARY` 里的表格 |

本地/手动跑：

```sh
gh workflow run Build_Kernel.yml --ref feat/kpm-lkm \
  -f use_kpm=true -f use_kpm_lkm=true -f kernel_name=Mi15-Dada-KPLKM
gh run download <run-id> -n KernelPatch-ko-vendor-android15-6.6-2026-01_r37
sha256sum kernelpatch.ko
```

或者在本机已有构建目录时直接跑脚本：

```sh
WORK=/home/runner/gki-work bash scripts/65_build_kp_lkm.sh
```

## 6. 里程碑

| | 目标 | 完成判据 | 状态 |
|---|---|---|---|
| **M1** | 构建级：CI 编出 `kernelpatch.ko` 并静态验收 | vermagic == `$KOUT/include/config/kernel.release`（含 `aarch64`）；`nm` 有 `hook_wrap`/`hook_install`/`kp_kpm_load_sc`/`kp_bypass_kcfi`/`kernelpatch_init`/`kp_resolve_symbol`/`kp_patch_text`；无 `.altinstructions`；`modinfo` 描述是 `KernelPatch LKM`；无未解析符号（modpost 通过） | 本分支 |
| **M2** | 让 SukiSU KPM 前端真的能调 KP | `patches/vendor/0008-*` 的 `sukisu_kpm_bridge` 改走 KP 的 inline hook（而不是现在的 `find_kernel_symbol_exact("__arm64_sys_truncate")` 探测）；`hook_wrap1` 是 `kernel/include/hook.h` 里的 `static inline`，M2 的 shim 必须用真实链式 hook API | 已完成（`patches/kernelpatch-lkm/sukisu_shim.*`，已合 main `17e4dad`） |
| **M3** | 真机加载 | 设备上 `insmod kernelpatch.ko` 成功，`dmesg` 出现 `kernelpatch-lkm: KernelPatch LKM ready`；`/proc/kallsyms` 里有 `hook_wrap`；`lsmod` 可见；卸载干净（`rmmod` 后无残留 hook） | 已完成（2026-12-09 main 内核实测，见 §11） |
| **M4** | KPM 端到端 | SukiSU 管理器安装并加载一个 `.kpm`（如 `kpm` 的 hello 包），KPM 的 `kpatch` 回调被调用；`ioctl` 返回成功而非 `-EOPNOTSUPP` | 未开始 |

## 7. 风险清单

1. **kCFI 不匹配会 panic**（最危险）。内核开了 `CONFIG_CFI_CLANG=y`：如果 ko 里
   某个函数类型哈希与内核里被调用的目标不一致，间接调用会直接
   `CFI failure` → panic。`lkm/Kbuild` 已经给 hook 引擎加了
   `-fno-sanitize=cfi`，但**凡是 `lkm/` 里新加的代码**（比如第 4 节的补丁）都
   必须让函数原型与内核完全一致，且间接调用只能用匹配的函数指针类型。
   M3 上机第一次加载前先准备好串口/`pstore`，并优先在 `permissive` 下试。
2. **insmod 时机**。`kernelpatch_init` 要 hook 内核函数、改 `sys_call_table`、
   解析符号，必须在大多数子系统初始化完之后（`late_initcall` 之后，用户空间
   `init` 起来时）加载；不要在 `early_initcall`/`post-fs-data` 之前。APatch 的
   做法是在 `late_start` 之后由管理器守护进程加载。**不要在 `init.rc` 的
   `on early-init` 里 insmod**。
3. **与 KSU/SUSFS 争 `sys_call_table`**。KP 的 supercall 走
   `sys_call_table[45]`（`__arm64_sys_...` 的第 45 项，APatch 协议）；
   本仓库的 KSU/SUSFS 也可能替换 syscall 项（`__x64_sys_*` 层）、并且 KernelSU
   的 `kpm` 前端会探测 `__arm64_sys_truncate`。两者同时改同一张表时**后加载的
   覆盖先加载的**：要么让 KP 用 inline hook 而不是 direct 改表，要么保证
   `sys_call_table[45]`（`truncate` 的邻居）不被另一方动。M3 上机要先
   `cat /proc/kallsyms | grep truncate` 对照加载前后的表项。
   **M2.1 起默认 KPM-only（第 10 节）**：模块根本不安装
   `sys_call_table[45]` 和 execve 钩子，这张表完全归 SukiSU，冲突面只剩
   inline hook（`hook_install` 换函数头，不改表）。
4. **vermagic 不一致就白编**。内核 release 带 `-g<sha>`（厂商树是 git checkout，
   `setlocalversion` 会加），甚至 `-dirty`（树被 KSU/lz4kd 补丁改过）。所以 ko
   必须用**同一次 CI 的 `$KOUT`** 编；换一次内核构建就要重编 ko。
5. **`CONFIG_MODULE_SIG`**。本树 `CONFIG_MODULE_SIG=y` 但**没有**
   `MODULE_SIG_FORCE`，所以未签名模块能加载；如果设备内核命令行带
   `module.sig_enforce=1`，`insmod` 会 `-EKEYREJECTED`。脚本会打印
   `MODULE_SIG_FORCE` 状态。
6. **`.altinstructions`**。已由 objcopy 去掉并断言；不要为了「少一步」把这步
   删掉。
7. **厂商树导出面偏小**（第 4 节）：四个符号未导出，靠模块侧适配补丁补齐。脚本已按需打补丁；换内核树
   （比如换回 ACK）时行为会自动切回「不打补丁」。
8. **上游 README 滞后**。`lkm/README.md` 里「kpm loader / inline hook 未实现」
   的描述已经过时（代码里有），别照它判断能力边界。

## 8. M3 的加载方式建议

两个位置，取舍不同：

### A. 放进 `vendor_dlkm`（随 `vendor_dlkm.img` 刷入，开机自动加载）

- 优点：`vendor_dlkm` 就是给厂商模块用的分区，模块在里面会被 `init` 按
  `modules.load` 自动 `insmod`，**时机最早**，KPM 在几乎所有用户空间服务起来
  之前就绪；不依赖 `/data` 是否挂载；OTA 之后仍在。
- 缺点：要重打 `vendor_dlkm.img` 并刷分区（属于「改镜像」，和 LKM 路线
  「不刷机」的卖点冲突）；`vendor_dlkm` 有 AVB/签名校验，改起来要处理 vbmeta；
  调试期每次改 ko 都要重新打包刷分区。
- 适合：**M4 定型之后**，想把 KP 当常驻功能时。

### B. 放 `/data/adb/` + `service.sh`（管理器/`magisk` 风格的晚加载）

- 优点：**不刷机、不改分区**，`adb push` 就能换 ko；加载失败只影响自己；
  回滚就是删文件。调试期（M3）首选。
- 缺点：**加载时机晚**（`post-fs-data` 之后、`late_start` 阶段），此时
  `system_server` 已经在跑，早启动的 hook 目标（比如某些 `__arm64_sys_*`）
  已经错过最佳时机；依赖 `/data` 解密挂载；如果设备走的是「无 root 方案」，
  还需要一个能执行脚本的入口（SukiSU 的 `service.sh`/`post-fs-data.sh`）。
- 适合：**M3 第一次上机**，先把 `insmod` 跑通、把 dmesg 抓全。

**建议**：M3 用 B（`/data/adb/kernelpatch/kernelpatch.ko` +
`/data/adb/service.d/kp-lkm.sh` 里 `insmod` + `dmesg | grep kernelpatch-lkm`），
确认 vermagic/kCFI/符号都过了之后，M4 再评估 A。两个位置都要注意：
**先 `insmod` KP 再加载 KPM**，顺序反了 KPM 前端只会拿到 `-EOPNOTSUPP`。

## 9. 回退

LKM 路线失败不影响静态 patch 路线：`scripts/15_build_kernelpatch.sh` 和
`docs/KPM.md` 里的静态 patch 方案原样保留，`use_kpm_lkm` 默认 `false`，
不勾选时 CI 行为和以前完全一样。

## 10. KPM-only 初始化（M2.1，`0002-kpm-only-init.patch`）

**为什么有这一节**：M2 的 `kernelpatch.ko`（CI run 48238504404，sha256
`d1d4ce44…c0a6c4`）在真机 dada（`6.6.144-android15-8-4k`，内置 SukiSU）上
`insmod` 返回 0，dmesg 也有 `KernelPatch LKM ready` / `hook
security_inode_rename rc: 0`，但设备 **root 全丢**：

```
$ su -c id                      -> uid=2000(shell)
$ ksud                          -> inaccessible or not found
$ rmmod kernelpatch             -> Operation not permitted
dmesg: path=/data/adb/ksu/bin/busybox (su_path=/system/bin/kp)
```

这不是「KPM 桥没生效」，而是 KP LKM 把**自己的 su 通道**装进了内核，顶掉了
SukiSU 的：`kp_sucompat_hook_init()` 接管 `__NR_execve`（`su` 被重定向到
`/system/bin/kp`，见 `lkm/supercall/sucompat_hook.c:301`）、
`kp_supercall_install()` 占 `sys_call_table[45]`、`kp_manager_init()` 扫
`/data` 找 APatch 管理器、`hook_rename_lsm()` 钩 `security_inode_rename`。
我们只需要 KPM bridge，这些必须一个都不装。

**补丁内容**（只改 `lkm/core/init.c`，不加 Kbuild 对象，避免和
`patches/kernelpatch/0001-vendor-symbol-compat.patch` 抢同一个文件）：

- 在 include 之后加编译开关，**默认 1**（源码里可以直接 `-DKP_LKM_KPM_ONLY=0`
  编回上游行为）：
  ```c
  #ifndef KP_LKM_KPM_ONLY
  #define KP_LKM_KPM_ONLY 1
  #endif
  ```
- `kernelpatch_init()` 里把四个接管阶段包进 `#if !KP_LKM_KPM_ONLY`，`#else`
  打一行 `logki("kpm-only: su hooks skipped (supercall/su/manager/rename not
  installed)\n")`；同时跳过 `kp_su_load_config()`（它只是读 `/data/adb/ap`
  的 su 路径给 sucompat 用）。
- `kernelpatch_exit()` 里对应地把 `kp_sucompat_hook_exit()`、
  `hook_rename_lsm_exit()`、`kp_supercall_uninstall()` 一起编译掉——**不能只跳过
  init 而保留 exit**：那三个 exit 会往 `sys_call_table[]` 里写回它们「以为」的
  原值，而表项现在是 SukiSU 的，写回就是二次破坏。
- 保留（KPM 与 shim 需要）：`kp_symres_init` / `kp_syscall_table_init`（只解析
  `sys_call_table` 地址，不写）/ `kp_patch_memory_init` / `kp_kstorage_init` /
  `kp_accctl_init` / `kp_sucompat_init`（只建数据，不装钩子）/
  `kp_hook_runtime_init` / `kp_bypass_kcfi` / `kp_kpm_init` /
  `sukisu_shim_init`。`kstorage`、`sucompat` 这些对象要留着，否则
  `lkm/kpm/symbols.c` 注册的 KPM 兼容符号会链不上。

**构建脚本的断言**（`scripts/65_build_kp_lkm.sh`，应用补丁后立刻检查，失败即
`die`）：

- `define KP_LKM_KPM_ONLY 1` 与 `kpm-only: su hooks skipped` 都出现在
  `lkm/core/init.c`；
- `kp_supercall_install();` 只剩 **1** 处（即 `#if` 分支里那个）；
- `kp_sucompat_hook_init` / `hook_rename_lsm` / `kp_manager_init` /
  `kp_su_load_config` 仍在文件里（只是被条件编译掉了，不许整个删）；
- 编出来的 `kernelpatch.ko` 的字符串表里必须有 `kpm-only: su hooks skipped`
  （上游未打补丁的构建不可能包含这个串）；
- `kernelpatch.txt` 记一行 `kpm only: yes (…)`，Step Summary 多一行
  `| KPM-only init | yes (no supercall/su/manager/rename hooks) |`。

**离线验证（不需要设备）**：`kernelpatch.ko` 是 ET_REL，跨目标文件的调用仍以
`R_AARCH64_CALL26` 重定位留在 `.rela.init.text` / `.rela.exit.text` 里，所以直接读
重定位表就能列出 `kernelpatch_init()` / `cleanup_module()` 的**真实调用点**：

| .ko | 接管阶段的调用点 | |
|---|---|---|
| M2 `d1d4ce44`（1571864 B） | **8 个**：init 里 `kp_su_load_config`、`kp_supercall_install`、`kp_sucompat_hook_init`、`kp_manager_init`、`hook_rename_lsm`；exit 里 `kp_sucompat_hook_exit`、`hook_rename_lsm_exit`、`kp_supercall_uninstall` | 就是掉 root 的那一版 |
| KPM-only `9ad6b7cf`（1571240 B） | **0 个**；只剩 `kp_hook_runtime_init`、`kp_bypass_kcfi`、`kp_kpm_init`、`sukisu_shim_init` / `sukisu_shim_exit` | 本次 |

注意：新的 `.ko` 的 `.rodata` 里仍能找到 `trusted manager not found yet`、
`sucompat: execve hook installed`、`security_inode_rename` 这些字符串——它们是
**链接进来但不可达**的死代码（对象还在，调用点没了），不要用 `strings` 判断是否
接管；以重定位表、或真机 dmesg 里**没有**那几行 log（而只有
`kpm-only: su hooks skipped`）为准。

**为什么这样就不会再接管 su**：`insmod` 后 `kernelpatch_init()` 里所有修改执行流
的分支都被编译掉了，模块只往内核里加 **inline hook 表项**（`hook_install`
换目标函数头，不改 `sys_call_table`）和 KPM 符号表；唯一的全局副作用是
`kp_bypass_kcfi()`（也只对模块自己的调用点生效）与 shim 的探测桩。`su`/`ksud`
走的 `execve`、`sys_call_table[45]`、SELinux `rename` 钩子都还是 SukiSU 自己的
那一份——没人覆盖，也就没有 uid 2000。`rmmod` 时 `kernelpatch_exit()` 会卸载
shim、还原 ini hook 链，然后返回，不会去动别人的表项，所以仍然可装载可卸载。

## 11. 真机验证记录（2026-12-09，main 构建）

**被测镜像**：main CI `48268907206`（`gh workflow run Build_Kernel.yml --ref main
-f use_kpm=use_kpm_lkm=true`），产物
`boot.img` sha256 `09529009934e0e7d105d34471968227f88d5d06e48385188ab46e316d5b52774`
（header v4、AVB footer 校验通过）与配套
`kernelpatch.ko` 1571240 B / sha256
`96fe4c80211e30391cd9884e9beec912ce3ed7d60fe56c96dc4b1e9bd5ccc834`
（vermagic 目录 `6.6.144-android15-8-4k-kp48c21d793958`）。
存档：`artifacts/main-kpm-boot.img`、`artifacts/kernelpatch-main-96fe4c80.ko`。

**环境**：小米 15 dada（`24129PN74C`），`6.6.144-android15-8-4k`，内置 SukiSU
3.0.0（uapi 6，版本串 `v32680-<sha>@<branch>`），A 槽。

**结果（全部通过）**：

| 检查 | 结果 |
|---|---|
| `insmod /data/local/tmp/kp.ko` | `insmod_rc=0` |
| dmesg | `kernelpatch-lkm: kpm compatibility symbol table ready (62 symbols)`、`CFI bypass ready`、`kpm loader ready`、`sukisu_kpm_supercall_install done: 0 (target=… abi=2 kpm=1)`、`kpm-only: su hooks skipped (supercall/su/manager/rename not installed)`、`KernelPatch LKM ready` |
| `su -c id` | `uid=0(root)` / `context=u:r:ksu:s0`（root 正常） |
| `ksud kpm list` | 返回**空列表**、`rc=0`（不再是 `os error 95`） |
| `ksud extension list` | `name=kpm id=0 supported=1`、`caps=0x00000001 api=2` |
| 管理器 UI | KPM 卡片从「不支持」变为可用的说明文案（“Requires a KPM-capable kernel build”） |
| `lsmod` | `kernelpatch 110592 0` |
| `rmmod kernelpatch` | `rc=0`，模块消失，`ksud kpm list` 回到 `-EOPNOTSUPP`，root 不受影响 |

**结论**：`kpm-only` 初始化的 LKM 在**内置 SukiSU 的 main 内核**上可以安全
装载/卸载，KPM 前端（`0008` 的 `sukisu_kpm_bridge`）已经能拿到 ABI v2 的 supercall
通道。剩下的 M4 是**装载一个真实 `.kpm` 模块**（`ksud kpm load <file>` 走
`KSU_IOCTL_KPM_LOAD` → shim → `kp_load_module_path`），需要先有一个 ABI v2 的
`.kpm` 样本。

**日常用法（开机自加载）**：默认 CI 的 `use_kpm_lkm=false`，内核里没有 ko；
要用时把与本内核配套的 `kernelpatch.ko` 放到
`/data/adb/modules/<任意模块>/system/etc/kernelpatch.ko`，用模块的 `service.sh`
在开机后 `insmod`（vermagic 不匹配会直接失败，所以必须跟内核同一次构建的 ko）。
## 12. 参考模块（加载器对照实验）

「我们的 LKM 能不能装载别人的 `.kpm`」不能只靠自写探针回答，还需要拿上游官方和社区真实分发的模块做对照。本节列出的模块**都不参与默认构建**，只在 `use_kpm_sample=true` 时编出来（官方 demo），或人工下载到 `artifacts/kpm-variants/`（社区样本，gitignore 覆盖）。

### 12.1 KernelPatch 官方 demo（同 pin 自己编）

pin 的上游树（`48c21d793958`）自带五个 demo，每个都有独立 `Makefile`：

| demo | 上游路径 | 用途 |
|---|---|---|
| `demo-hello` | `kpms/demo-hello/` | 最小模块：`init` 打印 + `ctl0` echo + `exit`；和本仓库的 `kpm_hello` 同源，用来自证「KDIR 头文件 + 工具链 + 链接方式」没问题 |
| `demo-syscallhook` | `kpms/demo-syscallhook/` | 真的注册 syscall 钩子，导入 `hook_wrap` 一类符号，用来看「带 UND 符号的模块」能否走完重定位 |
| `demo-inlinehook` | `kpms/demo-inlinehook/` | inline hook 用法 |
| `demo-btf` | `kpms/demo-btf/` | BTF 相关接口 |
| `demo-kconfig` | `kpms/demo-kconfig/` | 读取内核 config |

`scripts/66_build_kpm_sample.sh` 的 demo 段直接调用它们自带的 Makefile（不改 KP 源码）：

```sh
make -C "${KP_SRC}/kpms/demo-hello" clean
make -C "${KP_SRC}/kpms/demo-hello" TARGET_COMPILE="${CROSS_COMPILE}" KP_DIR="${KP_SRC}"
```

产物复制成 `kp_demo_hello.kpm` / `kp_demo_syscallhook.kpm`，和自写探针一起进 `artifacts/kpm-sample/` 与 CI artifact。本地（Bootlin 13.3.0，`CROSS_COMPILE=aarch64-linux-`）实测：

| 产物 | 大小 | sha256 | `kptools -l -M` |
|---|---|---|---|
| `kp_demo_hello.kpm` | 4016 B | `786be79d2539e57ed3bdb4dd5a8bfaad971d76c8940b807f18f18c5c25ef2368` | `name=kpm-hello-demo version=1.0.0 license=GPL v2 author=bmax121` |
| `kp_demo_syscallhook.kpm` | 8256 B | `c09ff362100696d2924e64a26c285e4d23255de0b49a6851e59893c5cb959df6` | `name=kpm-syscall-hook-demo version=1.0.0 license=GPL v2 author=bmax121` |

`kp_demo_hello.kpm` 与仓库自己的 `kpm_hello.kpm` 逐字节相同——两者是同一份 `hello.c` 加同一组 flags，这条相等本身就是构建流程正确的证据。官方 release 里另有 `demo-hello.kpm`（3928 B）/`demo-syscallhook.kpm`（7432 B），大小不同是因为 release 来自别的提交/工具链，装载对照时不要混用。

### 12.2 社区预编译 `.kpm`

下载到 `artifacts/kpm-variants/`（不会提交，`artifacts/` 已在 `.gitignore`）：

| 文件 | 来源 | 大小 | sha256 |
|---|---|---|---|
| `pftm10-kprobe.kpm` | `syttys123/pftm10-apatch-toolkit` release `v1.3.2`：<https://github.com/syttys123/pftm10-apatch-toolkit/releases/download/v1.3.2/pftm10-kprobe.kpm> | 10304 B | `95568f27b8ffbb21c66c47b4953b6081884d7bc07a67a01a460f79ac98a0e7db` |
| `shpte.kpm` | `1013503897/stealth-core` release `v0.1.0`：<https://github.com/1013503897/stealth-core/releases/download/v0.1.0/shpte.kpm> | 124792 B | `97e27e795c715e5c1081b2f62e63c4f14e6c7a883b902034fa7b8477c683e020` |

`kptools -l -M` 自检（两者都通过，说明 ELF/`.kpm.info` 结构是标准格式）：

```text
=== pftm10-kprobe.kpm ===
[kpm]
name=pftm10-kprobe
version=1.1.1
license=GPL v2
author=syttys123
description=Read-only PFTM10 kernel facts, symbol lookup, and bounded reads

=== shpte.kpm ===
[kpm]
name=shpte
version=0.6.6
license=GPL v2
author=wxy
description=P2/P3/P4: UXN redirect + maps hide + VMA-less ghost + fs-hide (statfs+mountinfo)
```

两者都带完整的 `.kpm.info` / `.kpm.init` / `.kpm.exit` / `.kpm.ctl0` 段（ELF64 REL AArch64），但**依赖的未解析符号差别很大**，正好是两组对照：

- `pftm10-kprobe.kpm`：`printk`、`kpver`、`kallsyms_lookup_name`、`current_uid`、`compat_copy_to_user`、`kf_snprintf`、`kf_strcmp`、`kf_strlen`、`kf_strncmp`。接近 hello 的复杂度，主要考「`kallsyms_lookup_name` + `kf_*` 这些 KP 惯用符号在我们的 shim 里有没有」。
- `shpte.kpm`：除上面一部分外，还要 `hook_wrap`、`hook_unwrap_remove`、`fp_wrap_syscalln`、`fp_unwrap_syscalln`、`has_syscall_wrapper`、`sp_el0_is_current`、`sp_el0_is_thread_info`、`task_in_thread_info_offset`、`thread_info_in_task`、`thread_size`。依赖 KP core 的 hook 语义和内核移植层常量，是最重的对照：适合验证「符号缺失时加载器是否在 `apply_relocations` 干净失败」，而不是把内核挂住。

如果某个符号缺失，预期失败点在 `simplify_symbols` / `apply_relocations`，此时 `kp_load_module_path` 应返回错误码、`kp_call_exit` 不会被调用（`init` 还没跑）。

### 12.3 ABI 版本从文件里看不到

本 pin 的 `kptools -l -M` 只打印 `name/version/license/author/description`，**没有 api/ABI 字段**；上游 `kernel/include/kpmodule.h` 也没有对应宏，两个社区样本的 `.kpm.info` 里同样没有 `api=`。也就是说：

- `.kpm` 文件里没有「ABI v2」标记，无法用 `kptools` 判断某个模块是按哪代 ABI 编的；
- 真正的 ABI 协商发生在装载时（shim 的 supercall 桥 / `ksud extension list` 里的 `api=2`）；
- 文件级别能做的自检只有：`kptools -l -M` 能解析、ELF64 REL AArch64、`.kpm.info` 存在、段齐全；
- 装载是否成功、失败在哪个阶段，只能以设备 dmesg 为准。

已知的加载器前置检查（`lkm/kpm/module.c`）：缺 `.kpm.init` 或 `.kpm.exit` 直接 `-ENOEXEC`；缺 `.kpm.info` 或 name/version 也拒绝；同名模块 `-EEXIST`。所以社区样本在「进 init 之前」就会因为符号缺失失败，不会走到执行阶段——这一点和我们的探针模块（无 UND 符号）不同，正好用来区分「加载器挂死」与「模块自身 init 挂死」。

### 12.4 我们的 LKM 导出哪些符号

装载外部模块前先看符号面。pin 的 `lkm/kpm/symbols.c` 里 `kp_kpm_symbols[]` 共 62 项，KPM 的 UND 符号先查这张表、再回落到内核 `kallsyms_lookup_name`；两边都没有就报 `unknown symbol: <name>` 并返回 `-ENOENT`，失败点在 `simplify_symbols`（`module.c:473`），此时 `init` 还没被调用。表内容按用途：

| 类别 | 符号 |
|---|---|
| 用户拷贝 | `compat_copy_to_user`、`compat_strncpy_from_user` |
| 进程/内核常量 | `current_uid`、`kver`、`kpver`、`thread_size`、`thread_info_in_task`、`sp_el0_is_current`、`sp_el0_is_thread_info`、`task_in_thread_info_offset`、`task_struct_offset`、`stack_in_task_offset`、`stack_end_offset`、`mm_struct_offset`、`has_config_compat`、`has_syscall_wrapper` |
| 打印/符号 | `printk`、`kallsyms_lookup_name`、`kallsyms_on_each_symbol`、`pgtable_entry` |
| `kf_*` 字符串/内存 | `sprintf`、`snprintf`、`vsnprintf`、`strcpy`、`strncpy`、`strncat`、`strcat`、`strcmp`、`strncmp`、`strlen`、`strnlen`、`strchr`、`strrchr`、`strstr`、`memset`、`memcpy`、`memmove`、`memcmp`、`memchr`、`kstrdup`、`kmemdup`、`kasprintf`（全部以 `kf_` 前缀导出） |
| hook | `hook_wrap`、`hook_unwrap_remove`、`hook_chain_add`/`hook_chain_remove`、`hook_prepare`、`hook_install`/`hook_uninstall`、`hook`、`unhook`、`hotpatch_nosync` |
| syscall 助手 | `hook_syscalln`/`unhook_syscalln`/`hook_compat_syscalln`/`unhook_compat_syscalln`、`syscalln_addr`、`syscalln_name_addr`、`_task_pt_reg` |
| su 策略 | `is_su_allow_uid`、`get_ap_mod_exclude`、`set_ap_mod_exclude` |

对照 §12.2 的 UND 列表：

- `pftm10-kprobe.kpm` 需要的 `printk`/`kpver`/`kallsyms_lookup_name`/`current_uid`/`compat_copy_to_user`/`kf_snprintf`/`kf_strcmp`/`kf_strlen`/`kf_strncmp` **全部在表内**，预期能过重定位、真正跑进 `init`，是「外部模块能装载」的正样本；
- `shpte.kpm` 另外需要 `fp_wrap_syscalln`/`fp_unwrap_syscalln`（KP 的 fphook 路径，LKM 没有编进去），这张表里没有 → 预期 `unknown symbol: fp_wrap_syscalln` + `-ENOENT`，在 `init` 之前干净失败，是「缺符号不挂死」的对照；
- 同样的情况也出现在**上游官方 demo 自己身上**：新编出来的 `kp_demo_syscallhook.kpm` 导入 `fp_wrap_syscalln`/`fp_unwrap_syscalln`/`inline_wrap_syscalln`/`inline_unwrap_syscalln`（kpimg 的 syscall hook helper，不在 62 项表里），另有 `__stack_chk_fail`/`__stack_chk_guard`（内核符号，回落 kallsyms 能解析）、`kf_strcmp`/`printk`/`kallsyms_lookup_name`/`sp_el0_*`/`thread_*`（表内）。也就是说官方 demo 里只有 `demo-hello` 能过我们的重定位，`demo-syscallhook` 也会在 `simplify_symbols` 处 `-ENOENT`。这本身就是对「能不能装载别人的 `.kpm`」的第一层回答：**结构合法（ELF REL + `.kpm.info/.init/.exit`）的都能进加载器，但依赖 KP kpimg 内部 helper 的模块过不了我们的兼容符号表**，而且失败是干净的错误返回，不是挂死；
- 两者的 `.kpm.info`/`.kpm.init`/`.kpm.exit`/`.kpm.ctl0` 段都齐全，不会撞上 §12.3 的前置检查。

设备侧定位挂死用这两行打点（`pr_emerg`，`KPLKM_TAG` = `kernelpatch-lkm`）：进入 `init` 前打印

```text
kernelpatch-lkm: KPM [<name>] entering init=<fn> image=<base> size=<n>
```

`init` 返回后打印 `KPM [<name>] init returned <rc>`；在这之前还有 `layout done`、`moved to`、`symbols resolved`、`relocations applied`、`icache flushed` 五条 `logkfe`。挂死落在哪一条之后，就对应到加载器的哪一段。
