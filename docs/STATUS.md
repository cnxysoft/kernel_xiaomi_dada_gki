# 仓库现状

最后更新：2026-12-09 19:0x（+0800）。这份文件是**当前状态**，不是历史记录；
需要历史请看 git log 与各专题文档（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、
`docs/EXTENSIONS.md`、`docs/KPM-LKM.md`、`docs/mem-control-module.md`、
`docs/MEMCOMP-6.6-BACKPORT.md`、`docs/OTA-KEEP-KERNEL.md`、`docs/LZ4-STACK.md`）。

## 1. 一句话

主线（`origin/main` = `381e159`）已是「可刷、可开机、带 root 与六项扩展、带
Mem Control 模块」的完整版本：AVB footer、boot header v4、SukiSU + SUSFS
v2.3、KPM bridge（LKM 形态）、双压缩器 zram（lz4kd + 二级 zstd）、Mem
Control v2.1.5 全部入库并被真机验证。剩下两条未闭环的线：**KPM 的 `.kpm`
实际装载会在真机冻住**（M4），**memcomp backport 在真机首屏挂死**（正在用
QEMU 串口复现定位）。

## 2. 主线关键提交

| 提交 | 内容 |
| --- | --- |
| `34c5d61` | AVB footer 进打包流水线（`scripts/add_avb_footer.sh`、`check_avb_footer.py`、vendor avbtool） |
| `ddd6366` | boot header 默认改回 v4（v3 镜像 fastboot 能写但不引导） |
| `a1d3776` | 扩展六件套：KPM/UAPI6/susfs/umount/version_spoof/cpu_spoof/dynamic_manager |
| `17e4dad` | KernelPatch LKM 构建线（`scripts/65_build_kp_lkm.sh` + vendor 符号兼容补丁 + module-list shim） |
| `c081f0f` | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y` 进主线配置 |
| `4151cec`/`1a75401` | `docs/STATUS.md` 重写与刷新 |
| `62fd27b` | `docs/KPM-LKM.md` 记录首次真机 KPM bridge 验证 |
| `381e159` | merge Mem Control v2.1.5（模块 + WebUI + 自测脚本） |

## 3. 设备现状（USB `82481a60`，小米 15 / dada）

| 项 | 当前值 |
| --- | --- |
| 内核 | `6.6.144-android15-8-4k #1 SMP PREEMPT Wed Dec 9 09:17:28 UTC 2026`（构建自 main + `use_kpm_lkm`） |
| 启动 | `boot_completed=1`、slot `_a`、`verifiedbootstate=green` |
| root | `su -c id` = `uid=0 u:r:ksu:s0`（SukiSU 3.0.0，uapi 6） |
| zram | 默认 `lz4kd`，16 GiB swap on；二级压缩器由 Mem Control 配置 |
| 模块 | `/proc/modules` 609；`kernelpatch.ko` **未加载**（按需 `insmod`） |
| Mem Control | v2.1.5 已装；当前配置为「全默认」（ENABLED=0、无主/二级压缩器记录、zstd 3） |
| memcomp | **未部署**（会挂） |

`fastboot boot <img>` 在小米 15 上可用：试引导危险镜像不会写 flash，挂住后
长按电源键 10 s 即回到 boot_a 的已刷内核。

## 4. 分支

| 分支 | 状态 |
| --- | --- |
| `main` = `381e159` | 可刷主线；CI 产物 boot.header v4 + AVB footer |
| `feat/memcomp-6.6` @ `958ec6f` | memcomp backport，仅编译验证过；真机首屏挂死 |
| `feat/memcomp-qemu` | 从 memcomp 拉出，QEMU 串口复现（进行中） |
| `feat/kpm-sample` @ `5846529` | `.kpm` 样本构建；装载即冻，正在做对照变体 |
| `feat/ota-keep-kernel` @ `cce584f` | OTA 保留内核工具（已真机 stage/restore 验证，未合） |
| `feat/zram-multicomp` @ `3bf5036` | 已退役（能力进 main、运行期由 Mem Control 管理） |
| `feat/lz4-analysis` @ `07ad5f5` | 只读分析 + 基准脚本 |
| `feat/wsf-silent-lock`、`feat/memcomp-experiment` | 待取舍的旧实验分支 |

## 5. 已验证

- 主线 CI 产物可刷可开机（`48246274442`，boot sha256 `38da6f8b…`）。
- AVB footer 配方 + header v4 是「从 boot 分区启动」的充分条件（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`）。
- 扩展页：KPM/CPU伪装/Umount/动态管理器/SuSFS/版本信息 **六项全部 supported**。
- KPM bridge：`insmod kernelpatch.ko` 后 `ksud kpm list` 可用、`su` 不坏、`rmmod` 干净（`docs/KPM-LKM.md §11`）。
- 双压缩器 zram：主 `lz4kd` + 二级 `zstd`（priority 1、idle 3600 s、threshold 2048 B）由 Mem Control 在 early-boot 重建、daemon 冷页重压。
- Mem Control v2.1.5：取消固定不再清压缩器配置、清除压缩器会在线重建、按钮/提示/内核变动重置全部真机验过。

## 6. 未闭环

1. **KPM M4**：`ksud kpm load kpm_hello.kpm` → 内核冻住约 30 s 后看门狗重启，无 panic
   文本（`console=ttynull`、pstore 空）。对照变体（meta-only / init-err / noop）已
   在编，用来区分「加载器挂」与「样本代码挂」。
2. **memcomp 真机首屏挂死**：全量挂、去 0006 挂、去 0005 挂；补丁互相依赖导致前缀
   bisect 编不过。正在搭 QEMU 串口复现（`scripts/70_qemu_boot.sh` + CI 输入
   `use_qemu_boot`），用 `fastboot boot` 试最小挂集。
3. **OTA 保留内核工具**在 `feat/ota-keep-kernel`，未合 main（合入前需确认与主线
   CI 产物的流程衔接）。
4. Mem Control 的算法 chip 排布是已知 TODO（`docs/mem-control-module.md §9`），不发版。

## 7. CI 参考

workflow 只有 `.github/workflows/Build_Kernel.yml`（`workflow_dispatch`，push 不触发）。

| run | 分支/参数 | 结果 |
| --- | --- | --- |
| `48246274442` | main `c081f0f` | ✅ boot `38da6f8b…`（含 ACTIME） |
| `48268907206` | main `-f use_kpm=use_kpm_lkm=true` | ✅ boot `09529009…` + `kernelpatch.ko` `96fe4c80…` |
| `48278528576` | `feat/kpm-sample -f use_kpm_sample=true` | ✅ `kpm_hello.kpm` |
| `48260684919` | `feat/memcomp-6.6 -f use_memcomp=true …` | ✅ boot `9bc31574…`（真机挂死） |
| `48268788052` | `use_memcomp_control=true` | ✅ 对照内核，能启动 |

## 8. 常用命令

```bash
# 主线内核（默认参数）
gh workflow run Build_Kernel.yml --ref main

# 扩展 + KPM bridge 内核
gh workflow run Build_Kernel.yml --ref main -f use_kpm=use_kpm_lkm=true

# memcomp（会挂，仅测试）
gh workflow run Build_Kernel.yml --ref feat/memcomp-6.6 \
  -f use_memcomp=true -f use_lz4kd=false -f kernel_name=Mi15-Dada-Memcomp

# 本地校验 boot.img
python scripts/check_avb_footer.py artifacts/<boot.img>
python scripts/inspect_bootimg.py artifacts/<boot.img>

# Mem Control 自测
bash scripts/mem_control_selftest.sh
```
