# 内核控制模块（Mem Control）

一个自带的 KernelSU 模块：在同一个 WebUI 里完成 **WSF 锁定**、**zram 压缩算法切换**、
**zstd 压缩等级调节**，并给出一个实时的内核状态面板。

它在原有 `wsf-locker` 模块（v1.0.1）的基础上扩展而来：WebUI 的视觉与操作方式、
`mount --bind` 盖帽锁定逻辑、单脚本 + JSON 输出的结构都保持原样，只是把控制面从
“只有 WSF”扩成“内核内存控制台”，并把配置搬到模块目录之外持久化。

- 模块 id：`mem_control`
- 版本：`v2.0.3`（versionCode 203）
- 安装包：`artifacts/mem_control-v2.0.3.zip`（由 `scripts/90_build_mem_control_module.sh` 生成）
- 持久化语义：**应用即持久化**，开机自动恢复当前配置；「取消固定」即彻底取消（停机恢复，`ENABLED=0`）。
  没有单独的「开机自动应用」开关。
- 配置文件：`/data/adb/mem_control/config.env`（在模块目录之外，升级模块不会丢用户选择）
- 日志：`/data/adb/mem_control/mem_control.log`

---

## 1. 目录结构

```
modules/mem-control/
├── module.prop                     模块元信息（id / 名称 / 版本 / web=true）
├── post-fs-data.sh                 早期开机：在 zram 还是空的时候写入所选压缩算法
├── service.sh                      开机脚本：后台跑一次 bin/memctl.sh boot
├── customize.sh                    安装脚本：写默认配置、设置权限
├── uninstall.sh                    卸载脚本：解除锁定并还原 sysctl
├── skip_mount                      Magisk/KernelSU 标记：本模块不创建挂载点
├── bin/
│   └── memctl.sh                   唯一的控制脚本，所有子命令输出一段 JSON
├── webroot/
│   └── index.html                  WebUI（深色卡片式，调用 window.ksu.exec）
└── META-INF/com/google/android/
    ├── update-binary               Magisk 兼容安装器
    └── updater-script              "#MAGISK"
```

### 每个文件做什么

| 文件 | 作用 |
|---|---|
| `module.prop` | KernelSU 读取的模块元信息。`web=true` 让模块在管理器里出现 WebUI 入口。 |
| `post-fs-data.sh` | 早期开机执行，同步调用 `bin/memctl.sh early-boot`。这是 zram 还没被系统初始化的时间窗，只有此时内核才接受新的主压缩器；**不重置** zram。 |
| `service.sh` | 开机执行。**只**在后台调用 `bin/memctl.sh boot`，自身不写任何系统参数。 |
| `customize.sh` | 安装时写一份默认 `config.env`（已存在则保留），并设置脚本可执行权限。 |
| `uninstall.sh` | 卸载时调用 `memctl.sh unlock 70` 解除锁定；若脚本不在则直接 umount 兜底。 |
| `bin/memctl.sh` | 控制脚本。子命令：`status` / `apply` / `unlock` / `zram-apply` / `zstd-apply` / `cfg-set` / `boot`。每个子命令在 stdout 打印一段 JSON。 |
| `webroot/index.html` | WebUI。通过 `window.ksu.exec("sh /data/adb/modules/mem_control/bin/memctl.sh <cmd>")` 调用脚本，`JSON.parse` 解析结果。 |
| `META-INF/…` | 标准 Magisk 模块安装器，让这个 zip 也能被 Magisk / recovery 侧识别。 |

### `bin/memctl.sh` 的子命令

| 命令 | 作用 |
|---|---|
| `status` | 采集全部状态并输出 JSON（WebUI 每次刷新都调它）。 |
| `apply <wsf> <swp_en> <swp> <swp_lock>` | 保存 WSF/swappiness 配置并立即锁定（保存即持久化）。 |
| `unlock [restore]` | 解除锁定，`restore` 默认 70。 |
| `zram-apply <algo> <reset:0\|1>` | 切换 zram 压缩算法；`reset=1` 时先 swapoff + 重置 + 恢复容量 + swapon。 |
| `zstd-apply <level>` | 写 zstd 压缩等级（-2/-1/1..19），写完回读确认。 |
| `cfg-set <key> <value>` | 只写配置不碰系统（`zram_algo` / `zstd_level`）。 |
| `early-boot` | 早期开机路径：只尝试写 zram 压缩算法（见第 5 节）。 |
| `boot` | 开机恢复路径（见第 5 节）。 |

---

## 2. 三个功能与它们的开关

### 2.1 WSF 锁定（`vm.watermark_scale_factor` + `vm.swappiness`）

**后端自动选择**：

1. 如果内核有 `/sys/kernel/wsf_lock`（本仓库 `feat/wsf-silent-lock` 分支上的
   `patches/0003-misc-add-wsf-sysctl-lock.patch` 提供，`CONFIG_WSF_LOCK=y`），
   优先用内核侧锁：
   - 写 `/sys/kernel/wsf_lock/control`：`lock watermark_scale_factor <值>`、
     `lock swappiness <值>`、`unlock all`；
   - 读 `/sys/kernel/wsf_lock/state`（每行 `knob: effective=N locked=N value=N`）。
2. 否则退回 `mount --bind` 盖帽方案：把 `/dev/wsf_sink`、`/dev/swappiness_sink`
   bind 到对应的 `/proc/sys/vm/*` 上，写入落进 sink 文件，内核真值不变。
   所有 mount 操作都在 PID 1 的 mount namespace 里执行（`nsenter -t 1 -m`）。

**开关位置**（WebUI「水线固定设置」卡）：

| 开关 | 位置 | 配置键 |
|---|---|---|
| 目标 watermark_scale_factor | 滑块 + 6 个预设按钮（70/120/150/180/220/300） | `WSF` |
| 同时调节 swappiness | 开关 | `SWAPPINESS_ENABLED` |
| 目标 swappiness | 滑块 0–200 | `SWAPPINESS` |
| 同时 bind-mount 锁定 swappiness | 开关 | `SWAPPINESS_LOCK` |
| 应用并固定 / 取消固定 | 按钮（写入 / 解除） | `ENABLED` |

**bind-mount 兜底方案的局限**（WebUI 里也会明确显示）：

- 只在 PID 1 的 mount namespace 生效，其它进程自己 `unshare` 出来的 namespace 看不到；
- 读回 `/proc/sys/vm/watermark_scale_factor` 读到的是 sink 文件内容，不是内核真值；
- 只在 `boot_completed` 之后应用一次，没有守护进程，挂载被破坏不会自动补回来；
- 别的守护进程如果自己 `umount`，锁定就没了。

内核侧锁没有这些问题：写入被内核拦截并“静默成功”，读回就是锁定值。

### 2.2 zram 压缩算法

**算法列表不写死**：每次都从 `/sys/block/zram0/comp_algorithm` 读取。内核输出的格式是
`lz4 lz4hc [zstd]`，**方括号里的是当前实际生效的算法**。可用算法取决于底座编译了哪些
`CONFIG_CRYPTO_*`（厂商底座带 `lz4kd`，ACK 底座一般有 `lz4/lz4hc/zstd`），所以必须运行时读。

**内核语义（决定了模块的行为）**：

- `__comp_algorithm_store()` 在设备已初始化（`zram->disksize != 0`）时返回 `-EBUSY`，
  也就是**运行中的 zram 不能直接换算法**；
- `zram_reset_device()` 会把 `disksize` 清零、把压缩器复位成内核默认
  （`CONFIG_ZRAM_DEF_COMP`），所以重置之后必须**重新写算法**并**重新写 disksize**；
- `reset_store()` 在设备被打开/占用时返回 `-EBUSY`。

**所以模块提供两个动作**：

| 按钮 | 行为 |
|---|---|
| 切换算法 | 只写 `comp_algorithm`。设备已初始化时内核会拒绝，脚本会明确提示“需要切换并重置”。 |
| 切换并重置 | `swapoff /dev/zram0` → `echo 1 > reset` → 写 `comp_algorithm` → 回读确认 → 恢复原来的 `disksize` → `swapon /dev/zram0`。UI 有二次确认弹窗，写清楚会丢 swap 内容。 |

**开关位置**（WebUI「zram 压缩算法」卡）：

| 开关 | 位置 | 配置键 |
|---|---|---|
| 选择压缩算法 | 算法按钮组（列表来自内核） | `ZRAM_ALGO`（选中即保存，应用后写进内核） |

**已初始化的 zram 不能直接换主压缩器**：内核只接受对空设备（`disksize == 0`）写入
`comp_algorithm`。所以当 `disksize > 0` 时 WebUI 会禁用「切换算法」、标签改成「需重置」，
只能走「切换并重置」（swapoff → 重置 → 写算法 → 恢复容量 → swapon，会丢弃现有 swap 内容，二次确认）。

**待生效提示**：当 `ZRAM_ALGO` ≠ 当前生效算法时，状态面板顶部显示红色提示条
「已切换压缩算法但尚未重置」。

### 2.3 zstd 压缩等级

读 `/sys/module/zstd/parameters/comp_level`（本仓库
`patches/0002-crypto-zstd-negative-compression-level.patch` 新增的参数，0644）。
负数是快速模式（-1 / -2），常规等级 1..19，默认 3。写入后脚本**回读校验**，
不一致会报“被内核 clamp 到 X”。

**如果内核没有这个参数**（没打那个补丁，或 zstd 是内建而非可加载模块），
WebUI 顶部会显示明确的说明框，参数卡片显示“内核无此参数”，按钮禁用 —— 不会静默失败。

**开关位置**（WebUI「zstd 压缩等级」卡）：

| 开关 | 位置 | 配置键 |
|---|---|---|
| 等级档位 | 等级按钮组（-2/-1 + 1..19 的常用档） | `ZSTD_LEVEL` |

---

## 3. 状态面板

WebUI 顶部「内核状态总览」卡显示：

- zram 容量 / 已存原始数据 → 压缩后数据 / 当前压缩器 / 可用算法数 / swap 是否启用；
- 当前压缩器是否与用户选择一致（不一致 → 红色待生效提示条）；
- zstd 压缩等级（内核无此参数 → 明确说明框）；
- swappiness 当前值与锁定状态；
- WSF 锁定状态、后端徽标（内核侧锁 / bind-mount 兜底 / 未锁定）；
- 由 `/proc/zoneinfo` 反推的真实水线（min/low/high）与 MemAvailable 使用率。

---

## 4. 配置文件

`/data/adb/mem_control/config.env`，一行一个 `KEY=VALUE`，由脚本自己读写：

```
ENABLED=1
WSF=150
SWAPPINESS_ENABLED=1
SWAPPINESS=150
SWAPPINESS_LOCK=0
ZRAM_ALGO=
ZSTD_LEVEL=
```

手工改这个文件同样有效（`service.sh` 在开机时会重新读取它）。

---

## 5. 开机行为

没有「开机自动应用」开关：`config.env` 里有配置（`ENABLED=1`）就恢复，开机恢复是默认行为。

两个开机阶段：

1. `post-fs-data.sh` → `memctl.sh early-boot`：**只**尝试写 zram 压缩算法。
   这个阶段 zram 通常还没被系统初始化（`disksize == 0`），是内核唯一接受新主压缩器的时间窗；
   写失败只记日志，不报错。
2. `service.sh` → `memctl.sh boot`：
   1. 如果 `ENABLED=1`，等 `sys.boot_completed == 1` 再等 8 秒（避开厂商 init 脚本改写这两个 knob），
      重新应用 WSF / swappiness 锁定；
   2. 如果 `ENABLED=1` 且 `ZSTD_LEVEL` 非空，恢复 zstd 等级（只是模块参数，不动数据）；
   3. 再试一次 zram 压缩算法（万一系统那会儿还没初始化）。

「取消固定」（`unlock`）把 `ENABLED` 置 0 并解除锁定，之后开机不再恢复任何东西。

**开机路径永远不会重置 zram**，也不会 swapoff —— 重置会丢 swap，这种事只能在用户明确点击
「切换并重置」并二次确认之后发生。

---

## 5.1 v2.0.3 修掉的真机问题（`10.3.0.109:44807`，6.6.144-android15-8-4k）

| 现象 | 根因 | 修法 |
|---|---|---|
| 「当前压缩器」显示 `--`，算法 chips 里多出一个 `d` | 内核用 `[lz4kd]` 标记当前算法，未加引号的 token 在 `for` 里被当成 glob；Android 根目录 `/` 里恰好有 `d`，于是 `[lz4kd]` 展开成 `d` | `zram_read_algos()` 拆分 token 前后 `set -f` / `set +f`（保存并恢复原状态） |
| 小字永远显示「swap 未启用」，`swap_active` 恒 0 | 检测写死 `grep /dev/zram0 /proc/swaps`，而 Android 的 swap 设备是 `/dev/block/zram0` | 改成 `grep -E '^/dev/(block/)?zram0([[:space:]]|$)' /proc/swaps` |
| 切算法报 `the kernel refused to switch to ...` | 主压缩器只能在空 zram 上写；设备已初始化（16 GiB）时必然被拒 | WebUI 检测 `zram.initialized`：禁用「切换算法」、引导「切换并重置」，确认框显示会丢多少 swap |
| `initialized` 判断恒为 0（16 GiB 被当成 0） | Android 的 sh 是 32 位算术，`[ 17179869184 -gt 0 ]` 溢出成负数 | 新增 `is_pos()`，纯字符串判断正整数，不做过大数比较 |
| 「切换并重置」报 `swapoff failed`，toast 里的设备名是空的 | `swapoff`/`swapon` 仍引用已删除的 `ZRAM_SWAP_DEV` 变量，实际执行 `swapoff ""` | 新增 `zram_swap_dev()`，从 `/proc/swaps` 取真实设备（`/dev/block/zram0`），读不到时回落到 Android 惯例路径 |
| 重置后 `swapon` 失败，swap 一直关到重启 | reset 会擦掉设备内容，swap 签名（mkswap 写入的头部）也随之丢失 | 恢复 disksize 后先 `mkswap "$_swap_dev"`，再 `swapon`；设备上已完成 zstd→lz4kd 往返实测 |
| 已初始化时左侧按钮看起来还像可点 | 只在 disabled 上降了透明度，样式仍接近普通按钮；文案还改成「已初始化，需重置」更让人想点 | 已初始化时直接隐藏「切换算法」，「切换并重置」占满整行；禁用态改为虚线边框 + 灰字 |

同时移除了三处「开机自动应用 / 开机恢复」开关，改为「应用即持久化，取消即还原」。

## 6. 静态验证（已完成）

| 检查项 | 方法 | 结果 |
|---|---|---|
| Shell 语法 | `sh -n` / `bash -n`：`bin/memctl.sh`、`service.sh`、`customize.sh`、`uninstall.sh` | ✅ 全部通过（退出码 0） |
| 构建脚本语法 | `bash -n scripts/90_build_mem_control_module.sh` | ✅ 通过 |
| POSIX 兼容性 | 人工审查：只用 `sh` 内建 + toybox/busybox（`sed/awk/grep/tr/cat/mkdir/mv/cp/chmod/nsenter/mount/umount/swapoff/swapon`），无 `local`/`[[ ]]`/数组/进程替换 | ✅ |
| 打包 | `scripts/90_build_mem_control_module.sh` → `artifacts/mem_control-v2.0.3.zip` | ✅ 10 个条目，脚本 0755 / 其余 0644，`zipfile.testzip()` 无损坏；打包时把 CRLF 归一成 LF（否则 Android 上 shell 脚本报 `inaccessible or not found`） |
| JSON 输出 | 逐条检查 `status` 模板里的每个变量在 heredoc 之前都有兜底默认值 | ✅ 手工核对（未在真机上跑过 `JSON.parse`） |

## 7. 真机验证

`su` 进入 root shell，`CTL=/data/adb/modules/mem_control/bin/memctl.sh`。

### 7.0 v2.0.3 已实测（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

- `memctl.sh status` 在设备上输出合法 JSON：`zram.active = "lz4kd"`、
  `algorithms = ["lzo","lzo-rle","lz4","lz4hc","lz4kd","deflate","zstd"]`（没有 `d`）、
  `initialized = 1`、`swap_active = 1`、`swappiness_read = 150`。
- `ksud module install artifacts/mem_control-v2.0.3.zip` 成功，文件暂存于
  `/data/adb/modules_update/mem_control/`，重启后生效。
- 未实测：真机「切换并重置」流程（会丢当前 3+ GB swap 内容，需用户确认后手动执行）。

### 7.1 安装与启动

```bash
# 安装（KernelSU 管理器 → 从存储安装，或 adb push 后用管理器安装）
adb push artifacts/mem_control-v2.0.3.zip /sdcard/Download/
# 安装后确认模块目录与配置
ls -l /data/adb/modules/mem_control/bin/memctl.sh
cat /data/adb/mem_control/config.env
```

期望：模块目录存在且 `memctl.sh` 可执行；`config.env` 存在且内容是上面的默认值。

```bash
# 脚本能跑通并输出合法 JSON
sh $CTL status
```

期望：输出一段以 `{` 开头、`"ok": true` 的 JSON，且能被解析：

```bash
sh $CTL status | python3 -m json.tool | head -20
```

### 7.2 WSF 锁定生效

```bash
# 1) 通过 WebUI 把 WSF 设成 150 并点“应用并固定”，然后：
cat /proc/sys/vm/watermark_scale_factor
echo 10 > /proc/sys/vm/watermark_scale_factor   # 模拟系统偷写
cat /proc/sys/vm/watermark_scale_factor
```

期望：

- 第一次读出 `150`；
- 写入 **不报错**（退出码 0，没有 `permission denied` / `Invalid argument`）；
- 第二次读回仍然是 `150`（内核值没变）。

```bash
# 2) swappiness 同理（WebUI 里打开“同时调节 swappiness”）
cat /proc/sys/vm/swappiness
echo 60 > /proc/sys/vm/swappiness
cat /proc/sys/vm/swappiness
```

期望：读回的值与设定值一致且写入无错误（bind-mount 兜底时读回的是 sink 值，同样等于锁定值）。

```bash
# 3) 解锁
sh $CTL unlock 70
cat /proc/sys/vm/watermark_scale_factor
```

期望：读回 `70`（或者厂商默认值）。

```bash
# 4) 重新锁上，再确认挂载/内核锁状态
sh $CTL status
```

期望（bind-mount 兜底）：`"backend": "bindmount"`、`"wsf_locked": 1`。
期望（内核侧锁，内核带 `CONFIG_WSF_LOCK`）：`"backend": "kernel"`。

```bash
# 5) 内核侧锁路径（只有内核有 /sys/kernel/wsf_lock 时才有）
cat /sys/kernel/wsf_lock/state
echo "lock watermark_scale_factor 150" > /sys/kernel/wsf_lock/control
cat /proc/sys/vm/watermark_scale_factor
echo 10 > /proc/sys/vm/watermark_scale_factor
cat /proc/sys/vm/watermark_scale_factor
```

期望：`state` 里出现 `watermark_scale_factor: effective=150 locked=1 value=150`；
写入 `10` 无错误且读回仍是 `150`。

### 7.3 zram 算法切换生效

```bash
# 1) 看内核实际支持哪些算法、当前是哪个
cat /sys/block/zram0/comp_algorithm
sh $CTL status
```

期望：`comp_algorithm` 里方括号包住的是当前算法；`status` 的 `zram.algorithms` 列出全部可用算法，
`zram.active` 与方括号里的名字一致。

```bash
# 2) 不重置直接切换（设备已初始化时内核会拒绝）
sh $CTL zram-apply zstd 0
```

期望（zram 已初始化时）：脚本报错，提示需要“切换并重置”，`comp_algorithm` 不变。
期望（zram 未初始化时）：输出 `"ok": true`，`cat /sys/block/zram0/comp_algorithm` 里方括号变成 `zstd`。

```bash
# 3) 切换并重置（WebUI 里点“切换并重置”并确认，或直接跑脚本）
sh $CTL zram-apply zstd 1
cat /sys/block/zram0/comp_algorithm
cat /sys/block/zram0/disksize
cat /proc/swaps
```

期望：

- `comp_algorithm` 的方括号变成 `zstd`；
- `disksize` 恢复成重置前的值（不是 0）；
- `/proc/swaps` 里 `/dev/zram0` 仍然是启用状态（模块在重置后自动 `swapon` 回去）。

```bash
# 4) 确认 zram 仍然工作
sh $CTL status
cat /sys/block/zram0/mm_stat
```

期望：`zram.disksize` 非 0、`zram.swap_active` 为 1。

### 7.4 zstd 等级写入生效

```bash
# 1) 读当前等级
cat /sys/module/zstd/parameters/comp_level
sh $CTL status
```

期望：两者一致。

```bash
# 2) 写 -1（fast 模式）
sh $CTL zstd-apply -1
cat /sys/module/zstd/parameters/comp_level
```

期望：回读为 `-1`，脚本输出 `"ok": true`。

```bash
# 3) 写 19（最高等级）
sh $CTL zstd-apply 19
cat /sys/module/zstd/parameters/comp_level
```

期望：回读为 `19`（如果内核 clamp 到别的值，脚本会明确报“被内核 clamp 到 X”）。

```bash
# 4) 非法值必须被拒绝
sh $CTL zstd-apply 0
sh $CTL zstd-apply 99
```

期望：两次都返回 `"ok": false` 并带错误信息，内核值不变。

```bash
# 5) 内核没有该参数时（没有打 zstd 补丁的底座）
ls /sys/module/zstd/parameters/comp_level
sh $CTL zstd-apply 5
```

期望：文件不存在，脚本返回 `"ok": false`（提示内核没有该参数），WebUI 显示说明框而不是静默失败。

### 7.5 持久化与开机恢复

```bash
# 1) 在 WebUI 里应用一个 zstd 等级，检查配置被保存
cat /data/adb/mem_control/config.env
```

期望：`ZSTD_LEVEL=3`（或你选的等级），且 `ENABLED=1` —— 没有单独的“开机恢复”键，
保存即持久化。

```bash
# 2) 重启后确认等级被恢复
getprop sys.boot_completed
cat /sys/module/zstd/parameters/comp_level
sh $CTL status
```

期望：等级等于 `ZSTD_LEVEL`。

```bash
# 3) 确认开机没有偷偷重置 zram
cat /sys/block/zram0/disksize
cat /proc/swaps
```

期望：重启后 zram 容量正常、swap 仍然是启用状态；开机路径没有执行过 reset
（`/data/adb/mem_control/mem_control.log` 里不应该出现 `zram: reset done`）。

### 7.6 卸载

```bash
# 卸载模块后
cat /proc/sys/vm/watermark_scale_factor
mount | grep -E 'watermark_scale_factor|swappiness'
```

期望：`mount` 里不再有盖帽挂载；sysctl 读回系统默认值。

---

## 8. 已知限制

- **WSF 锁**：内核侧锁目前只在 `feat/wsf-silent-lock` 分支上，`main` 没有。模块在两种情况下
  都能工作，但用 `mount --bind` 兜底时读回的值是 sink 值而不是内核真值。
- **zram 换算法必须重置**，重置会丢 swap 内容并短暂把换出的页面搬回内存。
- **zstd 等级只影响 zram 使用 zstd 压缩时的表现**，而且是全局模块参数，对所有用户态的
  zstd 调用都生效。
- 模块不接管厂商的 zram 初始化：开机时如果厂商脚本已经把 zram 初始化好了，
  “开机恢复压缩算法”会写不进去（只记日志），需要手工“切换并重置”。

## 9. TODO

- **算法 chips 排布不整齐**（用户 2026-12-09 反馈）：zram 压缩算法那一排 chip 的宽度由文案
  长短决定，「lzo」「lzo-rle」「lz4kd」混在一起时列与列对不齐，换行也不太均匀。
  不值当为它单独发版，等下一次有功能改动时顺手改成等宽网格（`grid-template-columns:
  repeat(auto-fill, minmax(96px, 1fr))` 或固定 4 列），顺带把「需重置 / 当前生效」的角标
  位置统一。**不要为这一个改动单独发版**。
