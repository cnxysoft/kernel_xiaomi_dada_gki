# WSF sysctl lock（内核侧锁定 vm 水线 / swappiness）

## 它解决什么问题

小米澎湃（HyperOS）的内存策略很激进：它会**反复改写**下面这几个内核可调项，

| 可调项 | 现象 |
|---|---|
| `/proc/sys/vm/watermark_scale_factor` | 被固定成 125，或者被拉到很低 |
| `/proc/sys/vm/swappiness` | 在 10 和 70 之间来回切换 |

结果就是 `kswapd` 基本不干活：回收水位和换页倾向都被厂商策略接管，系统的内存回收
行为不再由用户决定。

## 目标语义：写入静默成功，值保持锁定

这一条是本实现的**硬性设计目标**，不是副作用：

- 系统写这些值时，**写入必须返回成功**。不能返回 `-EPERM` / `-EINVAL`，否则厂商守护
  进程会报错、可能重试、可能判定内核异常。
- 但**值不能被改掉**。写完之后内核里仍然是锁定值。
- 读回来必须是**锁定值**（不是系统刚写的值），这样读取方看到的状态是自洽的。

## 实现：在 sysctl 写路径上拦截

拦截点是唯一的：

```
fs/proc/proc_sysctl.c
  proc_sys_call_handler()
    └── table->proc_handler(table, write, kbuf, &count, &iocb->ki_pos)   ← 这里
```

`struct ctl_table` 自带 `procname`（就是 sysctl 的叶子名）和 `data`（指向内核里的
那个 int 变量）。补丁在这里插入：

```c
	if (write && wsf_lock_write_intercept(table)) {
		error = count;          /* 写成功，返回写入的字节数 */
		goto out_free_buf;
	}
```

`wsf_lock_write_intercept()` 做三件事：

1. 查 `table->procname` 是不是被锁定的旋钮（`watermark_scale_factor`、`swappiness`、
   `min_free_kbytes`、`watermark_boost_factor`）；
2. 如果被锁定，**用锁定值再调一次 handler**：
   `table->proc_handler(table, 1, "125\n", &len, &pos)`。
   这一步很关键——它让旋钮自己的副作用照常执行
   （`watermark_scale_factor` 的 `setup_per_zone_wmarks()` 就挂在这里），
   所以内核内部的水线状态和这个值始终一致；
3. 返回 true，让上层按「写成功」返回，**不产生任何错误码**。

因为值没有变，系统那边看到的是「我写成功了，值就是我写的」——实际上内核值纹丝不动。

### 为什么不用用户态的 mount --bind

常见的用户态方案（也是目前 KSU 模块 `wsf-locker` 用的方案）是把一个普通文件
`mount --bind` 到 sysctl 路径上。系统写进去的内容落到那个文件里，内核里的真值不变。

这个方案能用，但有明显的边界：

- **只在 PID 1 的 mount namespace 里生效**。在别的 mount namespace 里跑的进程看到的
  还是真正的 sysctl，写进去就真的改了。
- **读回来的值是「sink 文件的内容」，不是锁定值**。系统写 10 之后，读
  `/proc/sys/vm/watermark_scale_factor` 返回的是 10（写进了 sink），而内核里其实是
  125。读和真值对不上。
- **一次性生效，没有守护**。模块在 `sys.boot_completed=1` 之后 8 秒应用一次，如果
  挂载被别的操作破坏，没有人会把它补回来。

内核侧的实现没有这些问题：跟 namespace 无关，读回来就是锁定值，而且一直有效。

## 锁定值从哪来

内核启动时的默认值就是锁定值，所以从开机第一刻起就是对的：

| Kconfig | 默认 | 含义 |
|---|---|---|
| `CONFIG_WSF_LOCK` | `n` | 打开整个机制 |
| `CONFIG_WSF_LOCK_WATERMARK_SCALE_FACTOR` | `125` | `vm.watermark_scale_factor` 锁定值 |
| `CONFIG_WSF_LOCK_SWAPPINESS` | `150` | `vm.swappiness` 锁定值 |

补丁同时改了两个变量的初值：

```
mm/vmscan.c:      int vm_swappiness = 60;                 → CONFIG_WSF_LOCK_SWAPPINESS
mm/page_alloc.c:  static int watermark_scale_factor = 10;  → CONFIG_WSF_LOCK_WATERMARK_SCALE_FACTOR
```

在 `late_initcall` 里登记锁（此时 `/proc` 还没挂载，所以登记而不写值；值已经是
内核里的初值了）。

## 运行时的开关

### sysfs

```
/sys/kernel/wsf_lock/control    0644   写命令
/sys/kernel/wsf_lock/state      0444   读状态
```

命令：

```bash
# 换一个锁定值（会先真正写进去，非法值会被 sysctl 的范围检查拒绝）
echo "lock swappiness 200" > /sys/kernel/wsf_lock/control

# 只写数值也可以，默认就是 lock
echo "watermark_scale_factor 150" > /sys/kernel/wsf_lock/control

# 解锁一个
echo "unlock swappiness" > /sys/kernel/wsf_lock/control

# 全部解锁
echo "unlock all" > /sys/kernel/wsf_lock/control
```

状态：

```bash
cat /sys/kernel/wsf_lock/state
# watermark_scale_factor: effective=125 locked=1 value=125
# swappiness: effective=150 locked=1 value=150
```

`effective` 是内核里当前真正生效的值，`locked` 表示是否被锁着。

### 内核启动参数

```
wsf.lock=watermark_scale_factor=125,swappiness=200
```

开机就登记这些锁。值在第一次写该旋钮时生效（那时 `/proc` 才挂载），所以启动参数
指定的值可能比 Kconfig 默认晚一点点生效。

```
wsf.unlock=1
```

整个机制关掉，一个锁都不登记。用来排查「是不是这个锁搞的鬼」。

> ⚠️ Android 13 以后内核命令行来自 `vendor_boot` 的 bootconfig，`boot.img` 里的
> cmdline 字段是不用的。所以**不要指望靠刷 boot.img 加启动参数**，用 sysfs 那个口。

## 对 KMI / OEM 模块的影响

这一条是硬约束，实现上刻意规避了：

- 新代码在 `kernel/wsf_lock.c`，**没有任何 `EXPORT_SYMBOL`**。`vmlinux.symvers` 里
  不会出现 `wsf_lock_*` 任何符号，vendor 模块无法引用，也就不存在新的 ABI。
- **没有改动任何导出结构体**。`struct ctl_table` 只是被**读**（读 `procname`），
  布局一个字节都没动。
- `android/abi_gki_aarch64`（受保护符号表）没有变化。
- 被改的两个变量 `vm_swappiness`（导出）和 `watermark_scale_factor`（静态）都只是
  **初值**变了，类型和 CRC 不变。

结论：**不影响原厂 `vendor_dlkm` / `system_dlkm` 模块加载**。

## 已知取舍

- 判定粒度是「内核变量」，不是「谁写的」。所有写入者（厂商守护进程、用户脚本、
  第三方 app）一律被拦截，这正是想要的。
- 被拦截的写入在 `/proc/sys/vm/...` 上**看不到任何痕迹**（写成功、值不变）。
  想看厂商到底想写什么，只能自己抓 `dmesg` 或者另开一个观测手段。
- 读回来看到的是锁定值。如果某个组件靠「写完读回确认」来判断是否生效，它会读到
  锁定值而不是它写的值——通常无害，但要心里有数。
- 只能锁 `vm` 这几个 int 旋钮（旋钮名在整棵树里唯一）。想锁别的，需要把名字加进
  `kernel/wsf_lock.c` 的 `wsf_lock_supported[]`。

## 状态

| 项 | 状态 |
|---|---|
| 代码 | ✅ 已实现（`patches/0003-misc-add-wsf-sysctl-lock.patch`） |
| 编译 | ✅ 通过，CI 产物里已校验 `wsf_lock_write_intercept` 存在 |
| KMI / OEM 模块 | ✅ 未新增导出符号，结构体布局未变 |
| 拦截语义 | ✅ 写入返回成功、值不变、读回为锁定值（代码级验证） |
| **真机行为** | ❌ **未在真机验证**（本轮没有设备） |
| 上游 | ❌ 本仓库自研，没有公开上游 |
