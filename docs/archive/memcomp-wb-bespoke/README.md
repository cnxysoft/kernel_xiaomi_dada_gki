# memcomp 自研块设备回写原型（已归档）

**状态：已归档、已被取代，不再继续开发。** 保留原因：设计本身完整，含 `MCWB/MCWD` 区域格式、`xxh32` 校验、块位图、claim/stage/settle/revert 状态机与锁不变量分析；若将来上游 swap 路线被设备约束否决，可回头参考。

- 归档日期：2026-12-10
- 原型基线：`feat/memcomp-wb` @ `c3d68c0`（= `origin/feat/memcomp-zram`）
- 取代路线：忠实移植上游 `nakixii/memcomp` main @ `27b3b92fb7c8f980d90ee2a91f152ace9a829739` 的 `patches/v1/v1-0007-mm-memcomp-write-cold-pages-back-to-swap.patch`（swap 槽位 + packed 4 KiB 页），并加 `memcomp.wb_type=` 目标 swap 设备选择器，回写落到独立 `/data` swapfile。
- 取代理由：
  1. 原设计文档 §2.4 的前提「本设备 memcomp 变体 `ZRAM=n`+`ZSWAP=n`、没有 swap 设备」已被共存变体 `feat/memcomp-zram`（`c3d68c0`）推翻：设备现为 `CONFIG_SWAP=y` + `CONFIG_ZRAM=y` + `/dev/block/zram0` 16 GiB swap（priority -2）。
  2. 本仓库 6.6 overlay（`patches/memcomp/0001..0006`）已是上游 v1-0001..0006 的切片，`mc16_swap_encode()`、`MC16_SWAPPED` 状态、`memcomp_slot_put()=swap_free()`、`memcomp_slot_put_packed()=free_swap_and_cache()` 均已存在但未被激活；自研块格式会替换掉这套已有的上游语义。
  3. 自研格式需自行证明块分配、read-vs-release 竞争、与 `zram`/`extm` 共享设备的隔离（风险 R1），估算 12–13 人日；上游路线 6–8 人日。

## 内容

| 文件 | 说明 |
| --- | --- |
| `WRITEBACK-DESIGN.md` | 完整设计（377 行）：目标/非目标、上游机制对照、token 编码（位置只进 slot、PTE 不动）、区段与块布局（`MCWB` region header + `MCWD` data block header + `xxh32`）、状态机、锁不变量 W1–W6、触发策略、错误路径、sysfs 接口、工作量分解、风险 R1–R8、验证计划 |
| `impl/mm/memcomp.c` | 原型期改写的 `memcomp.c` 快照（130 KB） |
| `impl/mm/memcomp/writeback.h` | 原型 `writeback.h`（26 KB，设备探测/格式化/位图/bio/校验） |
| `impl/mm/memcomp/load.h` | 原型 `load.h`（SWAPPED 读回分支） |
| `impl/mm/memcomp/mincore.h` | 原型 `mincore.h`（SWAPPED 视为 present） |

上述 `impl/` 文件**从未提交、从未编译、从未上机**，仅作设计参考，不可直接合用。

## 不复现的部分

原型期 clone 的上游参考树（`artifacts/recon/memcomp-wb/{upstream-6.12,port-6.1,port61,up612,v66}`，共数百 MB）不入库；需要时按 README 中的 URL 重新 clone（`nakixii/memcomp`、`ltcdz5/memcomp`）。
