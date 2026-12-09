# KernelPatch LKM × SukiSU KPM 魔数桥（M2 源码交付）

状态：**源码级交付，未编译验证**（本机没有 `$KDIR` 内核源码树）。补丁已对
bmax121/KernelPatch@`48c21d793958` 的 `lkm/` 目录做过 `git apply --check` 与
重放后逐字比对（见 §9）。

对应里程碑与计划：`artifacts/recon/kpm-plan.md` 的路线 A-LKM、M2。

```
docs/KPM.md 记录的真机现象：KSU_IOCTL_EXTENSION(KPM, IO) -> KPM_NUM result = -95 (EOPNOTSUPP)
本 shim 要把它变成 0（无 KPM 已加载）或模块数量。
```

---

## 1. 为什么需要它

SukiSU 的 KPM 前端（本仓库 `patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch`
里的 `drivers/kernelsu/kpm/kpm.c`）不是通过 ioctl 直接进 KPM loader 的，而是
**把 `__arm64_sys_truncate` 当 RPC 桩**：

1. `find_kernel_symbol_exact("__arm64_sys_truncate")`，失败再试 `.cfi_jt`、`.cfi`；
2. 在栈上构造 `struct pt_regs`，`pstate = PSR_MODE_EL1h`（**构造出"内核态保存现场"**），
   `regs[0] = 0x53554b504d000002`，`regs[1] = op`，`regs[2..5] = 参数`，
   `regs[6] = 0x4b504d4252494447`，`regs[7] = 0x53554b494e544552`，
   `regs[8] = 2`，`regs[9..30] = 0`；
3. 先发 `PROBE`，与 `SUKISU_KPM_ABI_VERSION`（=2）比对；不相等就 `-EOPNOTSUPP`；
4. 再按 op 发正式请求。

镜像版 KernelPatch 在 `kernel/patch/sukisu/sukisu.c` 里用 **inline hook** 挂在
`__arm64_sys_truncate` 上（`sukisu_kpm_supercall_install()`），校验魔数后
`skip_origin = 1` 并直接返回 dispatch 结果。

bmax121 的 **LKM 版没有 `patch/sukisu/` 目录**：它把 syscall 45 换成了 APatch 风格的
`kp_supercall_handler()`，只认 APatch 的 a0/a1 校验。于是上面第 3 步的合成调用一路
落到真正的 `truncate` 上，`ksud` 每次 probe 都拿到 `-EOPNOTSUPP`，KPM 通道整体不可用
（`docs/KPM.md:187`）。

本目录提供一个约 550 行的 shim：**在 LKM 内部安装同样的 inline hook，把 ABI v2 分发到
`lkm/kpm/module.h` 的内核侧 API**。不碰 `sys_call_table[]`，因此与 LKM 自带的
APatch 45 号 handler、KSU 自己的 syscall hook 都不冲突。

---

## 2. 交付物

| 文件 | 行数 | 作用 |
|---|---|---|
| `sukisu_shim.c` | 556 | 实现。落位 `lkm/kpm/sukisu_shim.c` |
| `sukisu_shim.h` | 103 | 协议常量 / op 枚举 / init-exit 原型。落位 `lkm/kpm/sukisu_shim.h` |
| `sukisu_shim.patch` | 765 | 对 `lkm/Kbuild`、`lkm/core/init.c`、`lkm/kpm/module.c` 的最小 diff + 两个新文件 |
| `0002-kpm-only-init.patch` | 86 | 对 `lkm/core/init.c` 的 diff：`KP_LKM_KPM_ONLY` 默认 1 时跳过 supercall / su / manager / rename 初始化（§11） |
| `../kernelpatch/0002-stage-panic.patch` | 402 | 对 `lkm/kpm/module.c` 的 diff：M4 调试用的阶段探针（`kp_abort_stage` + `kp_abort_action`：0=不干预 / 1=panic() / 2=返回 `-EINTR`；`kp_probe_mode=1` 把 init 放到 `kpm-probe` 内核线程里跑、10 s 超时返回 `-ETIMEDOUT` 并 dump 该线程），阶段表是 X-macro，清理标签由 `scripts/66_check_kpm_stage_probe.py` 校验（`docs/KPM-LKM.md` §12） |
| `README.md` | 本文件 | 应用方式、ABI、差异说明 |
| `selftest_shim.md` | — | 上机 / CI 验收步骤 |
| `selftest_shim.sh` | — | 上述步骤里可自动化的部分（`bash -n` 通过） |
| `../../docs/KPM-LKM-SHIM.md` | — | 设计说明、假设清单、未决问题 |

---

## 3. 怎么应用

### 3.1 方式 A：`git apply`（推荐）

```bash
git clone https://github.com/bmax121/KernelPatch && cd KernelPatch
git checkout 48c21d793958
git apply -p1 /path/to/patches/kernelpatch-lkm/sukisu_shim.patch
```

只要桥接、不动上游 loader 的实现（放弃 `module.c` 的三处加固）：

```bash
git apply -p1 --exclude=lkm/kpm/module.c /path/to/sukisu_shim.patch
```

### 3.2 方式 B：手工

1. `cp sukisu_shim.c sukisu_shim.h KernelPatch/lkm/kpm/`；
2. `lkm/Kbuild` 的 `kernelpatch-objs` 末尾：

   ```make
   -	kpm/kpm.o
   +	kpm/kpm.o \
   +	kpm/sukisu_shim.o
   ```

3. `lkm/core/init.c`：
   - 在 `#include "../kpm/module.h"` 后加 `#include "../kpm/sukisu_shim.h"`；
   - `kernelpatch_init()` 里、`kp_kpm_init()` 之后、`kp_supercall_install()` 之前：

     ```c
     rc = sukisu_shim_init(rc == 0);
     if (rc)
         logkw("sukisu KPM shim install failed: %d\n", rc);
     ```

   - `kernelpatch_exit()` 开头加 `sukisu_shim_exit();`。

### 3.3 与任务书里文件名的对照

任务书提到"`lkm/Makefile` 加 obj、`lkm/kpatch_module.c`"，那是 KernelPatch 早期/
别的分支的布局；**在 `48c21d793958` 上不存在这两个位置**：

| 任务书说法 | 该 commit 的真实位置 |
|---|---|
| `lkm/Makefile` 的模块对象清单 | `lkm/Kbuild` 里的 `kernelpatch-objs` |
| `lkm/kpatch_module.c` 的 init/exit | `lkm/core/init.c` 的 `kernelpatch_init()` / `kernelpatch_exit()` |

`lkm/Makefile` 只是 `make -C $(KDIR) M=$(ODIR) src=$(MDIR) modules` 的外壳，并把
`.altinstructions` 从 ko 里剥掉，**不需要改**。

### 3.4 导出符号

不需要新增任何导出符号。shim 只调用同一个 `kernelpatch.ko` 内已有的符号：

- `hook_wrap` / `hook_unwrap`（`lkm/hook/hook_engine.o`）
- `kp_load_module_path` / `kp_unload_module` / `kp_module_control0` /
  `kp_get_module_nums` / `kp_list_modules` / `kp_get_module_info` / `kp_load_module`
  （`lkm/kpm/module.o`）
- `kp_resolve_symbol_variant`（`lkm/infra/symbol_resolver.o`）
- `logki`/`logke`/`logkd`（宏）

`lkm/include/symbol.h` 的 `KP_EXPORT_SYMBOL()` 是空的（模块内直接链接），所以也没
有 `EXPORT_SYMBOL` 的兼容性问题。

---

## 4. ABI

### 4.1 入口寄存器

| 寄存器 | 含义 | 校验 |
|---|---|---|
| `x0` | `0x53554b504d000002` | 不等 → 不是桥请求，**原样放行** |
| `x1` | op（见 4.2） | 未知 op → `-EOPNOTSUPP` |
| `x2..x5` | a1..a4 | 按 op 校验 |
| `x6` | `0x4b504d4252494447`（"KPMBRIDG"） | 不等 → `-EPROTO` |
| `x7` | `0x53554b494e544552`（"SUKINTER"） | 不等 → `-EPROTO` |
| `x8` | ABI version = `2` | 不等 → `-EPROTO` |
| `x9..x30` | 保留，必须为 0 | 任一非 0 → `-EPROTO` |
| `pstate` | 必须 `PSR_MODE_EL1h`（`0x5`） | 否则原样放行 |

调用约定是 `void (*)(const struct pt_regs *)`，与 `__arm64_sys_truncate` 一致；
返回值走 `regs.regs[0]`（KSU 前端读 `fn()` 的 `long` 返回值）。

### 4.2 op 与参数映射

`a1..a4` 即 `x2..x5`。"内核指针"= 调用方已经 `copy_from_user` 过的内核缓冲区
（见 4.4）。"用户指针"= 协议里明确留给用户态的那一个。

| op | 名称 | a1 (x2) | a2 (x3) | a3 (x4) | a4 (x5) | 转发到（本 shim） |
|---|---|---|---|---|---|---|
| 0 | PROBE | 0 | 0 | 0 | 0 | 返回 `2`。全部参数必须为 0，否则 `-EINVAL` |
| 1 | LOAD | path（内核） | args（内核，可 NULL/空） | reserved（**用户指针**，0008 传 0） | 0 | `kp_load_module_path(path, args, reserved)` |
| 2 | UNLOAD | name（内核，≤32） | reserved（**用户指针**，0008 传 0） | 0 | 0 | `kp_unload_module(name, reserved)` |
| 3 | NUM | 0 | 0 | 0 | 0 | `kp_get_module_nums()` |
| 4 | LIST | out（内核，≥1 字节） | capacity（1..4096） | 0 | 0 | `kp_list_modules()` + 私有 scratch + 截断 |
| 5 | INFO | name（内核，≤32） | out（内核） | capacity（1..4096；0008 固定 256） | 0 | `kp_get_module_info()` + 私有 scratch + 截断 |
| 6 | CONTROL | name（内核，≤32） | ctl_args（内核，非空） | out_msg（**用户指针**，可 NULL） | outlen（0..4096；有 a3 才能非 0） | `kp_module_control0(name, args, out_msg, outlen)` |
| 7 | VERSION | out（内核） | capacity（1..4096） | 0 | 0 | `snprintf(out, cap, "%u (%s)", KP_LKM_VERSION_CODE, KP_LKM_VERSION_STRING)` |
| 8 | LOAD_EVENT | path（内核） | args（内核，可空） | event（内核，≤64，非空） | 0 | 读文件 + `kp_load_module(data, len, args, event, NULL)` |

0008 的等价注释（`drivers/kernelsu/kpm/bridge.h`）：
`LOAD(path,args,user_reserved)`、`UNLOAD(name,user_reserved)`、`NUM()`、
`LIST(kernel_buf,size)`、`INFO(name,kernel_buf,size)`、
`CONTROL(name,args,user_output,size)`、`VERSION(kernel_buf,size)`。

### 4.3 返回值 / errno

| 情况 | 返回 |
|---|---|
| 成功（PROBE / NUM / LIST / INFO / VERSION） | ≥0：ABI 版本、模块数、写入字节数 |
| 成功（LOAD / UNLOAD / CONTROL） | loader 的返回值（通常 0） |
| 魔数帧不完整（x6/x7/x8 错、x9..x30 非 0） | `-EPROTO`，且**不触碰任何参数** |
| op 的保留参数非 0、必填参数缺失 | `-EINVAL` |
| 字符串超长 / 未 NUL 终止 | `-ENAMETOOLONG` |
| 未知 op | `-EOPNOTSUPP` |
| 本 LKM 的 KPM loader 初始化失败（`kp_kpm_init()` 失败） | 非 PROBE 一律 `-ENOSYS`（PROBE 仍回 2） |
| VERSION 容量不足 | `-ENOBUFS` |
| 加载器自身错误 | 原样透传（`-ENOENT`、`-ENOMEM`、`-EIO`、`-EFBIG`、…） |

### 4.4 指针语义（本 shim 最容易写错的一点）

**shim 收到的字符串参数是内核指针，不是用户指针。**

`handle_kpm()` 在进桥之前已经：`kzalloc` + `strncpy_from_user`（LOAD 的 path 1024、
CONTROL 的 name 32、INFO 的 name 32……），LOAD_EVENT 的三个字段也同样
`copy_from_user`。桥调用发生在同一个 ioctl 栈帧里，这些内核缓冲区全程有效。

因此**不能**调用 `lkm/kpm/kpm.c` 里的 `kp_kpm_*_sc()` 系列：那些是给
"用户指针直接进来"的场景准备的（内部 `strncpy_from_user`），喂内核地址会稳定
`-EFAULT`。必须走 `lkm/kpm/module.h` 的内核侧 API（本 shim 的做法），`kp_load_module`
内部也只 `kstrdup` args、不拷贝 path 内容。

协议里仍然按用户指针处理的两个参数：

- LOAD / UNLOAD / LOAD_EVENT 的 `reserved`（KPM 的 load-result 输出缓冲），
  由 loader 的 `copy_to_user` 消费；0008 现在传 0/NULL；
- CONTROL 的 `out_msg`（`char __user *`）。

本 shim 对它们不做 `access_ok` 预检（loader 自己会 `copy_to_user` 并返回 `-EFAULT`），
只做"长度 ≤4096、有指针才能有长度"的帧校验。**LOAD_EVENT 的 `reserved` 被强制要求
为 0**：LKM 的 `kp_load_module()` 把 `reserved` 直接交给
`set_kpm_load_result()`，而我们这条路径没有"先读文件再带 reserved"的中间层，
传非 0 会返回 `-EINVAL`（0008 永远传 0，不影响）。

### 4.5 为什么必须是 EL1h

`__arm64_sys_truncate` 也会被**真正的 EL0 用户态调用**（直接走
`sys_call_table[45]`，或 LKM 的 `kp_supercall_handler()` 鉴权失败后回落到
`kp_orig_truncate()`）。这时 `pt_regs` 里是用户寄存器，`x0` 是 fd。

只看 `x0 == magic` 不足以区分"合成帧"和"真实 syscall"：magic 的构造是对外的，一个
恶意 EL0 进程没法让 `x0` 等于它（fd 只可能是 `int` 范围），但**内核里任何直接调用
`__arm64_sys_truncate()` 的代码**都可能凑出同样的寄存器。`pstate` 是唯一由调用方
显式指定的"现场来源"标签，再加上三重魔数和 `x9..x30` 全零，才构成 4 个独立约束。

本 shim 的顺序（全部 fail-closed）：

1. `!regs` 或 `processor_mode(regs) != PSR_MODE_EL1h` → 直接 `return`（原函数照常执行）；
2. `x0 != magic` → 直接 `return`；
3. 到这里才认领：`skip_origin = 1`、`ret = -EPROTO`；
4. 校验 `x6/x7/x8`、`x9..x30`，任一失败 → 保持 `-EPROTO` 返回；
5. 才 dispatch。

第 3 步必须发生在第 4 步之前：否则一个"魔数对、其余错"的帧会落回真正的
`truncate()`，把 `x0` 当 fd 去截断某个文件。默认 `-EPROTO` 让"帧畸形"和
"帧合法但 op 出错"在调用方看来都是明确的错误码，而不是副作用。

### 4.6 probe 返回 1 还是 2

三份材料互相矛盾，**以源码为准 = 2**：

| 来源 | 值 |
|---|---|
| `SukiSU-Nova/SukiSU_KernelPatch_patch` 的 `kernel/patch/sukisu/README.md` | 1（"returns 1"）— **文档漂移** |
| 同仓库 `supercall.h` 的 `SUKISU_KPM_ABI_VERSION` | 2 |
| 同仓库 `sukisu.c` 的 dispatch PROBE 分支 | `return SUKISU_KPM_ABI_VERSION;` = 2 |
| 本仓库 `patches/vendor/0008` 的 `drivers/kernelsu/kpm/kpm.c` | `if (fn(&regs) != SUKISU_KPM_ABI_VERSION) return -EOPNOTSUPP;` = 2 |

本 shim `PROBE` 返回 `SUKISU_SHIM_PROBE_ANSWER == SUKISU_SHIM_ABI_VERSION == 2`。
如果哪天遇到只认 1 的旧 ksud，它会把 2 当失败（`-EOPNOTSUPP`），这是协议层问题，
不是 shim 能兼容的——两边必须同时是 v2。

### 4.7 输出缓冲上限

协议上限 4096：LIST/INFO/VERSION 的 capacity、CONTROL 的 outlen 都是
`1..4096`（CONTROL 允许 0 + NULL）。**0008 的 INFO 固定只申请 256 字节**并按 256
调用，所以 INFO 实际永远拿不到 4096 的完整信息；本 shim 两种都支持，只保证
"capacity 是多少就写多少、超了截断"。

---

## 5. 调用链（与 0008 的对应关系）

```
ksud ──ioctl(KSU_IOCTL_EXTENSION, KPM, IO)──▶ drivers/kernelsu/kpm/kpm.c : handle_kpm()
                                                   │  copy_from_user / strncpy_from_user
                                                   ▼
                                             sukisu_kpm_bridge(op, a1..a4)
                                                   │  找 __arm64_sys_truncate(+.cfi_jt/.cfi)
                                                   │  填合成 pt_regs（pstate=EL1h, x0..x8）
                                                   ▼
                                   __arm64_sys_truncate  ← inline hook（本 shim 安装）
                                                   │  sukisu_shim_before_truncate()
                                                   │  EL1h + magic + x6/x7/x8 + x9..x30
                                                   ▼
                                   sukisu_shim_dispatch() ──▶ lkm/kpm/module.c 的内核 API
                                                   │
                                                   ▼
                                         fargs->skip_origin = 1 ; fargs->ret = rc
```

非桥调用（真实 EL0 truncate、以及 45 号 handler 回落）在第一步或第二步就 `return`，
走原函数，行为不变。

---

## 6. 与镜像版 fork 的差异（诚实清单）

除"要不要 hook 45 号"以外，行为基本对齐；以下是刻意不同或必须说明的点：

1. **校验顺序微调**：fork 在 `skip_origin` 之前就 `return` 掉 EL1h/魔数不匹配的情况，
   本 shim 相同；参数校验的先后（先 out/capacity 还是先 name）不同，**错误码集合不变**，
   只有"同时有两处错误"时才可能拿到不同 errno。
2. **INFO 返回长度**：fork 在 `rc >= capacity` 时把返回值截到 `capacity-1`；本 shim
   返回实际写入的字符串长度（同样 ≤ `capacity-1`）。语义一致，取值可能差 1 以内。
3. **LIST**：fork 调 `list_snapshot()`；LKM 只有 `kp_list_modules()`（返回"应有的
   总长度"且末尾 `out[off-1]=0`）。本 shim 用私有 scratch + memcpy，行为对齐且不给
   KSU 缓冲越界的可乘之机。
4. **LOAD_EVENT**：fork 有 `load_module_path_event()`；LKM 只有
   `kp_load_module(data,len,args,event,reserved)`。本 shim 自己 `filp_open` + `kernel_read`
   （与 `kp_load_module_path()` 同款实现，除事件名外行为一致），**reserved 必须为 0**。
5. **VERSION 的括号内容**：fork 打 build time（`get_build_time()`），LKM 没有该信息，
   改用编译期 `KP_LKM_VERSION_STRING`（"0.13.3"）。数字部分 `kpver` 的编码一致。
6. **KPM loader 不可用**：fork 不区分"没 KP"和"KP 的 loader 坏了"；本 shim 让
   PROBE 始终回 2，非 PROBE 回 `-ENOSYS`，上层可据此区分（与 LKM 自己的
   `kp_kpm_init()` 失败日志一致）。
7. **op > 8**：`-EOPNOTSUPP`（fork 相同）。

---

## 7. 本次侦察发现的上游/前端不一致点

| # | 位置 | 问题 | 本补丁的处理 |
|---|---|---|---|
| 1 | fork README vs `supercall.h`/`sukisu.c`/0008 | probe 返回值写 1，源码是 2 | 以 2 为准，README(§4.6) 写明 |
| 2 | 协议"输出缓冲 4096" vs 0008 INFO 固定 256 | 文档容易被读成 INFO 也有 4KB | shim 两者兼容；文档标注实际值 |
| 3 | `supercall.h` 有 LOAD_EVENT(8)，fork README 称"可选、旧 KP 回 -EOPNOTSUPP 时回退 LOAD" | LKM 没有 event-aware 的 path API | 已实现（自读文件）；reserved 必须 0 |
| 4 | `lkm/kpm/module.c: kp_list_modules()` | `snprintf(out+off, size-1-off, ...)` 在 `off >= size-1` 时长度下溢为 `SIZE_MAX`，越界写；末尾 `out[off-1]` 也可能越界 | 补丁给出 clamp（可选段）；shim 另有 scratch 隔离 |
| 5 | `kp_get_module_info()` 的 `!mod` 分支 | `goto out` 缺 `rcu_read_unlock()`（其它同级函数都是 `goto out`），直接 `return -ENOENT` 泄漏 rcu 读锁 | 补丁修复 |
| 6 | `kp_get_module_info()` 截断分支 | `out_info[sz-1]=0`，`sz` 是未截断长度，可能越界 | 补丁改为 `min_t(int, sz, size)-1` |
| 7 | module.c 的 `rcu_read_lock()` | 全文件没有配套 `synchronize_rcu()`/`kfree_rcu()`，load/unload 不等待宽限期，RCU 保护名不副实 | **未修**（上游设计问题，属 loader 的并发模型），在 `docs/KPM-LKM-SHIM.md` 未决问题里记录 |
| 8 | 0008 `bridge.h` 注释里的 `user_reserved` / `user_output` | 实际句柄永远传 0，两条路径都没被真机走过 | shim 按协议保留支持，但 LOAD_EVENT 的 reserved 显式拒绝 |
| 9 | `KPM_NAME_LEN=32` 只是编译期宏，loader 不校验 `.kpm.info` 名字长度 | 恶意/畸形 KPM 名称可触发 #4 | 补丁 clamp 后无害；文档记录 |
| 10 | LKM 与镜像版的 hook 目标解析都有 `.cfi_jt`/`.cfi` 回退 | 若两边解析结果不一致，probe 失败且无明确日志 | shim 优先精确名（与 0008 同序），并在成功日志里打 target 地址；selftest 有诊断项 |

---

## 8. 编译 / 集成注意

- **CFI**：`lkm/core/init.c` 里 `kp_bypass_kcfi()` 在 `kp_kpm_init()` 之前执行，
  本 shim 的 `sukisu_shim_init()` 又在其后（`kp_kpm_init` 之后、`kp_supercall_install`
  之前），因此 `hook_wrap1()` 安装 hook 时 CFI bypass 已经生效。shim 对象本身**不加**
  `-fno-sanitize=cfi`：它只做直接调用，不把函数指针交给被 CFI 检查的间接调用点；
  hook 引擎本身是 `-fno-sanitize=cfi` 编译的。若真机上出现 CFI trap（`CFI failure`），
  再在 `lkm/Kbuild` 加 `CFLAGS_sukisu_shim.o += -fno-sanitize=cfi`——注意那会关掉
  shim 内部的间接调用检查，只在确认必要时用。
- **initcall 顺序**：shim 不用 `module_init`/`late_initcall`，由 `kernelpatch_init()`
  显式调用，避免与 `NEED_OWN_STACKPROTECTOR` 的 naked `kernelpatch_init_early`
  互相干扰。
- **卸载**：`sukisu_shim_exit()` 放在 `kernelpatch_exit()` 最前面（早于
  `kp_supercall_uninstall()`）。卸载后 KSU 若还在发合成调用，会落到真正的
  `truncate()`：`x0` 是一个巨大值（`0x53554b504d000002`），作为 fd 必然越界，
  `ksys_truncate()` 返回 `-EBADF`，**不会误截断任何文件**；但没有桥也就没有 KPM
  能力，这是卸载 LKM 的必然结果。
- **不碰 `sys_call_table[]`**：KPM-only 模式（§11）下模块**不安装** 45 号
  supercall，也不替换 `__NR_execve`；整张表完全归 SukiSU。只有非 KPM-only
  构建（`KP_LKM_KPM_ONLY=0`，仅在纯 APatch 设备上用）才由 KP 占 45 号，
  此时 KSU 的 hook 走 `ni_syscall` 空槽，二者与 inline hook 互不影响。
- **只 hook `truncate`**：KSU 只用这一个桩；`truncate64`/`ftruncate`/`ftruncate64`
  不拦（否则每次文件截断都要多进一次回调）。

---

## 9. 自验（本机做了什么）

1. `sukisu_shim.patch` 的生成方式：从 KP 仓库的 **git blob**（LF）导出
   `lkm/Kbuild`、`lkm/core/init.c`、`lkm/kpm/module.c` 到临时仓库，施加集成改动，
   `git diff` 出补丁。用工作树（CRLF）会产出 116KB 的全文件重写，已在生成器里
   特意绕开。
2. 在另一份 pristine 副本上：
   - `git apply --check -p1`：通过；
   - `git apply -p1` 后与生成树 `diff -ru`（排除 `.git`）：**逐字一致**；
   - `git apply --check --exclude=lkm/kpm/module.c`：通过（可选段可单独放弃）。
3. `bash -n selftest_shim.sh`：通过。
4. **未做**：内核编译、`insmod`、真机 syscall。本机没有 `$KDIR`，也没有设备。

---

## 10. 后续（M2 之后，需要 kpm-lkm-build 配合的地方）

kpm-lkm-build 的 `feat/kpm-lkm` 负责 `scripts/`、`.github/`、`docs/KPM.md`，与本分支
独立（不改同一文件）。它需要在 CI 里补的步骤：

1. clone `bmax121/KernelPatch@48c21d793958`；
2. **应用本补丁**：`git apply -p1 patches/kernelpatch-lkm/sukisu_shim.patch`
   （或把 `sukisu_shim.c/.h` 拷进 `lkm/kpm/` 并改 `lkm/Kbuild`、`lkm/core/init.c`
   两处——若 CI 用"拷文件"而不是 patch，这两处**必须**有）；
3. 现有编译命令不变：`make -C $KDIR M=$WORK/kp/lkm src=$WORK/kp/lkm modules`
   + `llvm-objcopy --remove-section .altinstructions`；
4. 符号检查增加：`llvm-nm kernelpatch.ko | grep -E "sukisu_shim_init|sukisu_shim_exit"`，
   并确认 `hook_wrap`/`kp_load_module_path`/`kp_get_module_nums` 仍存在；
5. 产物仍按计划放 `/data/adb/kp/kernelpatch.ko`；
6. 真机验收按 `selftest_shim.md`；`docs/KPM.md` 的 -95 段落可在 M3 验收后由
   kpm-lkm-build 更新为"有 KP LKM 时 probe=2、NUM=0"。

需要 shim 侧配合的潜在调整（先不预先实现，等 CI/真机信号）：

- 若 CI 的 KP checkout 还带别的本地改动导致 `lkm/Kbuild` 冲突，改为"拷文件 + 两处
  手工编辑"分支；
- 若真机 CFI trap，按 §8 加 `CFLAGS_sukisu_shim.o`；
- 若 `.cfi_jt` 解析不一致导致 probe 恒 `-95`，抓
  `dmesg | grep sukisu_kpm_supercall_install`（打印 target 地址）与 KSU 侧解析日志
  对比。

---

## 11. KPM-only 初始化（`0002-kpm-only-init.patch`，M2.1）

**触发原因**：M2 的 `kernelpatch.ko`（run 48238504404，sha256 `d1d4ce44…c0a6c4`）
在真机 dada（`6.6.144-android15-8-4k`，**内置 SukiSU**）上 `insmod` 成功、
`lsmod` 也在，但 root 全丢：`su -c id` → `uid=2000(shell)`，`ksud` 不可达，
`rmmod` 无权限，只能重启。dmesg 里 KP 自己打了
`path=/data/adb/ksu/bin/busybox (su_path=/system/bin/kp)`——它把 su 通道换成了
APatch 的（`__NR_execve` → `/system/bin/kp`）。

**上游 `kernelpatch_init()` 在 KPM 之外还做四件事**（都是「接管执行流」）：

| 阶段 | 位置 | 作用 |
|---|---|---|
| `kp_supercall_install()` | `lkm/supercall/supercall.c:52` | `kp_syscall_hook(45, kp_supercall_handler, &kp_orig_truncate)`：拿 `truncate` 当 APatch supercall 桩 |
| `kp_sucompat_hook_init()` | `lkm/supercall/sucompat_hook.c:301` | 把 `__NR_execve` 换成 `kp_execve_handler`，`su` 被重定向到 `su_path`（本地/`/system/bin/kp`） |
| `kp_manager_init()` | `lkm/manager/` | 扫 `/data` 找 trusted APatch manager（dmesg 的 `trusted manager not found yet`） |
| `hook_rename_lsm()` | `lkm/hook/` | inline hook `security_inode_rename`（dmesg 的 `hook security_inode_rename rc: 0`） |

内置 SukiSU 的设备上 `execve` 和 syscall 表已有主人，这四件事只会在别人的表项上
再盖一层——所以 M2.1 把它们全部**条件编译掉**。

**补丁做法**（只改 `lkm/core/init.c`，不动 `lkm/Kbuild`，避免与
`patches/kernelpatch/0001-vendor-symbol-compat.patch` 的 Kbuild 两条 hunk 冲突）：

```c
#ifndef KP_LKM_KPM_ONLY
#define KP_LKM_KPM_ONLY 1        /* 默认 KPM-only；-DKP_LKM_KPM_ONLY=0 恢复上游 */
#endif
```

- `kernelpatch_init()`：`kp_su_load_config()` 与上述四个阶段包在
  `#if !KP_LKM_KPM_ONLY`，`#else` 只打
  `logki("kpm-only: su hooks skipped (supercall/su/manager/rename not installed)\n")`。
- `kernelpatch_exit()`：`kp_sucompat_hook_exit()`、`hook_rename_lsm_exit()`、
  `kp_supercall_uninstall()` 同样编译掉。**必须一起跳过**——它们会往
  `sys_call_table[]` 写回「原值」，而那个原值现在是 SukiSU 的。
- 保留：`kp_symres_init`、`kp_syscall_table_init`（只取地址）、
  `kp_patch_memory_init`、`kp_kstorage_init`、`kp_accctl_init`、
  `kp_sucompat_init`（只建数据）、`kp_hook_runtime_init`、`kp_bypass_kcfi`、
  `kp_kpm_init`、`sukisu_shim_init`。`kstorage`/`sucompat` 对象不能删：
  `lkm/kpm/symbols.c` 注册的 KPM 兼容符号要用它们。

**应用顺序**：必须**先** `sukisu_shim.patch`（它往 `kernelpatch_init()` 里插
`sukisu_shim_init`），**再** `0002-kpm-only-init.patch`（它的上下文是打过 shim
的文件）。顺序反了 `git apply` 会 reject。脚本里就是这个顺序，且两处都 `die`。

**CI 断言**（`scripts/65_build_kp_lkm.sh`）：

- 源码侧：`define KP_LKM_KPM_ONLY 1`、`kpm-only: su hooks skipped` 存在；
  `grep -c 'kp_supercall_install();'` 必须等于 **1**；
  `kp_sucompat_hook_init`/`hook_rename_lsm`/`kp_manager_init`/`kp_su_load_config`
  仍在文件里（只是 `#if` 掉，不许删）。
- 二进制侧：`llvm-strings kernelpatch.ko | grep 'kpm-only: su hooks skipped'`
  ——未打补丁的上游构建不可能有这个串。
- 元数据：`kernelpatch.txt` 里 `kpm only: yes (…)`；Step Summary 一行
  `| KPM-only init | yes (no supercall/su/manager/rename hooks) |`。

**为什么不再接管 su**：`insmod` 后模块对内核执行流**没有任何写入**——不换
`sys_call_table[45]`、不换 `__NR_execve`、不钩 `security_inode_rename`，只往
inline hook 表里加 KPM 自己的条目并导出 `kp_kpm_*`。SukiSU 的 su 通道原样保留，
所以 `su -c id` 仍是 `uid=0 u:r:ksu:s0`。卸载路径也对称：shim 退出 + inline hook
还原，不碰别人的表项，`rmmod` 依旧干净。
