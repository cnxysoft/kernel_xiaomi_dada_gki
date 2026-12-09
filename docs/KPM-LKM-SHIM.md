# KPM-LKM-SHIM：设计说明、假设与未决问题

> 配套代码：`patches/kernelpatch-lkm/`（`sukisu_shim.c/.h`、`sukisu_shim.patch`、`README.md`、`selftest_shim.md`）
> 目标平台：KernelPatch LKM 版（bmax121/KernelPatch@`48c21d793958`）+ 本仓库
> `patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch` 的 SukiSU KPM 前端
> 里程碑：M2（源码级）。**未编译、未上机**。

---

## 1. 目标与非目标

**目标**

- 让 `ksud` 通过 0008 前端的合成 syscall 协议（ABI v2）访问 LKM 里已有的 KPM loader；
- 失败时保持"桥不存在"的旧行为（`-EOPNOTSUPP`），不把 KPM 的失败放大成 LKM 加载失败；
- 不给 loader 增加新的导出符号，不改 `sys_call_table[]` 的既有占用；
- 输出截断、错误码、指针语义与镜像版 KernelPatch 的 `patch/sukisu/` 实现一致。

**非目标**

- 不实现 `ni_syscall`/`sys_call_table` 级别的第二条通道（不需要，inline hook 足够）；
- 不改 SukiSU 前端（`patches/vendor/0008` 是只读输入）；
- 不修 SukiSU 与 KernelPatch 的 UAPI 版本协商（那是 `ksud` 与 KSU 的 `KSU_IOCTL_EXTENSION` 层）；
- 不做 KPM 的加载/卸载策略、签名校验（loader 已有）。

---

## 2. 数据流与不变量

```
 EL0: ksud ─ ioctl(KSU_IOCTL_EXTENSION, KSU_EXTENSION_KPM, IO)
                 │
                 ▼
 KSU:  handle_kpm()                         drivers/kernelsu/kpm/kpm.c
        ├─ copy_from_user(op/args/长度)      ← 用户指针到此为止
        ├─ kzalloc + strncpy_from_user       ← 之后全是内核指针
        ▼
 KSU:  sukisu_kpm_bridge(op, a1..a4)        填合成 pt_regs，pstate=EL1h
        ▼
       __arm64_sys_truncate                 ← 本 shim 的 inline hook
        │  EL1h?  magic?  x6/x7/x8?  x9..x30?
        ▼
 shim: sukisu_shim_dispatch()
        ├─ PROBE / NUM / VERSION          → 直接构造结果
        ├─ LOAD / UNLOAD / CONTROL        → kp_load_module_path / kp_unload_module /
        │                                    kp_module_control0
        └─ LIST / INFO / LOAD_EVENT       → kp_list_modules / kp_get_module_info /
                                             (自读文件 + kp_load_module)
        ▼
        fargs->skip_origin = 1; fargs->ret = 返回值
```

**不变量**

| # | 不变量 | 保障位置 |
|---|---|---|
| I1 | 任何非 EL1h 的调用、或 `x0` 不是 magic 的调用，shim 零副作用放行 | `before_truncate` 前两个 if |
| I2 | 一旦魔数帧成立（`x0`+`x6`+`x7`+`x8` 中任意一部分匹配），原函数**绝不执行** | `x0` 匹配即 `skip_origin=1`，默认 `-EPROTO` |
| I3 | 畸形帧不触碰任何参数指针 | 参数校验全部在 dispatch 内、且 `-EPROTO` 路径不查参数 |
| I4 | shim 只读/写调用方提供的内核缓冲，不 `copy_from_user` | dispatch 只用 `strnlen`/`memcpy`/loader API |
| I5 | 任何 KPM 操作失败都不影响 LKM 的其它功能 | `sukisu_shim_init()` 返回值只记日志；hook 失败时 shim 完全退出 |
| I6 | 卸载 LKM 后不存在"半桥"状态 | `sukisu_shim_exit()` 顺序：unhook → 清标志；`kernelpatch_exit()` 最先调用 |

I2 的细节：`x0` 是 64 位魔数，而真实 EL0 truncate 的 `x0`（fd）是 `int` 范围、且
`pstate` 是 EL0，正常路径不可能同时满足；但如果**内核里别的代码**直接调用
`__arm64_sys_truncate(regs)` 并恰好构造出 `x0=magic`，I2 会把它吃掉并返回
`-EPROTO` 而不是截断一个文件。这是有意的：宁可报错，不可误操作。

---

## 3. 关键设计选择

### 3.1 inline hook，而不是 `sys_call_table[45]`

LKM 的 `supercall/supercall.c` 已经用 `kp_syscall_hook(45, kp_supercall_handler,
&kp_orig_truncate)` 占用了 45 号槽，且 KSU 的 syscall hook 走 `ni_syscall` 空槽。
再抢 45 号需要插件化链式处理，还会与 APatch 协议纠缠。

inline hook 挂在**函数本身**，与"哪个槽指向它"无关：45 号 handler 鉴权失败回落
`kp_orig_truncate(regs)` 时，也会进到 hook，被 EL1h/魔数检查原样放行。这是
`artifacts/recon/kpm-plan.md` §6/§7.4 推荐的路线，也避免了 EL0 空槽替换的竞态。

代价：每次 `truncate` syscall 多一次 trampoline 跳转 + 两次内存比较（见 Q5）。

### 3.2 认领（`skip_origin`）的时机与 `-EPROTO`

镜像版 fork 的顺序是：EL1h → magic → 认领（`skip_origin=1`, `ret=-EPROTO`）→
x6/x7/x8/x9..x30 → dispatch。本 shim 完全照搬，理由见 I2：

- 若先校验完整帧再认领，畸形帧会落回真正的 `truncate()`，`x0` 被当 fd；
  `0x53554b504d000002` 作为 fd 必然越界返回 `-EBADF`，**当前不会损坏文件**，但这是
  依赖"魔数恰好很大"的巧合，不能作为设计前提；
- 先认领 + 默认 `-EPROTO`，让"帧坏"和"op 坏"都是明确的负 errno，调用方不需要猜。

### 3.3 内核指针 API，而不是 `kp_kpm_*_sc()`

`lkm/kpm/kpm.h` 的 `_sc` 系列是"用户指针直接进来"的包装（内部
`strncpy_from_user`），是给未来某个 syscall 直通方案准备的。0008 前端在进桥前已经
把用户 buffer 拷成内核 buffer，shim 拿到的是内核地址；喂给 `_sc` 会稳定 `-EFAULT`。

所以 dispatch 全部走 `lkm/kpm/module.h`：

| op | 调用 |
|---|---|
| LOAD | `kp_load_module_path(path, args, reserved)`（内部 `filp_open`+`vmalloc`+`kernel_read`） |
| UNLOAD | `kp_unload_module(name, reserved)` |
| NUM | `kp_get_module_nums()` |
| LIST | `kp_list_modules(buf, size)` |
| INFO | `kp_get_module_info(name, buf, size)` |
| CONTROL | `kp_module_control0(name, args, out_msg, outlen)` |
| VERSION | `snprintf`（无 loader 参与） |
| LOAD_EVENT | 自读文件 + `kp_load_module(data,len,args,event,NULL)` |

这些函数的 `reserved`/`out_msg` 参数仍然按**用户指针**语义，由 loader 内部
`copy_to_user`；当前 0008 只传 0/NULL（见 README §4.4）。

### 3.4 私有 scratch：LIST/INFO 的上游越界写

`kp_list_modules()` 和 `kp_get_module_info()` 都有"用未截断长度做下标写终止符"的
问题（README §7 #4/#6）。补丁的 `lkm/kpm/module.c` 段已修根因；shim 侧再加一层
隔离：

- LIST：`kzalloc(capacity)` 私有缓冲 → `kp_list_modules(scratch, capacity)` →
  `memcpy(out, scratch, min(len, capacity-1))`。即使不加 clamp 补丁，越界写也只
  落在 shim 自己的堆上；
- INFO：私有 8192 字节缓冲（足够装下 6 个字段的最长组合）→ 截断到 capacity-1。

注意 shim 的隔离**不能替代** clamp 补丁：越界是"写到缓冲区之外"，scratch 只是把
受害对象从 KSU 的 256 字节 kzalloc 换成 shim 自己的 8KB；真正的修复在 loader。

### 3.5 LOAD_EVENT 自读文件

LKM 只暴露 `kp_load_module(data,len,args,event,reserved)`，事件名必须随"已经读好的
镜像"一起给。镜像版 fork 有 `load_module_path_event()`，LKM 没有。shim 复刻
`kp_load_module_path()` 的读文件逻辑（`filp_open`/`vfs_llseek`/`vmalloc`/`kernel_read`），
上限 64MiB（防止在 hook 上下文里被要求 `vmalloc` 任意大小），然后
`kp_load_module(data, len, args, event, NULL)`。

不直接调用 `kp_load_module_path()` 的原因：它会硬编码 `"load-file"` 事件，拿不到
调用方要的 event 名。

`reserved` 在这条路径上必须为 0：`kp_load_module()` 把 `reserved` 直接交给
`set_kpm_load_result()`，而这里没有"先读文件、出错时回报"的中间层，传非 0 无法
区分"读文件失败"和"KPM init 失败"的回报时机，因此返回 `-EINVAL`（0008 永远传 0）。

---

## 4. 生命周期

```
kernelpatch_init()
  ├─ kp_hook_runtime_init()            (hook trampoline 可执行内存)
  ├─ kp_bypass_kcfi()                  (CFI bypass，失败仅 warn)
  ├─ kp_kpm_init()  → rc               (loader；rc!=0 则 KPM 不可用)
  ├─ sukisu_shim_init(rc == 0)         ← 本 shim：解析符号 + hook_wrap1
  ├─ kp_supercall_install()            (45 号槽，APatch 协议)
  ├─ kp_sucompat_hook_init()
  └─ kp_manager_init()

kernelpatch_exit()
  ├─ sukisu_shim_exit()                ← 先 unhook（最前面）
  ├─ kp_sucompat_hook_exit()
  ├─ hook_rename_lsm_exit()
  ├─ kp_supercall_uninstall()
  └─ kp_bypass_kcfi_exit()             (最后，继续庇护 teardown)
```

**为什么 shim init 在 `kp_kpm_init()` 之后**：`kpm_ready` 标志要拿到真实结果；
PROBE 之外的 op 在 loader 不可用时统一 `-ENOSYS`。

**为什么在 `kp_supercall_install()` 之前**：45 号槽装上后，EL0 truncate 会先过
`kp_supercall_handler`；先装我们的 inline hook 可以保证一旦槽就位，两条路径都已
覆盖，不存在"槽已装、hook 未装"的窗口。

**为什么 exit 最先 unhook**：卸载流程后续会 `kp_bypass_kcfi_exit()`，hook 的
trampoline 依赖 CFI bypass 的保护；先 unhook 再拆 bypass，避免 unhook 过程中触发
CFI 检查。KSU 在 LKM 卸载后继续发合成调用会落到真 truncate，返回 `-EBADF`
（`x0` 巨大，fd 越界），不会误截断文件，见 README §8。

**幂等**：`sukisu_shim_init()` 在已安装时只更新 `kpm_ready` 返回 0；
`sukisu_shim_exit()` 未安装时直接返回。init/exit 各只被调用一次，幂等只是防御。

---

## 5. 并发与上下文

- hook 回调在**进程上下文**执行：真实 syscall 或 KSU ioctl 线程，都可能睡眠。
  因此 `kzalloc(GFP_KERNEL)`、`filp_open`、`kernel_read` 都是合法的；但 shim 仍
  尽量短（LIST/INFO 才分配）。
- 所有 CPU 都可能并发调用回调：`sukisu_shim_hooked/target/kpm_ready` 用
  `READ_ONCE`/`WRITE_ONCE`；`target` 只在 hooked 为 true 时被读，退出路径先
  `hook_unwrap()`（引擎保证不再回调）再清标志。
- KPM 列表本身由 loader 的 `module_lock` + `rcu_read_lock` 保护；shim 不额外加锁，
  也不持有 loader 的锁去做 `filp_open`（LOAD_EVENT 先读文件、后调 loader）。
- 同一帧不会被重入：hook 链在 `skip_origin=1` 下直接返回，不会再进原函数。

---

## 6. 假设清单

每条都标注"依据"和"若不成立会怎样"，供 M3/M4 真机验证时逐条勾掉。

| # | 假设 | 依据 | 若不成立 |
|---|---|---|---|
| A1 | `__arm64_sys_truncate` 在 kallsyms 里存在，且 `kp_resolve_symbol_variant()` 能解析到可 hook 的地址 | 0008 用同样的名字解析；LKM 的 `symbol_resolver` 支持精确名 + `.cfi_jt` + `.llvm.<hash>` | init 失败，打 `sukisu_kpm_supercall_install done: -ENOENT`，KSU 仍 `-95` |
| A2 | inline hook 的 trampoline 能在该函数上安装（不是 `.cfi_jt` 那种纯跳转桩、不在只读段） | KP hook 引擎在 6.6 GKI 上已有其它 hook 用例（`hook_rename_lsm`） | `hook_wrap1` 返回 4090–4095，打日志；不影响 LKM |
| A3 | `pt_regs` 里的 `pstate` 由 KSU 显式设成 `PSR_MODE_EL1h`，且在 `__arm64_sys_truncate` 入口仍保持 | 0008 `kpm.c` 的 `regs.pstate = PSR_MODE_EL1h`；调用是普通 C 调用，不会改 `pt_regs` 内容 | 判定为 EL0 放行，probe 恒 `-95` |
| A4 | 0008 在进桥前已把用户字符串拷成内核缓冲（内核指针） | `handle_kpm()` 的 `kzalloc`+`strncpy_from_user`（LOAD/CONTROL/UNLOAD/INFO/LOAD_EVENT 全覆盖） | 若某天改成直接传用户指针，shim 会 `strnlen` 到用户地址 → 极可能 oops；届时需要 shim 侧 `access_ok`+`strncpy_from_user` 分支 |
| A5 | `x9..x30` 在合成帧里确实是 0（KSU 用 `struct pt_regs regs = {0}` 初始化） | 0008 `kpm.c` | 全部请求 `-EPROTO` |
| A6 | ABI 版本恒为 2（`SUKISU_KPM_ABI_VERSION`） | `supercall.h`、0008 `bridge.h` | probe 失败 → `-95`；需要同步升版 |
| A7 | `kp_kpm_init()` 的返回值能代表 loader 可用性（失败时 loader 后续调用返回 `-ENOSYS`） | `lkm/kpm/module.c` 的 `kp_kpm_init()` 在无可执行内存分配器时返回 `-ENOSYS` | 非 PROBE op 的错误码可能从 `-ENOSYS` 变成 loader 具体错误，语义仍正确 |
| A8 | 没有第三方模块用**自己的** inline hook 抢 `__arm64_sys_truncate` 的 prologue | 本仓库/常见 SUSFS 版本未 hook 它 | 两个 hook 引擎互相打架；表现为偶发崩溃或 hook 安装失败。见 Q4 |
| A9 | KSU 的 KPM 前端只对 `truncate` 发合成调用 | 0008 只解析 `__arm64_sys_truncate` | `truncate64`/`ftruncate` 上的桥请求不会被识别（当前不会发生） |
| A10 | `KP_LKM_VERSION_CODE` 的编码（major<<16\|minor<<8\|patch）与 fork 的 `kpver` 一致，ksud 只解析数字部分 | `lkm/include/kp_lkm.h`、fork `supercall.h` | VERSION 的字符串部分不同（可接受，见 README §6.5） |

---

## 7. 未决问题

### Q1. kCFI 下 wrapper 的 CFI 兼容

- shim 的 TU 默认带 CFI；但它只做**直接调用**（`hook_wrap`、`kp_*` 都是直接符号），
  间接调用点都在 `-fno-sanitize=cfi` 编译的 hook 引擎里；`hook_wrap1()` 是
  `static inline`，把回调地址交给引擎，由引擎间接调用。
- 风险点：若未来 shim 里出现"通过函数指针调用内核函数"（例如加回调注册），CFI
  会检查 `__cfi_*` 哈希，而目标可能在 `-fno-sanitize=cfi` 的 TU 里、没有哈希。
- 备选：`CFLAGS_sukisu_shim.o += -fno-sanitize=cfi`（KP 对 `hook/hook_engine.o` 就是
  这么做的）。**当前未加**，避免无谓关闭检查。
- 待验证：真机 `dmesg | grep -i cfi` 是否有 `CFI failure at sukisu_shim_*`。

### Q2. 与 `sys_call_table`/KSU 的共存

- 45 号槽仍是 `kp_supercall_handler`；本 shim 不劫持槽。LKM 的 APatch 协议与 KSU
  的合成帧通过"EL1h + 魔数"区分，两者都在同一入口上分层。
- KSU 自己的 syscall hook（`ni_syscall` 空槽，`setresuid`/`execve`/`execveat`/
  `newfstatat`/`faccessat`）不碰 truncate，无交集。
- 待验证：KSU 与 KP 同时装时，谁先 hook `__arm64_sys_truncate` 不影响结果（KP 的
  chain 在函数 prologue，KSU 不 hook 它）。

### Q3. "只要 EL1h"是否足够

- 目前是 EL1h + `x0` + `x6` + `x7` + `x8` + `x9..x30` 共 6 个约束。理论上内核里
  任何能构造 `pt_regs` 并调用 `__arm64_sys_truncate` 的代码都能伪造（这是公开
  协议，本来就不做安全边界）。
- 真正的权限边界在 KSU ioctl：`handle_kpm()` 只对 manager/root 开放。若担心
  "非 KSU 的内核代码误触发"，可再加 `regs->sp`/`regs->pc` 的合理性检查，但会
  引入平台相关性，当前不做。
- 待办：真机上确认没有其它组件（如 KSU 的 su 兼容层）会以 EL1h 调 truncate。

### Q4. 其它 inline hook 的冲突

- 若某个模块（SUSFS 变体、厂商安全模块）也 hook `__arm64_sys_truncate` 的
  prologue，两个引擎会互相覆盖 trampoline。表现：后装者生效、先装者失效，
  或 `hook_wrap` 返回 `HOOK_DUPLICATED`(4094)。
- 当前无已知冲突；卸载时 `hook_unwrap` 只移除自己的链节点，不会拆别人的。

### Q5. 性能

- 每次 `truncate` syscall：一次 trampoline 跳转 + 一次 `pstate` 掩码比较 +
  一次 64 位比较（magic）。`ksud` 的 KPM 调用频率很低（list/info/load），可以忽略。
- 若将来把 hook 扩大到 `ftruncate64` 等高频路径，需要重新评估。

### Q6. 符号解析漂移（`.cfi_jt`/`.cfi`）

- 两边回退顺序不同可能解析到不同地址：0008 是 `__arm64_sys_truncate` →
  `__arm64_sys_truncate.cfi_jt` → `.cfi`；本 shim 是
  `kp_resolve_symbol_variant()`（精确名优先，然后 `.cfi_jt`/`.llvm.<hash>`）。
- 若真出现不一致，`ksud kpm list` 恒 `-95`，但 `dmesg` 里 shim 的成功日志会打印
  target 地址，KSU 侧日志（`CONFIG_KSU_DEBUG`）会打印它调用的地址，可对比。
- 待办：M3 真机把两边地址记录下来，写进 `docs/KPM.md`。

### Q7. loader 的 RCU 语义（上游问题）

- `lkm/kpm/module.c` 全文件有 `rcu_read_lock()`，但**没有任何**
  `synchronize_rcu()`/`kfree_rcu()`：unload 直接 `kfree(mod)`，read 侧没有宽限期
  保护。这不是 shim 引入的，但 shim 让 KPM 的 LIST/INFO 变得可达，等于把这个
  竞态暴露给 `ksud`（例如 list 与 unload 并发）。
- 建议：上游改成 `spin_lock` 全程，或 unload 用 `call_rcu`/`synchronize_rcu`。
  本补丁**不修**（超出 M2 范围，且要评估对已有 KPM 的影响）。

### Q8. 上游是否接受 loader 加固

- `sukisu_shim.patch` 的 `lkm/kpm/module.c` 段是独立可丢弃的（`git apply --exclude`）。
- 若上游不想改 loader，至少保留 shim 的 scratch 隔离；但 LIST/INFO 的根因 bug 仍在，
  建议单独向上游提 issue（附 README §7 #4/#5/#6 的复现描述）。

### Q9. 卸载后 KSU 的行为

- 卸载 LKM 后 `ksud` 的 probe 回到 `-95`（预期）。合成帧落到真 `truncate` 返回
  `-EBADF`，无副作用；但 `ksud` 可能把这个 `-EBADF` 当成"KPM 不可用"之外的错误。
  建议 ksud 把 `-EBADF` 也归入 "no KP"（上游行为，不在本仓库范围）。

### Q10. UAPI 版本 vs ABI 版本

- `docs/KPM.md` 记录 `UAPI=6` 是 KSU 与 ksud 的 ioctl 协议版本，与本 shim 的
  ABI v2 是两层协议。改动任一层都要同步三处：`supercall.h`、0008 `bridge.h`、
  本目录 `sukisu_shim.h`。M2 不涉及升级，但改版时容易漏。

---

## 8. 测试策略

- **静态**：`sukisu_shim.patch` 的 `git apply --check` 与逐字重放（已做）；
  `bash -n selftest_shim.sh`（已做）。
- **编译**：CI 里 clone KP → apply → `make -C $KDIR M=...`（M1 脚本已有）；
  符号检查加 `sukisu_shim_init/exit`。
- **真机**：`selftest_shim.md` 的步骤；先 PROBE/NUM（不需要 KPM 文件），再 demo
  `.kpm` 走 LOAD/LIST/INFO/UNLOAD。
- **负向**：`ksud kpm info 不存在的名字` 期望 `-ENOENT`（同时验证 rcu 修复不会
  卡死/告警）；`insmod` 后立刻 `rmmod` 不崩（hook 安装/移除对称）。
- **回归**：M4 跑 SUSFS/extension 既有用例，确认 45 号 handler 与 inline hook
  不互相影响。

---

## 9. 与其它文档的关系

- `docs/KPM.md`（kpm-lkm-build 维护）：记录"无 KP 时 -95"的现状与真机日志；M3 验收
  后应更新为"装载 KP LKM 后 probe=2、NUM=0"。本文件不修改它。
- `docs/EXTENSIONS.md`：路线 A/B/C 的取舍背景；本实现即路线 A 的 LKM 变体。
- `artifacts/recon/kpm-plan.md`：M1–M4 计划、CI 脚本形态、风险清单；本实现对应
  M2 交付物（计划里叫 `sukisu_sc.c`，交付时按任务书命名 `sukisu_shim.c`）。
