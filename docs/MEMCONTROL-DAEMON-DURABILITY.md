# Mem Control daemon 失活与冻结：机理、取证与分层修复

本文记录 `mem-control` 冷页重压缩 daemon（`bin/memctl.sh daemon`）在真机上"进程还在、
却按 `RECOMP_INTERVAL` 不干活"这一问题的调查结论与 v2.1.6 的修复设计。结论先行：

**它不是被 cgroup 冻住的，而是设备在 system suspend（s2idle）里睡着了，而旧实现用
`sleep RECOMP_INTERVAL`（CLOCK_MONOTONIC）计时，挂起时间不计入，于是"每 900 秒"实际是
"每 900 秒醒着的时间"，一晚上只跑一轮很正常。** 次要发现：重压缩 pass 本身是一段不可冻结
的忙等（同步 sysfs 写），pass 撞上 suspend 会让 PM 核的 freeze 超时、挂起失败——方向与
"daemon 被冻"正好相反。v2.1.6 因此把调度改成 boottime 截止时间 + 60 秒分片 + 亮屏闸门，
并补上心跳、外部 kick、失活/降级记账。

---

## 1. 现场数据（小米 15 / dada / HyperOS / 6.6.144 GKI + KSU）

| 观测 | 值 | 含义 |
| --- | --- | --- |
| daemon 进程 | pid 4658，PPid 1，`State: S` | 活着，可中断睡眠 |
| wchan | `sigsuspend` | shell 在等它的 `sleep` 子进程，不是在等锁 |
| cgroup | `4:memory:/mimd/uid_10136`、`3:cpuset:/top-app`、`2:cpu:/background`、`1:blkio:/background`、`0::/` | v1/hybrid 布局；`0::/` 是 root cgroup |
| `cgroup.freeze` | 路径上没有任何冻结 | 排除 cgroup v2 freezer |
| dmesg | 30× `PM: suspend entry (s2idle)` | 设备长期挂起 |
| 日志前后轮 | `23351s → 28238s`（墙钟 4887 s） | 两轮之间绝大部分时间在睡；日志时间戳是 boottime |
| 手动 pass | `echo 1800 > /sys/block/zram0/idle` + `echo "type=idle threshold=2048" > /sys/block/zram0/recompress` | 真机确实重压缩成功（mm_stat 变化 + dmesg `zram_recompress`），pass 本身没问题 |
| pass 与挂起对撞 | `Freezing user space processes failed after 1.002 seconds (2 tasks refusing to freeze)`、`OOM killer enabled. Restarting tasks` | 挂起被中止；现场 `task:printf state:R running task pid:4477 ppid:4658`，ppid 就是 daemon |
| suspend_stats | success 267 / fail 122 / **failed_freeze 55** / failed_prepare 11 / failed_suspend 43 | 冻结失败是除正常挂起外最大的失败来源 |

设备配置（`/data/adb/mem_control/config.env`）：`RECOMP_IDLE=1800`、`RECOMP_INTERVAL=900`、
`ZRAM_ALGO=lz4kd`、`ZRAM_ALGO2=zstd`、`ENABLED=0`。手动重启日志：
`daemon: started (pid 4658, idle=1800s threshold=2048B interval=900s)`。

## 2. 假设清单与判别方法

每条假设都给出"真机上怎么一眼区分"，`artifacts/recon/daemon-freeze-probe.sh` 把这些检查
打包成一次只读运行。

### H1 cgroup v2 freezer（app freezer / 厂商 freezer）— 已排除

- 机理：Android 11+ 的 `CachedAppOptimizer` 把**缓存应用进程**用 `Process.setProcessFrozen()`
  冻结，落到 `/sys/fs/cgroup/{apps|system}/uid_<uid>/pid_<pid>/cgroup.freeze` 写 1；
  cgroup v2 的冻结是整棵子树继承的，任务被迁移进已冻结的 cgroup 也会立刻被冻
  （`kernel/cgroup/freezer.c:233-268`）。被冻任务状态是 `TASK_INTERRUPTIBLE|TASK_FREEZABLE`，
  ps 里显示 `S`、wchan `do_freezer_trap`（`kernel/signal.c:2588-2626`），不是 `T`。
- 判别：读 `/proc/<pid>/cgroup` 的祖先，逐个看 `cgroup.freeze` 是否 1、`cgroup.events` 的
  `frozen` 是否 1、`cgroup.stat.local` 的 `frozen_usec` 是否在涨；wchan 是否为
  `do_freezer_trap`。
- 现场：cgroup 是 v1/hybrid 布局（`4:memory:`、`3:cpuset:`…），unified 路径只有 `0::/`；
  daemon 在 root cgroup 里，而 freeze 只写 per-app 子树。uid 0 的 root 进程不在 AMS 的
  `ProcessRecord`/`UidRecord` 账本里，AOSP 路径根本不会把它当目标。
- 结论：H1 不成立；「把 daemon 移出 uid cgroup」对防冻结没有收益（见 §5 的真实收益）。

### H2 厂商 freezer / SIGSTOP — 已排除

- HyperOS 的 "Millet"（`GreezeManagerService` in system_server + `com.miui.powerkeeper`）
  对外暴露 `freezeUids`/`freezePids`/`freezeAction`/`thawUid(s)` 等门控，公开资料里它的
  目标是应用进程；老 MIUI 时代确有 SIGSTOP 式冻结。任何 `SIGSTOP` 的判别很直接：
  ps `STAT T`、`/proc/<pid>/status` 的 `SigPnd/ShdPnd`、wchan `do_signal_stop`，
  且 cgroup freeze 文件全为 0。
- 现场是 `S` + `sigsuspend`，H2 不成立。

### H3 LMKD / OOM — 已排除

回收/杀死会让进程消失或换 pid，不会留下一个 `S` 状态的旧进程。判别：pid 是否还在、
dmesg 是否有 `Killed process`、pid 文件 boot_id 是否属于本次启动。

### H4 D 状态：pass 卡在 zram 同步写 — 现场不成立，但真实存在

- zram 的 `recompress` 是**同步** sysfs 写：驱动在写者上下文里遍历所有 slot
  （`drivers/block/zram/zram_drv.c:1740-1868`，`cond_resched()` 只是让出 CPU，不睡眠），
  大 pass 会让进程看起来在忙（R），短时也可能落进 D。判别：`STAT D`、wchan 在 zram 路径、
  `/proc/<pid>/stack`、以及日志里 `pass ran ... dur` 的时长。
- 现场 daemon `STAT S`+`sigsuspend`（sleep 子进程在睡），H4 不是本次原因；但 v2.1.6 仍把
  pass 时长写进日志，用来区分"在干活"与"被冻/睡着"。

### H5 系统 suspend（s2idle）— 真正原因

- 判别：`/sys/power/suspend_stats/success` 在涨、dmesg 有 `PM: suspend entry/exit (s2idle)`、
  `sleep` 期间 boottime 涨而 monotonic 不涨。`/proc/uptime` 是 CLOCK_BOOTTIME（含挂起），
  `sleep`/`timeout` 用 CLOCK_MONOTONIC（不含挂起）。
- 结果：旧循环 `sleep 900` = 900 秒**醒着**的时间。设备夜间挂起，一轮就跨掉几个小时；
  日志时间戳（boottime）之间的差看起来像"很久没动"，其实是睡得久。

### H6 定时语义缺陷（本次真正的 bug）

即使没有挂起，`sleep` 循环的相位漂移、pass 自身耗时、配置重读都在把"每 900 s"拖成
"每 900 s + pass 时长"，而且**错过的时间点不会补跑**（睡醒后不会因为 deadline 已过大半天
就补一次）。修复见 L1。

### H7 pass 挡住 suspend（衍生问题，方向相反）

- 不是 daemon 被冻，而是 daemon 的写 sysfs 子进程（现场 `task:printf ... ppid:4658`）
  在重压缩时**不可冻结**，PM 核 freeze 等 1 s 超时 → `Freezing user space processes failed`
  → `OOM killer enabled. Restarting tasks`，挂起中止。`suspend_stats.failed_freeze=55` 与
  `failed_suspend=43` 就是它的痕迹。
- 缓解：**亮屏闸门**（suspend 只在息屏时发起，pass 只在亮屏跑，就不正面撞上）。这是主要
  缓解手段，比任何 cgroup 操作都重要。

## 3. 为什么不能只靠守护进程自愈

被冻（H1/H2）或被挂起（H5）时，daemon 自己**没有机会运行**：它不能在冻结中给自己发信号、
不能在 suspend 中定时；而"自愈"的前提是"能跑"。所以必须有三件外部的东西：

1. 一个**在其他上下文里仍会运行**的探针（post-fs-data、service、WebUI status 拉取），
   读心跳并决定是否重启 daemon —— 即 `kick`；
2. 一份**跨进程可读的进度记账**（心跳 + 日志），让外部知道"它最后动过是什么时候"；
3. **正确的计时基准**（boottime）与**补跑语义**（pending），让"醒来后"能立刻补上欠的 pass。

## 4. v2.1.6 的分层修复

### L0 亮屏闸门（主要缓解，`screen_on` + `daemon_pass` 决策）

- 原理：pass 只在 `/sys/class/backlight/*/brightness`、`actual_brightness` 可读且 >0 时运行；
  suspend 只在息屏时发起，于是 pass 不再撞 freeze。没有可读 backlight 节点的设备上
  "视为亮屏"，不阻塞（失败打开）。
- 代价：息屏期间 pass 不跑，重压缩被推迟到下次亮屏；符合"用户能感知的时候才值得花 CPU"。
- 失败模式：某些机型 brightness 不归零（如 AOD）→ 闸门失效，退回 H7 的日志告警；节点
  不可读 → 不阻塞，靠 failed_freeze 增量发现对撞。

### L1 boottime 截止时间 + 60 秒分片（`cmd_daemon` 循环）

- 原理：以 `/proc/uptime`（CLOCK_BOOTTIME）为准维护 `next_deadline`；每 60 秒醒一次，
  deadline 到了且亮屏 → 跑一次 pass，`next_deadline += RECOMP_INTERVAL`；若已经落后多个
  周期（开机、长时间息屏），只补跑**一次**并重同步，不做"雪崩式追帧"。
- 代价：pass 最多晚 60 秒（分片粒度），对冷页重压缩完全够用。
- 失败模式：boottime 在极老内核上不可用（本机 6.6 可用）；时钟回退（重启后 uptime 归零，
  由进程重启兜底）。

### L1b 欠账补跑（pending）

- 原理：deadline 到点但息屏 → 置 `pending=1`，**不推进 deadline**；下一个"亮屏且 pending"
  的分片立刻补跑并推进 deadline。日志/心跳记录 `pass deferred (reason=… screen=off …)` 与
  `pending_for=…`。
- 代价：息屏期间完全不耗 CPU（这正是目的）。
- 失败模式：长时间息屏后 resume 的第一次补跑可能与刚亮屏的用户操作抢 CPU；已有
  `nice -n -5` 与分片，影响可控。

### L1c 每轮记账（asleep/awake 拆分、pass 证据）

- 原理：每个分片对比 boottime 与 monotonic 的差，拆出 `asleep_s`/`awake_s`；只有
  "无挂起计数却多花了时间"才算冻结（`was frozen for Xs`，写 `daemon.lastgap`）。pass 前后
  读 `/sys/block/zram0/mm_stat` 的 `compr_data_size`/`mem_used_total` 做差值（驱动没有
  recompression 计数器，`debug_stat` 是 `writestall miss_free`，不是 pass 计数），并读
  `/sys/power/suspend_stats/failed_freeze` 的增量，>0 时额外告警。
- 代价：每轮几次小文件读，忽略不计。
- 失败模式：`mono_s` 依赖 `/proc/timer_list`（内核 CONFIG_TIMER_LIST + 可读性），拿不到时
  退化为"用 suspend 计数差值推断"，再不行就把超时当冻结（会误报，但只写日志）。

### L2 心跳 + 外部 kick

- 原理：每个分片先写 `$STATE_DIR/daemon.heartbeat`（line1 seq、line2 boottime、line3
  boot_id，随后是 `screen=`/`pending=`/`next_bt=`/`last_pass_bt=`/`asleep_s=`/`awake_s=`；
  pass 之后升级为 `pass=ran`/`compr_delta=`/`mem_delta=`/`failed_freeze_delta=`）。
  `memctl.sh kick` 的判据：`ZRAM_ALGO2` 为空 → off；`daemon.stopped` 存在 → stopped；
  锁被占 → busy；否则 pid 不存在 / boot_id 不符 / 心跳年龄 > `RECOMP_INTERVAL + 900`
  （KICK_GRACE）→ 重启 daemon，否则输出 `{"ok":true,"kick":"healthy","pid":N,"age_s":M}`。
- 触发点：`post-fs-data.sh`（早期一次）、`service.sh`（boot 之后一次）、WebUI `status`
  拉取末尾异步触发（节流 ≥300 s，`MEMCTL_KICK_DISABLE=1` 可关）。
- 代价：每次 kick 一次进程启动；节流 + 只在配置了二级压缩算法时才动作。
- 失败模式：重启风暴由 L4 的降级记录兜底；kick 启动失败会打印 `restart-failed` 并记入
  `daemon.kicklog`。

### L3 冻结/挂起感知日志（`daemon_log`）

- 原理：事件同时写 `$STATE_DIR/daemon.log`（环形 200 行）与主日志 `mem_control.log`
  （`durability:` 前缀），主日志的 `[<uptime>s]` 时间戳可换算回墙钟；`was frozen` 只在
  "多花的时间没有对应 suspend 计数"时写，避免把正常睡眠误报成冻结。
- 代价：日志量很小（分片级每秒最多一行？不，仅事件行）。
- 失败模式：`/proc/uptime` 与日志时间戳都基于本次启动，跨重启比较需用 boot_id。

### L4 降级模式

- 原理：`daemon.kicklog` 记录最近 10 次重启的 uptime；600 秒内 ≥3 次 → 写
  `$STATE_DIR/daemon.degraded`；`status` JSON 增加 `daemon_degraded` 与
  `daemon_last_gap_s`，WebUI 显示"系统在冻结后台进程（最近失联 Ns），建议改用一次性触发"。
- 代价：只是一条状态标记，不改变行为。
- 失败模式：正常重启（用户手动）也可能计入；阈值 3/10 分钟足够区分。

### 隔离（setsid / oom_score_adj / nice）的真实收益

daemon 启动时 `setsid` 新会话、`oom_score_adj=-1000`、`renice -n -5`，并尽力把 cgroup
换到 `cgroup.freeze=0` 的父级 / 自建 `/sys/fs/cgroup/memctl`。按 §2-H1 的结论，**这些不是
防冻结手段**：daemon 本来就在 `0::/` root cgroup，`cgroup.freeze` 只写 per-app 子树。
真实收益是：脱离启动它的进程组（KernelSU service shell 退出、WebUI 命令结束时的信号不会
误伤）、对 LMKD/OOM 不可回收、CPU 竞争时略占优。文档与日志按此表述，不写成"防冻结"。

## 5. 为什么不做内核侧定时器（评审结论）

- `delayed_work` 走 jiffies，suspend 期间不走，语义与现在的用户态循环一样；工作线程还会在
  suspend 中段被 `freeze_workqueues` 冻住。
- `call_usermodehelper` 更糟：`freeze_processes()` 期间
  `__usermodehelper_set_disable_depth(UMH_DISABLED)` 会让 umh 直接失败
  （vendor `kernel/power/process.c:149` 附近）；且 umh 子进程在 `u:r:kernel:s0`，stock
  sepolicy `neverallow` 从 `/data` exec，`/data/adb/mem-control/bin/memctl.sh` 只有改过
  policy 的 root 栈才能跑，等于把模块焊死在特定 root 实现上。
- 需要"resume 立刻补跑"的原生接口是 `timerfd_create(CLOCK_BOOTTIME)` + `TFD_TIMER_ABSTIME`，
  但它是 C 接口，shell 里用不了；**本项目采用"60 秒分片 + boottime 轮询"，resume 后最多
  60 秒内补跑**，在纯 shell 约束下是最优解。
- 若将来真需要内核侧方案，正确形态是：在已有 mem-control 内核模块里用
  `delayed_work`，结合 `PM_POST_SUSPEND` notifier 补跑，并直接调 zram recompress；
  **不要**用 umh。更彻底地避免 pass 与 suspend 对撞，可以让内核模块在 pass 期间持一个
  wakeup source（shell 侧做不到 `__pm_stay_awake`）——列为后续选项。

## 6. 真机验证步骤与判据

前置：v2.1.6 模块、`ZRAM_ALGO2` 已配置、`ENABLED=1`（或手动 `memctl.sh boot`）。

1. **启动与心跳**：`cat /data/adb/mem_control/daemon.heartbeat`，line2 在涨、line1 递增；
   `memctl.sh kick` 输出 `healthy`。
2. **亮屏闸门/补跑**：息屏 10 分钟（或手动灭屏）→ 日志应出现
   `pass deferred (reason=deadline screen=off …)`，心跳 `pending=1`；亮屏后 60 秒内应出现
   `pass ran (reason=pending …)`，心跳 `pass=ran` 且 `compr_delta=`/`mem_delta=` 有值。
3. **suspend 语义**：息屏过夜后亮屏，`/sys/power/suspend_stats/success` 明显增长；日志中
   `pass ran` 的 `asleep …s awake …s` 应显示大量 asleep；两轮之间的 boottime 差应接近
   `RECOMP_INTERVAL`（不是 4887 s 这种）。
4. **人为 SIGSTOP 对照**：`kill -STOP <daemon pid>` 后，`kick` 的心跳年龄在
   `RECOMP_INTERVAL+900` 后超限 → 应重启 daemon（`SIGTERM` 对 stopped 进程无效，
   `stop_daemon` 5 秒后发 `SIGKILL`，能确实清掉）。验证完 `kill -CONT` 不需要（已被杀）。
   判据：`kick` 返回 `restarted` 且新 pid 的心跳恢复递增；这是"外部 kick 能救活被冻进程"
   的直接证据。
5. **pass 对撞**：`grep 'collided with a suspend' mem_control.log`；正常情况下亮屏闸门
   生效后该行不应再增长；`/sys/power/suspend_stats/failed_freeze` 在 pass 前后不应有
   正增量。
6. **降级**：连续 3 次 `kick` 重启（可人为 kill -9 三次）→ `daemon.degraded` 出现、
   `status | grep daemon_degraded` 为 1、WebUI 出现提示。
7. **取证脚本**：`sh artifacts/recon/daemon-freeze-probe.sh > /dev/sdcard/probe.txt`（root），
   把输出贴回；脚本只读，按 §7 的判定表读。

## 7. 10 分钟定位流程（拿到鲸宝数据后）

1. `grep 'daemon:' /data/adb/mem_control/mem_control.log | tail -n 40`：最近一次
   `started`/`pass ran`/`pass deferred`/`was frozen`/`collided`。**时间戳是 boottime**，
   用 `cat /proc/uptime` 换算成"多久以前"。
2. `cat daemon.heartbeat`：`age = now_uptime - line2`。age > `RECOMP_INTERVAL+900`
   → 真失联（走 4）；age 正常且 `pending=1` → 只是息屏，正常。
3. `dmesg | grep -E 'PM: suspend|Freezing user space' | tail`；`cat /sys/power/suspend_stats/*`。
   suspend entry 密集 → 设备长期睡，检查亮屏后是否补跑（step 1 的 `reason=pending`）。
4. 失联时看进程状态（probe 的 SUBJECT PID 段）：
   - `STAT T` + wchan `do_signal_stop` → SIGSTOP 类（H2），查谁发的（无内核审计则只能看
     厂商日志/复现）；
   - `STAT D` + zram wchan 或日志 `dur` 很长 → pass 在跑（H4），不是冻结；
   - 任一祖先 `cgroup.freeze=1` / wchan `do_freezer_trap` → cgroup 冻结（H1），记录路径；
   - 进程不存在、pid 文件 boot_id 不符 → 被杀/没启动（H3），查 dmesg `Killed process`、
     logcat AMS kill 行。
5. 有 `was frozen for Xs` 且无 suspend 计数 → 冻结/长时间无调度；结合 4 的状态行定性。
6. `failed_freeze` 增量 >0 且日志有 pass `dur` 长 → pass 与 suspend 对撞（H7），确认
   `screen_on` 是否失效（brightness 节点是否存在、是否为 0）。
7. 结论只允许落在四类：睡（正常/需补跑）、冻（cgroup/SIGSTOP）、忙（pass）、没了（OOM/
   未启动）。每类对应上面一条日志证据，其他数据都是佐证。

## 8. 尚未验证 / 需要真机的点

- `screen_on` 在 dada 上的取值（brightness 归零时机、AOD 场景）；代码在节点不可读时选择
  "视为亮屏"，需真机确认不会因此撞 suspend。
- `mono_s` 在目标内核上 `/proc/timer_list` 是否可读（不可读时走 suspend 计数推断路径）。
- pending 补跑与用户刚亮屏操作的 CPU 竞争体感。
- kick 由 WebUI status 触发的节流在真实 WebUI 轮询频率下的行为。
- 人为 SIGSTOP 对照与 `stop_daemon` 的 SIGKILL 升级在 KSU `u:r:ksu:s0` 下的实际行为
  （SIGKILL 应可杀 stopped 进程，待真机确认）。
- 内核侧 wakeup source 方案（后续选项，未实现）。
