# 仓库状态快照（2026-12-09 13:05，交接点）

> 本文件记录「此刻」的事实，供下一次接手（人或 AI）直接续上。历史细节见
> `docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、`docs/KPM.md`、`docs/EXTENSIONS.md`、
> `docs/MEMCOMP.md`、`docs/zram-multicomp.md`、`docs/OTA-KEEP-KERNEL.md`、
> `docs/mem-control-module.md`。

## 一句话

`main` 已经是一棵**能刷、能开机、带 AVB footer、header v4、六项扩展里五项可用**
的内核；KPM 的最后一个缺口（KernelPatch）已经开了新分支在 CI 里验证；zram 双重
压缩与 memcomp 各有一条分支，前者可上机、后者只到编译验证。

## 主线（origin/main = `a1d3776`）

| 提交 | 内容 |
|---|---|
| `34c5d61` | AVB footer 进打包流水线（`scripts/add_avb_footer.sh`、`vendor/avbtool.py`、`check_avb_footer.py`、文档） |
| `ddd6366` | boot header 必须是 **v4**（dada 引导器拒绝 v3，v3 会回 fastboot） |
| `a1d3776` | 合并 `feat/sukisu-ext-full`：六项 extension handler（编号 1/3 的 cpu_spoof、dynamic_manager）、真实版本串注入 `v32680-<sha8>@<branch>`、`docs/EXTENSIONS.md` |

- 设备侧验证过的产物：`boot.img` sha256 `0c97c36e…`（100663296 B，header v4，
  AVB footer `AVBf`，`--partition_size 100663296`，props os_version=15 /
  fingerprint Xiaomi dada / security_patch 2026-10-01）。
- 真机跑的就是它：`6.6.144-android15-8-4k`、`boot_completed=1`、609 个模块加载、
  `ksud extension list` 六项里 **5 项 AVAILABLE**、管理器的内核版本显示
  `v32680-a1d3776d@feat/sukisu-ext-full`。

## 分支与 worktree

| 分支 | 状态 | 说明 |
|---|---|---|
| `feat/kpm` | **进行中** `bf86d1b` | KernelPatch 集成：`scripts/15_build_kernelpatch.sh` + CI 输入 `use_kernelpatch`；`docs/KPM.md` 有 ABI v2 协议与里程碑 |
| `feat/zram-multicomp` | 可上机 | zram 二级压缩 + 守护进程；产物 sha `39874d2a…`，AVB 校验通过 |
| `feat/memcomp-6.6` | 仅编译验证 | memcomp backport；产物 sha `238477fb…`；`artifacts/recon/memcomp-verify.md` 是离机审查 |
| `feat/ota-keep-kernel` | 工具已真机往返验证 | `scripts/ota-keep-kernel.sh`（status/stage/restore） |
| `feat/mem-control-module` | v2.0.3 已装设备 | 模块在 `.worktrees/feat-auto-20261209-048ba05a/modules/mem-control` |

worktree：`.worktrees/kpm`、`.worktrees/zram-multicomp`、`.worktrees/memcomp-6.6`、
`.worktrees/ota-keep-kernel`、`.worktrees/feat-auto-20261209-048ba05a`。

## 设备现状（USB `82481a60`，小米 15 / dada）

- slot `_a`；boot_a 是我们刚刷的 `0c97c36e…`（ext-full 全功能）；boot_b 是原厂
  `7935a651…`；init_boot_b 原厂 `ba4864d8…`。
- SuSFS 的 uname spoof 生效：`uname -r` 报 `6.6.118-…`，`/proc/version` 是
  `6.6.144`。用 `ksud susfs set-uname <RELEASE> <VERSION>` 改运行时、
  `ksud susfs config` 持久化（`auto_start_enabled=true` / `execute_in_post_fs_data=true`）。
- 六个扩展：cpu_spoof / umount_paths / dynamic_manager / susfs / version_spoof
  AVAILABLE；KPM NOT_SUPPORTED（缺 KernelPatch 对端，见下）。

## 进行中的 CI（2026-12-09 12:52 之后）

| run | 分支 | 内容 |
|---|---|---|
| `48228426012` | main | 合并后的主线回归（AVB + v4 + 扩展） |
| `48229133581` | feat/kpm | 带 `use_kernelpatch=true`：KP 构建 + patch Image + 打包 |

## KPM 线（新开，正在推进）

- 现状：SukiSU KPM 前端已移植（`patches/vendor/0008`），通道全通；`do_kpm()` 解析
  `__arm64_sys_truncate` 并以下面 ABI 直接调用，**没有 KP 就返回 -EOPNOTSUPP**。
- 对端：`SukiSU-Nova/SukiSU_KernelPatch_patch`（KP fork），pin
  `1c5b608916357ac86a94cc736e235db1fac4a29d`；ABI v2 定义在
  `kernel/patch/sukisu/supercall.h`（magic `0x53554b504d000002`、magic2
  `0x4b504d4252494447`、magic3 `0x53554b494e544552`、x8=2、x1 操作号 0..8、保存
  模式必须 EL1h）。
- 做法：KP 是**静态修补 Image** 而非内核模块——`scripts/15_build_kernelpatch.sh`
  编 arm64 `kpimg`、host `kptools`、host patch tool，然后
  `Image -> oImage`（原文件留 `Image.kp-original`），再走原来的 mkbootimg/AVB 流程。
- 判据：构建日志 `Image patched: X -> Y bytes`；上机后 `ksud kpm list` 不再返回
  `-95`；最终目标能加载一个 `.kpm`。
- 风险：KP 不认识 vendor Image 布局会直接失败（不会静默）；`CFI_CLANG` /
  `ARM64_BTI` 下的 hook、与 SUSFS 的 syscall 表冲突要上机看 dmesg。

## 待用户决定 / 下一步

1. **刷机**：用户出门了，zram 与 memcomp 都等用户回来再刷（已明确）。
2. memcomp 离机验证完成后决定是否进入真机验证（它要关掉 zram/zswap，swap 方案
   要单列）。
3. KPM 线：CI 通过后刷入验证 `ksud kpm list`；再决定是否把 KP 作为默认构建项。
4. mem-control 模块：v2.0.3 已装设备，等用户确认；「算法排布」记为 TODO
   （`docs/mem-control-module.md` 第 9 节）。
5. `feat/wsf-silent-lock`、`feat/memcomp-experiment` 两个旧分支待取舍。

## 快速上手命令

```bash
# 主线构建
gh workflow run Build_Kernel.yml --ref main

# 带 KernelPatch（KPM 对端）
gh workflow run Build_Kernel.yml --ref feat/kpm -f use_kernelpatch=true

# 校验产物
python scripts/check_avb_footer.py boot.img
bash scripts/selftest_bootimg.sh
bash scripts/selftest_avb_footer.sh

# 刷机（boot_a）
fastboot flash boot_a boot.img && fastboot reboot

# OTA 前把我们的内核装到空闲槽
bash scripts/ota-keep-kernel.sh status
bash scripts/ota-keep-kernel.sh stage boot.img --yes
```
