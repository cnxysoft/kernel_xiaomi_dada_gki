# 候选补丁（未接入构建，默认不启用）

> **这里的东西不会被任何脚本自动应用。** 想用必须手动 `cat` 进 `config/dada.config`（或 `sed -i` 追加），并且自己承担后果。
> 调研背景与结论见 `docs/LZ4-STACK.md`。

## 目录

| 文件 | 用途 | 风险 |
| --- | --- | --- |
| `zram-lz4-backends-vendor.config` | 厂商底座（6.6.144，有 lz4kd）：把 `lz4`/`lz4hc`/`zstd` 三个后端显式编进内核，默认压缩器**保持 lz4kd 不变** | 低（只加后端，不改默认） |
| `zram-lz4-backends-ack.config` | ACK 底座（6.6.118，无 lz4kd）：同上，但默认压缩器只能用 `lzo-rle`/`lz4`/`zstd` 之一 | 低-中（ACK 底座本身在本机起不来，见 `docs/KMI.md`） |

## 为什么需要这两份片段

后端是否出现在 `/sys/block/zram0/comp_algorithm` 里，由 `zcomp.c` 的 `backends[]` 数组和 `IS_ENABLED(CONFIG_CRYPTO_*)` 决定；而 `zram` 能不能用某个算法，还要求对应的 `lib/` 压缩库也被选中（`CONFIG_CRYPTO_LZ4` 的 `select` 链会把 `LZ4_COMPRESS`/`LZ4_DECOMPRESS` 拉进来）。

设备实测（`docs/FLASHING.md:305`）显示出厂镜像已经有全部 7 个后端：`lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd`。**所以这两份片段只在"我们自己重新构建底座时"才有意义**——用来保证自建镜像不会因为 config 裁剪把 lz4/lz4hc 弄丢，导致 `scripts/bench_zram_algos.sh` 无可比对象。

## 怎么用（仅基准用，别进正式构建）

```sh
# 1) 新建一个一次性 worktree/分支，别在主分支上动
# 2) 把片段追加到 config/dada.config 末尾
cat patches/candidate/zram-lz4-backends-vendor.config >> config/dada.config
# 3) 只构建 boot.img / zram 相关部分，刷到备用机
# 4) 在设备上跑 scripts/bench_zram_algos.sh info 确认后端列表，再决定要不要 bench
```

## 刻意没做的事

- **没改默认压缩器**。把 `CONFIG_ZRAM_DEF_COMP_LZ4HC=y` 写进去会让每次 page 压缩慢几十倍，属于"用续航换 zram 空间"的赌注，不在本调研的建议里（见 `docs/LZ4-STACK.md` §6，P2）。
- **没放 NEON asm 的候选补丁**。参考补丁（`walunt236/oppo_oplus_realme_sm8750@memcomp-6.6` 的 `lz4_1.10_neon.patch`）有三个卫生问题：asm 实体文件不在补丁里、`lz4hc_compress.c` 删除 hunk 缺失、IntelliJ 格式且基线是另一棵树；直接放进 `patches/candidate/` 会给出一个"看起来能打、实际打不上"的假候选。按 `docs/LZ4-STACK.md` 的路线，NEON 方案属于 **P1，且只在 P0 基准数据支持时才写**；届时应当是"在 6.6 现树 `lib/lz4/lz4_decompress.c` 上加 asm + 标量收尾"的小补丁，而不是整棵替换成 1.10。

## 与现有补丁的关系

- 不冲突：SukiSU 的 `lz4kd.patch` 只动 `lib/{Kconfig,Makefile}`、`crypto/{Kconfig,Makefile}`、`drivers/block/zram/{Kconfig,zcomp.c}`、`kernel/module/main.c`，不碰 `lib/lz4`、`include/linux/lz4.h`、`crypto/lz4.c`。
- 与 `patches/vendor/0002-crypto-zstd-negative-compression-level.patch` 无交集（那份改的是 zstd 等级参数，这里只保证后端存在）。
