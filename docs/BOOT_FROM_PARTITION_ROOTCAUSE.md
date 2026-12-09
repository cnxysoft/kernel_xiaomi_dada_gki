# 从分区启动：boot 镜像缺少 AVB footer 的根因与修复

日期：2026-12-09
设备：小米 15 (dada / SM8750, unlocked)
内核：6.6.144-android15-8-4k（本仓库构建）
适用：所有自编译 boot 镜像的打包、刷入与验证流程

---

## 1. 结论（TL;DR）

**根因：boot 分区缺少 AVB footer 与 vbmeta 块，引导器的「boot 链式校验」无从进行，
直接拒绝启动并退回 fastboot。**

设备上的 `vbmeta_a` 对 `boot` 分区是 **Chain Partition descriptor**（链式校验）：

1. 引导器先读 `vbmeta_a`，从中取出 `boot` 的 chain descriptor；
2. 去 **boot 分区自身的尾部**找 AVB footer（魔数 `AVBf`）；
3. 按 footer 里的 `vbmeta_offset` / `vbmeta_size` 取出子 vbmeta；
4. 用子 vbmeta 里的 hash descriptor 校验 boot 分区内容。

我们的镜像尾部是全零 ⇒ 没有 footer ⇒ 引导器找不到子 vbmeta ⇒ 链式校验无法完成 ⇒
拒绝启动。表现：**刷完 10 秒内回到 fastboot，slot 被标记 `slot-unbootable:a:yes`。**

**修复：给 boot 镜像补 footer + vbmeta 块，且 vbmeta 必须带齐三个 build props。**
这一步现在由流水线自动完成（`scripts/add_avb_footer.sh`，见
`docs/FLASHING.md`），不再需要手工处理。

## 2. 对照矩阵（实测变体）

| 变体 | footer | rollback index | 三个 build props | 结果 |
|---|---|---|---|---|
| 无 footer（原始 boot-stockheader） | ✗ | – | – | **回 fastboot** |
| 有 footer | ✓ | ✗ | ✗ | 回 fastboot |
| 有 footer | ✓ | ✓ | ✗ | 回 fastboot |
| 有 footer | ✓ | ✓ | 仅 os_version | 回 fastboot |
| 有 footer | ✓ | ✓ | 仅 fingerprint | 回 fastboot |
| 有 footer | ✓ | ✓ | 仅 security_patch | 回 fastboot |
| 有 footer | ✓ | ✓ | 任意两个 | 回 fastboot |
| 有 footer | ✓ | ✗ | **三个齐全** | **进系统** ✓ |
| 有 footer | ✓ | ✓ | **三个齐全** | **进系统** ✓ |

即：**footer + 三个 build props 是充分且必要的**；rollback index 非必需，但与原厂
一致（`1790812800`），推荐带上。

三个 prop（值必须与设备原厂一致，少一个都会被拒）：

```
com.android.build.boot.os_version     = 15
com.android.build.boot.fingerprint    = Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN:user/release-keys
com.android.build.boot.security_patch = 2026-10-01
```

## 3. 关键证据

设备 `vbmeta_a` 的链式描述符（`avbtool info_image` 权威输出）：

```
Chain Partition descriptor:
  Partition Name:          boot
  Rollback Index Location: 3
  Public key (sha1):       de5be2a57e0cfbb83ec5c9523806eb6b7a72f809
```

第三方可开机内核（cellakernel v1.1.0）的 boot 镜像自带 footer + 未签名 vbmeta，
与原厂结构一致，只是 `Algorithm: NONE`：

```
Footer version:        1.0
Original image size:   36483072 bytes
VBMeta offset:         36483072
VBMeta size:           768 bytes
Algorithm:             NONE
Rollback Index:        1790812800
Hash descriptor:       boot, sha256
Prop: os_version -> '15' / fingerprint -> 'Xiaomi/haotian/...' / security_patch -> '2026-10-01'
```

我们的镜像：`avbtool info_image` 报
`Image does not contain a valid AVB footer`，末尾 64 字节全零。

**决定性对照实验**：同一内核、同一 header，只差 footer——

```
fastboot flash boot_a boot-avbf.img      → 进系统（ANDROID, verifiedbootstate=green）
fastboot flash boot_a boot-stockheader.img → 10 秒内回 fastboot（slot-unbootable:a:yes）
```

唯一变量就是 footer。

## 4. `fastboot --disable-verity` 是作废路线，不要用

`fastboot --disable-verity --disable-verification flash vbmeta ...` 会让**原厂 boot 也
无法启动**：fastboot 只在内存里改写 vbmeta 结构，并未更新签名覆盖的 hash，破坏了
vbmeta 的自洽性；恢复必须刷回原厂 `vbmeta_a.img`。

正确做法就是本仓库现在做的：**在 boot 镜像内部自带一份未签名的 vbmeta + footer**，
不动 `vbmeta_a`。`vbmeta_disabled.img` 与 `--disable-verity` 均已从流水线和文档移除。

## 5. 构建配方（流水线自动执行）

`scripts/80_package.sh` 在生成 `boot.img` 之后固定执行 `scripts/add_avb_footer.sh`：

```bash
scripts/add_avb_footer.sh boot.img          # 原地补 footer，可给第二个参数输出到新文件
```

脚本做三件事：

1. 按 boot header 描述的内容末尾（`page + kernel + ramdisk + second`，v4 另加
   signature）截断，并**向上对齐到 4096**。对齐后必须满足
   `vbmeta_offset == original_image_size`，与原厂和可用第三方镜像一致。
   头部版本（v0–v4）由 `scripts/inspect_bootimg.py` 解析，v3/v4 与 v0–v2 的字段布局
   不同，脚本按版本取偏移，不会算错截断长度。
2. 调 `avbtool add_hash_footer`，参数：
   - `--partition_size 100663296`（dada 的 boot_a = 96 MiB）
   - `--partition_name boot`
   - `--hash_alg sha256`
   - `--algorithm NONE`（未签名，unlocked 设备接受）
   - `--rollback_index 1790812800`（与原厂一致，推荐）
   - 三个 build props（必需）
   - 固定 salt（`ce29c2b6…`），保证同输入产出同字节
3. `scripts/check_avb_footer.py` 自检（footer 魔数/字段、vbmeta 描述符、三个 prop、
   尺寸），失败即构建失败；再用 `avbtool info_image` 打印结构。

`avbtool` 已 vendor 进仓库（`scripts/vendor/avbtool.py`，pin 与许可见
`scripts/vendor/README.md`），不依赖网络、不依赖 PyPI，工具缺失或执行失败都会让
构建明确失败，绝不会静默产出不带 footer 的镜像。

产物是**完整分区镜像**：大小恒为 100663296 字节（96 MiB），末尾 64 字节为
`AVBf` footer，文件内不再有第二份 vbmeta。

## 6. 刷入配方

```bash
adb reboot bootloader
fastboot flash boot_a boot.img    # 只刷 boot_a，不要动 vbmeta
fastboot reboot
```

- 不需要 `--disable-verity` / `--disable-verification`，不需要刷 `vbmeta_disabled.img`、
  不需要刷 `init_boot`、不需要动 `boot_b`。
- **必须刷完整的 96 MiB 镜像**；不要用 `fastboot flash boot`（无槽位名）在 A/B 设备上
  的模糊语义，也不要拿 37 MB 的裸 boot 镜像去刷。
- Recovery / KernelSU / SukiSU 管理器刷 AnyKernel3 zip 时，zip 里装的就是同一份
  96 MiB 整分区镜像，由 `flash_generic boot` 整块写入并回读校验（见第 8 节）。

## 7. 判定

- 进系统：约 30–120 秒后 `adb devices` 出现 `device`；`adb shell uname -a` 显示目标内核；
  `getprop ro.boot.verifiedbootstate` 为 `green`（或 `orange`，取决于 bootloader 解锁状态）。
- 回 fastboot：10 秒内 `fastboot devices` 出现设备，`fastboot getvar all` 中
  `slot-unbootable:a:yes`。

引导耗时波动较大（30s–120s），判定时不要用短超时。

## 8. Recovery / AnyKernel3 刷入路径

AnyKernel3 zip 不再只放裸 `Image` 再在设备上 repack：那样会留下原厂 footer（它描述
原厂内核），`write_boot` 后镜像尾部与内容不匹配，同样开不了机。现在 zip 里直接放
完成态 `boot.img`（96 MiB，带 footer），`anykernel.sh`：

1. source `tools/ak3-core.sh`（解析出 `$BLOCK`，即 boot_a 或按槽位选择）；
2. `flash_generic boot`：整块写入分区（大小不符会 abort）；
3. 回读校验：分区大小必须是 100663296，sha256 必须等于打包时嵌入的值
   （无 `sha256sum` 的环境退化为校验末尾 `AVBf` 魔数），不一致即 abort。

验证方式：recovery 刷完 zip 后，`adb shell su -c 'sha256sum /dev/block/by-name/boot_a'`
应与 zip 内 `boot.img` 的 sha256 一致（或与 `build-info.txt` 的 `boot sha256` 一致）。

## 9. 设备最终状态（本次验证）

```
Linux localhost 6.6.144-android15-8-4k #1 SMP PREEMPT Tue Dec  8 21:52:25 UTC 2026 aarch64 Toybox
ro.boot.verifiedbootstate = green
ro.boot.slot_suffix       = _a
sys.boot.reason           = bootloader
```

| 分区 | 大小 | sha256 |
|---|---|---|
| `boot_a` | 100663296 | `888320a5d348f58f8c7b74da015690aae5a84799d4f5b9f7dda55e8704b7c3dc` |
| `boot_b` | 100663296 | `7935a651b43945b020bd02744489e1f1f7eeff032bb6c245b70fd31b0c1e2a2f`（原厂，未动） |
| `vbmeta_a` | 131072 | `5bb4e891dca1bf2f55bd8b2f2aa85376534017c2ec000a9f8a81fed6fc56f6bc`（原厂，未动） |

`boot_a` 的 sha256 与本仓库流水线从 `boot-stockheader.img` + `Image` 重新生成的镜像
完全一致（固定 salt），即设备上运行的就是这条流水线产出的镜像；`scripts/selftest_avb_footer.sh`
把这条复现固化成了测试。

回退：`boot_b` 与 `vbmeta_a` 均为原厂原样，`fastboot flash boot_a <原厂 boot_a.img>` 即可。

## 10. 与 init_boot / seccomp 的关系（避免误判）

- **init_boot 不参与本次故障。** slot a 的 init_boot 是 SukiSU 修补版（注入
  `kernelsu.ko`、`ksud`、`ksu_config`，`init` 换成壳、原版改名 `init.real`），
  slot b 是原版；boot 分区链式校验发生在更早的引导阶段。本次成功镜像用的仍是同一份
  init_boot_a。若引导器回退到 slot b，内核仍能开机，只失去 KernelSU（功能降级）。
- **seccomp 与本故障无关。** 内核 seccomp 子系统完整（`actions_avail` 八种动作齐全）；
  管理器首页显示的 "Seccomp 状态" 读的是管理器**自身进程**的
  `prctl(PR_GET_SECCOMP)`，与刷入回 fastboot 无关。详见
  `docs/SUKISU-MANAGER-SECCOMP-STATUS.md`，不要为此改内核。

## 11. 早期 `94b57944…` 变体为何不再使用

早期手工变体 sha256 `94b57944a499af2eab6f4b156debaf8838e1d583c509babd800012c93f388153`
也能开机，但它把 boot header 里 v4 不存在的 `page_size` 字段当 0 处理，截断边界比正确值
少 4096 字节，**切掉了内核尾部约 2 KiB 非零数据**——属侥幸，不能作为流水线依据。
现在统一按 `page_size = 4096`（v3/v4）并在 `add_avb_footer.sh` 里对 v0–v2 单独取偏移，
产出的就是 `888320a5…` 这一版。

## 12. 证据文件

- 交付镜像与原始实验材料：`artifacts/final-48169829979/`
  （`avb-footer/boot-avbf.img` 器件实测镜像、`boot-stockheader.img` 无 footer 对照、
  `avbtool.py`、`build-info.txt`）。
- 完整实验流水（每一步刷入/判定/槽位计数、avbtool 解析、seccomp 取数）在
  `.worktrees/bootfix/logs/`（本地工作树，未入库）：`step17_dev_vbmeta_info.txt`
  （chain descriptor 证据）、`step30b_full_info.txt`（变体矩阵）、
  `step52_final_state.txt`（最终状态与三分区 sha256）。
- 仓库内回归测试：`scripts/selftest_avb_footer.sh`（正/负样本、二次加 footer 幂等、
  缺 avbtool 必须失败）。

## 7. 追加：boot header 必须是 v4（2026-12-09 真机实测）

AVB footer 修好之后，CI 产物仍然起不来，原因不在 footer 而在 **boot image header 版本**：

| 镜像 | header | 结果 |
|---|---|---|
| CI 从零合成（`80_package.sh` 旧默认 `BOOT_HEADER_VERSION=3`） | v3，1580 字节 | fastboot 写入成功，`fastboot reboot` 后约十秒回到 fastboot |
| 同一个内核用原厂 header 重打（`mkbootimg.py --stock boot-stockheader.img` + `add_avb_footer.sh`） | v4，1584 字节 | 正常启动 |

两次的 AVB footer 都通过了 `check_avb_footer.py`（footer 1.0、链式 vbmeta、三个 build prop 齐全），
所以差异只能在 header：dada 的引导器只接受 v4 的 boot 分区镜像。v4 比 v3 多 4 字节
（`signature_size`，写 0 即可，解锁设备不校验 GKI 签名）。

修法：`scripts/80_package.sh` 的 `BOOT_HEADER_VERSION` 默认改为 4，`mkbootimg.py` 的
`--header-version` 默认也改为 4，并在打包断言里保留 `header_version` 校验；
有 `STOCK_BOOT` 时依旧逐字节沿用原厂 header（那条路径本来就产出 v4）。
