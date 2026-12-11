# 仓库现状

最后更新：2026-12-11 17:30（+0800）。这份文件是**当前状态**，不是历史记录；
需要历史请看 git log 与各专题文档（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`、
`docs/EXTENSIONS.md`、`docs/KPM-LKM.md`、`docs/KPM-HOST-MODULE.md`、
`docs/mem-control-module.md`、`docs/MEMCOMP-6.6-BACKPORT.md`、
`docs/OTA-KEEP-KERNEL.md`、`docs/LZ4-STACK.md`）。回写专题的两份文档
（`docs/MEMCOMP-WRITEBACK-PLAN.md`、`docs/MEMCOMP-WRITEBACK-DEVICE.md`）目前只在
`feat/memcomp-wb` 分支上，未合 main。

## 1. 一句话

主线（`origin/main` = **`ee9bc61`**）在 441abf5（memcomp + 内建 zram 共存基线）
之上合入了 memcomp parity 修复 0007–0012（含上游迁移 hook 与脏 swapcache 重压缩），
**0013–0016**（A10 shmem 反向回退、A7 UFFDIO_MOVE 专属性、A9 reclaim ctx 预检、
A11 hmm 路径），
以及**本轮最重要的修复**：vendor `arch/arm64/lib/memcmp.S` 里一段未受
`kernel_neon_begin()/kernel_neon_end()` 保护的 NEON 循环被删除（`patches/vendor/0012`）。
这段 vendor 底座缺陷会在深压 + 缺页/直接回收时**静默清零用户态 FPSIMD 寄存器 q0–q5**，
正是 composer 反复 `Scudo ERROR: internal unmap failure Addr 0x0 Size 0` 的根因
（09:42、13:01、18:42、00:11 四次签名逐字节相同）。memcomp 只是把它触发频率放大；
**默认内核（memcomp 关闭）同样带着该缺陷**。memcomp 仍默认关闭，默认构建行为不变。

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
| `9265dcd` | stock 构建回归修复：`assert_config_one_of()` 接受 `CONFIG_ZRAM=m` |
| `441abf5` | **合入 main**：memcomp + 内建 zram 共存基线（15 文件 +13442/−5） |
| `d29d935` | `docs/STATUS.md` 记录共存基线合并 |
| `c77239a` | 0007：不可压缩页回退 zram0（修复回收活锁） |
| `9f114d1` | 0008 zap COW 守卫 + 0009 MGLRU aging |
| `5e5cedd` | 0010：`migrate_folio_extra()` 迁移 hook（三态契约） |
| `91d0417` | **合入 main**：memcomp parity 修复 0007–0010（5 文件 +236/−3） |
| `ad2ab76` | vendor `arch/arm64/lib/memcmp.S` 删除未保护 NEON 循环（composer 崩溃根因，0012） |
| `e529c14` | **合入 main**：0012 + `70_verify.sh` 断言 `memcmp.o` SIMD=0（并打印 objdump 路径） |
| `ce99ae9` | **合入 main**：`modules/kpm-host`（开机自动加载管理器自带 KPM 宿主 ko，ko 不入库） |
| `85f1a49` | **合入 main**：`scripts/ota-keep-kernel.sh` + `docs/OTA-KEEP-KERNEL.md`（OTA 保住内核） |
| `59d486b` | 0013–0016：A10 shmem 反向回退重试、A7 UFFDIO_MOVE 专属性、A9 reclaim ctx 预检、A11 hmm fault |
| `ee9bc61` | **合入 main**：0013–0016（4 补丁 + `35_apply_memcomp.sh` 依赖与判别性检查；仅编译/静态验证） |

## 3. 设备现状（USB `82481a60`，小米 15 / dada）

| 项 | 当前值 |
| --- | --- |
| 内核 | **main 默认修复版**：`#1 SMP PREEMPT Thu Dec 10 18:34:16 UTC 2026`（`6.6.144-android15-8-4k`，无 memcomp，含 0012 memcmp 修复） |
| 镜像 | boot_a = `artifacts/main-memcmpfix-default-boot.img`（sha256 `f12d5809…`，CI `48617378106`）；旧内核备份 `artifacts/boot_a-backup-before-memcmpfix.img`（`35483285…`） |
| 启动 | `boot_completed=1`、slot `_a`、green |
| root | `su -c id` = `uid=0 u:r=ksu:s0`（SukiSU 3.0.0，uapi 6） |
| zram | 内建 zram0 16 GiB swap（priority −2），默认压缩器 `lz4kd` |
| memcomp | **未加载**（当前默认内核无 memcomp；共存版镜像已验过可启动，只在灰度实验里用） |
| KPM | `kpm_host` 模块开机加载管理器自带宿主模块；`ksud kpm version` = `kver=06067f kpver=000100` |
| Mem Control | v2.1.6（自迁 root cgroup + watchdog + 到期即跑）；v2.1.7 已构建（`artifacts/mem_control-v2.1.7.zip`）但**未装机** |
| 回滚镜像 | `artifacts/boot_a-backup-before-migrate.img`（sha256 `0d260c0b…`，= 09:42/13:01 事故内核）；更早的 `artifacts/boot_a-backup-before-memcomp.img`（`09529009…`） |

`fastboot boot <img>` 在小米 15 上可用：试引导危险镜像不会写 flash，挂住后
长按电源键 10 s 即回到 boot_a 的已刷内核。

## 4. 分支

| 分支 | 状态 |
| --- | --- |
| `main` = `ee9bc61` | 可刷主线；含 0007–0016 parity 修复、arm64 memcmp NEON 修复、kpm-host 模块与 OTA 工具；memcomp 默认关闭 |
| `fix/memcomp-remaining-parity` @ `59d486b` | 已合 main（0013–0016） |
| `fix/arm64-memcmp-no-neon` @ `e529c14` | 已合 main（0012） |
| `feat/kpm-host-module` @ `b84ad3f` | 已合 main（`ce99ae9`） |
| `feat/ota-keep-kernel` @ `cce584f` | 已合 main（`85f1a49`） |
| `fix/memcomp-migrate-hook` @ `5e5cedd` | 已合 main |
| `fix/memcomp-zap-and-mglru` @ `9f114d1` | 已合 main |
| `fix/memcomp-incompressible-off-main` @ `c77239a` | 已合 main |
| `feat/memcomp-race-qemu` @ `8b4f0ef` | peer 的 QEMU scudo_race/compaction 验证臂（`coexist_compact` 等），实验分支 |
| `feat/memcomp-zram` @ `9265dcd` | memcomp+zram 共存基线，已合 main |
| `feat/memcomp-wb` | 上游 v1-0007 回写路线；S0/S1/S2 QEMU 取证完成，真机未验。2026-12-11 已 rebase 到 main，回写补丁重编号 `0017`/`0018` |
| `feat/memcomp-wb-bespoke` @ `7673fbe` | 自研块设备回写原型，**已归档**（`docs/archive/memcomp-wb-bespoke/`） |
| `feat/kpm-lkm` @ `5c55c1d` | 自研 KP LKM 线冻结（stage=7 干净返回、=8 硬挂；管理器宿主模块路线已可用） |
| `feat/kpm-sample` @ `8dc1179` | `.kpm` 样本与社区样本 |
| `feat/zram-multicomp` @ `3bf5036` | 已退役（能力进 main、运行期由 Mem Control 管理） |

## 5. 已验证

- **0007（不可压缩页回退）**：QEMU `coexist` 臂 300 s 内 `delta_pswpout` 651 → **258,008（396×）**，
  单块 590 页 VMA 从「294 memcomp + 1 zram」变为 **「294 memcomp + 296 zram」**（`48474908376`）；
  修复前基线 `48472987609` 为对照；无 memcomp 阴性对照 `48474912995` 全 PASS。
- **0010（迁移 hook）**：`coexist_compact` 臂（`48485310821`）`compact_triggers=123`、
  `compact_migrate_scanned=5,311,795`、`pgmigrate_ok=81,605`、`pgmigrate_fail=69`、
  **mismatches=0、零 WARN**；跳过 0010 的对照臂（`48489849697`）同样 0 mismatch（57,760 次迁移）
  ⇒ 0010 目前是**防御性加固**，未观测到数据差异。
- **0008/0009**：CI `48478113743` ✅，补丁逐字节重建校验 + `35_apply_memcomp.sh` fixture 全过。
- **A6 可达性（2026-12-10，QEMU `qemu_init_mode=zap_cows`）**：tmpfs 挖洞走
  `shmem_fallocate()→unmap_mapping_range(even_cows=false)`，1024 页 COW 页全部压进
  memcomp；全修版 `PUNCHED_MISMATCH=0`（`48501075723`），跳过 0008 版
  `PUNCHED_MISMATCH=512`（`48501095297`）⇒ A6 是**真数据丢失**，0008 是 bug 修复
  而非加固；harness 在 `feat/memcomp-zap-verify`。
- **真机全修版**：刷入后 `boot_completed=1`；`dmesg` 无 memcomp 相关 WARNING/BUG、无拒冻；
  `pgmigrate_success` 正常增长。
- **q0/FPSIMD 假说已证伪**：peer 在事故旧内核真机上跑 7,427 次同步 direct reclaim、
  29.7 万 eviction、2 万次 q0 活持跨 zstd 解压，**0 损坏**。
- **parity 审计**：11 项上游接线漏移植已列全（`artifacts/recon/memcomp-parity.md`），A1/A6/A8/A5 已修。
- AVB footer + header v4 是「从 boot 分区启动」的充分条件（`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`）。
- 扩展页六项全部 supported；KPM 管理器宿主模块加载后 `ksud kpm load` 可用且 su 不坏。
- 双压缩器 zram、Mem Control v2.1.5 真机验过。
- **composer 崩溃根因已闭环**：vendor `arch/arm64/lib/memcmp.S` 的 `L(loop64)` NEON 循环未保护，
  深压缺页时清零用户 q0–q5；修复内核（`de210d4b…`）真机 12×1 GiB + `qreg2` **60 万次迭代 0 命中**
  （基线 116 次/3 万次）；补丁语义经用户态 qemu 12,350 组用例 `fails=0`；详见
  `artifacts/recon/reboot-20261210-0942-lead-report.md` 附录 H.2–H.4。

## 6. 未闭环

1. **composer 崩溃已修并上机**：vendor memcmp NEON 缺陷（§5）已修、合 main、默认修复版已刷 boot_a；
   真机 memcomp 修复版 60 万次 `qreg2` 0 命中。剩余：默认修复版本身尚未复跑 `qreg2`（同类修复、置信度高但未实测），
   历史上 QQ `Scudo invalid chunk state`、keymint `Broken pipe`、system_server 连崩很可能同源，可观察是否消失。
2. **0013–0016 只有编译/静态证据**：A10（`shmem_writepage` swap 路径失败时改为重试
   memcomp store，不再把新 folio 标脏）、A7（`UFFDIO_MOVE` 在大 folio 上改用被移动页判
   `PageAnonExclusive()`）、A9（`shrink_folio_list()` 预检预留槽）、A11（`hmm_vma_handle_pte()`
   对 memcomp entry 走 fault 而非迁移）已合 main（`ee9bc61`）；`scripts/35_apply_memcomp.sh`
   的判别性检查会在下一次 memcomp 构建时证明补丁真的在树里，但**还没有 QEMU 臂和真机数据**。
3. **memcomp 回写**：`feat/memcomp-wb` 按上游 v1-0007 packed swap 路线；S0/S1/S2 QEMU 取证完成，
   真机未验（需专用 `/data` swapfile + Enforcing 权限核实）。回写补丁 2026-12-11 随
   rebase 到 main 重编号为 `0017`/`0018`（main 占用 `0007`–`0016`）。
4. **KPM M4**：自研 LKM shim 在调用 KPM init 前冻住；管理器宿主模块路线已可用，自研线冻结。
5. **memcomp 回写真机灰度**：用户已批准用 `fastboot boot`（不写 flash）跑 2 小时；
   runbook 见 `feat/memcomp-wb` 的 `docs/MEMCOMP-WRITEBACK-DEVICE.md`；main 已合入（2026-12-11）。
6. Mem Control 算法 chip 排布是已知 TODO（`docs/mem-control-module.md §9`）。
7. Mem Control v2.1.7 面板未装机（等唤醒源排查结束后再排）。

## 7. CI 参考

workflow 只有 `.github/workflows/Build_Kernel.yml`（`workflow_dispatch`，push 不触发）。
memcomp 输入：`use_memcomp`、`use_memcomp_patch_limit/skip/control`、
`use_qemu_boot` + `qemu_init_mode`/`qemu_pressure_mib`/`qemu_scudo_arm`/`qemu_scudo_seconds`。

| run | 分支/参数 | 结果 |
| --- | --- | --- |
| `48493932113` | main `91d0417` `-f use_memcomp=true -f use_lz4kd=true` | ✅ boot `9efe1cff…`、v4、AVB OK、`CONFIG_MEMCOMP=y`+`CONFIG_ZRAM=y` |
| `48485310821` | `feat/memcomp-race-qemu` `coexist_compact`（0007–0010） | ✅ PASS，0 mismatch，迁移 81,605 页 |
| `48489849697` | 同上但 `use_memcomp_patch_skip=0010` | ✅ PASS，0 mismatch，迁移 57,760 页 |
| `48482038634` | `fix/memcomp-migrate-hook`（10 补丁） | ✅ 13m17s |
| `48478113743` | `fix/memcomp-zap-and-mglru`（0008/0009） | ✅ 12m |
| `48472118182` | `fix/memcomp-incompressible-off-main`（0007） | ✅ |
| `48474908376` / `48472987609` / `48474912995` | QEMU 修复版 / 修复前 / 无 memcomp | ✅ 全绿 |
| `48377976443` | main `441abf5` 默认 | ✅ boot `eec2d89d…` |

## 8. 常用命令

```bash
# 主线内核（默认参数；memcomp 关）
gh workflow run Build_Kernel.yml --ref main

# 全修版 memcomp + 内建 zram 内核（0007–0010；必须 use_lz4kd=true）
gh workflow run Build_Kernel.yml --ref main \
  -f use_memcomp=true -f use_lz4kd=true -f kernel_name=Mi15-Dada-Memcomp-AllFixes

# 跳过某个补丁（bisect / 对照）
gh workflow run Build_Kernel.yml --ref main -f use_memcomp=true -f use_lz4kd=true \
  -f use_memcomp_patch_skip=0010

# QEMU 启动 + compaction/scudo 验证（不需要设备）
gh workflow run Build_Kernel.yml --ref feat/memcomp-race-qemu -f use_memcomp=true \
  -f use_lz4kd=true -f use_qemu_boot=true -f qemu_init_mode=scudo_race \
  -f qemu_scudo_arm=coexist_compact -f qemu_scudo_seconds=300

# 本地校验 boot.img
python scripts/check_avb_footer.py artifacts/<boot.img>
python scripts/inspect_bootimg.py artifacts/<boot.img>

# Mem Control 自测
bash scripts/mem_control_selftest.sh
```
