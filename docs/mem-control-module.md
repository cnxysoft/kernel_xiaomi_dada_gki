# 内核控制模块（Mem Control）

一个自带的 KernelSU 模块：在同一个 WebUI 里完成 **WSF 锁定**、**zram 主/二级压缩器配置**、
**冷页重压缩 daemon**、**zstd 压缩等级调节**，并给出一个实时的内核状态面板。

它在原有 `wsf-locker` 模块（v1.0.1）的基础上扩展而来：WebUI 的视觉与操作方式、
`mount --bind` 盖帽锁定逻辑、单脚本 + JSON 输出的结构都保持原样，只是把控制面从
“只有 WSF”扩成“内核内存控制台”，并把配置搬到模块目录之外持久化。

v2.1.0 起模块**独占 zram 管理**：主压缩器（`comp_algorithm`）和二级压缩器
（`recomp_algorithm`）都由它写，冷页重压缩也由它自己的 daemon 驱动，
不再需要单独的 `zram-multicomp` 模块。

- 模块 id：`mem_control`
- 版本：`v2.1.8`（versionCode 218）
- 安装包：`artifacts/mem_control-v2.1.8.zip`（由 `scripts/90_build_mem_control_module.sh` 生成）
- 持久化语义：**应用即持久化**，开机自动恢复当前配置，没有单独的「开机自动应用」开关。
  两类设置互相独立：WSF/swappiness 的锁由 `ENABLED` 控制，「取消固定」只解除它们；
  压缩器、冷页参数与 zstd 等级只要存过就在开机时恢复，清掉要用 zram 卡的
  「清除压缩器设置」（`zram-reset`）。
- 配置文件：`/data/adb/mem_control/config.env`（在模块目录之外，升级模块不会丢用户选择；
  v2.1.5 起先写 `config.env.tmp.<pid>` 再 `mv`，不会留下半份配置）
- 日志：`/data/adb/mem_control/mem_control.log`（每行带开机秒数前缀，如 `[24s] ...`）
- daemon pid：`/data/adb/mem_control/daemon.pid`（同样是临时文件 + `mv` 原子写）
- 互斥锁：`/data/adb/mem_control/lock/`（v2.1.5 起所有会动 zram 或写配置的命令都要先拿到它，
  见 2.6）

**内核能力要求**（都按节点存在与否运行时探测，缺了就明确降级，不会静默失败）：

| 能力 | 依赖的接口 | 缺失时的表现 |
|---|---|---|
| 主压缩器切换 | `/sys/block/zram0/comp_algorithm` | WebUI 显示「无 zram」，所有 zram 控件禁用 |
| 二级压缩器 | `CONFIG_ZRAM_MULTI_COMP`（`/sys/block/zram0/recomp_algorithm`、`recompress`） | `zram.secondary_supported=0`，卡片明确提示不支持，只能单压缩器 |
| 冷页重压缩 | `CONFIG_ZRAM_TRACK_ENTRY_ACTIME`（`/sys/block/zram0/idle`） | `zram.idle_supported=0`，daemon 不启动，只保留配置 |
| zstd 等级 | `/sys/module/zstd/parameters/comp_level`（本仓库 zstd 补丁） | 卡片显示「内核无此参数」，按钮禁用 |

---

## 1. 目录结构

```
modules/mem-control/
├── module.prop                     模块元信息（id / 名称 / 版本 / web=true）
├── post-fs-data.sh                 早期开机：按需重建 zram（主 + 二级压缩器）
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

v2.1.0 没有新增文件：二级压缩器、冷页 daemon、内核变动重置全部落在现有的
`bin/memctl.sh`、`post-fs-data.sh`、`service.sh`、`customize.sh` 里。

### 每个文件做什么

| 文件 | 作用 |
|---|---|
| `module.prop` | KernelSU 读取的模块元信息。`web=true` 让模块在管理器里出现 WebUI 入口。 |
| `post-fs-data.sh` | 早期开机执行，同步调用 `bin/memctl.sh early-boot`。这是 zram 还没被系统初始化的时间窗，只有此时内核才接受新的主压缩器；压缩器与配置不一致时在这一阶段重建 zram（受 uptime ≤240s 限制，见第 5 节）。 |
| `service.sh` | 开机执行。**只**在后台调用 `bin/memctl.sh boot`，自身不写任何系统参数。 |
| `customize.sh` | 安装时写一份默认 `config.env`（13 个键，已存在则保留），并设置脚本可执行权限。 |
| `uninstall.sh` | 卸载时先 `memctl.sh stop` 停掉冷页 daemon，再调用 `memctl.sh unlock 70` 解除锁定；若脚本不在则直接 umount 兜底。 |
| `bin/memctl.sh` | 控制脚本，子命令见下表。每个子命令在 stdout 打印一段 JSON。 |
| `webroot/index.html` | WebUI。通过 `window.ksu.exec("sh /data/adb/modules/mem_control/bin/memctl.sh <cmd>")` 调用脚本，`JSON.parse` 解析结果。 |
| `META-INF/…` | 标准 Magisk 模块安装器，让这个 zip 也能被 Magisk / recovery 侧识别。 |

### `bin/memctl.sh` 的子命令

| 命令 | 参数 | 作用 |
|---|---|---|
| `status` | — | 采集全部状态并输出 JSON（WebUI 每次刷新都调它）。 |
| `apply` | `<wsf> <swp_en> <swp> <swp_lock>` | 保存 WSF/swappiness 配置并立即锁定（保存即持久化）。 |
| `unlock` | `[restore]` | 只解除 WSF/swappiness 固定（`restore` 默认 70），`ENABLED=0`；**不动**压缩器/等级配置，也不停 daemon。 |
| `stop` | — | 只停冷页 daemon，不改任何配置（`uninstall.sh` 用）。 |
| `zram-reset` | — | 清除已保存的主/二级压缩器与 zstd 等级，并停止冷页 daemon；不影响 WSF/swappiness 固定。 |
| `zram-config` | `<primary\|-> <secondary\|-> <prio> <reset:0\|1>` | 一次配置主压缩器、二级压缩器与优先级；`reset=1` 重建 zram（丢弃当前 swap 内容）。v2.1.0 的 WebUI 走这条。 |
| `zram-apply` | `<algo> <reset:0\|1>` | v2.0.x 的单压缩器兼容命令，只处理主压缩器；WebUI 不再使用。 |
| `zstd-apply` | `<level>` | 写 zstd 压缩等级（-2/-1/1..19），写完回读确认。 |
| `cfg-set` | `<key> <value>` | 只写配置不碰系统。key：`zram_algo` / `zram_algo2` / `zram_algo2_prio` / `recomp_idle` / `recomp_thresh` / `recomp_interval` / `zstd_level`。 |
| `early-boot` | — | `post-fs-data` 阶段的开机路径（见第 5 节）。 |
| `boot` | — | `service` 阶段的开机恢复路径（见第 5 节）。 |
| `daemon` | — | 冷页重压缩 daemon 本体，由 `boot` 后台拉起；不要手工在前台跑（见 2.3）。 |

---

## 2. 功能与它们的开关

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

### 2.2 zram 压缩器（主 + 二级）

模块同时管理两个压缩器，一次 `zram-config` 调用把算法和优先级一起写下去：

- **主压缩器**：`/sys/block/zram0/comp_algorithm`，内核用它压缩所有新写入的页；
- **二级压缩器**：`/sys/block/zram0/recomp_algorithm`（`CONFIG_ZRAM_MULTI_COMP`），
  只用于**重压缩** —— 把闲置的页用更强的算法再压一遍；
- **二级优先级**：写进 `recomp_algorithm` 的 `priority=`（1–3，默认 1）。

**算法列表不写死**：每次都从 `/sys/block/zram0/comp_algorithm` 读取。内核输出的格式是
`lz4 lz4hc [zstd]`，**方括号里的是当前实际生效的算法**。可用算法取决于底座编译了哪些
`CONFIG_CRYPTO_*`（厂商底座带 `lz4kd`，ACK 底座一般有 `lz4/lz4hc/zstd`），所以必须运行时读。

**内核语义（决定了模块的行为）**：

- `__comp_algorithm_store()` 在设备已初始化（`zram->disksize != 0`）时返回 `-EBUSY`，
  也就是**运行中的 zram 不能直接换压缩器**；
- 二级压缩器同理：`recomp_algorithm` 只在 zram 为空时接受写入，格式是
  `algo=<名字> priority=<1-3>`，读出来是 `#1: lzo lz4hc [zstd]`（方括号是该槽当前生效的算法）；
- `zram_reset_device()` 会把 `disksize` 清零、把压缩器复位成内核默认
  （`CONFIG_ZRAM_DEF_COMP`），所以重置之后必须**重新写压缩器**并**重新写 disksize**；
- `reset_store()` 在设备被打开/占用时返回 `-EBUSY`。

**重建（rebuild）的完整顺序**（`zram_rebuild`，主/二级都靠它注册）：

1. `/proc/swaps` 里有 zram0 → 按真实设备路径（Android 上是 `/dev/block/zram0`）`swapoff`；
2. `echo 1 > /sys/block/zram0/reset`；
3. 写主压缩器（配置为空则跳过，保持内核默认）；
4. 写 `algo=<二级> priority=<优先级>`（配置为空则跳过）；
5. 恢复重置前的 `disksize` 并回读确认；
6. `mkswap` 重建 swap 头，再 `swapon`；
7. 日志：`zram: rebuilt (primary=lz4kd secondary=zstd)`（没有的项写 `kernel default` / `none`）。

重建会丢弃 zram 里现有的全部 swap 内容，所以只发生在两个地方：**开机早期**（第 5 节）
和用户明确点「切换并重置」。

**命令语义**：

| 命令 | zram 状态 | 行为 |
|---|---|---|
| `zram-config <p> <s> <prio> 1` | 已初始化（`disksize>0`） | 走上面的 rebuild：丢弃当前 swap 内容后写入主/二级并恢复容量与 swap |
| `zram-config <p> <s> <prio> 1` | 未初始化 | 直接写两个节点，不 reset |
| `zram-config <p> <s> <prio> 0` | 已初始化 | 直接失败：`zram is initialized (disksize>0): switching needs a reset that drops the current swap content` |
| `zram-apply <algo> 0\|1` | 任意 | 兼容旧版的单压缩器路径，只写 `comp_algorithm`（`reset=1` 时 reset + 恢复容量 + swapon） |

其他约束：

- `-` 表示这一项「不指定」：主压缩器留内核默认（reset 后不重写），二级关闭；
- 主、二级不能是同一个算法（`the secondary compressor must differ from the primary one`）；
- 优先级只能是 1、2、3（`the secondary priority must be 1, 2 or 3`）；
- 配了二级但内核没有 `CONFIG_ZRAM_MULTI_COMP` 时直接失败（`this kernel has no CONFIG_ZRAM_MULTI_COMP`）；
- 命令成功即写盘并持久化；`zram-config` 不会改 `ENABLED`（它只管 WSF 锁是否在开机时恢复）。

**待生效提示**：只有存过主压缩器（`config.zram_algo` 非空）时才比较：主压缩器或
二级压缩器与内核当前 active 不一致就显示红色提示条。v2.1.1 起 `zram_algo2` 为空
不再算“不一致”（空 = 没要二级，不是配置过期）。
已初始化时 WebUI 的「应用」按钮变成「切换并重置」，点击前弹确认框写明会 swapoff、
丢弃 swap 内容、恢复容量并重新 swapon。

### 2.3 冷页重压缩 daemon

`memctl.sh daemon` 是 daemon 本体，由 `boot` 在恢复完成后后台启动，
pid 写到 `/data/adb/mem_control/daemon.pid`：

```text
nohup sh /data/adb/modules/mem_control/bin/memctl.sh daemon >/dev/null 2>&1 &
[24s] daemon: started (pid 9417, idle=3600s threshold=2048B interval=1800s)
```

**启动条件**（`boot` / `zram-config` 都走 `start_daemon`）：

1. `ZRAM_ALGO2` 非空（没有二级压缩器就没有重压缩的意义；与 `ENABLED` 无关）；
2. 内核有 `/sys/block/zram0/idle`（`CONFIG_ZRAM_TRACK_ENTRY_ACTIME`）；
3. 先 `stop_daemon` 停掉旧进程、删掉旧 pid 文件，再 spawn；
4. spawn 后轮询 `daemon.pid`（最多 10 秒），等 daemon 自己把 pid 文件写好才算启动成功；
   超时就停掉这次尝试并记 `daemon: ERROR the daemon did not come up within 10s`，
   不会出现「进程在跑但 pid 文件没有」的孤儿；
5. daemon 启动时发现 `daemon.pid` 已经指向另一个活着的 daemon，会直接退出，拒绝起第二个。

**启动时的自我隔离**（`daemon_isolate`，全部尽力而为、失败只记日志）：新会话
（`setsid`）、`oom_score_adj=-1000`、`nice -n -5`；**并把自己迁回 root cgroup**
（`echo $$ > /sys/fs/cgroup/cgroup.procs`），迁完复核 `0::` 是 `/`，不是就记
`daemon: WARN cgroup is not the root group` 交给 5 分钟 watchdog 重试。这是防冻结的主要
手段：从 WebUI（KSU manager 上下文）启动的 daemon 会继承 manager 的 `apps/uid_<uid>`
组，MIUI 在息屏时冻结整个子树，daemon 一起被冻（§2.3.1 与
`docs/MEMCONTROL-DAEMON-DURABILITY.md` §1/§2）。

**每一轮（v2.1.6 起是 60 秒分片，见 §2.3.1）**：

1. 重新读 `config.env`；
2. `ZRAM_ALGO2` 为空 → 记日志 `daemon: the configuration changed, stopping` 后退出；
   `idle` 节点消失同样退出；
3. 写心跳（`daemon.heartbeat`），`sleep` 一个分片（正常 60s，第一片 5s，便于尽快补跑）；
   心跳里保留**上一次 pass 的证据行**（`pass=ran`/`compr_delta=`…），两次 pass 之间也读得到；
4. 用 `/proc/uptime`（boottime）判断截止时间是否已到；**到点就跑，不区分亮/灭屏**：
   `echo "$RECOMP_IDLE" > /sys/block/zram0/idle`、
   `echo "type=idle threshold=$RECOMP_THRESH" > /sys/block/zram0/recompress`（默认 2048），
   并记 `daemon: recompression pass done (idle … thresh …, asleep …, compr …, mem_used …,
   failed_freeze +…, reason=initial|resume|deferred, screen=…, dur=…s, orig=…,
   next_deadline=…s)`；
5. pass 前后读 `/sys/block/zram0/mm_stat` 第 1/2/3 列（`orig/compr_data_size`、
   `mem_used_total`）的差值作为"真的重压了"的证据；**第 7 列 `pages_compacted` 是
   compaction 计数，不是重压次数**；
6. 写 `daemon.lastpass`（boottime 秒）供面板显示「上次压缩 N 分钟前」；
   `next_deadline += RECOMP_INTERVAL`，若已落后多个周期则改成 `now + RECOMP_INTERVAL`
   重同步，只补一次、不雪崩。

**语义**：超过 `RECOMP_IDLE` 秒没有被访问的页被标记为 idle，交给二级压缩器重压；
重压后仍然大于 `RECOMP_THRESH` 字节的页保留在二级压缩器里。阈值判定由内核的
`recompress` 实现完成，模块只负责写参数（内核是否支持见开头的表）。

**停止**：

- 「清除压缩器设置」（`zram-reset`）或改动二级配置时会 `stop_daemon`：先 SIGTERM，
  最多等 5 秒，仍在就 SIGKILL；「取消固定」（`unlock`）**不会**停 daemon；
- `zram-config` 先 `stop_daemon`，改完配置后立即按新配置重新拉起 daemon，
  **不需要**等到下次开机（v2.1.2 起；v2.1.5 起拉起前还会等新 pid 文件出现）；
- daemon **只**看二级压缩器配置：`ZRAM_ALGO2` 被清空时下一轮退出；与 `ENABLED` 无关；
- 进程退出时**只删属于自己的** `daemon.pid`（pid 对不上就不动，避免删掉接替自己的新 daemon 的 pid 文件）。

**改参数不会立刻作用在正在跑的这一轮**：daemon 每个分片都重新读配置，新的 idle/threshold
从下一次 pass 开始生效；周期本身在下一个分片用新值。这些都只写配置、不重置设备。

### 2.3.1 daemon 失活、冻结与定时语义（v2.1.6）

真机（小米 15 / HyperOS）上报"daemon 进程还在、但按 RECOMP_INTERVAL 不干活"。2026-12-11
的取证结论（逐字证据与判别表见 `docs/MEMCONTROL-DAEMON-DURABILITY.md`）：

1. **主因：MIUI 的 cgroup v2 freezer**。从 WebUI（KSU manager 上下文）触发的 apply 以
   manager 进程的 cgroup 启动 `memctl.sh`，daemon 因此落在
   `0::/apps/uid_10136/pid_29517`；MIUI 息屏时冻结整个 `apps/uid_10136` 子树。冻结发生在
   **祖先层**：`apps/uid_10136/cgroup.freeze=1` 而叶子 `.../pid_29517/cgroup.freeze=0`，
   只看叶子会把被冻的 daemon 判成健康。被冻任务 `ps STAT=S`、`wchan=do_freezer_trap`；
   把 pid 写进 `/sys/fs/cgroup/cgroup.procs` 后 2 秒内 pass 就跑了（迁移即解冻）。
2. **次因（真实但小）**：`sleep` 用 CLOCK_MONOTONIC、不含挂起时间（实测 900 s 的 sleep
   跨了 912 s）；pass 是同步 sysfs 写、不可冻结，撞上 suspend 的 freeze 阶段会让本次挂起
   失败（`failed_freeze` 增长）。

v2.1.6 的对应行为（分层设计见设计文档 §4）：

- **自迁 root cgroup**：daemon 启动时、以及每个 pass 前，把 `$$` 写入
  `/sys/fs/cgroup/cgroup.procs`，然后复核 `0::` 是 `/`；失败只 WARN（不阻塞启动）。
  固定日志：`daemon: cgroup before=<path> after=<path> (moved|no change|failed)`。
- **5 分钟 watchdog**：`service.sh` 用 busybox crond 注册
  `*/5 * * * * memctl.sh watchdog`（cron 目录 `$STATE_DIR/cron`；找不到 busybox 时退化为
  300 秒 `setsid sh` 循环）。watchdog 与 `status` **共用同一个祖先链判断函数**：pid 在但
  cgroup 不是 `/` → 迁回（同时解冻）并记日志；心跳年龄超过 `RECOMP_INTERVAL + 900` →
  `kick` 重启；显式 `stop` 不会被复活。每轮固定一行：
  `daemon: watchdog cgroup=<path> frozen=<0|1> layer=<路径|-> heartbeat_ago=<秒>`。
- **计时基准**：截止时间用 `/proc/uptime`（CLOCK_BOOTTIME，含挂起），60 秒分片轮询；
  `RECOMP_INTERVAL` 仍是"墙钟秒"，实际执行落在最近一个到点的分片，resume 后最多 60 秒补跑。
- **到期即跑，不看亮/灭屏**：字段数据表明"等亮屏"只会继续推迟 pass；亮/灭屏、asleep 秒数、
  pass 前后 `failed_freeze` 增量都记录，但**不拦** pass。
- **外部 kick**：pid 不存在 / boot_id 不符 / 心跳超过 `RECOMP_INTERVAL + 900` / cgroup 不在
  根组且迁不回 → 重启；由 `post-fs-data.sh`、`service.sh`、WebUI `status`（节流 ≥300s）
  触发。`daemon.stopped` 优先于一切 kick。
- **感知与降级**：分片里"多花的时间"没有对应 suspend 计数 → `daemon: was frozen for Xs`
  + `daemon.lastgap`；600 秒内 3 次 kick 重启 → `daemon.degraded`，status 暴露
  `degraded`/`last_gap_s`。
- **状态与面板**：`status` JSON 新增 `daemon` 对象：
  `running/pid/cgroup/in_root_cgroup/frozen/frozen_at/heartbeat_age_s/last_pass_at/
  last_pass_ago_s/asleep_s/degraded/last_gap_s`；WebUI 显示「上次压缩 N 分钟前 · 睡眠 M 分钟 ·
  cgroup 根组 / ⚠️ 已被移出（watchdog 5 分钟内迁回）」。
- **日志口径修正（v2.1.7）**：`daemon_isolate` 的 `case` 原来把 `no change` 落进 `*)`
  分支，健康的 daemon（本来就在 root 组）会被误记成 `cgroup=/(warn)`；现在 `no change`
  记 `cgroup=/(already)`，只有真正的迁移失败才记 `(warn)`。固定行
  `daemon: cgroup before=<path> after=<path> (no change)` 保持逐字不变（真机复测按它 grep）。
  另外 v2.1.6 的 watchdog 迁移日志会打印错误的 `from`：`cmd_watchdog` 先把路径存进 `_cg`，
  随后 `daemon_cgroup_move_root` 里的 helper 复用同名全局变量（sh 没有 `local`）把它覆盖成
  `/`，于是永远记 `from /`。v2.1.7 给这些 helper 换成独立变量名，并在迁移前快照
  `_cg_before`：日志与 JSON 的 `from`/`now` 现在是迁移前的真实路径与迁移后的结果。

### 2.4 zstd 压缩等级

读 `/sys/module/zstd/parameters/comp_level`（本仓库
`patches/0002-crypto-zstd-negative-compression-level.patch` 新增的参数，0644）。
负数是快速模式（-1 / -2），常规等级 1..19，默认 3。写入后脚本**回读校验**，
不一致会报“被内核 clamp 到 X”。

v2.1.0 起这个等级主要给**二级压缩器是 zstd**时的冷页重压缩用；主压缩器是 zstd 时
同样作用于普通 zram 压缩。它仍然是内核全局模块参数，对所有 zstd 调用生效，
所以「二级不是 zstd」时 WebUI 会提示等级暂不用于冷页。

**如果内核没有这个参数**（没打那个补丁，或 zstd 是内建而非可加载模块），
WebUI 顶部会显示明确的说明框，参数卡片显示“内核无此参数”，按钮禁用 —— 不会静默失败。

**开关位置**（WebUI「zstd 压缩等级」卡）：

| 开关 | 位置 | 配置键 / 命令 |
|---|---|---|
| 等级档位 | 等级按钮组（-2/-1 + 1..19 的常用档） | `ZSTD_LEVEL`，落到 `zstd-apply <level>` |
| 恢复默认 | 按钮 | `zstd-apply 3` |

### 2.5 WebUI 控件（v2.1.0）

WebUI 仍是「一个 `index.html` + `window.ksu.exec` 调 `memctl.sh` + `JSON.parse` 结果」。
zram 卡片从 v2.0.3 的“一个算法”扩成“主 + 二级 + 优先级 + 冷页参数 + daemon 状态”：

| 卡片 / 控件 | 作用 | 落到配置 / 命令 |
|---|---|---|
| zram 卡：主压缩器 chips | 选主压缩器（列表来自 `comp_algorithm`） | `ZRAM_ALGO` |
| zram 卡：二级压缩器 chips（含「无」） | 选二级压缩器或关闭 | `ZRAM_ALGO2` |
| zram 卡：二级优先级 1/2/3 | 内核重压冷页时优先选优先级小的 | `ZRAM_ALGO2_PRIO` |
| zram 卡：「应用」/「切换并重置」 | 一次写主/二级/优先级 | `zram-config <主\|-> <二级\|-> <prio> 1` |
| 冷页卡：idle 秒 / 保留阈值 / daemon 周期 | 冷页重压缩参数（保存不重置设备） | `cfg-set recomp_idle` / `cfg-set recomp_thresh` / `cfg-set recomp_interval` |
| 总览：二级 / daemon | 显示内核当前二级算法、daemon 运行中/未运行 | 读 `status` 的 `zram.secondary_active` / `zram.daemon_running` |
| zstd 卡 | 等级按钮组 + 恢复默认 | `zstd-apply <level>` |
| WSF 卡 | 同 v2.0.3 | `apply` / `unlock` |
| 「取消固定」 | 只解除 WSF/swappiness 锁定，保留压缩器/等级与 daemon | `unlock 70` |
| zram 卡：「清除压缩器设置」 | 清空压缩器/等级并停 daemon | `zram-reset` |

约束：已初始化时只有一个按钮，文案是「切换并重置」并弹二次确认（会 swapoff、丢 swap、
swapon）；`secondary_supported=0` 或 `idle_supported=0` 时卡片显示明确提示并禁用对应控件，
不会静默失败。

### 2.6 并发保护（v2.1.5）

两个 WebUI 标签页、或 WebUI 与开机路径同时操作时，`swapoff → reset → 写压缩器 → 恢复 disksize
→ mkswap → swapon` 交错会留下「swap 关着、disksize=0、压缩器和配置对不上」的设备状态。
v2.1.5 起所有会动 zram 或写配置的命令都要先通过同一把锁：

- 锁目录 `/data/adb/mem_control/lock/`，用 `mkdir` 做原子抢占（拿不到就失败退出），
  里面写 `owner`（pid + boot_id）；`trap` 保证正常退出、失败、被信号打断都会释放；
- 抢不到锁时判断是否过期：`boot_id` 变了、owner pid 不在了、或 `/proc/<pid>/cmdline`
  不再是 `memctl.sh` → 视为死锁残留，`rm -rf` 后重试（最多 3 次），否则报
  `another memctl is running, try again later`；
- 走锁的命令：`apply`、`unlock`、`zram-apply`、`zram-config`、`zram-reset`、`zstd-apply`、
  `cfg-set`、`stop`、`early-boot`；`boot` 在自己的内核变动段和 zram 段内部加锁；
- `status` 和 `daemon` 循环**不**持锁：daemon 只在每轮前后重新读配置并检查二级是否被清空；
- 锁是同一进程可重入的（`LOCK_HELD=1` 时直接返回），`boot` 里再调 `cfg-set`/`start_daemon`
  不会自锁死。

`config.env` 本身也改为临时文件 + `mv` 的原子写，写失败会返回错误而不是静默成功。

---

## 3. 状态面板

WebUI 顶部「内核状态总览」卡显示：

- zram 容量 / 已存原始数据 → 压缩后数据 / **主压缩器 + 二级压缩器** / 可用算法数 / swap 是否启用；
- **daemon 状态**（运行中 / 未运行）、`idle` 节点是否可用、二级优先级；
- 当前主/二级压缩器是否与用户选择一致（不一致 → 红色待生效提示条）；
- zstd 压缩等级（内核无此参数 → 明确说明框；二级不是 zstd → 提示等级暂不用于冷页）；
- swappiness 当前值与锁定状态；
- WSF 锁定状态、后端徽标（内核侧锁 / bind-mount 兜底 / 未锁定）；
- 由 `/proc/zoneinfo` 反推的真实水线（min/low/high）与 MemAvailable 使用率。

- **压缩收益卡（v2.1.7）**：原始数据 / 压缩后 / 压缩比 / 实际占用（含索引）/ 实际倍率 /
  当前实际节省；
- **双重压缩统计（v2.1.7）**：只在配置了二级压缩器时出现，显示算法、priority、idle、
  threshold、interval、累计重压次数、有效轮次累计、本轮净变化、上轮三个增量，以及
  「上次压缩 N 分钟前 · 睡眠 M 分钟」。

### 3.1 status JSON

`memctl.sh status` 在 stdout 打印**一个** JSON 对象；失败时也是合法 JSON
（`{"ok":false,"error":"..."}`，退出码 1）。v2.1.0 新增字段：

| 位置 | 字段 | 含义 |
|---|---|---|
| `zram` | `secondary_supported` | 有 `recomp_algorithm` + `recompress`（`CONFIG_ZRAM_MULTI_COMP`） |
| | `secondary_raw` | `recomp_algorithm` 原文，如 `#1: lzo lz4hc [zstd]` |
| | `secondary_active` | 二级槽当前生效的算法（方括号里的名字；没有则为空串） |
| | `secondary_active_prio` | 二级槽当前生效的优先级（0=没有二级槽） |
| | `idle_supported` | 有 `/sys/block/zram0/idle`（`CONFIG_ZRAM_TRACK_ENTRY_ACTIME`） |
| | `daemon_running` | `daemon.pid` 里的进程还活着 |
| `config` | `zram_algo2` / `zram_algo2_prio` | 已保存的二级算法 / 优先级 |
| | `recomp_idle` / `recomp_thresh` / `recomp_interval` | 冷页重压缩参数 |
| | `kernel_id` | 写入配置时的内核标识（`<release>\|<stamp>`） |

真机样例（2026-12-09，小米 15 / `6.6.144-android15-8-4k`；字段有删减，
`backend` / `wsf_*` / `zone` / `meminfo_kb` / `memcomp` 等段落省略，WSF 数值为默认值示意）：

```json
{
  "ok": true,
  "zram": {
    "present": 1,
    "algorithms": ["lzo", "lzo-rle", "lz4", "lz4hc", "lz4kd", "deflate", "zstd"],
    "active": "lz4kd",
    "raw": "lzo lzo-rle lz4 lz4hc [lz4kd] deflate zstd",
    "disksize": 17179869184,
    "initialized": 1,
    "swap_active": 1,
    "secondary_supported": 1,
    "secondary_raw": "#1: lzo lz4hc [zstd]",
    "secondary_active": "zstd",
    "idle_supported": 1,
    "daemon_running": 1
  },
  "zstd": { "present": 1, "level": "3" },
  "config": {
    "enabled": 1,
    "wsf": 150,
    "swappiness_enabled": 1,
    "swappiness": 150,
    "swappiness_lock": 0,
    "zram_algo": "lz4kd",
    "zram_algo2": "zstd",
    "zram_algo2_prio": 1,
    "recomp_idle": 3600,
    "recomp_thresh": 2048,
    "recomp_interval": 1800,
    "kernel_id": "6.6.144-android15-8-4k|#1 SMP PREEMPT Wed Dec 9 05:20:59 UTC 2026",
    "zstd_level": ""
  }
}
```

---

### 3.2 压缩收益与双重压缩统计（v2.1.7）

用户反馈「内核控制面板只能看到主算法的原始数据和压缩后的数据，压缩率/倍率是黑盒；启用
双重压缩后又看不到二压收益」。v2.1.7 只做**可观测性**：不做历史曲线、不做按天汇总
（明确推迟），不改压缩与调度行为。

派生量全部取自**同一时刻的一份 `mm_stat`**（第 1/2/3 列：
`orig_data_size` / `compr_data_size` / `mem_used_total`），不在派生时二次读节点，
因此同一张卡里的比值自洽：

| 字段 | 公式 | 含义 |
|---|---|---|
| `ratio` | `orig_data_size / compr_data_size` | 压缩比（纯算法效果） |
| `mem_ratio` | `orig_data_size / mem_used_total` | 实际倍率（算上索引/元数据的真实内存收益） |
| `overhead_bytes` | `mem_used_total − compr_data_size` | 索引与元数据开销（含 lz4kds 索引、per-slot 结构） |
| `saved_bytes` | `max(0, orig_data_size − mem_used_total)` | 当前实际节省（相对「不压缩」占用的内存） |
| `compr_saved_bytes` | `max(0, orig_data_size − compr_data_size)` | 纯压缩节省（不含索引，仅作对照） |

分母为 0（zram 空或未初始化）时 `ratio` / `mem_ratio` 输出 `null`，其余为 0；WebUI 对
`null` 一律显示 `--`。人类可读格式两端口径一致（`bin/memctl.sh` 的 `bytes_human()` 与
`webroot/index.html` 的 `fmtBytes()`）：

- `< 1 KiB` → 整数 `B`；`< 1 MiB` → 整数 `KiB`；`< 100 MiB` → 整数 `MiB`；
- `≥ 100 MiB` → 两位小数 `GiB`（`0.42 GiB` / `1.24 GiB`）；倍率两位小数（`×2.81`）。

`status.zram.recomp` 对象：

| 字段 | 含义 |
|---|---|
| `secondary` / `prio` | 二级压缩器与优先级（未配置为空串 / 0） |
| `idle` / `thresh` / `interval` | 冷页重压缩参数（秒 / 字节 / 秒） |
| `passes` | 累计**真正执行**的重压缩轮次数 |
| `effective_passes` | 其中 `Δcompr < 0` 且 `Δmem_used` 不上升的轮次。**这是粗筛，不是结论**：pass 结束时 zsmalloc 的新旧 class 页并存，`Δmem_used` 会系统性偏高，所以另有一个 90 s 后的补采值 |
| `settle_passes` | 已完成的补采次数（每次 pass 结束 arm 一次，约 90 s 后采；daemon 重启或长时间挂起会丢弃未采的那次） |
| `settle_saved_mem_bytes` | 补采 `Δmem_used < 0` 的正值累加（与 pass 口径分开累加，不混算） |
| `last_settle_mem_bytes` | 上一次补采的 `Δmem_used`（负 = 补采时看到的净省；`0` 表示尚无补采） |
| `last_settle_after_s` | 该次补采距 pass 结束的秒数 |
| `last_settle_same_pages` | 补采窗口内 `same_pages`（第 6 列）增量 |
| `last_settle_huge_pages` | 补采窗口内 `huge_pages`（第 8 列）增量；负 = huge class 页被回收 |
| `last_settle_huge_compr_bytes` | 补采窗口内 `huge_compressed_size`（第 9 列）增量（带符号） |

`mem_used_total` 的下降分不清「页真的释放了」和「页从 huge class 挪回了普通 class」，
所以补采同时存第 6/8/9 列的增量；arm 时把三个基线写进 `settle_base_same` /
`settle_base_huge` / `settle_base_huge_size`。
| `settle_pending` | `1` = 已 arm、补采尚未执行（面板显示「补采中…」） |
| `effective_saved_compr_bytes` / `effective_saved_mem_bytes` | 有效轮次上 `−Δcompr` / `−Δmem_used` 的正值累加 |
| `last_delta_orig` / `last_delta_compr` / `last_delta_mem` | 上一轮 `mm_stat` 第 1/2/3 列增量，**保留内核原始符号**（负 = 变小） |
| `last_net_bytes` | 等于 `last_delta_mem`：负 = 净省，正 = 净增（含索引与并发分配，可能为正） |
| `last_pass_ago_s` | 距上次 pass 的秒数（从未跑过为 `-1`） |
| `last_asleep_s` / `last_dur_s` / `last_reason` | 该轮跨过的挂起秒数 / 该轮耗时 / 触发原因（`initial` / `deadline` / `deferred` / `resume`） |

持久化文件 `$STATE_DIR/recomp_stats`（**不是** `config.env`；纯计数，一行一个
`key='value'`，先写 `recomp_stats.tmp.<pid>` 再 `mv` 原子替换）：

```
passes='12'
effective_passes='9'
effective_saved_compr_bytes='420000000'
effective_saved_mem_bytes='380000000'
last_pass_bt='41337'
last_asleep_s='0'
last_dur_s='3'
last_reason='deadline'
last_delta_orig='0'
last_delta_compr='-5470876'
last_delta_mem='-5242880'
settle_passes='9'
settle_saved_mem_bytes='410000000'
last_settle_mem_bytes='-62000000'
last_settle_after_s='91'
settle_due_bt='0'
settle_pass_bt='0'
settle_base_mem='0'
```

口径与边界：

- **只累计真正执行了 pass 的轮次**：没有二级压缩器、内核没有 `idle` 节点、daemon 被冻结、
  配置被清空等「跳过」都不加计数。
- **计数跨 daemon 重启单调递增**；`cfg_reset_to_defaults`（换内核重置配置）**不清零**——
  它是设备历史遥测，不是配置项。
- 二压节省 = **daemon 逐轮实测增量累加**：内核不提供按算法分解的压缩计数，所以这个数不能
  与主卡的 `saved_bytes` 直接相加或换算成「二压相对单主算法的比值」；有效轮次累计
  **不含负值轮次与并发增长，不代表当前实际节省**。
- **为什么有补采（v2.1.8）**：pass 结束时的 `mem_used_total` 包含尚未回收的旧 zsmalloc
  class 页（现场实测 `compr −91.7 MB` 而 `mem_used +22.5 MB`，两者并不矛盾）。补采在 pass
  结束 `SETTLE_DELAY_S`（默认 90 s，可用 `MEMCTL_SETTLE_DELAY_S` 覆盖）后读一次
  `mm_stat` 第 3 列，只在 daemon 的 60 s 切片循环里检查是否到期，**不额外 sleep、不推迟
  下一轮 deadline**；到期超过 10 分钟（例如跨了一次长挂起）则丢弃，不把陈旧的采样当成
  90 s 读数。面板把「本轮压缩后 / 当场占用 / 补采」三个数并列，不合并成单一判定。
- 不同时刻读到的比例不可直接比较（zram 内容在变，`mm_stat` 是瞬时快照）。

---

## 4. 配置文件

`/data/adb/mem_control/config.env`，一行一个 `KEY='VALUE'`，**所有值统一带单引号**
（`KERNEL_ID` 里含 `|` 和 `#`，不加引号会被 shell 当成管道和注释）。
脚本用逐键 `sed` 读取、不会 `source` 这个文件：值里的引号、管道、`#` 都不会变成 shell 语法。
默认内容：

```text
ENABLED='0'
WSF='150'
SWAPPINESS_ENABLED='1'
SWAPPINESS='150'
SWAPPINESS_LOCK='0'
ZRAM_ALGO=''
ZRAM_ALGO2=''
ZRAM_ALGO2_PRIO='1'
ZSTD_LEVEL=''
RECOMP_IDLE='3600'
RECOMP_THRESH='2048'
RECOMP_INTERVAL='1800'
KERNEL_ID=''
```

| 键 | 默认 | 取值 | 含义 |
|---|---|---|---|
| `ENABLED` | `0` | `0` / `1` | 只有 WSF/swappiness 锁看它：`1`=开机重新加锁，`0`=不加锁（取消固定后的值）。压缩器/等级的恢复与它无关。 |
| `WSF` | `150` | 10–500 | 目标 `vm.watermark_scale_factor` |
| `SWAPPINESS_ENABLED` | `1` | `0` / `1` | 是否同时调 swappiness |
| `SWAPPINESS` | `150` | 0–200 | 目标 swappiness |
| `SWAPPINESS_LOCK` | `0` | `0` / `1` | 是否 bind-mount 锁定 swappiness（内核侧锁时不看这个） |
| `ZRAM_ALGO` | 空 | 内核列出的算法名 | 主压缩器；空=保持内核默认 |
| `ZRAM_ALGO2` | 空 | 内核列出的算法名 | 二级压缩器；空=关闭（单压缩器） |
| `ZRAM_ALGO2_PRIO` | `1` | 1–3 | 二级优先级（数字越小越优先） |
| `ZSTD_LEVEL` | 空 | `-2` / `-1` / 1..19 | zstd 等级；空=保持内核默认 |
| `RECOMP_IDLE` | `3600` | ≥60 | 多久没访问算冷页（秒） |
| `RECOMP_THRESH` | `2048` | ≥0 | 重压后仍大于该字节数的页保留在二级压缩器 |
| `RECOMP_INTERVAL` | `1800` | ≥60 | daemon 周期（秒） |
| `KERNEL_ID` | 空 | `<release>\|<stamp>` | 写配置时的内核标识；**不要手改** |

手工改这个文件同样有效（`early-boot`、`boot`、daemon 每轮都会重新读取），
但**不要手改 `KERNEL_ID`**：它和当前内核不一致会被当成“换了内核”，
下次开机会把整份配置重置为默认（见第 5 节）。`cfg-set` 只写配置、把值持久化，
**不会**动 `ENABLED`（只有 `apply` 会把 `ENABLED` 置 `1`）。写入前会做范围校验：
`recomp_idle` / `recomp_interval` 必须 60..86400、`recomp_thresh` 0..1073741824、
`zram_algo2_prio` 1..3、`zstd_level` 只能 -2/-1/1..19、算法名只能是内核列出的名字，
越界或非法直接报错、不落盘。

反过来，手改出的坏值也不会让脚本崩：`load_cfg` 逐键校验，非法值会记
`config: invalid <KEY>=... keeping <默认值>` 并回落到默认值（v2.1.5 起）。

同一个目录里还有一个**不属于配置**的持久文件 `recomp_stats`（v2.1.7 起）：
daemon 每跑完一轮重压缩就更新它（累计轮次、有效轮次、累计节省、上轮增量），
`status` 读它填 `zram.recomp`。语义与字段见 §3.2；它由脚本用临时文件 + `mv` 原子写，
换内核重置配置时**不清零**（历史遥测），手动删掉只会让面板回到 `--`。

---

## 5. 开机行为

没有「开机自动应用」开关：存过的配置开机就会恢复。`ENABLED=1` 只决定 WSF/swappiness
的锁是否在开机时重新加上；压缩器、冷页参数与 zstd 等级只看对应键是否非空。

一次开机按顺序走三段：

1. `post-fs-data.sh` → `memctl.sh early-boot`（同步，必须短）；
2. `service.sh` → `memctl.sh boot`（后台）；
3. `boot` 末尾按需拉起 `memctl.sh daemon`（后台常驻）。

### 阶段 1：`early-boot`（post-fs-data）

1. 读配置；
2. **内核变动检查**（见下面「内核变动重置」）；
3. `/sys/block/zram0` 不存在 → 退出；
4. `ZRAM_ALGO`、`ZRAM_ALGO2` 都为空 → `early-boot: no zram compressor configured`，退出；
5. 配了二级但内核没有 `CONFIG_ZRAM_MULTI_COMP` → 记日志
   `early-boot: ... has no CONFIG_ZRAM_MULTI_COMP, applying the primary only`，
   只应用主压缩器（不再整体退出：主压缩器仍然可以生效）；
6. 比较 `comp_algorithm` 的 active 与 `ZRAM_ALGO`、`recomp_algorithm` 的 active 与
   `ZRAM_ALGO2`（有二级时还要比二级优先级与 `ZRAM_ALGO2_PRIO`）；
7. 都一致 → `early-boot: zram already matches the configuration`，退出；
8. 不一致时看 `uptime`：超过 **240 秒** → 记
   `early-boot: too late to rebuild zram (uptime Ns), keeping the current compressors`，
   退出（不冒丢 swap 的风险）；
9. 调 `zram_rebuild <主> <二级> <优先级>`：swapoff → reset → 写主 → 写二级 →
   恢复 disksize → `mkswap` → `swapon`（完整顺序见 2.2），
   日志 `zram: rebuilt (primary=… secondary=…)`；
10. 任何失败只记日志（`early-boot: <LAST_ERROR>`），不会阻塞开机。

阶段 1 是**唯一会为了“应用配置”而重建 zram 的地方**：二级压缩器只能在 zram 为空时注册，
而这是开机时唯一确定“设备还空着”的时间窗，所以重建限定在 uptime ≤240s。

### 阶段 2：`boot`（service）

1. 读配置；同样先做内核变动检查；
2. `ENABLED=1` 时等 `sys.boot_completed == 1`（最多 120×2s），再固定等 8 秒
   （避开厂商 init 脚本改写这些 knob），重新读配置后 `apply_lock`；
3. `ZSTD_LEVEL` 非空、内核有该参数 → 恢复 zstd 等级；
4. 再试一次主压缩器（`boot_zram_algo`）：设备已初始化就放弃，
   只记 `boot: zram is already initialized with <当前算法>, keeping it`；
5. `ZRAM_ALGO2` 非空、内核有 `idle` 节点 → `start_daemon`：先停旧 daemon、删旧 pid 文件、
   spawn，再轮询新 `daemon.pid` 最多 10 秒；超时停掉这次尝试并记
   `boot: the daemon did not start`；
6. 记 `boot: done`，退出 0。

阶段 2 不会 reset zram，也不会 swapoff —— 它只在设备还空着时补写主压缩器。

### 阶段 3：daemon

见 2.3。只在“配了二级 + 内核支持 idle 节点”时存在；`zram-reset` 或配置变化后自行退出
（`unlock` 不影响它）。

### 内核变动重置（`KERNEL_ID`）

`kernel_id()` 从 `/proc/version` 取 release 和 build stamp，格式 `<release>|<stamp>`，例如：

```text
6.6.144-android15-8-4k|#1 SMP PREEMPT Wed Dec 9 05:20:59 UTC 2026
```

用 `/proc/version` 而不是 `uname -r`：后者可能被 SuSFS 之类的模块 spoof，
改一个字符串不该被当成“换了内核”。

`early-boot` 和 `boot` 都会检查：

| `config.env` 里的 `KERNEL_ID` | 与当前内核 | 行为 |
|---|---|---|
| 空（首次运行 / 刚安装） | — | 只写入当前值，其他配置不动 |
| 一致 | 一致 | 什么都不做 |
| 非空 | 不一致 | `cfg_reset_to_defaults <旧值>`：`ENABLED=0`、所有键回默认、写入新 `KERNEL_ID`、记日志 `config: the kernel changed (旧 -> 新), settings reset to the defaults` |

理由：换了 boot 镜像就是换了内核，新内核可能少一个压缩器、改 sysfs 节点路径或收紧某个限制，
旧配置里的选择不可信，带着它开机可能写出无效值。所以第一次进新内核一律回到默认
（`ENABLED=0`，什么都不应用），由用户在新内核上重新点一次；之后的重启才恢复。
重置后 `ENABLED=0`、压缩器与等级也清空，所以 `early-boot` 不会重建 zram、`boot`
不会加锁也不会拉起 daemon。

### 「取消固定」

`unlock [restore]`（`restore` 默认 70，只接受 10–500）解除 bind mount / 内核侧锁，
把 WSF 写回 `restore`、`SWAPPINESS_LOCK=0`，然后 `ENABLED=0` 并存盘。

它**不碰**压缩器、冷页参数、zstd 等级，也**不停** daemon：这些属于 zram 卡的设置，
要用「清除压缩器设置」（`zram-reset`）才会清掉。

重启后：不恢复 WSF/swappiness；压缩器与等级照常按保存的配置恢复，daemon 照常启动。

---

## 5.1 v2.0.3 / v2.1.0 修掉的真机问题

### v2.0.3（`10.3.0.109:44807`，6.6.144-android15-8-4k）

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

### v2.1.0（2026-12-09，小米 15 / 6.6.144-android15-8-4k，zram MULTI_COMP+ACTIME 分支内核）

| 现象 | 根因 | 修法 |
|---|---|---|
| 存过一次配置后，所有命令都报 shell 语法错误，配置整份读不出来 | `KERNEL_ID` 的值形如 `6.6.144-…\|#1 SMP …`，`save_cfg` 原样写出后，`load_cfg` 用 `source`/`.` 读回时 `\|` 被当成管道、`#` 之后被当注释 | `save_cfg` 所有值统一加单引号写出；`load_cfg` 改成逐键 `sed -n "s/^KEY=//p"` 读取并剥掉首尾单引号，**不再 source 配置文件** |
| 值里带引号/管道就把整份配置带坏（同一根因的另一面） | 同上：配置文件被当 shell 脚本执行 | 同上，`load_cfg` 只做文本解析，值不再参与语法 |
| `unlock` 后 daemon 还活着，过一会儿又重压一遍 | daemon 大多时间睡在 `sleep RECOMP_INTERVAL` 里，SIGTERM 不一定立刻生效；旧逻辑发完 SIGTERM 就删 pid 文件返回 | `stop_daemon` 发 SIGTERM 后最多等 5 秒，仍在就 `kill -9` 兜底 |
| 刷了新内核后旧配置把开机搞坏（压缩器不存在、节点改名、限制变化） | 配置跨内核沿用，模块按旧内核的能力假设执行 | 新增 `KERNEL_ID`（取自 `/proc/version`，不是可能被 SuSFS spoof 的 `uname -r`）；与当前内核不一致时 `cfg_reset_to_defaults`：`ENABLED=0`、所有键回默认、写新 ID、写日志 |

### v2.1.1（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

| 现象 | 根因 | 修法 |
|---|---|---|
| 没改过设置，顶部却一直提示「已保存的压缩器组合与内核当前生效值不一致」 | 解锁后 `ZRAM_ALGO2` 为空，而内核当前二级仍是 `zstd`，UI 用 `(cfgSecondary \|\| "") !== secActive` 比较，空值永远判成不一致 | 只有存过主压缩器时才比较二级；空值表示「没要二级」，不算待应用 |
| 点过「取消固定」后冷页 daemon 变成未运行 | `unlock` 清空 `ZRAM_ALGO`/`ZRAM_ALGO2`/`ZSTD_LEVEL` 并 `stop_daemon`，而 daemon 又依赖 `ENABLED=1` | 两类设置解耦：`unlock` 只解除 WSF/swappiness 锁；压缩器/等级由新的 `zram-reset` 清除；daemon 只看二级压缩器是否配置 |
| 装好模块什么都没做，开机 WSF 就被固定成 150 | 默认配置 `ENABLED=1` | 默认 `ENABLED=0`，用户点「应用并固定」才置 1 |

### v2.1.5（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

本轮按 `artifacts/recon/memctl-logic-audit.md` 的审计结果修 `bin/memctl.sh` 的逻辑缺陷
（1×P0 + 4×P1 + 关键 P2），不改任何语义：`ENABLED` 仍只表示「开机是否加 WSF/swappiness 锁」，
`unlock` 仍只解 WSF/swp、保留 zram 与 daemon，`zram-reset` 仍是破坏性的。

| 现象 | 根因 | 修法 |
|---|---|---|
| 「切换并重置」失败后 swap 一直关着、disksize 停在 0，只能重启 | `cmd_zram_apply` 自己复制了一遍 reset 流程，写新压缩器失败或回读不符时直接 `exit`，不恢复 disksize、不 `mkswap`/`swapon`、不调用 `zram_recover` | 改为一律复用 `zram_rebuild`（它自带完整失败恢复：恢复旧主/二级压缩器与优先级、disksize、`mkswap`+`swapon`），失败时保留用户 wish 并提示「必要时重启」，不再静默丢 swap |
| `start_daemon` 的 stop+spawn 非原子：连点两次或 boot 与 WebUI 同时触发时会出现两个 daemon，或进程在跑却没有 pid 文件 | 父进程 `stop_daemon` 后直接 spawn、立刻写 pid，谁赢谁写 | spawn 后由 daemon 自己原子写 `daemon.pid`，父进程只轮询等新 pid 文件（≤10s，超时停掉这次尝试）；daemon 启动时发现别的活 daemon 就拒绝起第二个；退出时只删属于自己的 pid 文件 |
| 两个 WebUI 操作（或 WebUI 与开机路径）交错，把 zram 弄成「swap 关着、压缩器和配置对不上」 | 没有任何互斥，`swapoff → reset → 写压缩器 → swapon` 序列可被穿插 | 新增 `/data/adb/mem_control/lock` 目录锁：`mkdir` 原子抢占、owner 写 pid+boot_id、`trap` 释放、过期判断 + 最多 3 次重试防死锁；所有会动 zram 或写配置的命令都走它，`status`/daemon 循环不持锁（可重入，`boot` 内部再调 `cfg-set` 不会自锁） |
| 切压缩器成功后 `ENABLED` 被写成 1，用户没点「应用并固定」却开始锁 WSF/swappiness | `cmd_zram_apply` 顺手写了 `ENABLED=1` | 切压缩器不再动 `ENABLED`（全脚本只剩 `cmd_apply` 会置 1） |
| `config.env` 写到一半断电/被杀会留下半份配置；手改出的坏值（如 `RECOMP_INTERVAL=abc`）让 daemon 行为异常 | `save_cfg` 直接逐行覆盖原文件；`load_cfg` 不校验 | `save_cfg` 先写 `config.env.tmp.$$` 再 `mv`，失败返回非 0 并让调用方报错；`load_cfg` 逐键校验（bool、范围、算法名、zstd 等级），坏值记 `config: invalid ...` 并回落默认值，旧配置缺新键也能正常启动 |
| 「清除压缩器设置」不清二级优先级，daemon 与配置不一致；`early-boot` 在二级不支持时整体放弃，主压缩器也没应用 | `cmd_zram_reset` 漏清 `ZRAM_ALGO2_PRIO`；`cmd_early_boot` 判断到二级不支持就退出 | 重置同时把 `ZRAM_ALGO2_PRIO` 归 1 并确保 daemon 停掉；`early-boot` 二级不支持时只应用主压缩器并记日志 |
| WebUI 里 swappiness 设成 0 会被当成 150；「取消固定」后滑块不回位；二级优先级改了却没提示「待应用」 | `Number(x) \|\| 150` 把合法的 0 当假值；`doUnlock` 用 `render(data,false)`；pending 判断用 `cfgPrimary` 短路且不比优先级 | 新增 `finiteOr()` 只把非有限值当缺省；解锁后 `render(data,true)` 同步滑块；pending 比较二级优先级且不再被空 `cfgPrimary` 短路 |
| 卸载模块后冷页 daemon 还在跑 | `uninstall.sh` 只 `unlock` 不停 daemon | 卸载时先 `memctl.sh stop` |

### v2.1.4（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

| 现象 | 根因 | 修法 |
|---|---|---|
| 「清除压缩器设置」不清 zstd 等级，卡片里还是旧值 | `cmd_zram_reset` 只清了保存键，没有写 `/sys/module/zstd/parameters/comp_level` | 重置时若 zstd 存在就写回默认 3 |
| 「取消固定」后 swappiness 停在 150 这类提高值 | `unlock_lock` 只恢复 WSF，swappiness 只解绑不写回 | 恢复 `SWAPPINESS_DEFAULT=100`（内核/Android 默认），config 同步写 100 |
| 「清除压缩器设置」按钮混在应用按钮旁边 | 破坏性操作与常规操作同排，误触代价大 | 移到卡片最底部，`btn-danger` 红色、整行宽，并加说明框 |

### v2.1.2（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

| 现象 | 根因 | 修法 |
|---|---|---|
| 「清除压缩器设置」后再把二级压缩器切回 zstd，daemon 一直显示未运行 | daemon 只在 `boot` 末尾启动；`zram-config` 只会 `stop_daemon`，运行时改压缩器后没人再把它拉起来 | 抽出 `start_daemon()`（无二级或内核无 idle 节点就只停不启），`zram-config` 改完配置立即调用；`boot` 共用同一段逻辑 |

---

### v2.1.6（2026-12-11，小米 15 / 6.6.144-android15-8-4k）

两次真机取证后的修复。最终结论：**主因是 MIUI 的 cgroup v2 freezer 冻结了 daemon 所在的
`apps/uid_<uid>` 祖先组**（从 WebUI 启动会继承 manager 的组），次因是 suspend +
CLOCK_MONOTONIC 计时。逐字证据、判别表与分层设计见
`docs/MEMCONTROL-DAEMON-DURABILITY.md`。

| 现象 | 根因 | 修法 |
|---|---|---|
| daemon 进程在、按周期不跑；`ps STAT=S`，叶子 `cgroup.freeze=0` | MIUI 冻结祖先组 `apps/uid_10136`；只看叶子误判健康 | 启动/每个 pass 前写 `cgroup.procs` 迁回 root（写即解冻）；status 与 watchdog 走祖先链判断并报告 `frozen_at` |
| 被冻后无法自救 | 被冻进程不运行 | busybox crond 每 5 分钟 `watchdog`：迁回 + `kick`；`service.sh` 注册，失败退化为 300 秒循环 |
| pass 计数不可靠 | `mm_stat` 第 7 列是 `pages_compacted`（compaction） | 用第 1/2/3 列增量 + `daemon.lastpass`；面板显示「上次压缩 N 分钟前」 |
| 息屏/挂起期间错过周期 | `sleep` 走 CLOCK_MONOTONIC，挂起时间不计；旧逻辑息屏不跑 | boottime 截止 + 60 秒分片；到期即跑（不再等亮屏）；resume 后补跑一次并重同步 |
| pass 撞 suspend 导致 `failed_freeze` 增长 | pass 是同步 sysfs 写、任务不可冻结 | 记录 pass 前后 `failed_freeze` 增量与 asleep，不拦 pass；是否要内核侧 wakeup source 进 TODO |
| daemon 失联无人知晓 | 无跨进程记账 | `daemon.heartbeat`（含上次 pass 证据）+ `kick`（post-fs-data/service/WebUI 节流）+ 3 次/10 分钟失败 → `daemon.degraded` |

### v2.1.7（2026-12-11，小米 15 / 6.6.144-android15-8-4k）

用户反馈「内核控制面板只能看到主算法的原始数据和压缩后的数据，能不能把压缩率或倍率展示出来；
启用双重压缩后要能看到二压的数据，否则就是黑盒」。这一版只做**可观测性**与两个日志口径
修正，不改压缩/调度行为；历史曲线与按天汇总明确推迟。

| 现象 | 根因 | 修法 |
|---|---|---|
| 主 zram 卡只有原始/压缩两个数，没有倍率 | 面板未派生，用户只能自己心算 | `status` 从同一份 `mm_stat` 派生 `ratio`/`mem_ratio`/`overhead_bytes`/`saved_bytes`/`compr_saved_bytes`；WebUI 新增「压缩收益」卡（§3.2） |
| 启用双重压缩后看不到二压收益 | 内核不提供按算法分解的压缩计数，面板也没展示 | daemon 每轮把 `mm_stat` 增量写进 `recomp_stats`（原子写、跨重启单调）；`status.zram.recomp` 暴露轮次/有效轮次/增量/上次时间；WebUI 新增「双重压缩统计」块，只有配置了二级压缩器才显示 |
| 健康的 daemon 日志出现 `cgroup=/(warn)` | `daemon_isolate` 的 `case` 把 `no change` 落进 `*)` 分支 | `no change` → `cgroup=/(already)`；`(warn)` 只留给真正的迁移失败。固定行保持逐字不变 |
| watchdog 从 `apps/uid_99999` 迁回，日志却写 `from /` | sh 没有 `local`，helper 复用的全局 `_cg` 覆盖了调用者的快照 | helper 改用独立变量名（`_dci_cg`/`_dcmr_pid`/`_dcf_*`/`_dct_f`）；watchdog 迁移前快照 `_cg_before`，日志与 JSON 给 `from` 与 `now` |

自测扩展（`scripts/mem_control_selftest.sh`）：压缩比数学（含 0 分母）、`recomp_stats`
累计/跳过/跨重启/原子写、`zram.recomp` schema 与旧键名缺席、`bytes_human` 三段边界、
`(already)` vs `(warn)` 标签、WebUI 无头渲染（`scripts/mem_control_ui_test.js`，
真机 fixture + 空 status，无 NaN/undefined）。

### v2.1.8（2026-12-11，小米 15 / 6.6.144-android15-8-4k）

鲸宝指出 `effective_passes` 是**粗筛**：pass 结束时的 `mem_used_total` 含尚未回收的旧
zsmalloc class 页（实测 `compr −91.7 MB` 而 `mem_used +22.5 MB`，两者不矛盾），当场采样
会系统性低估重压收益。这一版只补观测，不改压缩/调度行为：

| 改动 | 说明 |
|---|---|
| pass 后补采 | pass 结束记 `settle_due_bt = pass_bt + SETTLE_DELAY_S`（默认 90 s）与 `settle_base_mem`；daemon 的 60 s 切片里检查到期后读一次 `mm_stat` 第 3 列，**不 sleep、不推迟下一轮 deadline**；到期逾 10 分钟（跨长挂起）则丢弃 |
| 新计数 | `settle_passes`、`settle_saved_mem_bytes`、`last_settle_mem_bytes`、`last_settle_after_s`、`settle_pending`；与 pass 口径分开累加，不混算 |
| 面板 | 「有效轮次」改标 `有效轮次 · 粗筛`；新增一行「90 s 后实际占用 + 补采时间」，与「本轮压缩后 / 当场占用」并列，不合并成单一判定 |
| huge/same 增量 | 补采取 `mem_stat` 第 6/8/9 列（`same_pages` / `huge_pages` / `huge_compressed_size`）增量，区分「真的释放」与「从 huge class 挪回普通 class」 |
| 测试 | selftest 新增 arm→settle→清 pending 全流程（`MEMCTL_SETTLE_DELAY_S=1`）与三列增量断言；UI 测试新增补采完成/进行中/字段缺席三态 |

## 6. 静态验证（已完成）

| 检查项 | 方法 | 结果 |
|---|---|---|
| Shell 语法 | `sh -n`：`bin/memctl.sh`、`post-fs-data.sh`、`service.sh`、`customize.sh`、`uninstall.sh` | ✅ 全部通过（退出码 0，2026-12-09 复核） |
| 构建脚本语法 | `bash -n scripts/90_build_mem_control_module.sh` | ✅ 通过；脚本内 `out=` 已指向 `artifacts/mem_control-v2.1.5.zip` |
| 配置键闭环 | `save_cfg` 写出的 13 个键、`load_cfg` 读取的 13 个键、`customize.sh` 的默认配置三处逐键比对 | ✅ 完全一致（`ENABLED`/`WSF`/`SWAPPINESS*`/`ZRAM_ALGO*`/`ZSTD_LEVEL`/`RECOMP_*`/`KERNEL_ID`） |
| POSIX 兼容性 | 人工审查：只用 `sh` 内建 + toybox/busybox（`sed/awk/grep/tr/cut/cat/mkdir/mv/cp/chmod/nsenter/mount/umount/swapoff/swapon/mkswap/nohup`），无 `local`/`[[ ]]`/数组/进程替换 | ✅ |
| JSON 输出 | 逐条检查 `status` 模板里的每个变量在 heredoc 之前都有兜底默认值；v2.1.0 新增字段沿用同一模式 | ✅ 手工核对（本次未在真机上重跑 `JSON.parse`） |
| 打包 | `scripts/90_build_mem_control_module.sh` | ✅ v2.1.5 已重新打包（`artifacts/mem_control-v2.1.5.zip`，LF 换行、条目数校验通过） |
| 离线自测 | `sh scripts/mem_control_selftest.sh`（临时 `MEMCTL_STATE_DIR`，不连设备、不用 adb） | ✅ `selftest: 24 passed, 0 failed`：status 合法 JSON、坏配置回落默认、`cfg-set` 范围夹取、非法算法/优先级/zstd 等级拒绝、死锁残留接管、活锁拒绝、`zram-apply` 参数校验、无 `config.env.tmp.*` 残留 |
| 锁与原子写 | 人工审查 + 自测里并发占锁用例 | ✅ 所有写 zram/写配置的命令先在 dispatch 层 `lock_acquire`；`save_cfg`/`daemon.pid` 都是临时文件 + `mv`，失败返回非 0 |
| 压缩比派生（v2.1.7） | 假 zram 节点 `11431452672 4069749205 4409094144` + `status`，`PY` 断言五个派生量；再来一组 `1000000 0 0` 断言 0 分母 | ✅ ratio 2.81 / mem_ratio 2.59 / overhead 339344939 / saved 7022358528 / compr_saved 7361703467；0 分母时 ratio/mem_ratio 为 `null`、saved 为 0 |
| 二压计数（v2.1.7） | 假 zram + `MEMCTL_FAKE_RECOMP_HOOK` 让两轮 pass 产生固定增量；跳过、daemon 重启续计、原子写、`zram.recomp` schema | ✅ 见 §3.2；`last_net_bytes = last_delta_mem`，旧键名（`saved_*_bytes`/`last_net_compr_bytes`）已不存在 |
| 字节格式（v2.1.7） | `fmt-bytes` 命令跑 0/1023/1024/1 MiB/100 MiB/1 GiB/5470876 | ✅ `0 B`/`1023 B`/`1 KiB`/`1 MiB`/`0.10 GiB`/`1.00 GiB`/`5 MiB` |
| WebUI 无头渲染（v2.1.7） | `node scripts/mem_control_ui_test.js`（DOM stub）跑真机 fixture 与空 `{}`；`node --check` 提取的 `<script>` | ✅ 全部断言通过，无 `NaN`/`undefined`；fixture 显示 2.81×/2.59×，无二级时二压块隐藏 |

---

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
adb push artifacts/mem_control-v2.1.0.zip /sdcard/Download/
# 安装后确认模块目录与配置
ls -l /data/adb/modules/mem_control/bin/memctl.sh
cat /data/adb/mem_control/config.env
```

期望：模块目录存在且 `memctl.sh` 可执行；`config.env` 存在，包含 13 个键（全部带单引号），
`ZRAM_ALGO` / `ZRAM_ALGO2` / `ZSTD_LEVEL` / `KERNEL_ID` 为空。

```bash
# 脚本能跑通并输出合法 JSON
sh $CTL status
```

期望：输出一段以 `{` 开头、`"ok": true` 的 JSON，且能被解析：

```bash
sh $CTL status | python3 -m json.tool | head -40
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

### 7.3 zram 压缩器（主 + 二级）生效

```bash
# 1) 看内核实际支持哪些算法、当前主/二级是哪个
cat /sys/block/zram0/comp_algorithm
cat /sys/block/zram0/recomp_algorithm      # 没有这个节点 = 内核无 MULTI_COMP
cat /sys/block/zram0/idle                  # 没有这个节点 = 无 ACTIME，daemon 不会跑
sh $CTL status
```

期望：`comp_algorithm` 里方括号包住的是主压缩器；`recomp_algorithm` 每行形如
`#1: lzo lz4hc [zstd]`；`status` 的 `zram.algorithms` / `zram.active` /
`zram.secondary_active` 与之一致。

```bash
# 2) 未初始化时直接应用（不 reset）
sh $CTL zram-config lz4kd zstd 1 0
cat /sys/block/zram0/comp_algorithm
cat /sys/block/zram0/recomp_algorithm
```

期望（`disksize == 0`）：两个节点都被写入，方括号分别落到 `lz4kd` / `zstd`。

```bash
# 3) 已初始化时 reset=0 必须被拒绝
sh $CTL zram-config lz4kd zstd 1 0
```

期望：`"ok": false`，错误信息为
`zram is initialized (disksize>0): switching needs a reset that drops the current swap content`，
内核里主/二级都不变。

```bash
# 4) 切换并重置（WebUI 里点“切换并重置”并确认，或直接跑脚本）
sh $CTL zram-config lz4kd zstd 1 1
cat /sys/block/zram0/comp_algorithm
cat /sys/block/zram0/recomp_algorithm
cat /sys/block/zram0/disksize
cat /proc/swaps
```

期望：

- `comp_algorithm` 的方括号变成 `lz4kd`；
- `recomp_algorithm` 的方括号变成 `zstd`；
- `disksize` 恢复成重置前的值（不是 0）；
- `/proc/swaps` 里 zram 仍然是启用状态（模块重建后自动 `mkswap` + `swapon` 回去）；
- `mem_control.log` 里出现 `zram: rebuilt (primary=lz4kd secondary=zstd)`。

```bash
# 5) 确认 zram 仍然工作
sh $CTL status
cat /sys/block/zram0/mm_stat
```

期望：`zram.disksize` 非 0、`zram.swap_active` 为 1。

### 7.4 冷页重压缩 daemon

```bash
# 1) 配置了二级 + 内核支持 idle 时，boot 之后应该有 daemon
sh $CTL status
cat /data/adb/mem_control/daemon.pid
ps -A | grep memctl
```

期望：`zram.daemon_running = 1`，pid 文件存在且对应进程是 `sh …/memctl.sh daemon`。

```bash
# 2) 看它写进内核的参数
cat /sys/block/zram0/idle
cat /sys/block/zram0/recompress
tail -n 10 /data/adb/mem_control/mem_control.log
```

期望：`idle` 等于 `RECOMP_IDLE`；日志里出现
`daemon: started (pid …, idle=3600s threshold=2048B interval=1800s)`，
每隔 `RECOMP_INTERVAL` 出现一条 `daemon: recompression pass done`。

```bash
# 3) 取消固定后 daemon 必须停掉
sh $CTL unlock 70
sh $CTL status
ls -l /data/adb/mem_control/daemon.pid
```

期望：`zram.daemon_running = 0`，pid 文件被删除，`ps` 里没有 `memctl.sh daemon`。

### 7.5 zstd 等级写入生效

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

### 7.6 持久化与开机恢复

```bash
# 1) 在 WebUI 里应用一套压缩器 + 冷页参数，检查配置被保存
cat /data/adb/mem_control/config.env
sh $CTL status
```

期望：`ENABLED='1'`，`ZRAM_ALGO` / `ZRAM_ALGO2` / `RECOMP_*` 与所选一致 ——
没有单独的“开机恢复”键，保存即持久化。

```bash
# 2) 重启后确认被恢复
getprop sys.boot_completed
cat /sys/block/zram0/comp_algorithm
cat /sys/block/zram0/recomp_algorithm
cat /sys/block/zram0/disksize
cat /sys/block/zram0/recompress
cat /sys/module/zstd/parameters/comp_level
sh $CTL status
```

期望：主/二级压缩器、disksize、swap、zstd 等级都与配置一致，`daemon_running = 1`。

```bash
# 3) 确认开机只在必要时重建 zram
grep -E "zram: (reset done|rebuilt)" /data/adb/mem_control/mem_control.log
```

期望：重启前配置的压缩器与内核当前值**不同**时，`early-boot` 会重建一次：
日志里有 `zram: reset done` 紧跟 `zram: rebuilt (primary=… secondary=…)`，
且 uptime 很小（如 `[24s]`）；压缩器本来就一致时两行都不应出现。

```bash
# 4) 改内核后的第一次开机应该什么都不恢复
#    （刷入新 boot 镜像后重启）
cat /data/adb/mem_control/config.env
sh $CTL status
```

期望：`ENABLED='0'`、压缩器/等级被清空、`KERNEL_ID` 是当前内核；
日志里有一条 `config: the kernel changed (旧 -> 新), settings reset to the defaults`；
没有 daemon，也没有二级压缩器。

### 7.7 v2.1.0 已实测（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

测试内核是带 `MULTI_COMP` + `ACTIME` 的 zram 分支内核（`6.6.144-android15-8-4k`）。

**配置主 `lz4kd` + 二级 `zstd` 后重启**：

- `/sys/block/zram0/comp_algorithm` 里方括号落在 `lz4kd`（`... [lz4kd] ...`）；
- `/sys/block/zram0/recomp_algorithm` 为 `#1: … [zstd]`；
- `disksize` 保留 `17179869184`，swap 重新启用；
- 日志：`[24s] zram: rebuilt (primary=lz4kd secondary=zstd)`；
- 日志：`daemon: started (pid 9417, idle=3600s threshold=2048B interval=1800s)`；
- `config.env` 里 `KERNEL_ID='6.6.144-android15-8-4k|#1 SMP PREEMPT Wed Dec 9 05:20:59 UTC 2026'`。

**`unlock 70` 后重启**：

- `config.env` 里 `ENABLED='0'`，`ZRAM_ALGO` / `ZRAM_ALGO2` / `ZSTD_LEVEL` 清空；
- `/proc/sys/vm/watermark_scale_factor` 为 `70`；
- `/proc/sys/vm/swappiness` 为 `100`（系统默认）；
- 没有 `memctl.sh daemon` 进程，`daemon.pid` 不存在；
- `recomp_algorithm` 没有二级压缩器（`secondary_active` 为空）。

**未实测**：

- WebUI 新版 zram / 冷页卡片的端到端点击（`webroot/index.html` 正在重写）；
- 安装包 `artifacts/mem_control-v2.1.0.zip` 尚未重新打包；
- 除上述内核外的其它底座（尤其没有 `MULTI_COMP` / `ACTIME` 的内核）只做了降级路径的静态核对。

### 7.8 v2.1.1 已实测（2026-12-09，小米 15 / 6.6.144-android15-8-4k）

**默认配置（`ENABLED='0'`）安装后重启**：

- `watermark_scale_factor` 保持系统值（`70`），没有 bind mount，`wsf_locked=0`；
- 没做任何操作时顶部没有「待应用」提示条。

**配置主 `lz4kd` + 二级 `zstd` 后点「取消固定」**：

- `config.env` 里 `ENABLED='0'`、`WSF='70'`、`SWAPPINESS_LOCK='0'`；
- `ZRAM_ALGO='lz4kd'`、`ZRAM_ALGO2='zstd'`、`RECOMP_*` 原样保留；
- `memctl.sh daemon` 仍在运行（`daemon_running=1`），`recomp_algorithm` 仍有 `[zstd]`；
- WebUI 不再提示“不一致”（保存值与当前生效值一致）。

**点「清除压缩器设置」后**：

- `ZRAM_ALGO` / `ZRAM_ALGO2` / `ZSTD_LEVEL` 清空、`daemon` 停止、`daemon.pid` 删除；
- WSF/swappiness 的固定状态不变；
- 重启后 zram 回到内核默认压缩器，不再有二级压缩器。

### 7.9 卸载

```bash
# 卸载模块后
cat /proc/sys/vm/watermark_scale_factor
mount | grep -E 'watermark_scale_factor|swappiness'
ps -A | grep memctl
```

期望：`mount` 里不再有盖帽挂载；sysctl 读回系统默认值；没有残留的 daemon 进程。

---

## 8. 已知限制

- **WSF 锁**：内核侧锁目前只在 `feat/wsf-silent-lock` 分支上，`main` 没有。模块在两种情况下
  都能工作，但用 `mount --bind` 兜底时读回的值是 sink 值而不是内核真值。
- **换压缩器必须重建**，重建会丢 swap 内容并短暂把换出的页面搬回内存；运行中的 zram 不能直接换。
- **二级压缩器只能在 zram 为空时注册**：自动配置只可能发生在开机早期（uptime ≤240s）。
  错过这个窗口（例如系统很慢、模块加载晚）就只能等下次重启，或在 WebUI 里点「切换并重置」
  手动重建。状态面板会一直显示待生效提示条。
- **冷页重压缩依赖内核**：需要 `CONFIG_ZRAM_MULTI_COMP`（二级槽）与
  `CONFIG_ZRAM_TRACK_ENTRY_ACTIME`（`idle` 节点）。目前只在
  `6.6.144-android15-8-4k` 的 zram MULTI_COMP+ACTIME 分支内核上实测过，别家底座未验证。
- **换内核会重置配置**（设计取舍）：`KERNEL_ID` 变化时所有键回默认、`ENABLED=0`，
  用户需要在新内核上重新点一次。这是为了避免拿旧内核的配置去写新内核。
- **zstd 等级只影响 zstd 压缩路径**，而且是全局模块参数，对所有用户态的 zstd 调用都生效；
  二级压缩器不是 zstd 时它不参与冷页重压缩。
- 模块不接管厂商的 zram 初始化：如果厂商脚本在 `early-boot` 之前就把 zram 初始化好了，
  且压缩器与配置不一致，模块会放弃自动重建，需要用户手工「切换并重置」。
- daemon 只按周期写 `idle` / `recompress` 参数，不修复 zram、不监控 swap 用量。
- **daemon 与 freezer/suspend**：主因是 MIUI cgroup v2 freezer（祖先组），v2.1.6 靠
  "自迁 root cgroup + 5 分钟 watchdog"兜底，恢复延迟最坏约 5 分钟；若 SELinux 不允许
  `u:r:ksu:s0` 写 `/sys/fs/cgroup/cgroup.procs`，迁回会失败（日志 WARN），只能等 watchdog
  重启（新进程仍可能继承原组）。次因 suspend：pass 是同步 sysfs 写且不可冻结，撞上 freeze
  阶段会中止本次挂起；`suspend_stats.failed_freeze` 与 pass 行是观测点，需要内核侧
  wakeup source / PM notifier 才能根治（见 TODO）。注意「cgroup 冻结」与「挂起冻结」不是
  一回事：已经停在 cgroup freezer trap 里的任务会被 suspend 直接升级成 `TASK_FROZEN`，
  不会让挂起超时；真正超时的是「在冻组里但此刻正在 CPU 上跑（R）」的任务，也就是 pass
  子进程同步写 `recompress` 的 16–24 秒窗口。因此 `failed_freeze` 必须绑定到 pass 的
  R 窗口来解释，`asleep>0` 才是跨过真实挂起的证据（见
  `docs/MEMCONTROL-DAEMON-DURABILITY.md` §2.2.1）。
- **`apps/uid_99999` 是 KSU 给 uid 0 的伪 uid landing 组**，MIUI/HyperOS 同样会整组冻结
  （真机观测 `frozen=1 layer=apps/uid_99999`）。所以「uid 0 的 `sh` 一定安全」不成立：
  manager 上下文、`su -c`、WebUI 按钮之外，**任何非 crond 的 spawn 都可能落进会被冻的组**。
  自迁 root cgroup 是主路径（daemon 启动即迁），watchdog 只是「迁出后又被挪回/冻住」的
  恢复手段，而且 watchdog 自己也可能被冻。
- **二压收益不能与主卡数字混算**：`recomp_stats` 是 daemon 逐轮 `mm_stat` 增量累加，内核
  不提供按算法分解的计数，`class_stats` 也不按算法分；有效轮次累计不含负值轮次与并发增长，
  不等于当前实际节省，也换不出「二压相对单主算法的比值」。
- **`asleep_s` 需要一次真实挂起**：插着 USB 时 `a600000.dwc3` 在 prepare 阶段 EBUSY 会拒绝
  s2idle，`asleep_s` 恒为 0——这是环境限制，不是回归；判断跨没跨挂起要用
  `/sys/power/suspend_stats` 的计数增量。
- **watchdog 依赖 busybox crond**：`service.sh` 找不到 busybox 时退化为 300 秒 `setsid sh`
  后台循环，语义相同但更耗电；crond 注册在每次开机只做一次（`$STATE_DIR/watchdog.boot`
  记录 boot_id），注册失败只记日志。
- **纯 shell 计时**：无法使用 `timerfd_create(CLOCK_BOOTTIME)`，因此 resume 后的补跑精度是
  一个分片（60 秒）。`mono_s()` 依赖 `/proc/timer_list`，不可读时退化为用 suspend 计数
  推断 asleep/awake，最坏情况会把"醒得太晚"记为 `was frozen`（只影响日志，不影响调度）。
- **kick 的判据依赖心跳文件**：状态目录被清掉或心跳写失败时，kick 会在
  `RECOMP_INTERVAL+900` 秒后按 pid/boot_id 判定重启；`MEMCTL_KICK_DISABLE=1` 可整体关闭
  WebUI 侧的自动 kick。

## 9. TODO

- **算法 chips 排布不整齐**（用户 2026-12-09 反馈）：zram 压缩算法那一排 chip 的宽度由文案
  长短决定，「lzo」「lzo-rle」「lz4kd」混在一起时列与列对不齐，换行也不太均匀。
  不值当为它单独发版，等下一次有功能改动时顺手改成等宽网格（`grid-template-columns:
  repeat(auto-fill, minmax(96px, 1fr))` 或固定 4 列），顺带把「需重置 / 当前生效」的角标
  位置统一。**不要为这一个改动单独发版**。
- 新版 WebUI 的 zram / 冷页卡片需要真机端到端点一遍（`webroot/index.html` 正在重写）。
- `artifacts/mem_control-v2.1.0.zip` 待重新打包（本次只更新了文档）。
- 若 pass 与 suspend 对撞的频率（`suspend_stats.failed_freeze` 增速）不可接受，后续可在
  mem-control 内核模块里于 pass 期间持 wakeup source，或用
  `delayed_work + PM_POST_SUSPEND` notifier 做内核侧补跑（**不要**用
  `call_usermodehelper`：umh 在 freeze 阶段被禁用，且 `u:r:kernel:s0` 从 `/data` exec
  过不了 stock sepolicy，见设计文档 §5）。
- **评估"纯 crond"调度**：v2.1.6 仍是常驻 daemon + crond watchdog。等两个稳定周期后评估
  改成"crond 每 5 分钟调一次 `pass-now`（无常驻进程）"，那会彻底摆脱"常驻进程被冻"这一类
  问题；代价是 crond 频率决定最小延迟（见设计文档 §5）。
- 真机确认 `u:r:ksu:s0` 能写 `/sys/fs/cgroup/cgroup.procs`（当前按"尽力而为 + WARN"实现），
  以及 `service.sh` 的 busybox crond 注册在 early-boot 阶段是否成功（`$STATE_DIR/cron/root`
  存在 + `daemon: watchdog` 行每 5 分钟一条）。
