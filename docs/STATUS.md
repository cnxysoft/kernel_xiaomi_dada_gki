# 仓库现状（2026-12-09 09:4x 快照）

这是一份时点快照，不是长期文档：记录 2026-12-09 上午这一轮工作结束时的
仓库、分支、CI、真机与待办状态。上一版（08:0x 接管点）的问题——AVB
footer 未入库、`main` 未推送、bootfix 未合并——在本轮全部闭环，结论见 §2。

## 1. 一句话结论

`main` 已带上 AVB footer 打包流水线（`34c5d61`）并推送；四个分支
（zram 双压缩、memcomp 6.6、SukiSU 扩展、LZ4 调研）都在 CI 上编译通过；
bootfix 遗留的 6.25 GiB 证据与临时目录已清理，唯一证据已归档到
`artifacts/evidence/bootfix/`。设备（`82481a60`）当前未连 adb，因此
「扩展整页不支持」和「Mem Control WebUI 空面板」这两个运行期修复只完成了
静态验证，**还需要一次真机复验**。

## 2. 本轮闭环的事

- **AVB footer 入库**：`scripts/add_avb_footer.sh`（138 行）、
  `scripts/check_avb_footer.py`（438 行）、`scripts/selftest_avb_footer.sh`
  （188 行）、`scripts/vendor/avbtool.py`（pin 上游 `0cf9e8f7`，sha256
  `e5a664a3…`）、`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、以及
  `80_package.sh` / `mkbootimg.py` / `selftest_bootimg.sh` / workflow /
  `FLASHING.md` / `README.md` 的接入，共 15 文件 +6461/−207。旧的
  `vbmeta_disabled.img` 路线已删。
- **自检**：`scripts/selftest_bootimg.sh` 与 `scripts/selftest_avb_footer.sh`
  本机全过（含 8 组正反例）；对 `artifacts/final-48169829979/boot-stockheader.img`
  现场打包得到 **100663296 B / sha256 `888320a5…`**，与真机验证过的镜像逐字节一致。
- **CI 产物复核**：run `48202132336` 的 `boot.img` 是 100663296 B，
  footer 版本 1.0、`Algorithm: NONE`、`Salt: ce29c2b6…`、
  `Rollback Index: 1790812800`，三个 build prop（`os_version=15`、
  `fingerprint=Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN`、
  `security_patch=2026-10-01`）齐全。
- **bootfix 清理**：`git worktree remove --force` + 删已合并分支
  `fix/boot-image-and-module-load`，释放 **6.25 GiB**；真机证据
  `evidence-v2-device.txt`、93 份调试日志、原版根因文档与脚本归档到
  `artifacts/evidence/bootfix/`；`docs/KMI.md` 中指向已删目录的两处已改写。
- **清理审计 A 阶段**：另外释放 1.05 GiB（`.tmp_modules`、四份过期 CI 产物、
  旧 Image/boot.img 等），`artifacts/final-48169829979/avb-footer/` 完好保留。
- **`.gitignore`**：补 `.work/` 与 `.agents/`。

## 3. 提交与分支

| 引用 | 内容 | 状态 |
| --- | --- | --- |
| `main` @ `c1008a2`（本文提交后更新） | AVB 流水线、config 修复、清理文档 | 本地，未推 |
| `origin/main` @ `34c5d61` | 同上减去 `c1008a2` | 已推 |
| `feat/zram-multicomp` @ `5b7fac5` | zram 双压缩（zstd 二级 + 空闲重压守护） | 已推，CI 绿 |
| `feat/memcomp-6.6` @ `ff8c47b` | memcomp 6.6 回移（阶段一，含 CI 开关） | 已推，CI 绿 |
| `feat/sukisu-ext` @ `fea0138` | 0008 extension 静态表换成注册表 + 三个 handler | 已推，CI 绿 |
| `feat/lz4-analysis` @ `07ad5f5` | `docs/LZ4-STACK.md` 与候选配置/基准脚本 | 已推，纯文档 |
| `feat/mem-control-module` @ `c7d3e01` | Mem Control WebUI 空面板修复（v2.0.1） | 本地，未推 |

仍存在的旧 worktree：`exp`、`fix`、`fix2`、`mainmerge`、`memcomp`、`wsf`
（共约 25 MiB，分支均已合并或已废弃），以及四个活跃分支和本 worktree。

## 4. CI（workflow_dispatch，托管 runner）

| run | 分支 | 结果 | 备注 |
| --- | --- | --- | --- |
| `48202132336` | `main` | ✅ 14m41s | 产物带 AVB footer，见 §2 |
| `48202434807` | `feat/zram-multicomp` | ✅ 13m35s | `config` 里 `ZRAM_MULTI_COMP=y`、`ZRAM_TRACK_ENTRY_ACTIME=y`、`ZRAM_DEF_COMP="lz4kd"` |
| `48203430774` | `feat/sukisu-ext` | ✅ 20m15s | 构建日志出现 `the extension registry … are in`；镜像里有 `ksu_extension_*`/`ksu_version_spoof*` 字符串 |
| `48203725303` | `feat/memcomp-6.6` | ✅ 12m24s | `use_memcomp=true`；`MEMCOMP=y`、`ZRAM` 不带（`ZSWAP` 也不带） |
| `48202377383` | `feat/memcomp-6.6` | ❌ 4m57s | 0006 补丁遗留 6.12 的 `struct page *page`，`-Werror` 报 unused variable；已删并重跑 |
| `48169829979` | `main` | ✅ 13m3s | 设备当前内核的来源（`93d4958` + 本地 AVB footer） |

`Build_Kernel.yml` 只有 `workflow_dispatch` 触发，push 不会自动构建。

## 5. 真机现状（最后一次采样）

机型 24129PN74C（dada），Android 15/AQ3A.250226.002，adb `82481a60`。
内核 `6.6.144-android15-8-4k`，`boot_completed=1`，slot `_a`，green；
`su -c id` = `uid=0 u:r=ksu:s0`；`/proc/modules` 609 项；`zram0` `[lz4kd]`；
`boot_a` 尾部有 `AVBf`；管理器加冕 `uid=10136`。

A/B 事实：`boot_a` 是我们打了 footer 的镜像（sha256 `888320a5…`），
`boot_b` 与 `vbmeta_a` 保持原厂未动；`init_boot a` 是 SukiSU 修补版、
`init_boot b` 是原版——**回退到 b slot 会失去 KSU**。

`kptr_restrict=2`、`dmesg_restrict=1`，手工 kallsyms 探针不可用（内核态不受影响）。

**当前设备离线**（`adb devices` 为空），以下两项待复验：
1. `feat/sukisu-ext` 的 CI 产物刷入后，管理器扩展页应不再是整页「不支持」；
2. Mem Control v2.0.1（`artifacts/mem_control-v2.0.1.zip`，sha256
   `332255bd…`）刷入后 zram/swappiness/zstd 面板应有数值。

## 6. LZ4 调研结论（`docs/LZ4-STACK.md`）

- 默认 swap 路径完全不经过 `lib/lz4`：`crypto/lz4kd.c` 走华为自有
  `lib/lz4kd/lz4kd_decode.c`，与 LZ4 block 格式不兼容，NEON 拿不到 bitstream。
  参考补丁只加速 `crypto/lz4.c`、`crypto/lz4hc.c`、`fs/incfs/`，其中 incfs
  本内核没开。
- `LZ4 1.10` 的 +60% 是 CLI 多线程重叠 I/O，库级只有 HC 压缩 +5%，没有
  「块级解压更快」的声明。**所以「升 1.10 提速 zram 解压」不成立。**
- KMI 唯一缺口：`LZ4_resetStreamHC` 未导出，且 `LZ4_streamHC_t` +8 B；
  因 `config/oem-module-symbols.txt` 不含 LZ4 符号、两底座都跳过 CRC 比对，
  属合规瑕疵而非开机红线。
- 最大单点风险：厂商树把 zram 解压失败改成 `panic()`，asm 边界 bug 会黑屏。
- 决策：**只做 P0（设备侧 `bench_zram_algos.sh` 量 lz4 后端占比），
  暂不做 P1/P2**；NEON 与全量 1.10 均不进主线。

## 7. 待办（按优先级）

1. **真机复验**（设备连上 adb 或用户自己动手）：扩展页、Mem Control 面板。
2. `main` 推送 `c1008a2`（清理文档 + 本文）。
3. 扩展补丁真机通过后，把 `feat/sukisu-ext`（含 `0011` 的 `cpu_spoof` 与
   `dynamic_manager`）合入 `main`。两个 handler 都**没有额外的编译开关**：
   `cpu_spoof` 只有管理器显式下发才动作（开机不改任何东西），
   `dynamic_manager` 默认 `enabled=false`、表为空（文件不存在），等价于
   「未启用」，所以不需要 `CONFIG_` 开关。
4. zram 双压缩：真机验证 idle 重压与回退路径后合入 `main`。
5. memcomp：阶段 A 编译已过，阶段 B（真机 uffd 对拍）/C（默认启用）待定；
   真机未验证前不设默认。
6. 旧 worktree（`exp`/`fix`/`fix2`/`mainmerge`/`memcomp`/`wsf`）与
   `feat/wsf-silent-lock` 的收尾移除；`.work/` 236 MiB 待确认后删除。
7. Mem Control 模块若确认可用，考虑把 `modules/mem-control` 合入 `main`。

## 8. 证据位置

- AVB 真机与对照实验：`artifacts/evidence/bootfix/`（含
  `BOOT_FROM_PARTITION_ROOTCAUSE.original.md`、`add_avb_footer.original.sh`、
  `logs/`、`evidence-v2-device.txt`）。
- 清理审计：`artifacts/recon/cleanup.md`；扩展差距：`artifacts/recon/ext-handlers.md`；
  LZ4 抓取：`artifacts/recon/lz4/`；memcomp 三方源码：`artifacts/recon/memcomp/`。
- CI 产物：`artifacts/ci-48202132336/`、`ci-48202434807/`、`ci-48203430774/`、
  `ci-48203725303/`；最终 AVB 镜像：`artifacts/final-48169829979/avb-footer/`。
