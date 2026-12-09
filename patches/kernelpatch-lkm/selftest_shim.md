# selftest：KPM 魔数桥真机 / CI 验收

适用：KernelPatch **LKM** 版（含本目录的 `sukisu_shim`）+ 本仓库 SukiSU KPM 前端。
**M2 只保证源码；下面第 1 步（静态）现在就能跑，第 2 步起需要编译产物和设备。**

约定：

- `KP_KO`：编好的 `/data/adb/kp/kernelpatch.ko`（或临时路径）；
- `KSUD`：设备上的 `ksud`，命令名以 `ksud kpm --help` 为准；
- 所有命令在设备 root shell 里执行（`adb shell su -c '...'` 或 `adb root` 后 `adb shell`）。

---

## 0. 前置检查（M2 现在可做）

| 检查 | 命令 | 期望 |
|---|---|---|
| 补丁能应用到干净的 KP | `git -C KernelPatch apply --check -p1 patches/kernelpatch-lkm/sukisu_shim.patch` | 无输出，退出码 0 |
| 只看桥接段（放弃 loader 加固） | `git -C KernelPatch apply --check -p1 --exclude=lkm/kpm/module.c patches/kernelpatch-lkm/sukisu_shim.patch` | 无输出，退出码 0 |
| 脚本语法 | `bash -n patches/kernelpatch-lkm/selftest_shim.sh` | 退出码 0 |
| 源码含协议常量 | `grep -c 'SUKISU_SHIM_SUPERCALL_MAGIC2' patches/kernelpatch-lkm/sukisu_shim.c` | ≥1 |

---

## 1. 静态检查（编译产物，无需设备）

```bash
llvm-nm -g kernelpatch.ko | grep -E ' (T|t) (sukisu_shim_init|sukisu_shim_exit|hook_wrap|hook_unwrap)$'
llvm-nm -g kernelpatch.ko | grep -E ' (T|t) kp_(load_module_path|unload_module|module_control0|get_module_nums|list_modules|get_module_info)$'
readelf -S kernelpatch.ko | grep -c altinstructions   # 期望 0（lkm/Makefile 已剥）
modinfo kernelpatch.ko | grep -E '^(vermagic|license)'  # vermagic 与设备内核一致、license=GPL
```

期望：`sukisu_shim_init`/`sukisu_shim_exit` 存在；loader 的 6 个函数存在；
无 `altinstructions`；vermagic 与 `$KDIR/include/config/kernel.release` 前缀一致。

> 如果 CI 用"拷文件 + 手改"而不是 patch：少改 `lkm/Kbuild` 或 `lkm/core/init.c`
> 任一处，`sukisu_shim_init` 就不会在 `nm` 里，或者 init 里不会被调用（第 2 步日志
> 缺失）。这是最常见的集成失败。

---

## 2. 装载与基础日志

```bash
adb root
adb push kernelpatch.ko /data/local/tmp/
adb shell su -c 'insmod /data/local/tmp/kernelpatch.ko'
adb shell dmesg | grep -E 'KernelPatch LKM|sukisu_kpm'
```

期望（顺序可能被其它 KP 日志穿插）：

```
[+] KP I KernelPatch LKM loading (version d03, kernel ...)
[+] KP I KernelPatch LKM ready
[+] KP I sukisu_kpm_supercall_install done: 0 (target=ffffffc0xxxxxxxx abi=2 kpm=1)
```

判定：

- `done: 0` 且 `kpm=1`：桥已装、loader 可用 → 进第 3 步；
- `kpm=0`：桥已装但 `kp_kpm_init()` 失败。PROBE 仍会通过（ksud 不会再报 -95），
  但任何 LOAD/LIST 会得到 `-ENOSYS`；转第 6 步诊断；
- **完全没有** `sukisu_kpm` 行：shim 没被编译进去或 init 没调用（第 1 步的检查）；
- `done: -ENOENT`：符号解析失败 → 转第 6 步。

---

## 3. PROBE / NUM（KPM 通道不再 -95）

这一步不需要任何 `.kpm` 文件。

```bash
ksud kpm list        # 期望：空列表，退出码 0（之前是 -95 / EOPNOTSUPP）
ksud kpm num         # 若该子命令存在：输出 0
```

判定：

| 现象 | 结论 |
|---|---|
| `list` 退出码 0、空输出 | **M2 通过**：probe=2、NUM=0，桥通了 |
| 仍 `-95` / `EOPNOTSUPP` | shim 未生效、或 KSU 解析到的地址与 shim hook 的地址不同（`Q6`） |
| `-ENOSYS` | 桥通了但 `kpm=0`（loader init 失败） |
| `-EBADF` | 装载前已卸载 LKM 的残留，或 hook 没装上而合成帧落到真 truncate（见 README §8） |

可交叉验证：`/proc/kallsyms` 里 `__arm64_sys_truncate` 的地址，与第 2 步日志里
`target=` 的地址对比（若两边都解析到 `.cfi_jt`，地址可能不同但都指向同一跳转桩）。

---

## 4. demo `.kpm`：LOAD / LIST / INFO / UNLOAD

需要 M3 的 `demo-hello.kpm`（`artifacts/` 或 CI 产物）。

```bash
adb push demo-hello.kpm /data/local/tmp/
adb shell su -c 'ksud kpm load /data/local/tmp/demo-hello.kpm'
adb shell su -c 'ksud kpm list'                    # 期望：demo-hello
adb shell su -c 'ksud kpm info demo-hello'         # 期望：name=/version=/license=/author=/description=/args=
adb shell su -c 'ksud kpm ctl demo-hello hello'    # 若 demo 实现 ctl0
adb shell su -c 'ksud kpm unload demo-hello'
adb shell su -c 'ksud kpm list'                    # 期望：空
```

判定：

- LOAD 成功返回 0，`dmesg` 出现 KPM 自己的 init 日志（`pr_emerg`）；
- `info` 的输出字段完整、以 NUL 结尾（没被截断成半行）；
- 反序列化错误：`ksud kpm info 不存在的名字` 期望 `-ENOENT`，且 `dmesg` **不出现**
  RCU 告警（"BUG: sleeping function called from invalid context" 之类）——这是
  `kp_get_module_info()` 的 `rcu_read_unlock()` 修复在起作用。

LOAD_EVENT（op 8）目前没有独立 CLI 入口；若 ksud 版本支持（`--event` 之类），
用它加载同一个 demo，期望与普通 LOAD 等价，只是 KPM init 收到的事件名不同。

---

## 5. 卸载与回滚

```bash
adb shell su -c 'rmmod kernelpatch'
adb shell dmesg | grep -E 'sukisu_kpm|KernelPatch LKM unloaded'
adb shell su -c 'ksud kpm list'     # 期望：回到 -95（没有桥了）
```

期望日志：`sukisu_kpm_supercall_uninstall done` → `KernelPatch LKM unloaded`。
`rmmod` 之后 `ksud kpm list` 返回 `-95` 属于正常回滚，不是回归。

---

## 6. 失败诊断表（`dmesg | grep -i kp`）

| 日志 | 含义 | 处理 |
|---|---|---|
| 无 `sukisu_kpm_supercall_install` | shim 未编译/未调用 | 查 `lkm/Kbuild` 的 `kernelpatch-objs`、`lkm/core/init.c` 的两处调用 |
| `done: -ENOENT (__arm64_sys_truncate not found)` | 符号解析失败 | 查内核 kallsyms 是否有该符号、`.cfi_jt` 变体；见 Q6 |
| `done: 4090..4095 (hook_wrap1 ...)` | hook 安装失败（地址非法/重复/无内存） | 4094=`HOOK_DUPLICATED`：有别的 hook 抢先；4095=地址不可写；4093=无 trampoline 内存 |
| `done: 0 ... kpm=0` | 桥装了，loader 不可用 | 查 `kpm loader init failed: -N` 的原因（无 `module_alloc`/`execmem_alloc`） |
| `bad frame magic (x6=.. x7=.. x8=..)` | 前端 ABI 版本不一致或帧被改 | 对齐 `SUKISU_KPM_ABI_VERSION`（=2） |
| `reserved xN = ...` | 前端没清零保留寄存器 | 前端 bug；当前 0008 用 `{0}` 初始化，正常不会出现 |
| `op N -> -errno` | 具体 op 的 loader 错误 | 按 errno 定位（`-ENOENT` 模块不存在、`-EINVAL` 参数、`-ENAMETOOLONG` 超长） |
| `CFI failure at ...` | kCFI 与 hook/回调冲突 | 见 Q1，必要时给 shim 对象加 `-fno-sanitize=cfi` |
| `rcu_read_lock` 相关 BUG | loader 旧 bug（未打 module.c 加固段） | 应用完整补丁，或确认 `--exclude=lkm/kpm/module.c` 的取舍 |

---

## 7. CI 可自动化 vs 必须真机

| 步骤 | CI（无设备） | 真机 |
|---|---|---|
| 0 静态/补丁检查 | ✅ | — |
| 1 编译 + 符号 + vermagic + altinstructions | ✅ | — |
| 2 `insmod` + dmesg | ❌（除非模拟器/真机池） | ✅ |
| 3 PROBE/NUM（`ksud kpm list`） | ❌ | ✅ |
| 4 demo `.kpm` 加载 | ❌ | ✅ |
| 5 卸载回滚 | ❌ | ✅ |

`selftest_shim.sh` 覆盖：第 0 步的本地检查 + 第 2/3/4/5 步的设备部分（用 `ADB=`
指定 adb 路径；默认只读，`DO_LOAD=1` 才执行 LOAD/UNLOAD）。

---

## 8. M2 通过标准（本次交付的验收口径）

1. `git apply --check` 通过（完整 + `--exclude=module.c` 两种）；
2. 编译出的 `kernelpatch.ko` 里 `sukisu_shim_init` / `sukisu_shim_exit` 存在，
   且 `lkm/core/init.c` 的调用被编译进去（`nm` 只能证明前者，后者靠第 2 步日志）；
3. `insmod` 后 dmesg 出现 `sukisu_kpm_supercall_install done: 0`；
4. `ksud kpm list` 不再 `-95`（空列表 + 退出码 0）；
5. `rmmod` 后 dmesg 有 `sukisu_kpm_supercall_uninstall done`，且 `ksud kpm list`
   回到 `-95`（回滚正常）。
