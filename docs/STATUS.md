# 仓库状态快照（2026-12-09 16:20，交接点）

> 本文件记录「此刻」的事实，供下一次接手（人或 AI）直接续上。历史细节见
> `docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、`docs/KPM.md`、`docs/KPM-LKM.md`、
> `docs/EXTENSIONS.md`、`docs/MEMCOMP.md`、`docs/OTA-KEEP-KERNEL.md`、
> `docs/mem-control-module.md`。

## 一句话

`main`（`9263f6f`）是**能刷、能开机、带 AVB footer、header v4、六项扩展里五项可用、
已接入 KPM 的 LKM 通路、并自带 Mem Control 模块 v2.1.4** 的内核；zram 双重压缩
（主 + 二级 + 冷页 daemon）不再需要独立分支，由模块在新内核上直接管理；
memcomp 仍只到编译与离机审查。

## 主线（origin/main = `9263f6f`）

| 提交 | 内容 |
|---|---|
| `34c5d61` | AVB footer 进打包流水线（`scripts/add_avb_footer.sh`、`vendor/avbtool.py`、`check_avb_footer.py`、文档） |
| `ddd6366` | boot header 必须是 **v4**（dada 引导器拒绝 v3，v3 会回 fastboot） |
| `a1d3776` | 合并 `feat/sukisu-ext-full`：六项 extension handler、真实版本串 `v32680-<sha8>@<branch>` |
| `24e28b3` | KPM 线启动时的状态文档 |
| `17e4dad` | 合并 `feat/kpm-lkm`：KernelPatch 以 LKM 形式构建、KPM-only 初始化、SukiSU 魔数桥 shim |
| `c081f0f` | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`（冷页重压缩需要的 idle 节点） |
| `4151cec` | 状态快照刷新（KPM + 模块） |
| `dbcdc27` | 合并 `feat/mem-control-module`：Mem Control v2.1.2 |
| `9263f6f` | 合并 v2.1.4：重置真正回内核默认、解锁恢复 swappiness=100、运行时改压缩器即重启 daemon、破坏性按钮移到卡片底部红色 |

- 内核侧的 zram 能力（都在 main 的 `config/dada.config`）：`CONFIG_ZRAM_MULTI_COMP=y`、
  `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y`、`CONFIG_ZRAM_DEF_COMP_LZ4KD=y`；
  zstd 负等级来自 `patches/0002-crypto-zstd-negative-compression-level.patch`。
- 设备侧验证过的 `boot.img`（均为 100663296 B、header v4、AVB footer 通过）：
  - main `48246274442`（`c081f0f`）：`38da6f8b…`，带 ACTIME；
  - ext 分支 `48215339000`：`e57ba4c8…`（扩展 5 项可用）；
  - ext-full `48220294055`：`1d30c328…`（六项扩展全注册，KPM 仍 NOT_SUPPORTED）；
  - zram 分支 `48235138166`：`bbe054bd…`（设备当前内核即它）。
- 真机：`6.6.144-android15-8-4k`、`boot_completed=1`、609 个模块加载。

## 分支与 worktree

| 分支 | 状态 | 说明 |
|---|---|---|
| `feat/kpm-lkm` | **已合 main** `17e4dad` | CI 输入 `use_kpm=true use_kpm_lkm=true`；产物 `kernelpatch.ko` |
| `feat/mem-control-module` | **已合 main**（v2.1.4，`9263f6f`） | 模块源码 + WebUI + 文档；`artifacts/mem_control-v2.1.4.zip` |
| `feat/zram-multicomp` | **退役**（功能被模块接管） | 独立的 `scripts/zram-multicomp.sh` 不再部署；内核配置已进 main |
| `feat/memcomp-6.6` | 仅编译验证 | 构建期断言 + 上机验证清单已进 `docs/MEMCOMP-6.6-BACKPORT.md` |
| `feat/ota-keep-kernel` | 真机往返验证 | `scripts/ota-keep-kernel.sh`（status/stage/restore），未合 main |
| `feat/version-meta` / `feat/version-ext` | 已合入 | 版本串注入 |
| `feat/wsf-silent-lock` / `feat/memcomp-experiment` | 待取舍 | 旧实验分支 |

## 设备现状（USB `82481a60`，小米 15 / dada）

- slot `_a`；`/proc/version` = `6.6.144-android15-8-4k ... #1 SMP PREEMPT Wed Dec 9
  05:20:59 UTC 2026`（zram 分支内核，配置与 main 等价）；boot_b 原厂 `7935a651…`。
- zram：当前为**全默认**状态 —— `comp_algorithm` 主 `[lz4kd]`、`recomp_algorithm` 空、
  disksize 17179869184、swap 已启用、daemon 未运行。
- Mem Control **v2.1.4**（live 文件已覆盖，免重启）：`ENABLED=0`、WSF 70 /
  swappiness 100；压缩器设置已清空。语义：应用即持久化，取消固定只还原 WSF/swappiness，
  「清除压缩器设置」才是压缩层面的全还原（会重建 zram、丢 swap 内容）。
- SuSFS uname spoof 生效（`uname -r` 6.6.118…）；扩展五项由 `ksud extension list` 查。

## KPM 线（LKM 方案，已通）

- 不再静态 patch Image（kpimg 方案需要 NDK，已放弃）；改为 CI 里对 vendor 树外编
  `kernelpatch.ko`（`scripts/65_build_kp_lkm.sh`，基于 bmax121 upstream `lkm/`
  @`48c21d793958`），同次构建保证 vermagic 一致。
- SukiSU 魔数桥：`patches/kernelpatch-lkm/sukisu_shim.c`（ABI v2，probe 返回 **2**）。
- **KPM-only**：`patches/kernelpatch-lkm/0002-kpm-only-init.patch` 把 supercall /
  sucompat / manager / rename 钩子全部编译掉（`KP_LKM_KPM_ONLY=1`），只保留 hook
  引擎 + kallsyms + `kp_kpm_*` + shim 符号，所以**不会再抢 su 通道**、`rmmod` 可回退。
- 真机实测（ko sha256 `9ad6b7cf…`、1571240 B、vermagic 匹配）：
  `insmod` rc=0、dmesg `kpm-only: su hooks skipped`、`sukisu_kpm_supercall_install
  done: 0`、`KernelPatch LKM ready`；`su -c id` 仍是 `uid=0 u:r:ksu:s0`；
  `ksud kpm list` **返回空列表（不再 -95）**；`rmmod kernelpatch` rc=0，之后
  `ksud kpm list` 回到 -95（说明桥已卸）。
- 仍需：真正的 `.kpm` 模块加载验证（需要 KP SDK 编一个 demo），以及是否把
  KPM 作为默认构建项的决策。

## CI

所有已派发的 run 均成功：main `48246274442`、ext `48215339000` / `48220294055` /
`48222962422` / `48228426012`、KPM `48235100714` / `48238504404`、zram
`48219130415` / `48235138166`、memcomp `48219147735` / `48232203738`。
`Build_Kernel.yml` 仅 `workflow_dispatch` 触发，push 不会自动构建。

## 进行中

- `memctl-logic-audit`：Mem Control 操作逻辑独立审计（只读），报告将落
  `artifacts/recon/memctl-logic-audit.md`；P0/P1 修完后出 v2.1.5。

## 待用户决定 / 下一步

1. **是否刷 main 产物**：设备现在跑 zram 分支内核（功能等价），main
   `48246274442` 的 `38da6f8b…` 可直接换，刷完回到「主线内核 + 主线模块」。
2. **mem-control 审计结果**：P0/P1 修完再升 v2.1.5；算法 chip 排布 TODO 仍开着。
3. **memcomp**：离机审查 3 个 P1（无可用压缩器时静默无 swap、direct reclaim 同步压缩、
   无 `/dev/block/zram0`）已记入 `artifacts/recon/memcomp-verify.md`，上机前先读。
4. **KPM**：要不要编 demo `.kpm`、要不要默认带上 LKM。
5. `feat/wsf-silent-lock`、`feat/memcomp-experiment` 取舍；`feat/ota-keep-kernel`
   是否合 main。

## 快速上手命令

```bash
# 主线构建
gh workflow run Build_Kernel.yml --ref main

# 带 KPM 的 LKM（产物是 kernelpatch.ko，内核镜像不变）
gh workflow run Build_Kernel.yml --ref main -f use_kpm=true -f use_kpm_lkm=true

# 校验产物
python scripts/check_avb_footer.py boot.img
bash scripts/selftest_bootimg.sh
bash scripts/selftest_avb_footer.sh

# 刷机（boot_a）
fastboot flash boot_a boot.img && fastboot reboot

# OTA 前把我们的内核装到空闲槽
bash scripts/ota-keep-kernel.sh status
bash scripts/ota-keep-kernel.sh stage boot.img --yes

# Mem Control（设备上）
sh /data/adb/modules/mem_control/bin/memctl.sh status
```
