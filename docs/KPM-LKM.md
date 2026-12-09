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
| **M4** | KPM 端到端 | SukiSU 管理器安装并加载一个 `.kpm`（如 `kpm` 的 hello 包），KPM 的 `kpatch` 回调被调用；`ioctl` 返回成功而非 `-EOPNOTSUPP` | 进行中：首次真实 `.kpm`（4008 B）装载时内核冻住约 30 s 后看门狗重启、无日志；panic 也算不出证据（真机 panic 不落 oops 分区），已加 abort 探针（`kp_abort_stage` + `kp_abort_action=2` 返回 `-EINTR`）逐阶段二分，见 §12；**真机已把挂点夹到 stage 7→8 之间（`kp_call_init` 里），见 §13** |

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


## 12. M4 调试：KPM 装载 abort 探针（`0002-stage-panic.patch`）

> 文件名是历史遗留（最初只有 `panic()` 版本），现在的主用法是**提前返回**：
> `kp_abort_action=2` 让 loader 在指定阶段之后返回 `-EINTR`，不再重启设备。

**为什么不用 panic**：M4 第一次在真机上装真实 `.kpm`（`kpm_hello.kpm`，4008 B，
ABI v2）时，`ksud kpm load` 之后内核冻住约 30 s，看门狗重启，什么都没留下。这台
dada 是 `console=ttynull`，pstore/ramoops 为空。原本以为
`printk.always_kmsg_dump=1` + `mtdoops`/`block2mtd` 会把 panic 落到
`/dev/block/by-name/oops`（`sda24`），但真机实测：**用 `sysrq-trigger` 制造一次真正
的 panic，oops 分区没有任何新记录**（只有 407–411 区段的旧记录）；`panic=-1` 时内核
是挂住等看门狗，dump 路径不可靠。结论：**「panic 后重启」和「挂住后重启」在设备上
不可区分**，panic 拿不到信息。所以改成**提前返回**：把「挂住」变成「看得见的错误
返回」，设备不用重启就能一个阶段一个阶段地二分。

**补丁内容**（`patches/kernelpatch/0002-stage-panic.patch`，只改
`lkm/kpm/module.c`，+128/−5，不碰 `lkm/Kbuild`，所以和
`patches/kernelpatch/0001-vendor-symbol-compat.patch` 不冲突、也不依赖它）：

- 两个模块参数（都是 `0644`，可直接写 sysfs，不用重装 ko）：

  | 参数 | 含义 |
  |---|---|
  | `kp_abort_action` | `0` = 不干预（默认，行为与 M2.1 完全一致）；`1` = 到点 `panic()`（留给有可靠 dump 的内核）；`2` = 到点**直接 `return -EINTR`** |
  | `kp_abort_stage` | `0` = 关闭；`1..8` = 在第 N 个阶段点**完成后** abort |

- 统一打点函数（返回 0 = 继续；返回 `-EINTR` = 调用方走本阶段资源归属的清理标签）：

  ```c
  static int kp_stage_mark(int n, struct kp_load_info *info)
  {
          char message[KPM_LOAD_ERROR_MESSAGE_LEN];

          if (n > 0 && READ_ONCE(kp_abort_stage) == n) {
                  switch (READ_ONCE(kp_abort_action)) {
                  case 1:
                          panic("KPLKM_STAGE_%d_%s", n, kp_stage_names[n]);
                          break;
                  case 2:
                          snprintf(message, sizeof(message), "aborted at stage %d", n);
                          set_load_error(info, message);
                          pr_emerg(KPLKM_TAG ": aborted at stage %d (simulated)\n", n);
                          return -EINTR;
                  default:
                          break;
                  }
          }
          pr_info(KPLKM_TAG ": stage %d %s ok\n", n, kp_stage_names[n]);
          return 0;
  }
  ```

  `-EINTR` 之后调用方**不自己 free**，而是跳到该阶段资源归属的标签，最终都汇到
  `kp_load_module()` 里唯一的清理点。逐阶段的返回策略：

  | 阶段 | abort 目标 | 释放策略 | 为什么 |
  |---|---|---|---|
  | 0 进入 loader | 只打日志，永不 abort | 无分配 | `n > 0` 守卫保证 `kp_abort_stage=0` 仍是「关闭」 |
  | 1 ELF 头校验后 | `goto out` | 无分配（`sechdrs` 指向调用方缓冲区） | 直接返回，无泄漏 |
  | 2 section 解析后 | `goto out` | 同上 | 同上 |
  | 3 `move_module()` 后 | `goto free` | `kvfree(mod->args)` + `kp_free_exec(mod->start)` + `kfree(mod)` | 本阶段起 `mod`/`mod->args`/`mod->start` 都已存在 |
  | 4 `set_memory_x` 后 | `goto free` | 同上 | 可执行内存已分配，不能泄漏 |
  | 5 `clear_bti_gp` 后 | `goto free` | 同上 | 同上 |
  | 6 `icache_flush` 后 | `goto free` | 同上 | 同上 |
  | 7 调 `init` 前 | `goto free` | 同上 | 标记点已挪到 `WRITE_ONCE(kp_loading_mod, mod)` **之前**，abort 时没有「正在 init」的指针要清 |
  | 8 `init` 返回后 | 走「init 失败」路径 | 先 `kp_call_exit(mod->exit, reserved)`，再统一清理 | KPM 的 `init` 已经跑过，不能直接 free 镜像；按 init 失败处理（loader 本来就这么清理），且不会把 `set_load_error` 的 `"aborted at stage 8"` 覆盖成 `"module init failed"` |

  `free` 标签是全函数唯一的清理点（`kfree(mod)` / `kvfree(mod->args)` /
  `kp_free_exec(mod->start)` 各 1 处且都带 NULL 守卫），所以既不会 double free，
  也不会漏 `module_alloc` 的内存。

- **阶段表是一张 X-macro 表**，同时生成 enum（调用点不用裸数字）、日志名数组
  `kp_stage_names[]`，以及给校验脚本读的「abort 目标」列：

  ```c
  #define KP_STAGE_TABLE(X)                                     \
          X(KP_STAGE_ENTER, 0, "enter_load", out)               \
          X(KP_STAGE_ELF, 1, "elf_header_check", out)           \
          X(KP_STAGE_INFO, 2, "setup_load_info", out)           \
          X(KP_STAGE_MOVE, 3, "move_module", free)              \
          X(KP_STAGE_SET_X, 4, "set_memory_x", free)            \
          X(KP_STAGE_BTI, 5, "clear_bti_gp", free)              \
          X(KP_STAGE_ICACHE, 6, "icache_flush", free)           \
          X(KP_STAGE_INIT, 7, "before_init", free)              \
          X(KP_STAGE_RET, 8, "init_returned", exit)
  ```

**阶段语义与二分表**（`kp_abort_stage=N, kp_abort_action=2` 表示「第 N 个阶段点完成
后立刻返回 `-EINTR`」。判定规则：**哪一步开始不再干净返回、而是挂住**）：

| N | 插桩位置（完成后打点） | abort 后返回 | 该阶段返回时的资源状态 / 卡住的含义 |
|---|---|---|---|
| 0 | `kp_load_module()` 入口 | —（永不 abort） | 只确认 loader 被调到（shim/supercall → loader 链路通） |
| 1 | `elf_header_check()` 通过 | `-EINTR`（out） | 无分配；0→1 卡住 = ELF 头校验 |
| 2 | `setup_load_info()` 通过 | `-EINTR`（out） | 无分配；1→2 卡住 = section 表/函数表解析 |
| 3 | `move_module()` 通过 | `-EINTR`（free） | `mod`/`mod->args`/`mod->start` 已分配；2→3 卡住 = 段布局、`layout_symtab`、分配并复制可执行内存 |
| 4 | `set_memory_x()` 之后 | `-EINTR`（free） | 可执行内存已存在；3→4 卡住 = `simplify_symbols()`（kallsyms 解析）/ `apply_relocations()`（重定位，最可疑） |
| 5 | `kp_clear_bti_gp()` 之后 | `-EINTR`（free） | 4→5 卡住 = `set_memory_x()` 改写 PTE |
| 6 | `kp_flush_kpm_icache()` 之后 | `-EINTR`（free） | 5→6 卡住 = BTI/GP 清零 + icache 同步 |
| 7 | **调用 KPM `init` 之前** | `-EINTR`（free） | 6→7 只剩两条 `pr_emerg`/`WRITE_ONCE`；**stage 7 返回 = KPM 代码一行都没跑** |
| 8 | KPM `init` **成功**返回后 | `-EINTR` + 走 init 失败路径（先 `exit` 再 free） | **stage 8 返回 = 进了 KPM、`init` 正常返回**；7→8 之间挂住/重启 = 问题在 `.kpm` 自己的代码里 |

`kp_stage_mark(` 一共 10 处 = 1 个定义 + 9 个调用，构建脚本按这个数断言。

**用法（设备侧，不重启设备）**：

```sh
# 0) 装调试版 ko（默认参数 = 探针关闭）
insmod /data/local/tmp/kernelpatch.ko

# 1) 设定：到 stage 8 就返回 -EINTR（不 panic、不重启）
echo 8 > /sys/module/kernelpatch/parameters/kp_abort_stage
echo 2 > /sys/module/kernelpatch/parameters/kp_abort_action

# 2) 触发同一份 .kpm 的装载
ksud kpm load /data/local/tmp/kpm_hello.kpm
#    -> 返回失败，错误信息 "aborted at stage 8"

# 3) 看两边证据
dmesg | grep -E "kernelpatch-lkm: (stage|aborted)"
#    kernelpatch-lkm: stage 7 before_init ok
#    kernelpatch-lkm: aborted at stage 8 (simulated)
```

`ksud` 拿到的错误信息来自 KP 的 `reserved`（`struct kpm_load_result`）回传，同时
`set_load_error()` 里写的也是同一条字符串，所以用户态和 dmesg 能对上。

**二分流程**（每步只要两条 `echo`，不重装 ko、不重启）：

| 目的 | 设置 | 期望结果 | 读法 |
|---|---|---|---|
| 确认探针生效 | `stage=8 action=2` | `-EINTR` + `aborted at stage 8 (simulated)` | 能看到这条 = loader 走到了 8 并干净返回 |
| 找「开始不干净」的点 | 从 8 往下依次 `stage=7,6,5,...`，`action=2` | 第一次**不再**返回 `aborted at stage N`、而是挂住/重启的点 = 问题阶段 | 最后一条 `stage M ... ok` 说明卡在 M→M+1 |
| 复现原始故障 | `stage=0 action=0` | 与 M2.1 一致（挂住） | 对照用 |
| 备用：有可靠 dump 的内核 | `stage=N action=1` | `panic("KPLKM_STAGE_N_<name>")` | 本机不可用（见上） |

**不 abort 的读法**（默认 `action=0`，行为和 M2.1 完全一致，只多 9 行 `pr_info`）：
正常装载时 `dmesg` 里是一串连续的

```text
kernelpatch-lkm: stage 0 enter_load ok
kernelpatch-lkm: stage 1 elf_header_check ok
kernelpatch-lkm: stage 2 setup_load_info ok
kernelpatch-lkm: stage 3 move_module ok
kernelpatch-lkm: stage 4 set_memory_x ok
kernelpatch-lkm: stage 5 clear_bti_gp ok
kernelpatch-lkm: stage 6 icache_flush ok
kernelpatch-lkm: stage 7 before_init ok
kernelpatch-lkm: stage 8 init_returned ok
```

最后一条 `stage N ... ok` 就是已完成到的点。但注意：**整机冻住时 ring buffer 不会
被写出去**，所以「挂起」场景要靠上面 `action=2` 的返回拿到证据；`stage ... ok` 这串
用于确认「根本没走到 loader」或「装载其实是成功的、卡在别处」。

**构建侧断言**（`scripts/65_build_kp_lkm.sh`，应用补丁后立刻检查、失败即 `die`）：

- 两个 `module_param_named(..., int, 0644)`（`kp_abort_stage`、`kp_abort_action`）和
  `KPLKM_STAGE_%d_%s` 都在 `lkm/kpm/module.c`；
- `kp_stage_mark(` 恰好 10 处；
- `scripts/66_check_kpm_stage_probe.py` 做真正的结构校验：阶段表与调用点/清理标签
  一一对应、阶段顺序单调、stage 7 在 `WRITE_ONCE(kp_loading_mod, mod)` 之前、
  stage 8 在 `kp_call_init()` 之后并经 `kp_call_exit()` 收尾、全函数只有一处
  `kfree(mod)`/`kvfree(mod->args)`/`kp_free_exec(mod->start)`；带 `--cc` 时还会用
  本机 gcc/clang 把 X-macro 表编译一遍，断言 9 个阶段的名字和编号；另外还查
  「stage guard 之后的第一条语句只能缩进一层」——clang 在 `-Werror` 下会以
  `-Wmisleading-indentation` 拒绝看起来像 guard body 的缩进（见下面的踩坑记录）；
- 编出来的 `kernelpatch.ko` 字符串表里必须有 `parm=kp_abort_stage` 和
  `parm=kp_abort_action`（即 `modinfo kernelpatch.ko` 的两行 `parm:`），以及
  `aborted at stage %d (simulated)` 与 `aborted at stage %d` 两条字符串；
- `kernelpatch.txt` 记一行 `abort probe: ...`，Step Summary 多一行
  `| M4 abort probe | ... |`；
- 可用 `KP_STAGE_PATCH=<path>` 换补丁文件（默认
  `patches/kernelpatch/0002-stage-panic.patch`）。

**踩坑记录**：run 48296181315（`2870960`）在 `make` 阶段失败：

```text
/home/runner/gki-work/kernelpatch/src/lkm/kpm/module.c:994:3: error: misleading
indentation; statement is not part of the previous 'if'
[-Werror,-Wmisleading-indentation]
```

上游那行 `kp_clear_bti_gp((unsigned long)mod->start, mod->size);`（连同它上面的注释）
本来就是两个 tab 缩进；新加的 `if ((rc = kp_stage_mark(KP_STAGE_SET_X, info)))` 一插
到它前面，这行看上去就成了 stage guard 的 body。补丁里已把该语句和注释改回一个 tab
（顺带修正了上游的缩进瑕疵），并把这条规则加进 `scripts/66_check_kpm_stage_probe.py`，
本地就能复现这条 clang 报错、不用等 13 分钟 CI。

**风险**：默认 `action=0` 时唯一副作用是 9 行 `pr_info`；`action=1` 会故意 panic
重启设备（只用于调试）；`action=2` 只让这一次 load 失败（返回 `-EINTR`，镜像按上表
释放或按 init 失败清理），不会留下无法卸载的钩子。`panic()` 在上游是
`EXPORT_SYMBOL`（`kernel/panic.c`，6.6 里第 456 行），modpost 不会报 `undefined!`。

## 13. M4b：stage 7→8 之间的挂死与 init 调用探针（`kp_probe_mode`）

### 13.1 真机二分结论（2026-12-09，Lead 实测）

| 参数 | 结果 |
|---|---|
| `kp_abort_stage=7` `kp_abort_action=2` | 干净返回 `-EINTR`；dmesg 完整打出 `stage 0..6 ... ok` + `aborted at stage 7 (simulated)` |
| `kp_abort_stage=8` `kp_abort_action=2` | 整机硬挂（无返回、无日志） |

stage 7 的标记在 `kp_call_init()` **之前**、stage 8 的在它**之后**，所以挂死发生在这一句里：

```c
rc = kp_call_init(mod->init, mod->args, event, reserved);
```

样本是 noop `.kpm`：8 字节 `.kpm.init`、零未定义符号、init 只是 `return 0;`。也就是说
符号解析/重定位/参数传递都已经走完，卡在「进入 KPM 代码」这一步本身（kCFI 间接调用
检查、BTI、或调用点的指令/栈约定）。设备重启后 dmesg/pstore/console 全部丢失，于是需要
把「挂死」变成「能看见的失败」。

### 13.2 本版做的两件事（同一补丁 `patches/kernelpatch/0002-stage-panic.patch`）

1. **`kp_call_init` / `kp_call_exit` 加 `__noinline__`**（保留 `no_sanitize("cfi")`）：

   ```c
   __attribute__((no_sanitize("cfi"), __noinline__))
   static long kp_call_init(...);
   __attribute__((no_sanitize("cfi"), __noinline__))
   static long kp_call_exit(...);
   ```

   怀疑点是 `static` 函数被内联进 CFI 插桩的 `kp_load_module()` 后，间接调用带着调用者
   的 kCFI 检查/栈约定；`__noinline__` 把这条边界变成独立函数帧，CFI 检查只发生在它
   自己的 `blr` 上。

2. **新模块参数 `kp_probe_mode`**（`int`，`0644`，默认 `0`）：`=1` 时 init 不直接在
   主线程调，而是 `kthread_run()` 一个名为 `kpm-probe` 的线程去调，主线程
   `wait_for_completion_timeout(&probe->done, 10 * HZ)`：

   | 情况 | 行为 |
   |---|---|
   | 10 s 内返回 | 照常继续（stage 8 检查、成功入链表或失败清理） |
   | 超时 | 不 panic：`set_load_error(info, "init call did not return within 10 s")` + 返回 `-ETIMEDOUT`，`ksud` 正常报错，**设备保持存活** |

   超时后立刻打印 stuck 线程（这是本实验最重要的产出）：用 `for_each_process_thread()`
   找 `comm == "kpm-probe"` 的任务，`pr_emerg` 打：

   - `pid`、`comm`、`state`（`task->__state`）、`tflags`（`task->flags`）、`on_cpu`；
   - `pc` / `sp`（`thread_saved_pc()`/`thread_saved_sp()`，即最后一次上下文切出的位置）、
     `stack` 范围（`task->stack` .. `+THREAD_SIZE`，`%px`）、`ti_flags`（`thread_info->flags`）；
   - 若 `sp` 落在该栈范围内，再打栈顶 8 个字，每个字带 `%pS` 解析成符号——这就是一条
     「不依赖 unwinder 的调用栈」。

### 13.3 超时路径为什么故意泄漏

挂住的线程可能仍在 KPM 镜像里执行。释放它正在跑的代码页（或它正引用的 `args` 字符串）
会把「挂死」变成随机崩溃，而本机没有可用的 dump 通道。所以超时路径：**不释放** KPM
镜像、`args` 字符串和 `struct kp_module`，且**保留** `kp_loading_mod`（它的范围检查还会
掩护这个仍然活着的镜像，避免 CFI bypass 把它判成非法地址），只把 `-ETIMEDOUT` 通过
`set_kpm_load_result()` 报回 `ksud`。代价是一次装载的内存泄漏，换来设备活着 + 证据。

### 13.4 与 abort 探针的关系

`kp_probe_mode=1` 与 `kp_abort_stage`/`kp_abort_action` 可同时设置，**以 abort 为准**：
stage 7 在起线程之前检查、stage 8 在线程返回之后检查，所以 abort 触发的阶段不会被
probe 线程插队。

### 13.5 设备用法

```sh
insmod kernelpatch.ko
echo 1 > /sys/module/kernelpatch/parameters/kp_probe_mode
ksud kpm load /data/adb/.../kpm_noop.kpm      # 10 s 后返回 -ETIMEDOUT，设备不死
dmesg | grep kpm-probe
```

典型输出与读法：

```text
kernelpatch-lkm: kpm-probe armed, waiting up to 10 s for the KPM init
kernelpatch-lkm: kpm-probe timed out after 10 s
kernelpatch-lkm: kpm-probe stuck: pid=1234 comm=kpm-probe state=0x1 tflags=0x402 on_cpu=0
kernelpatch-lkm: kpm-probe stuck: pc=ffffffc012345678 sp=ffffffc0abcdef00 stack=... ti_flags=0x40
kernelpatch-lkm: kpm-probe stuck: stack[0] sp+ 0 = ffffffc0... kp_call_init+0x1c/0x40
```

| 观察 | 含义 |
|---|---|
| `state` 为可中断/不可中断睡眠值 | init 里进了睡眠且没人唤醒（锁/等待队列） |
| `state=0x0`（running）但 `on_cpu=0` | 线程被切走后没再被调度（自旋/死锁/关抢占） |
| `stack[i]` 的 `%pS` | 直接给出卡在哪个函数（sp 之后的第一条即可） |
| 连 `kpm-probe timed out` 都没有 | 挂点更早（起线程前或 `wait_for_completion_timeout()` 内部），说明问题不在 init 体里 |
| 线程正常返回 `init returned 0` 但仍挂 | 挂点在 stage 8 之后（`set_memory_x`/链表/上报），与 init 无关 |

### 13.6 构建侧断言

- 源码里必须有 `module_param_named(kp_probe_mode, kp_probe_mode, int, 0644)`、
  `kthread_run(kp_init_probe_thread, probe, "kpm-probe")`、
  `wait_for_completion_timeout(&probe->done, 10 * HZ)`、
  `set_load_error(info, "init call did not return within 10 s")`；
- `kernelpatch.ko` 字符串表里必须有 `parm=kp_probe_mode`、
  `init call did not return within 10 s`、`kpm-probe stuck`；
- `kernelpatch.txt` 记 `init probe: kp_probe_mode=1 ...`，Step Summary 多一行
  `| M4 init probe | ... |`；
- `scripts/66_check_kpm_stage_probe.py` 的阶段/清理不变量检查照旧执行。

本版产物（CI run 48311448542，commit `5c55c1d`）：`kernelpatch.ko` 1587832 字节，
sha256 `befc9e7b7c50a404af674af4e591928e1b3539634dae31c737b9f6c89e2dfe38`；`.modinfo`
里有 3 条 `parm:`（`kp_abort_action` / `kp_abort_stage` / `kp_probe_mode`）。符号表里
`kp_call_init`（68 B）和 `kp_call_exit`（60 B）仍是独立函数，可证明 `__noinline__` 生效
（被内联时这两个局部符号会消失）。

### 13.7 已知限制

- kthread 的 `current->mm` 是 `NULL`：KPM init 若通过 `reserved` 参数写回用户态
  （`copy_to_user`）会失败。noop 样本不用它，装载结果本身仍由调用线程上报；
- 超时后那次装载的内存不回收（见 13.3），同一 boot 内再次 probe 会继续泄漏；
- `pc`/`sp` 是最后一次上下文切出的值：若线程一直在 CPU 上打转，它们指向 `cpu_switch_to`
  附近而不是当前指令，所以栈顶的 `%pS` 比 `pc` 更可信。
