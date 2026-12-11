# 系统 OTA 后保留自定义内核

本机是 A/B 无缝更新（Virtual A/B）设备。系统更新**永远写非当前槽**，所以正在运行的
`boot_a` 不会被当场擦掉；内核丢失发生在重启那一刻——新原厂 boot 被写进空闲槽，重启后
就切过去了。KO 掉这个窗口，就能做到「新系统 + 我们的内核」。

配套脚本：`scripts/ota-keep-kernel.sh`（`status` / `stage` / `restore`）。
背景证据与 AOSP 源码分析见 `artifacts/recon/ota-survival.md`。

## 流程

1. **正常点系统更新**，让 updater 把包装进空闲槽（差分包校验不过时会自动回落到完整包，
   这是预期行为），装完**不要重启**。
2. 确认状态：

   ```bash
   scripts/ota-keep-kernel.sh status
   ```

   期望看到 `boot_a`（当前槽）和 `boot_b`（空闲槽）哈希不同——说明新系统的 boot 已经落到
   空闲槽了。顺手记下当前内核版本与两槽哈希。
3. 把我们的镜像写进空闲槽：

   ```bash
   scripts/ota-keep-kernel.sh stage artifacts/mi15-dada-v4-avbf.img --yes
   ```

   脚本会先校验镜像（**header v4 + AVB footer**，v3 镜像会让机器回 fastboot）、把旧内容备份到
   `/data/local/tmp/ota-keep-kernel/backup-boot_b.img`、写入后回读 sha256 确认。
4. 重启：`adb reboot`。新系统启动、内核是我们的（KSU 是 builtin 进内核的，root 随内核走，
   **不需要**再拿管理器去补 init_boot）。
5. 回滚：`scripts/ota-keep-kernel.sh restore --yes`，或 `fastboot --set-active=a` 切回旧槽。

## 为什么不用「管理器补 init_boot」

管理器的「修补 init_boot」是给 LKM 模式装 root 的，它不会替换内核。我们这套是
**内核内置 KSU**（外加 SUSFS / lz4kd / KPM 补丁），所以必须整分区替换 boot，补 init_boot
只会得到「原厂内核 + 一个用不上的修补 ramdisk」。

## 注意事项

- **别动 vbmeta**：它是 OTA 差分包的分区之一，改了会让 OTA 彻底装不上；我们镜像自带的
  AVB footer 用 `Algorithm NONE`，解锁设备靠 bootloader 放行，不需要重新签 vbmeta。
- **delta 校验失败是正常的**：当前槽的 boot/init_boot 已经被我们改过，差分包 source hash
  对不上，updater 会自动改下完整包（用户实测经验一致）。代价只是每次 OTA 多下几个 GB。
- **KMI 要匹配**：新系统若仍是 `android15-8` KMI，6.6.144 内核可以直接跑；如果大版本升级
  换了 KMI，就需要用新源码重新构建内核再套用本流程。
- `status` 里的 update_engine 信息来自 `/data/misc/update_engine/prefs/`，仅作参考；
  判断「OTA 是否已装好」以两个槽的 boot 哈希不同为准。
- 脚本只写 boot 分区，不碰 userdata / vbmeta / 其它分区。
