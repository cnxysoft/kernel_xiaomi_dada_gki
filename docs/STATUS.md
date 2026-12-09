# 仓库现状

最后更新：2026-12-10 02:5x（+0800）。这份文件是**当前状态**，不是历史记录；
需要历史请看 git log 与各专题文档（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、
`docs/EXTENSIONS.md`、`docs/KPM-LKM.md`、`docs/KPM-HOST-MODULE.md`、
`docs/mem-control-module.md`、`docs/MEMCOMP-6.6-BACKPORT.md`、
`docs/OTA-KEEP-KERNEL.md`、`docs/LZ4-STACK.md`）。

## 1. 一句话

主线（`origin/main` = `441abf5`）在 `381e159` 的基础上合入了 **memcomp + 内建
zram 共存基线**（`feat/memcomp-zram`）：内核侧 memcomp 代码、配置片段与构建
守卫全部入库，但 **默认关闭**（`use_memcomp` 默认 false，默认构建仍是
lz4kd + 内建 zram，与之前完全一致）。默认路径与 stock 对照两条 CI 都在合并树上
验证过；合的提交与评审对象逐字节一致（就是评审过的 `441abf5`）。

## 2. 主线关键提交

| 提交 | 内容 |
| --- | --- |
| `34c5d61` | AVB footer 进打包流水线（`scripts/add_avb_footer.sh`、`check_avb_footer.py`、vendor avbtool） |
| `ddd6366` | boot header 默认改回 v4（v3 镜像 fastboot 能写但不引导） |
| `a1d3776` | 扩展六件套：KPM/UAPI6/susfs/umount/version_spoof/cpu_spoof/dynamic_manager |
| `17e4dad` | KernelPatch LKM 构建线（`scripts/65_build_kp_lkm.sh` + vendor 符号兼容补丁 + module-list shim） |
| `c081f0f` | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y` 进主线配置 |
| `62fd27b` | `docs/KPM-LKM.md` 记录首次真机 KPM bridge 验证 |
| `381e159` | merge Mem Control v2.1.5（模块 + WebUI + 自测脚本） |
| `a9cf2b9` | `docs/STATUS.md` 重写 |
| `bcd7724` | merge `feat/memcomp-zram` 到合并测试分支（评审对象） |
| `9265dcd` | **stock 构建回归修复**：`assert_config_one_of()` 接受 `CONFIG_ZRAM=m`（vendor 原生 defconfig 把 zram 当模块） |
| `441abf5` | **合入 main**：memcomp + 内建 zram 共存基线（15 文件 +13442/−5，memcomp 默认关闭） |

## 3. 设备现状（USB `82481a60`，小米 15 / dada）

| 项 | 当前值 |
| --- | --- |
| 内核 | 最近一次刷入是 **memcomp + zram 共存实验内核**（`#1 SMP PREEMPT Wed Dec 9 14:40:41 UTC 2026`）；之后只做过只读与 soak，未再刷写 |
| 启动 | `boot_completed=1`、slot `_a`、`verifiedbootstate=green` |
| root | `su -c id` = `uid=0 u:r=ksu:s0`（SukiSU 3.0.0，uapi 6） |
| zram | 内建 zram0 16 GiB swap（priority -2），默认压缩器 `lz4kd`；二级压缩器由 Mem Control 管理 |
| memcomp | 运行时 `compressor=zstd`、`stat` 正常（约 3.8–5:1），40 分钟 soak 无掉线 |
| KPM | `kpm_host` 模块开机自动 `ksud insmod` 管理器自带宿主模块；`ksud kpm load kpm_noop.kpm` rc=0 |
| Mem Control | v2.1.5 已装；开机恢复行为按配置（`ENABLED` 只管 WSF/swappiness） |
| 回滚镜像 | `artifacts/boot_a-backup-before-memcomp.img`（sha256 `09529009…`，= 刷 memcomp 前的主线内核）+ 各分支验证过的 v4 镜像 |

`fastboot boot <img>` 在小米 15 上可用：试引导危险镜像不会写 flash，挂住后
长按电源键 10 s 即回到 boot_a 的已刷内核。

## 4. 分支

| 分支 | 状态 |
| --- | --- |
| `main` = `441abf5` | 可刷主线；CI 产物 header v4 + AVB footer；memcomp 默认关闭 |
| `feat/memcomp-zram` @ `9265dcd` | memcomp+zram 共存基线，已合 main；实验基线冻结 |
| `feat/memcomp-wb` @ `4c7a554` | 上游 v1-0007 回写路线：S0 观测补丁 + 计划文档；独立推进中 |
| `feat/memcomp-wb-bespoke` @ `7673fbe` | 自研块设备回写原型，**已归档**（`docs/archive/memcomp-wb-bespoke/`） |
| `feat/memcomp-6.6` / `feat/memcomp-qemu` | memcomp 首轮移植与 QEMU 串口验证；QEMU 四次全绿 |
| `feat/kpm-host-module` @ `b84ad3f` | KPM 宿主模块（管理器 APK 内 ko 打包成模块，开机加载）；未合 main |
| `feat/kpm-lkm` @ `5c55c1d`（+探针） | 自研 KP LKM 线：`kp_probe_mode`/`kp_abort_stage` 探针；结论「挂点在调用 KPM init 的路径」；不再往下推 |
| `feat/kpm-sample` @ `8dc1179` | `.kpm` 样本与社区样本；官方 demo 与我们的样本逐字节相同 |
| `feat/ota-keep-kernel` @ `cce584f` | OTA 保留内核工具（真机 stage/restore 验过，未合） |
| `feat/zram-multicomp` @ `3bf5036` | 已退役（能力进 main、运行期由 Mem Control 管理） |

## 5. 已验证

- 主线默认 CI（`441abf5` 合并树）：`48372225517` ✅、boot `572df9e6…`、header v4、AVB footer+链式 vbmeta OK；合并前 `48368805089` ✅。
- stock 对照（`use_lz4kd=false`）：`48372233500` ✅、`CONFIG_ZRAM=m` 被新断言接受；修复前 `48371769667` ❌ 暴露该回归。
- memcomp 共存内核真机：`fastboot boot` 与刷入均可启动；`/sys/kernel/mm/memcomp/compressor=zstd`；zram0 16 GiB swap；40 分钟 soak 40 采样 0 掉线。
- memcomp QEMU：全量/control/skip0005/压力四条全绿，1021–1023 条 initcall 全返回、无 panic，压力模式真实发生压缩回收。
- AVB footer + header v4 是「从 boot 分区启动」的充分条件（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`）。
- 扩展页六项全部 supported；KPM 管理器宿主模块加载后 `ksud kpm load` 可用且 su 不坏（`docs/KPM-HOST-MODULE.md`）。
- 双压缩器 zram、Mem Control v2.1.5（取消固定不清压缩器、清除会在线重建、内核变动重置）真机验过。

## 6. 未闭环

1. **memcomp 回写**：`feat/memcomp-wb` 按上游 v1-0007 packed swap 路线推进；S0 观测补丁已提交，M3 的 QEMU 三性质（分配去向、写失败保数据、swapcache miss 读回 + 存活 token 下 swapoff）待验证。真机后端候选 = 专用 `/data` swapfile（已 pin 的 F2FS swapfile 优先；Enforcing 权限待灰度前核实）。
2. **KPM M4**：自研 LKM shim 在调用 KPM init 的路径上冻住（`kp_abort_stage=7` 可干净返回、`=8` 硬挂）；管理器自带宿主模块路线已可用，自研线冻结；是否继续定位由项目方定。
3. **OTA 保留内核工具**在 `feat/ota-keep-kernel`，未合 main。
4. **KPM 宿主模块** `feat/kpm-host-module` 未合 main（模块不含二进制 ko，构建时从管理器 APK 取）。
5. Mem Control 的算法 chip 排布是已知 TODO（`docs/mem-control-module.md §9`），不发版。

## 7. CI 参考

workflow 只有 `.github/workflows/Build_Kernel.yml`（`workflow_dispatch`，push 不触发）。
memcomp 相关输入：`use_memcomp`、`use_memcomp_patch_limit/skip/control`、`use_qemu_boot` + `qemu_init_mode`/`qemu_pressure_mib`。

| run | 分支/参数 | 结果 |
| --- | --- | --- |
| `48372225517` | `feat/memcomp-zram-merge` 默认（`441abf5`） | ✅ boot `572df9e6…` |
| `48372233500` | 同分支 `-f use_lz4kd=false` | ✅ stock，`CONFIG_ZRAM=m` |
| `48371769667` | 同分支 `-f use_lz4kd=false`（修复前） | ❌ 回归证据 |
| `48377976443` | main `441abf5` 默认（合入后复核） | ✅ boot `eec2d89d…`、v4、AVB OK、`CONFIG_ZRAM=y` |
| `48268907206` | main `-f use_kpm=use_kpm_lkm=true` | ✅ boot `09529009…` + `kernelpatch.ko` `96fe4c80…` |
| `48326394221` | `feat/memcomp-zram -f use_memcomp=true -f use_lz4kd=true` | ✅ boot `0d260c0b…`（真机可启动） |
| `48294020226`/`48294026542`/`48294034493`/`48298391324` | QEMU 全量/control/skip/压力 | ✅ 全绿 |

## 8. 常用命令

```bash
# 主线内核（默认参数；memcomp 关）
gh workflow run Build_Kernel.yml --ref main

# 扩展 + KPM bridge 内核
gh workflow run Build_Kernel.yml --ref main -f use_kpm=use_kpm_lkm=true

# memcomp + 内建 zram 共存内核（注意：必须 use_lz4kd=true）
gh workflow run Build_Kernel.yml --ref main \
  -f use_memcomp=true -f use_lz4kd=true -f kernel_name=Mi15-Dada-Memcomp

# QEMU 启动验证（不需要设备）
gh workflow run Build_Kernel.yml --ref main -f use_memcomp=true \
  -f use_lz4kd=true -f use_qemu_boot=true -f qemu_init_mode=pressure

# 本地校验 boot.img
python scripts/check_avb_footer.py artifacts/<boot.img>
python scripts/inspect_bootimg.py artifacts/<boot.img>

# Mem Control 自测
bash scripts/mem_control_selftest.sh
```
