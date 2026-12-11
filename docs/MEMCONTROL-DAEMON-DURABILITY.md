# Mem Control daemon 失活与冻结：机理、取证与分层修复（v2.1.6）

> 设备：小米 15（dada）/ HyperOS / Android 16 / 内核 6.6.144 GKI + KernelSU + SuSFS
> 模块：`modules/mem-control`，daemon = `bin/memctl.sh daemon`，`$STATE_DIR=/data/adb/mem_control`
> 本文的结论以 2026-12-11 的现场逐字取证为准（见 §1），早期「只有 suspend、不是 cgroup freezer」的判断已被推翻，不再沿用。

## 0. 结论摘要（TL;DR）

1. **主因：MIUI 的 cgroup v2 freezer 冻结了 daemon。** daemon 被冻结前在
   `0::/apps/uid_10136/pid_29517`，祖先层 `apps/uid_10136/cgroup.freeze=1`，
   `wchan=do_freezer_trap`。从 WebUI/Manager 触发 apply 时 KernelSU 以 manager
   进程上下文 spawn 子进程，daemon 继承了 manager 的 `/apps/uid_<uid>` cgroup；
   manager 被 MIUI 冻结后 daemon 一起冻。
2. **次因：suspend + `sleep` 的时钟语义。** `sleep` 用 `CLOCK_MONOTONIC`，不跨睡眠，
   `sleep 900` 实际是「900 秒清醒时间」，会把 900 s 间隔拉长到 ~912 s 甚至更久；
   另外 pass 与 suspend 对撞会让本次 suspend 失败约 1 秒（`failed_freeze`）。
3. **修复：外部恢复路径 + 自迁 cgroup。** daemon 启动即迁入 cgroup v2 root（root
   不可冻结），每轮 pass 前复核；`service.sh` 用 busybox crond 每 5 分钟跑
   `memctl.sh watchdog` 做「祖先链冻结检测 → 迁移回 root → 心跳检查 → kick」；
   调度改为 boottime 截止时间 + 60 秒分片，到期即跑（不看亮灭屏）。
4. **可观测性：** `status` JSON 与 WebUI 暴露 `daemon.cgroup` / `daemon.frozen` /
   `daemon.frozen_at` / `daemon.last_pass_ago_s` / `daemon.asleep_s` 等字段，
   日志固定 `daemon: cgroup before=… after=… (moved|no change|failed)`、
   `daemon: watchdog cgroup=… frozen=… layer=… heartbeat_ago=…`、
   `daemon: recompression pass done (idle … thresh …, asleep …, compr …, mem_used …, failed_freeze +…)`。
5. **调度模型暂不改：** 先落地「常驻 daemon + crond 看门狗」；纯 crond 定时方案
   等 v2.1.6 稳定两周后再评估（取舍见 §5）。

## 1. 现场证据（逐字取证）

> 来源：设备侧 `android_shell`（uid 0）只读采集，2026-12-11 11:38 CST，由手机侧
> agent「鲸宝」执行，lead 复核设备节点。以下均为原始读数，未经改写。

**冻结前的 daemon（pid 4658）**

```
/proc/4658/cgroup
  0::/apps/uid_10136/pid_29517
  4:memory:/mimd/uid_10136
  3:cpuset:/top-app
  2:cpu:/background
  1:blkio:/background

ps -o PID,PPID,USER,STAT,WCHAN -p 4658
  4658  1  root  S  do_freezer_trap        # S 而不是 T
栈：do_freezer_trap ← get_signal ← do_notify_resume

/sys/fs/cgroup/apps/uid_10136/cgroup.freeze          = 1   ← 祖先层被冻
/sys/fs/cgroup/apps/uid_10136/pid_29517/cgroup.freeze = 0   ← 叶子自己是 0
```

**同一时刻被冻结的 app 组（MIUI 常态）**

```
uid_10133 / uid_10136 / uid_10547 / uid_99000 / uid_99005
uid_10136 = com.sukisu.nova（KernelSU manager）
同组进程：15204 sleep 900 · 29517 com.sukisu.nova · 29564 sh · 29608 sh
          32332 webview:sandboxed_process0… · 4658 sh memctl.sh daemon
```

**解冻实验（因果证据）**

```
# 手工把 daemon 迁到 root 组
echo 4658 > /sys/fs/cgroup/cgroup.procs
# 2 秒内出现 pass 子进程，随后日志出现：
child: printf type=idle threshold=%s\n 2048
[31367s] daemon: recompression pass done
```

daemon 的 monotonic deadline 早就过了，挡住它的就是 freezer；迁移出冻组后立即执行。

**对照组：service.d 拉起的 crond 从未中招**

```
pid 3423  crond
/proc/3423/cgroup: 0::/ 4:memory:/apps
wchan: __arm64_sys_nanosleep
```

**为什么 WebUI apply 会落进 apps 组**

- KernelSU 的 WebUI/Manager 触发命令时，以 manager 进程上下文 fork 子进程
  （`su -c`/命令执行都发生在 manager 的进程树里），子进程继承 manager 的
  `apps/uid_<manager>` cgroup；
- `service.d` 的脚本由 init 拉起，天生在 root cgroup（`0::/`），所以 boot/kick
  链路从未中招——这解释了「手动跑就好、开机自启有时候也活着」的差异。

**补充说明**

- v2 迁到 `/` 后，**v1 memory 仍是 `4:memory:/mimd/uid_10136`**；freeze 只在 v2，
  功能无影响。若要彻底脱离 manager 的 v1 组，需要另写 v1 的 `cgroup.procs`，当前不做。
- 旧结论「11:08–11:38 手机醒着但没跑 pass，纯 suspend 解释不了」依然成立，但它证明的是
  「有东西挡住了 pass」，不是「suspend 是唯一原因」——真正的挡路者是 freezer。

**2026-12-11 下午复测（v2.1.6 → v2.1.7 取证，设备侧只读/可回滚操作）**

```
# 1) 从非 root cgroup 启动 daemon（等价于 manager 上下文）
sh memctl.sh daemon
  …: daemon: cgroup before=/apps/uid_99999 after=/ (moved)      # 1 秒内 0:: 复核为 /

# 2) 人为把 daemon 塞进 KSU root 伪 uid 组并冻结
echo <pid> > /sys/fs/cgroup/apps/uid_99999/cgroup.procs
echo 1     > /sys/fs/cgroup/apps/uid_99999/cgroup.freeze
ps -o STAT,WCHAN -p <pid>        →  S   do_freezer_trap

# 3) 外部 watchdog 恢复
sh memctl.sh watchdog
  …: daemon: watchdog cgroup=/ frozen=1 layer=apps/uid_99999 heartbeat_ago=…
  …: watchdog: moved daemon pid <pid> from /apps/uid_99999 (…) into the root cgroup
ps -o STAT,WCHAN -p <pid>        →  S   sigsuspend               # 同一 pid 继续跑
```

两条新的现场事实：

1. **`apps/uid_99999` 是 KSU 给 uid 0 的伪 uid landing 组**（不是 `apps/uid_0`），
   MIUI/HyperOS 的 Greeze 同样会把它整组冻掉（`frozen=1 layer=apps/uid_99999`）。
   所以「uid 0 的 `sh` 一定安全」不成立：**任何非 crond 的 spawn 都危险**——manager
   上下文、`su -c`、WebUI 按钮，以及 init 之外任何经由 KSU 的 fork，落点都可能是会被
   冻的组。
2. **自迁 root cgroup 是主路径，不是兜底**：daemon 启动时那一行 `cgroup before=… after=/
   (moved)` 就是主路径（上面第 1 条）；watchdog 只负责「迁出之后又被挪回/冻住」的恢复。
   反过来说 watchdog 本身也可能被冻，它的写权限还受 SELinux 约束（见 §8）。

## 2. 机理

### 2.1 cgroup v2 freezer 语义（内核 6.6 代码证据）

来源：`artifacts/recon/vendor-src/kernel`（小米 6.6 源码快照，main checkout）。

- `cgroup/freezer.c:156-177` `cgroup_freeze_task()`：置/清 `task->jobctl` 的
  `JOBCTL_TRAP_FREEZE`，并 `signal_wake_up()` 让任务进入冻结陷阱。
- `kernel/signal.c:2588-2626` `do_freezer_trap()`：以
  `TASK_INTERRUPTIBLE|TASK_FREEZABLE` 睡眠 → `ps` 里 STAT 是 **S**、wchan 是
  `do_freezer_trap`（SIGSTOP 是 **T** + `do_signal_stop`，可据此区分）。
- `cgroup/freezer.c:182-225` `cgroup_do_freeze()`：置 `CGRP_FREEZE`，记录
  `freeze_start_nsec`，遍历任务跳过 `PF_KTHREAD`。
- `cgroup/freezer.c:233-268` `cgroup_freezer_migrate_task()`：任务被迁入冻结组时
  立即冻结；**迁出时立即解冻**（这正是 watchdog 迁移能救活 daemon 的原因）。
- `cgroup/freezer.c:271-336` `cgroup_freeze()`：沿 `e_freeze` 递归向下传播，
  **冻一个 cgroup 就冻整个子树**；root cgroup 不能写 `cgroup.freeze`。
- `cgroup/cgroup.c:3692-3699` `cgroup.events`：`populated N` + `frozen N`。
- `cgroup/cgroup.c:3993-4025` `cgroup.freeze` 只接受 0/1；
  `:5735-5748` 新建子组继承父的 `e_freeze`；`:6743-6761` fork 进冻组的子进程
  直接带 `JOBCTL_TRAP_FREEZE`。
- `cgroup/cgroup.c:3714-3732` `cgroup.stat.local`：`frozen_usec <us>`（累计冻结
  时间，可用于判断某层是否长期冻过）。
- `kernel/freezer.c:39-58` `freezing_slow_path()`：`PF_NOFREEZE`、OOM victim 不冻；
  `kernel/power/process.c:30-90,127-149` 是系统 suspend 的冻结点路径（与 cgroup
  freezer 是两套机制，但都走同一个 trap）。

**关键推论：判断「是否被冻」必须走完整祖先链。** 现场就是
`apps/uid_10136/cgroup.freeze=1` 而 `apps/uid_10136/pid_29517/cgroup.freeze=0`，
只读叶子会误判为「没冻」。

### 2.2 谁会冻结一个 uid 0 的 `sh`：判决表

| 可能 | 判别方法（真机只读） | 现场结论 |
| --- | --- | --- |
| cgroup v2 freezer（MIUI/HyperOS app freezer） | `0::` 路径祖先链任一 `cgroup.freeze=1`；`wchan=do_freezer_trap`；`ps STAT=S`；`cgroup.events` 显示 frozen | **主因（已证）** |
| MIUI 冻结 `apps/uid_99999`（KSU 给 uid 0 的伪 uid landing 组） | 同上；`0::` 祖先链里出现 `apps/uid_99999` 且 `cgroup.freeze=1`；`wchan=do_freezer_trap` | **已证（2026-12-11 复测，见 §1）** |
| 厂商自有 freezer / SIGSTOP | `ps STAT=T`，wchan `do_signal_stop`；无 freeze 标志；`/proc/<pid>/status` SigPnd/SigBlk 可见 SIGSTOP | 未发现 |
| LMKD / OOM | 进程消失（pid 不存在）或 `oom_score_adj`；dmesg 有 lmkd 记录 | 未发现（daemon 活着） |
| D 状态：pass 卡在 zram 同步写 | `ps STAT=D`，wchan 在 zram 写路径；`mm_stat` 在变；pass 会自己返回 | 未发现（当时 STAT=S） |
| 系统 suspend（s2idle） | `wchan=sigsuspend`，PM 日志 `PM: suspend entry (s2idle)`；boottime 与 monotonic 差值大 | **次因（真实存在）** |
| 纯定时缺陷 | 进程活着、心跳新鲜，但间隔对不上（MONOTONIC 不跨睡眠） | **次因（真实存在）** |
| 进程已消失 / pid 文件过期 | `kill -0` 失败或 pid 被复用（boot_id 不匹配） | 需要 kick 区分 |

### 2.2.1 「cgroup 冻结」与「挂起冻结」不是一回事（内核代码证据）

- `kernel/cgroup/freezer.c:108` `cgroup_enter_frozen()` 只给任务打 frozen 标记并计数；
  任务真正停下来是在 `kernel/signal.c:2597` `do_freezer_trap()`：
  `__set_current_state(TASK_INTERRUPTIBLE|TASK_FREEZABLE); cgroup_enter_frozen(); schedule();`
- suspend 侧：`kernel/freezer.c:163` `freeze_task()` → `:146` `__freeze_task()` →
  `task_call_func(p, __set_task_frozen)`；`:113` `__set_task_frozen()` 在 `p->on_rq`
  （`:117`）或 `p != current && task_curr(p)`（`:120`）时**拒绝**，否则把 `TASK_FREEZABLE`
  改写成 `TASK_FROZEN`。
- **推论一**：已经停在 cgroup freezer trap 里的任务，suspend 会直接把它升级为
  `TASK_FROZEN`，不计入 todo、也不会让这次挂起失败。真正让 `freeze_processes()` 1 秒
  超时的是「任务在冻组里、但此刻正在 CPU 上跑（R）」。
- **推论二**：v2.1.6 日志里的
  `Freezing user space processes failed after 1.002 seconds (1 tasks refusing to freeze)`
  加 `task:printf state:R … ppid:4658`，是 **pass 子进程正在同步写 `recompress`**
  （R 窗口 16–24 秒），不是「cgroup 冻结导致整机挂起失败」。因此 `failed_freeze` 的解读
  必须绑定到这次 pass 的 R 窗口，不能绑定到 frozen 时长。
- **推论三**：`asleep>0`（`/sys/power/suspend_stats` 计数在 pass 前后增加）才是「跨过一次
  真实挂起」的证据。插着 USB 时 `a600000.dwc3` 在 prepare 阶段 EBUSY 会拒绝 s2idle，
  `asleep` 恒为 0——那是环境限制，不是回归。

### 2.3 为什么 uid 0 也会被 sort 进 app 冰箱

uid 0 不在 AMS 的 `ProcessRecord`/`UidRecord` 里，AOSP `CachedAppOptimizer` 只按 app
进程处理，理论上永远不管 uid 0 的 `sh`。但 **cgroup 继承与 uid 无关**：KernelSU 在
manager 进程上下文 fork 子进程，子进程落在 `apps/uid_<manager>`；MIUI 的
Greeze/Millet（`freezeUids`/`freezePids`，以及 `/apps/uid_*` 子树的整体冻结）按 uid/
cgroup 集合下发，不会二次校验「这个进程是不是 app」。因此「daemon 是 uid 0」并不能
保护它——**保护它的是 cgroup 位置**。

KSU 还有一个专门的落点：**uid 0 的 spawn 落在伪 uid 组 `apps/uid_99999`**，而不是
`apps/uid_0`。2026-12-11 的复测证明 MIUI 的 Greeze 同样会冻这个组
（`frozen=1 layer=apps/uid_99999`），所以「root 进程不会被 sort 进冰箱」的假设对 KSU 的
spawn 也不成立——**任何非 crond 的 spawn 都危险**。

## 3. 为什么不能只靠守护进程自愈

被 cgroup freezer 冻住的任务停在 `do_freezer_trap`（`TASK_INTERRUPTIBLE|TASK_FREEZABLE`），
不执行任何用户态代码：它无法写心跳、无法检查自己的 cgroup、无法重新调度 pass，也无法
自己 `echo $$ > cgroup.procs`。所以恢复必须来自**冻组之外**的进程：

- 迁移：把 daemon 的 pid 写入 root 组的 `cgroup.procs`（内核在迁移路径里清
  `JOBCTL_TRAP_FREEZE`，任务立即恢复运行）——`watchdog` 做的就是这个；
- 或者杀掉重启（`SIGKILL` 对冻结任务有效），由 root 组的新进程重新拉起。

`kick` 和 `watchdog` 本身必须**不在** `apps/uid_*` 里：所以 `service.sh` 注册的 crond
从 root 组每 5 分钟执行一次。daemon 自己的「冻结感知」（比较本轮 boottime 与上轮）
只能在解冻后记录「was frozen for Xs」，属于事后取证，不是自愈。

## 4. 分层修复（v2.1.6）

| 层 | 实现 | 原理 | 代价 | 失败模式 |
| --- | --- | --- | --- | --- |
| L1 cgroup 自迁 | `daemon_isolate()` + `cmd_daemon` 开头 + `daemon_pass` 开头：`echo $$ > /sys/fs/cgroup/cgroup.procs`，日志 `cgroup before/after (moved|no change|failed)` | root 组不可冻结；子进程继承 root | 一次 sysfs 写；SELinux 需允许 `u:r:ksu:s0` 写 cgroup.procs | 不可写时只能 WARN，靠 watchdog 兜底 |
| L2 外部看门狗 | `memctl.sh watchdog`（祖先链检测 → 迁回 root → 心跳超 `INTERVAL+900` → kick）；`service.sh` 用 busybox crond 每 5 min 注册；无 busybox 退回 300 s 后台循环 | 恢复路径在冻组之外，周期远小于一次冻死 | 每 5 分钟一次只读检查；crond 常驻内存 ~100 KB | busybox/crond 不可用 → fallback 循环；crond 被 SELinux 拒绝 → 日志留痕 |
| L3 boottime 调度 | `cmd_daemon` 60 s 分片，`now_s` 用 `/proc/uptime`；`next_deadline += RECOMP_INTERVAL`；「到期即跑」不看亮灭屏；`asleep_s`/`awake_s` 记账 | sleep 用 MONOTONIC 不跨睡眠，`sleep 900` 变成「900 s 清醒」；boottime 才等于墙钟 | 息屏也会跑 pass，与 suspend 对撞概率增加（每次对撞 suspend 失败 ~1 s） | 对撞只能记录 `failed_freeze +N`，不能避免 |
| L4 pass 证据 | pass 日志带 `idle/thresh/compr/mem_used/orig/failed_freeze`；mm_stat 只用第 1/2/3 列增量 | zram 没有二压计数器；第 7 列 `pages_compacted` 是 compaction（实测无 pass 40 分钟从 1,082,003 涨到 1,413,852） | 无 | 设备没有 `mm_stat` 时显示 unknown |
| L5 status/WebUI | JSON `daemon.{cgroup,frozen,frozen_at,in_root_cgroup,last_pass_at,last_pass_ago_s,asleep_s,degraded,last_gap_s}`；面板「上次压缩 N 分钟前 · 睡眠 M 分钟 · cgroup 根组/被移出」 | 冻结/失联不用再手翻 `/proc` | 每次 status 多读几次 /proc 与 cgroup | 无 pid 时字段为空/0 |
| L6 降级 | 3 次 kick 重启都在 10 分钟内再失联 → `daemon.degraded`，status `degraded:1` | 把「系统在冻后台进程」显式化 | 无 | 误报（例如设备连续重启） |

### L1 细节：自迁与子进程

- 启动时：`daemon_isolate` 先 setsid（脱离 spawn 者的进程组）→ `oom_score_adj=-1000`
  → `nice -n -5` → 迁 root cgroup；`cmd_daemon` 在进主循环前再复核一次；
- 每次 pass：`daemon_pass` 开头复核一次（pass 用 shell 子进程写 sysfs，子进程继承
  daemon 的 cgroup），不在 root 就再迁并记日志；
- `v1 memory` 不迁移：freeze 只在 v2。

### L2 细节：watchdog 与 kick

`watchdog`（每 5 分钟，root 组）：

1. 配置没有二级压缩器 / 用户显式 `stop` → 直接退出；
2. 有 pid：读 `0::` 路径 → 祖先链检测（与 status 同一个函数
   `daemon_cgroup_frozen`）→ 不在 root 就 `daemon_cgroup_move_root`（迁出即解冻）；
3. 心跳（boottime）超过 `RECOMP_INTERVAL+KICK_GRACE`（默认 900+900）→ `cmd_kick`；
4. 没有 pid → `cmd_kick`（按配置重启）；
5. 固定一行日志：`daemon: watchdog cgroup=… frozen=<0|1> layer=<路径|-> heartbeat_ago=…`。

`kick`（boot / service / WebUI status 节流触发）在原有判据（无 pid / boot_id 不匹配 /
心跳超时）之外，增加「cgroup 不在 root 组」：先尝试迁移回 root，迁移成功且心跳新鲜算
healthy；迁不出去或心跳已过期则重启 daemon（新 daemon 启动时自迁）。

### L3 细节：为什么改成「到期即跑」

早期设计是「只在亮屏跑 pass」，理由是 pass 会让 PM 冻结超时、abort 一次 suspend。
但现场证明：**闸门本身会造成新的假死**——息屏 30 分钟就没有 pass，用户看到的就是
「daemon 又不干活了」。v2.1.6 的取舍：

- 到期就跑，不看亮灭屏；亮屏只是「下一片就立刻跑」的优先信号；
- 欠账「补跑」不滚雪球：一次只跑一个 pass，然后 `next_deadline` 从当前时间重排，
  日志里记 `deferred=<超时秒数>`；
- 与 suspend 的对撞保持可观测：pass 前后读 `/sys/power/suspend_stats/failed_freeze`，
  增量写进日志，不因此阻止 pass。

## 5. 调度模型取舍：为什么先「常驻 daemon + crond 看门狗」

- **常驻 daemon**：900 s 精确定时、pass 状态（`next_deadline`/`asleep` 累计）跨轮保留、
  开销最低；缺点是「进程被冻就没戏」——所以需要下面的外部路径。
- **crond 看门狗**：每 5 分钟从 root 组跑一次 `watchdog`，是唯一能在 daemon 被冻时
  救活它的路径；缺点是 crond 本身的可用性依赖 busybox（已做三级探测 + 后台循环兜底）。
- **纯 crond 定时 pass（不常驻）**：会丢掉跨轮状态（每次新进程要重建 mm_stat 基线、
  无 asleep 记账），且每次 fork 成本更高；等 v2.1.6 稳定运行两周后再评估，不在这版
  同时改调度模型（手机侧复测也需要稳定基线）。

## 6. 真机验证步骤与判据（复测口径）

> 全部使用 **boottime**（`/proc/uptime`）做时间判据，**不要用墙钟 `date` 差值**：
> suspend 会拉长/缩短墙钟与 boottime 的对应关系，用 `date` 会把正常的跨睡眠间隔
> 算成「延迟」。

1. **apply 自迁（1 秒判据）**：WebUI apply 后 1 秒内连续读 5 次
   `grep '^0::' /proc/<daemon_pid>/cgroup`；1 秒内变成 `/` 算生效；5 次都还是
   `apps/uid_*` 算失败。
2. **息屏 30 分钟追平**：按 boottime 差 ≥ `RECOMP_INTERVAL+60` 应至少有一次 pass；
   `status` 的 `last_pass_ago_s` 不超过 `RECOMP_INTERVAL+900`。
3. **before/after 两行**：
   `grep 'cgroup before' /data/adb/mem_control/mem_control.log | tail -5` 能看到
   `before=… after=/ (moved)`；`grep 'daemon: watchdog' ... | tail -5` 能看到每
   5 分钟一行。
4. **人为冻结对照**：对 daemon 所在的 app 组执行
   `echo 1 > /sys/fs/cgroup/apps/uid_<uid>/cgroup.freeze`（或用 probe 脚本定位到的
   祖先层）→ `status` 应出现 `frozen:1`、`frozen_at=<层>`；≤5 分钟内 watchdog 日志
   出现迁移记录、daemon 心跳恢复、pass 补跑；再 `echo 0 > …` 解冻确认恢复。
5. **pass 行**：`grep 'recompression pass done' mem_control.log | tail -5`，检查
   `idle … thresh …`、`asleep`、`compr`、`mem_used`、`failed_freeze`、`deferred=`。

一键取证脚本：`artifacts/recon/daemon-freeze-probe.sh`（root 只读，输出可直接贴回）。

## 7. 10 分钟定位流程（拿到鲸宝数据后）

1. `ps -A -o PID,PPID,USER,STAT,WCHAN,NAME | grep -E 'memctl|zram|crond'`：STAT=S +
   wchan `do_freezer_trap` → 冻结；STAT=T → SIGSTOP；STAT=D → 卡 zram 写。
2. `grep '^0::' /proc/<pid>/cgroup`，再沿路径逐层读 `cgroup.freeze` 与
   `cgroup.events`：**祖先层=1 即冻结**，记下层级（叶子可能是 0）。
3. 读 `$STATE_DIR/daemon.heartbeat`（boottime、seq）与 `daemon.lastpass`，算
   `heartbeat_ago` 与 `last_pass_ago`；对照 `status` JSON。
4. `grep -E 'cgroup before|daemon: watchdog|recompression pass done' mem_control.log`
   看最近 10 条：before/after 是否 moved、watchdog 是否每 5 分钟在跑、pass 间隔。
5. `dmesg | grep -iE 'suspend|freez'` 与 `/sys/power/suspend_stats`：区分 suspend 次因。
6. `cat /sys/block/zram0/mm_stat` 前后差值（第 1/2/3 列），确认真跑了 pass；
   `debug_stat` 的 `writestall/miss_free` 不是 pass 计数。

## 8. 尚未验证 / 需要真机的点

- 真机上 `echo $$ > /sys/fs/cgroup/cgroup.procs` 在 `u:r:ksu:s0` 下是否被 SELinux
  允许（不允许时只能 WARN，靠 watchdog 迁移，仍受同一限制——需要在真机确认
  watchdog 有写权限；必要时给模块 sepolicy 或改用 `cgroup.subtree_control` 路径）。
- boot 早期（`post-fs-data.sh`）cgroup v2 是否已挂载、`cgroup.procs` 是否可写。
- busybox crond 在 `service.sh` 上下文能否启动、`crond -b -c <dir>` 的 crontab
  文件名（本实现用 `root`）是否被该 busybox 版本识别。
- 息屏 30 分钟追平的实际 pass 数；pass 与 suspend 对撞的频率（`failed_freeze` 增量）。
- 人为冻结后 watchdog 的实际恢复时延（理论 ≤5 分钟）。
- WebView 上 status 新字段的显示（老 WebView 的 `??` 兼容已规避）。
- 迁移后 v1 memory 组残留是否影响 MIUI 的其他判定（预期无影响，需观察）。
- **`asleep>0` 需要真实挂起**：桌面/插 USB 调试时 `a600000.dwc3` 在 prepare 阶段 EBUSY
  会拒绝 s2idle，`asleep` 恒为 0。判断跨没跨挂起要用 `/sys/power/suspend_stats` 的计数
  增量，不能用 `asleep` 是否为 0 反推「没睡」。
- v2.1.7 的日志口径修正（`no change` → `cgroup=/(already)`、watchdog `from` 取迁移前快照）
  只在离线自测里验证过；真机上还需按 §6 的口径重跑一次
  `grep -E 'cgroup before|daemon: watchdog' mem_control.log`，确认既有固定行逐字不变、
  `from` 与 `ps -o` 看到的真实组一致。
