# S15｜这不是硬件隔离 —— 信任边界与权限重放

> **Part VI — 收束：失败、边界、演化** · 约 2h · Tier 2 实验（已真跑）
> 承接 S14 残留问题：*guest 能不能通过 backend 做到它在裸机上做不到的事？*
>
> **本讲自包含**：RM 权限模型与四层防护全部写在这里。
> 代码出处以 `文件:行` 标注（virtio-nvgpu 或 ogkm），关键代码已内嵌。
>
> **横向参照**：[`reference/isolation-comparison.md`](../../reference/isolation-comparison.md) ——
> virtio-nvgpu / gVisor nvproxy / HAMi 三方对比（威胁模型、攻击面、沙箱、强制点、泄露面、DoS、隔离强度总表）。
> 本讲讲"这套防护是什么"，那份答"它在同类方案里处于什么位置"。

---

## 1. 问题

S14 展示了一个"四方都成功但语义错了"的失败。本讲问一个更根本的：

> **这套东西的安全边界在哪？**

项目自述很直白：

> "**It isn't hardware isolation.** There's no IOMMU between guest GPU work and the host. The GPU's own MMU separates them, so **the host NVIDIA driver is part of the trusted base**. … passthrough or vGPU is stronger."
>
> "It's roughly the same trust boundary Docker containers have."

三个具体问题：

1. **backend 以服务账号跑在 host 上。** RM 会答应它很多请求 —— 那些请求若来自 guest 自己的 uid 会被拒。**这算不算提权？**
2. **RM 的权限模型能直接拿来用吗？** 它回答的是什么问题？
3. **`flags == 0` 为什么是最特权？** 这个陷阱怎么防？

---

## 2. RM 没有自己的身份系统，它借用 Linux 的

**这是理解任何 GPU 代理的前提。** 谁发起 ioctl，RM 就拿谁的 uid 和 capability 判特权。

### 2.1 凭据链【已核实，ogkm 580.126.20】

这条链很短，但整个权限模型都建立在它上面：

```
ioctl(fd, NV_ESC_RM_CONTROL, ...)
  │
  ▼  escape.c:304   （另两处相同：entry_points.c:187、deprecated_context.c:180）
secInfo.privLevel = osIsAdministrator() ? RS_PRIV_LEVEL_USER_ROOT : RS_PRIV_LEVEL_USER;
  │
  ▼  os.c:614-617 → os-interface.c:377-381 → nv-linux.h:536
#define NV_IS_SUSER()   capable(CAP_SYS_ADMIN)          ← ★ 就是这一句
  │
  ▼  control.c:677  rmControlValidateClientPrivilegeAccess(cmd, ctrlFlags, pSecInfo)
  ├─ :686-698   if (ctrlFlags & RMCTRL_FLAGS_PRIVILEGED /*0x4*/)
  │                 if (privLevel < RS_PRIV_LEVEL_USER_ROOT) → INSUFFICIENT_PERMISSIONS
  └─ :702-711   if (!(ctrlFlags & (NON_PRIVILEGED|PRIVILEGED|INTERNAL)))  // flags==0 即 KERNEL_PRIVILEGED
                    if (privLevel < RS_PRIV_LEVEL_KERNEL)     → INSUFFICIENT_PERMISSIONS
```

class 分配是平行的另一条，`alloc_free.c:612` `_serverAllocValidatePrivilege()`：

```
:622-628   三个 ALLOC_* 位一个都没设 → 直接拒（NVOC 漏标，GPUSWSEC-1560），并打 warning
:649-658   RS_FLAGS_ALLOC_PRIVILEGED        → 要 >= RS_PRIV_LEVEL_USER_ROOT
:662-671   RS_FLAGS_ALLOC_KERNEL_PRIVILEGED → 要 >= RS_PRIV_LEVEL_KERNEL
```

**注意 `capable(CAP_SYS_ADMIN)` 查的是发起 syscall 那个进程的 `cap_effective`。**

### 2.2 两层，不是一个

| | 是什么 | 谁定义 | 与 Linux 进程权限的关系 |
|---|---|---|---|
| **Linux DAC / capability** | 能不能 `open("/dev/nvidia*")`；以及 RM 判特权的**输入** | 内核 | 就是它本身 |
| **RM 特权模型** | 哪个 control / class 可用 | NVIDIA（NVOC flags） | **借用** Linux 凭据；RM 自己没有身份系统 |

于是任何把 RM 放到代理后面的方案都必须做**两件事，缺一不可**：

1. **把自己降权** —— 因为代理进程的 Linux 权限会**直接变成每个 guest 的 RM 权限**。
2. **自己重放 RM 的规则表** —— 因为即使代理无权，它和 guest 仍然是**不同的 principal**。

第 2 件事还有一层 RM 覆盖不到的东西：**RM 的规则回答的是"本地用户能不能问本地机器"，而代理场景下问的是别的机器。**

**权限只能单向丢失。guest 里的 root 不会让任何特权命令变得可用。**

### 2.3 RM 的权限模型里没有「多租户」

RM 的每条规则回答的都是同一个问题：**一个本地用户能不能问本地机器。**

在裸机上这个问答自洽 —— 你在这台机器上，你问这台机器的事。它从来没被要求回答「**一个租户能不能问宿主机的机器**」，因为 **RM 的世界里没有租户**。

具体后果：`libnvidia-ml` 的很多查询会返回**关于 host 的信息**。`NV2080_CTRL_CMD_GPU_GET_PIDS` 等命令 RM 认为**非特权**，但答的是 **host 的进程列表**。

**"非特权" ≠ "无害"。** 任何代理方案都必须在 RM 之外自己补上这一维。

---

## 3. 为什么降权不够：另一个 principal

**§2.1 那条链上没有任何一处能读到"guest 里的 uid"。**

在代理架构里，真正对 host `nvidia.ko` 发起 ioctl 的**是 backend 进程，不是 guest**。

`gen/src/rmallow/mod.rs:8-12`：

> "A control RM would have refused to the guest's own uid **it will run for the backend without complaint**. So the backend applies RM's rule itself."

`SECURITY.md:33-36` 从用户视角重述：

> "**Privileged RM calls.** NVIDIA's RM decides privilege by who called it, and that's the backend, not the guest. So the backend applies RM's rules itself. The allowlist is generated from RM's own tables, never hand-written."

**所以代理必须自己重放 RM 的权限判定。这不是可选的加固，是必需的功能** —— 否则 guest 就自动获得了 backend 的全部特权。

而 backend 的特权可以很高。`device/src/posture.rs:5-11`：

> "The host NVIDIA driver takes a caller's privilege from its credentials: RM treats a process with `CAP_SYS_ADMIN` as an administrator, and every guest process's RM calls are made by this process. A backend running as root therefore makes every guest process an RM administrator, which among other things **lets it map all of BAR0 read-write**."

**BAR0 是寄存器空间且没有页表保护** —— 能读写它基本等于能控制整张卡（改页表、改 channel 调度、绕过 GPU MMU）。

> 【标注】"map all of BAR0" 是仓库自述。可追到的两块拼图：给出 BAR0 寄存器偏移的 control
> （如 `NV2080_CTRL_CMD_GPU_GET_ENGINE_RUNLIST_PRI_BASE` = `0x20800179`，NVOC flags 恰为 `0x4`）是 `PRIVILEGED` 的；
> MMIO 映射的门禁是一句 `!osIsAdministrator()`（`osmemdesc.c:452-466`，注释 "Don't allow MMIO mappings for unprivileged users"）。
> 方向一致，但具体说法按【文档自述】处理。

---

## 4. 四层防护

### 第 1 层：posture（`device/src/posture.rs`）

- **拒绝以 root 或 CAP_SYS_ADMIN 启动**
- 然后 `drop_all()` 丢掉所有 capability
- 设置 `no_new_privs`

**本机实测日志**：
```
INFO device::posture] privileges: uid 1001, capabilities effective 0x0,
                      permitted 0x0, no_new_privs set
```

### 第 2 层：sandbox（`device/src/sandbox.rs`）

**进入时机很关键**（`sandbox.rs:2-4`）：

> "The backend's sandbox, entered once its listening socket is bound and **before any thread is started or any guest message is read**."

而且**必须单线程**（`sandbox.rs:28-30`）：

> "Landlock has no way to reach threads that already exist, so `enter` must run while the process is single-threaded; **it checks**."

两个子层：

| 子层 | 限制什么 | 具体规则 |
|---|---|---|
| **Landlock** | **能打开什么** | 本 guest 被服务的 GPU 节点可读写且带 `FS_IOCTL_DEV`；NVIDIA 的 procfs/sysfs 只读；文件系统其他地方一律不可达；TCP 与向其他进程发信号也被拒 |
| **seccomp** | **能调什么 syscall** | 约 100 条白名单：无可执行映射（禁 `exec`、禁 `mmap PROT_EXEC`）、可建线程但不能建进程、禁 ptrace/bpf/io_uring/userfaultfd、socket 靠参数检查限制为 AF_UNIX |

**为什么 seccomp 在这里帮不上 ioctl 的忙**（`sandbox.rs:15-21`）：

> "seccomp does not filter ioctl command numbers. UVM's are plain integers rather than `_IO`-encoded, so there is no namespace byte to match on, and **a filter cannot follow the pointer a command carries**. Which files an ioctl can reach is Landlock's rule instead (`FS_IOCTL_DEV` on the GPU nodes and on nothing else), and which commands reach the driver is the ABI profile's and the RM tables' job, **in the backend itself**."

**这与 gVisor 提案的论证是同一个道理**：seccomp 看不见 ioctl 的参数内容，所以必须在应用层做白名单。

**失败即拒绝**（`sandbox.rs:23-26`）：

> "A kernel without one of them is **refused at start with the reason; there is no flag to go on without**."

两个都不需要 user namespace，所以 Ubuntu 23.10+ 对非特权 user namespace 的 AppArmor 限制不适用。

> ⚠️ **本实验环境的诚实标注**：本机 host 内核 **`# CONFIG_SECURITY_LANDLOCK is not set`**，
> backend 因此拒绝启动（**fail-closed 生效，正是本节说的行为**）。
> 实验用了项目自带的 **TEST-ONLY** 开关 `NVGPU_ALLOW_NO_LANDLOCK=1`（经用户确认）。
> 该开关的注释自标 "Do NOT set this in production"，**与上面那句"没有开关可以绕过"直接矛盾** ——
> 它是 bring-up 期的临时措施，不是设计的一部分。
> **本环境只演示了 seccomp 那一半（实测 139 条指令），Landlock 路径约束未生效。**
> **不得声称演示了完整四层。**

### 第 3 层之前：选表

`NV_ESC_CHECK_VERSION_STR` 本来是 UMD 用来和 KMD 核对版本的。本项目把它变成**发现 host 驱动版本的手段**：

- backend 强制把 `Cmd` 字段改成 `'2'`（`device/src/nvidia/simple.rs:50-54`）
- 从回复读出版本串，据此选定整套 ABI 表（`device/src/nvidia/ioctl.rs:13-49`，`learn_driver_version`）

**版本不匹配的处理是"拒绝启动"，不是"尽力兼容"**：

```rust
// device/src/nvidia/mod.rs:524-556（节选）
let Some(t) = abi::versions::table_for(v) else {
    return Err(format!("host driver {v} is older than every ABI profile"));
};
// ... rmctrl / rmallow / uvm / osdesc 逐个检查，任一缺失即 Err
```

### 第 3 层：两道门 —— ABI 门与规则门

**规则门的顺序**（`gen/src/rmallow/mod.rs:334-398` 的 `Selected::ctrl_rule`，严格对齐 RM 自己的 `_nv04ControlWithSecInfo`）：

```
1. DENY 列表            ← 手写，8 条，无条件拒绝
2. deprecated 表        ← 命中即终局（重写到新版本命令，或拒绝）
3. GSS 规则             ← 位模式判定 + 尺寸上限（S12 §7）
4. 导出方法表 (CTRL)     ← NVOC flags 提取的结果
5. BINAPI catch-all 区间 ← 兜底
```

**顺序很重要**：DENY 在表之前检查，因为那 8 条命令在 RM 表里**是允许的**，必须抢先拒绝。

**ABI 门**（`device/src/nvidia/ioctl.rs:224-239`）返回**五值枚举而不是布尔**：

```rust
pub fn check_abi(&self, escape: u32, param_size: u32) -> AbiCheck {
    let Some(table) = self.abi else { return AbiCheck::NoProfile };
    let Some(entry) = abi::versions::lookup(table, escape) else {
        return AbiCheck::UnknownEscape
    };
    match entry.param_size {
        None => AbiCheck::VariableLength,
        Some(expected) if expected == param_size => AbiCheck::Ok,
        Some(expected) => AbiCheck::SizeMismatch { expected, actual: param_size },
    }
}
```

四种非 `Ok` 各有含义，**但只有 `SizeMismatch` 和 `UnknownEscape` 会导致拒绝**：

| 结果 | 含义 | 拒绝？ |
|---|---|---|
| `NoProfile` | 根本没选到表 | **否** —— `CHECK_VERSION_STR` 本身就是最早发出的几条 ioctl 之一，拒了它就永远选不到表 |
| `UnknownEscape` | 这个 release 没定义这条 escape | **是** |
| `SizeMismatch` | 定义了但尺寸不对 | **是** |
| `VariableLength` | 表里 `param_size` 是 `None` | 否，交后续逻辑 |

它的文档注释解释了为什么这个检查不能省略：

> "Without a check it surfaces as **corrupt GPU state rather than an error**."

运行期还有三道尺寸检查：参数块尺寸必须精确等于 RM 的（`CtrlAllow::Exact`）或在拷贝上限内（`UpTo`，用于 GSS）；调用者声明的尺寸 == 实际发送的尺寸；分配命令的 params 必须匹配 `params_size`/`params_required`。

### 规则从哪来：提取器的判据

**control 命令** —— 允许当且仅当：
- ✅ `RMCTRL_FLAGS_NON_PRIVILEGED` **置位**
- ❌ `PRIVILEGED` / `INTERNAL` / `PRIVILEGED_IF_RS_ACCESS_DISABLED` 均不置位

**class 分配** —— 允许当且仅当：
- ✅ `RS_FLAGS_ALLOC_NON_PRIVILEGED` 置位
- ❌ `RS_FLAGS_INTERNAL_ONLY` / `ALLOC_PRIVILEGED` / `ALLOC_KERNEL_PRIVILEGED` 均不置位

**一个命令被多个 class 导出且 flags 不同时，最严者胜。**

### `flags == 0` 为什么是最特权

源码证据（ogkm）：
```
control.h:175              RMCTRL_FLAGS_KERNEL_PRIVILEGED   0x000000000   ← 0
resource_desc_flags.h:27   RS_FLAGS_NONE                    0             ← 0
control.h:205              RMCTRL_FLAGS_NON_PRIVILEGED      0x000000008
resource_desc_flags.h:50   RS_FLAGS_ALLOC_NON_PRIVILEGED    NVBIT(8)
```

**直觉上"没有任何标志位"= 无限制。RM 的编码恰恰相反 —— 它是最高特权。**

`gen/rmallow_extract.py:29-31`：

> "`RMCTRL_FLAGS_KERNEL_PRIVILEGED` and `RS_FLAGS_NONE` are **both 0**, so an entry with no bits set is **the most privileged thing in RM's table, not the least**."

所以规则必须写成"**测试 non-privileged 位被置位**"，而非"测试 privileged 位没被置位"：

```
允许 ⟺ (flags & NON_PRIVILEGED) != 0  &&  (flags & 各种 PRIVILEGED/INTERNAL) == 0
```

写成 `flags == 0 → 允许` 会放行 RM 表里**所有最特权的命令**。

### catch-all：一整片命令押在一个判断上

因为 class 在命令号高 16 位，`CATCH_ALL` 只需一个 `AllowRange` 就能覆盖一整个 class：

```rust
/// Classes whose control entry point forwards whatever it is handed. The
/// privilege is the class's, and the class table above already applied it.
pub static CATCH_ALL: &[AllowRange] = &[
    AllowRange::new(0x2081), // NV2081_BINAPI
];
```

`0x2081xxxx` 的任何命令都命中 —— 因为 BINAPI 的 control 入口是 `binapiControl`，它把手上的命令和参数块**原样转给 GSP**，**没有导出的方法条目**，所以 CTRL 表里一条都没有。

> No exported-method entry anywhere. … Permitting the range rests entirely on **the class table having permitted the class**.

**这一整片命令的权限，全部押在"class 表放不放 `0x2081`"这一个判断上** —— 而它之所以可靠，正是因为命令号高 16 位就是 class（S6）。

### 非精确表：drift refusal

`gen/src/rmctrl/mod.rs:163-207` 定义 `Selected { table, exact }`：

> "`exact`: The host release has a table of its own. When false the table is an older release's, and what it says about a newer release's controls is **an assumption rather than a reading**."

**危险场景**：host 是 600.x，表是 595 的。600 新增了一个带内嵌指针的 control，而 595 的表对此一无所知 —— 于是 backend 会**原样转发**，把 guest 的指针直接交给 RM。**这正是"no guest address reaches RM"这条不变量的破口。**

**解法叫 drift refusal**：当表非 exact 时，凡是**被任何一个 release 的表描述过**、却没被**当前选中的表**描述的 control，一律拒绝。**宁可误拒，不可漏放。**

> "forwarding it on the strength of an older table's silence is **the one thing this module exists to prevent**."

**一个兼容性缺口值得知道**：`gen/src/versions/`（前端 ioctl 尺寸）**只有 3 张表**（535.129.03、580.178.04、595.71.05），而 rmctrl/rmallow/uvm/osdesc/vidmem 各有 5 张。且 `versions` 模块**没有 `exact` 标志**，所以它的 nearest-older 回退是**静默的**。

这不是安全漏洞 —— 每条 ioctl 仍过 `check_abi`，尺寸不符就拒，fail-closed。但它是兼容性缺口：615 上某个前端 escape 尺寸若变了，那条 ioctl 会被拒，guest 少一个功能。

### 第 3 层最后一块：8 条手写 DENY

`gen/src/rmallow/mod.rs:166-208`。表头注释：

> "RM marks all of these non-privileged, and for RM's own purposes that is right: on a normal machine they tell a local user about **the machine they are already on**. Here the machine is the host, and the caller is a guest, so the same answers are **a different thing entirely**."

| 命令号 | 名称 | 泄露什么 |
|---|---|---|
| `0x2080018d` | `NV2080_CTRL_CMD_GPU_GET_PIDS` | **host 上所有打开了 GPU 的进程的 pid** |
| `0x2080018e` | `NV2080_CTRL_CMD_GPU_GET_PID_INFO` | 上述某个 pid 的详细信息 |
| `0x00000b02` | `GPUACCT_GET_ACCOUNTING_STATE` | GPU 记账是否开启 |
| `0x00000b03` | `GPUACCT_GET_PROC_ACCOUNTING_INFO` | 某进程的记账数据 |
| `0x00000b04` | `GPUACCT_GET_ACCOUNTING_PIDS` | 记账记录过的 pid 列表 |
| `0x00000b06` | `GPUACCT_GET_PROC_ACCOUNTING_INFO_V2` | 同 0b03 的 V2 |
| `0x00000901` | `NV0000_CTRL_CMD_SET_SUB_PROCESS_ID` | 让调用者在 backend 的 client 里**自称是别的身份** |
| `0x00000902` | `DISABLE_SUB_PROCESS_USERD_ISOLATION` | **关掉 host 上的一个隔离机制** |

> "The matching setters are privileged in RM already; these three reads are not."
> "A guest does not get to switch off an isolation mechanism on the host."

**这 8 条是整套权限表里唯一手写的部分**，其余 741 条 control + 147 条 class 全部由 `rmallow_extract.py` 生成：

> "Generated by `gen/rmallow_extract.py`, which reads each release's own headers and compiles a probe against them. **Nothing here is transcribed.**"

### 第 4 层：配额

`--caps`（能力门控）与 `--vram-limit-mib`（显存限额）。

`--help` 实测：limit "is announced in device config, so **a VMM given one refuses to start a guest on a backend that is not enforcing it**" —— **双向确认**。

**已知局限**：`--vram-limit-mib` misses memory RM allocates internally，**每 guest 几十 MiB**。配额是近似值。

---

## 5. 合起来看：一个特权命令的十步

一个需要特权的请求从 guest 发出后，会死在 `serve_ioctl()`（`device/src/nvidia/ioctl.rs:332-663`）的某一步：

| # | 步骤 | 位置 | 拒绝时的编码 |
|---|---|---|---|
| ① | payload 长度自洽 | `:333-350` | `hdr.status = -EINVAL` |
| ② | 取 host_fd | `:370-373` | `Status::BadHandle` |
| ③ | 按 namespace 计数（**拒绝也计数**） | `:378-392` | — |
| ④ | UVM 文件转 UVM 分支 | `:398-400` | 见下 |
| ⑤ | **ABI 门**（仅 `ioc_type == 'F'`） | `:404-435` | `hdr.status = -EINVAL` |
| ⑥ | `nvidia-modeset`（`'m'`） | `:438-473` | 自称 "a gap and not a decision" |
| ⑦ | `nvidia-drm`（`'d'`） | `:495-519` | — |
| ⑧ | `ioc_type != 'F'` → 原样透传 | `:526-528` | — |
| ⑨ | `RM_CONTROL`：DENY → 表 → GSS → 尺寸 | `:564-588` | NVOS54 @28 = `0x56` |
| ⑨ | `RM_ALLOC`：`--caps` → rmallow class → 尺寸 | `:593-631` | NVOS64 @40 = `0x22` |
| ⑩ | 其余 escape 透传 | `:648-661` | host 的 errno |

**这是 dispatch 层的顺序**；⑨ 内部还有 rule 层的顺序（§4 的五步），**两者不要混**。

**注意 ⑤ 在 ⑨ 之前**：很多特权入口根本走不到权限判定。例如 `NV_ESC_RM_LOCKLESS_DIAGNOSTIC`（`0x5F`，NVIDIA 用一句 `if (!osIsAdministrator())` 拒），它**不在** versions 表的 24 个条目里 → `check_abi` 返回 `UnknownEscape` → 以 `-EINVAL` 拒。

⑩ 是最后的兜底：真漏到 host 的，由 host driver **用 backend 的无权身份**拒。**这道网是免费的，posture 降权一次就全覆盖。**

### 两种"失败"编码在不同地方 ★ 最容易搞混

| 拒绝来源 | `MsgHeader.status` | 参数块里的 status word | guest `ioctl()` 返回 |
|---|---|---|---|
| rmallow 拒的 control | **0** | NVOS54 @28 = `0x56` | **0** |
| rmallow / `--caps` 拒的 class | **0** | NVOS64 @40 = `0x22` | **0** |
| ABI 门拒的 escape | **`-EINVAL`** | 不涉及 | **`-1`**, `errno=EINVAL` |
| host 拒的 | **`-EPERM`** 等 | 或 status word | **`-1`** |

guest 驱动侧（`driver/virtio_gpu_nv.c:2243-2256`）：

```c
ret = (int)(s32)le32_to_cpu((__le32)resp->hdr.status);          // = 0
if (copy_to_user(uarg, resp_buf + sizeof(*resp), sizeof(params)))  // ← 无条件拷回
    ret = -EFAULT;
return ret;                                                      // = 0
```

`hdr.status == 0` → `ret = 0` → 被改写过的参数块（含 `status = 0x22`）照样 `copy_to_user`。**这正是 NVIDIA 用户态库检查的地方。**

`nested.rs:433-437` 记了一次踩坑：

> A control call routinely comes back rc=0 with a failure in the NVOS54 status word, and the caller believes the status, not the rc. **Counting non-zero rc told us every call succeeded while the ICD was reading refusals.**

**→ 这与 S3 的核心论断（status 独立于 ioctl 返回值）在此闭环。**

**UVM 是例外**：`/dev/nvidia-uvm` 上没有这套东西（`uvm_ioctl.h` carries no flags word），能查的只有号码、精确尺寸和 fd 位置，**特权这一维复刻不了**，只能靠 ⑩ 兜底。

---

## 6. 一个具体失败：guest 是 root 也没用

RM 有一对**同功能、不同特权**的 class（ogkm `resource_list.h:440-461`）：

```c
NV2081_BINAPI             (0x2081)   RS_FLAGS_ALLOC_NON_PRIVILEGED   // NVBIT(8)
NV2082_BINAPI_PRIVILEGED  (0x2082)   RS_FLAGS_ALLOC_PRIVILEGED       // NVBIT(9)
```

`0x2081` 在 backend 的 `CATCH_ALL` 里；`0x2082` **五个 profile 里全是 0 命中**。

guest 里的 root 发 `RM_ALLOC{hClass=0x2082}`：

```
guest (uid=0，在 guest 里是真的 root)
  │  ioctl → virtqueue          ← 凭据到此为止，virtqueue 上没有承载它的字段
  ▼
backend (uid=1001，capability 全清)
  ├─ 闸 1  class = param_in[12..16] = 0x2082
  │        rm_class_refusal() → class_entry(0x2082) = None
  │        refuse_alloc() → NVOS64.status = NV_ERR_INVALID_CLASS (0x22)
  └─ ✗ host driver 一次都没被调用
  ▼
guest: ioctl() 返回 0，NVOS64.status = 0x22
```

**即使把闸 1 拆了**，闸 2 也会拒：`alloc_free.c:649-658` 拿到的 `privLevel` 来自 backend 的 `capable(CAP_SYS_ADMIN)`，是 `RS_PRIV_LEVEL_USER`。

**失败是静默的**（`ioctl.rs:51-56`）：

> The ioctl succeeds and RM's own status word says INVALID_CLASS, which is what RM answers for a class the GPU does not have. Drivers probe for engines that way and fall back; **an errno instead reads as a broken device**.

`0x22` 与"这块卡没有这个引擎"是同一个答案，guest 里看不到 "permission denied"。

**这不是缺陷，是设计意图**：guest 里的 root 是 *guest* 的 root，卡不是它的。跑不了的那批（persistence mode、compute mode、ECC 开关、`NVC371_DISP_SF_USER`、`LOCKLESS_DIAGNOSTIC`）全是**整机级**操作 —— guest A 若能把整卡设成 `EXCLUSIVE_PROCESS`，guest B 的负载当场就崩。它们该在 host 上、起 guest 之前做。

**反过来说，posture 拒绝以 root 启动也就有了着落**：root backend 让闸 2 整个消失，那 **55 个** `RS_FLAGS_ALLOC_PRIVILEGED` 的 class、所有 flags 带 `0x4` 的 control、以及任意 MMIO 范围的注册映射，会对每一个 guest 打开，只剩闸 1 那张表兜着。

> 55 这个数字实测于 ogkm 580.126.20 的 `resource_list.h`：209 个 `RS_ENTRY` 中，
> `ALLOC_NON_PRIVILEGED` 146（70%）、`ALLOC_PRIVILEGED` 55、`ALLOC_KERNEL_PRIVILEGED` 5、一个特权位都没设 3。
> **那 3 个不是漏标 —— 它们正是 `NV01_ROOT` / `NV01_ROOT_NON_PRIV` / `NV01_ROOT_CLIENT`**：
> client 分配走 `serverAllocClient` 而不是 `serverAllocResourceUnderLock`，因此到不了那个检查（S5）。

---

## 7. 可观测性

> "The backend counts every refusal and prints the totals when a guest exits."

启动时打印规模（`device/src/nvidia/mod.rs:560-580`）：
```
host driver {v}: {N} RM controls carry a pointer RM dereferences
host driver {v}: RM exports {M} controls and {K} classes to an unprivileged caller, less 8 refused under every cap
host driver {v}: ABI profile selected, {T} escapes
```

**本机实测（595.99.02）**：`37` 个带指针的 control、**`741` controls / `147` classes**、`24` escapes。
（615.71.09 则是 756 / 154。）

---

## 8. 实验（Tier 2，已真跑）

### 8.1 allowlist 拒绝的活体证据 ★

**不需要专门构造特权调用 —— guest 里跑 `nvidia-smi` 就会自然触发。**

backend 日志实测：
```
WARN device::nvidia::ioctl] RM_CONTROL cmd 0x2080018d refused:
     NV2080_CTRL_CMD_GPU_GET_PIDS answers about the host, not this guest
WARN device::nvidia] NvidiaBackend::teardown:
     refused by the RM allowlist: RM_CONTROL cmd 0x2080018d x12
```

**这正是 §2.3 与 §4 的 8 条 DENY 的活体演示**：
- RM 自己认为它非特权（在生成的 allowlist 里）
- 但 backend 的 **8 条手写 DENY** 之一拦下了它
- 拒绝理由明确写着 **"answers about the host, not this guest"**
- 一次 `nvidia-smi` 触发 **12 次**

**注意 `0x2080018d` 的位模式**：`[15:8] = 0x01`，bit15=0 → **普通命令**，走 NVOC flags，不是 GSS-legacy（S12 §7）。**两条不同的拒绝路径在此交汇。**

### 8.2 第 1、2 层实测

```
INFO device::posture] privileges: uid 1001, capabilities effective 0x0,
                      permitted 0x0, no_new_privs set
INFO vhost_user_nvgpu] sandbox: landlock ABI 0, 139 seccomp instructions
```
→ 降权到 uid 1001、capabilities 全 0、no_new_privs、**139 条 seccomp 指令**。
**Landlock ABI = 0**（见 §4 的诚实标注）。

### 8.3 能力门与配额

```sh
./scripts/rig/rig.sh caps                      # 每个 cap 集合恰好显示应有的节点
BACKEND_ARGS="--caps graphics,compute,video,utility --vram-limit-mib 512" \
GUEST_ARGS="VRAM_LIMIT_MIB=512" \
  ./scripts/rig/rig.sh probe rig-probe-vramlimit.sh
```

判据：`nvidia-smi`、Vulkan heap、CUDA **三方都报 N**；分配到 N 即 OOM；无限制时跑到卡的实际大小。
**注意实测可能超出 N 几十 MiB**（RM 内部内存，已知局限）。

### 8.4 延伸（学生自己做）

1. **guest 里以 root 发 `RM_ALLOC{hClass=0x2082}`** → 应得 `ioctl()=0` 但 `NVOS64.status=0x22`，**host 一次都没被调用**
2. **逐条读那 8 条 DENY**，说明为什么生成规则抓不到每一条
3. **guest 里跑 `nvidia-smi` 看进程列表是 guest 的还是 host 的** → 验证 §2.3
4. 用 S3 的 sniffer 抓一个被拒的调用，确认 backend 写的是 **status 而非 errno**
5. **读 [`reference/isolation-comparison.md`](../../reference/isolation-comparison.md) §5–§6**，回答：
   为什么"显存 limit 是 per-VM 自律而非全局配额"是本项目**最弱的一环**？
   为什么同一招（骗应用看到的总量）在 RM 层要改**三处**、在 `libcuda` 层只需改**一处**？
6. **读该文 §10**，回答：为什么"host 不可信"这个目标**只有 VM 方案在架构上存在**，而容器方案连选项都没有？

---

## 9. 残留问题

信任边界清楚了：不是硬件隔离，host 驱动在信任基里，backend 必须自己重放权限规则并补上"多租户"这一维。

但第 3 层防护依赖那些表，而 S6 已经证明 **sizeof 会随 release 漂移**。最后一个长线问题：

> **整套版本知识怎么管理？**
> 为什么 rmctrl 用静态表（guest 也自带一份），而 alloc_sizes 用活表？
> 而且 **本机跑的 595.99.02 根本不在那 5 个版本里** —— 会发生什么？

→ **S16｜ABI 会变，怎么办？—— 活表与 drift refusal**（回收 S6 长线残留，并回到 S1）

---

## 附：本讲的第一性原理链条

```
RM 没有自己的身份系统，借用 Linux 凭据
  → capable(CAP_SYS_ADMIN) 查的是**发起 syscall 的进程**
  → 代理架构里那是 backend，不是 guest
      → 降权不够：backend 与 guest 是不同 principal
      → 必须自己重放 RM 规则表

RM 规则回答"本地用户能不能问本地机器"
  → **RM 世界里没有租户**
  → "非特权" ≠ "无害"（GET_PIDS 答 host 进程列表）
      → 必须补 8 条手写 DENY

没有 IOMMU → GPU 直接 DMA 到 host 物理地址
  → 隔离靠 GPU 自己的 MMU
  → MMU 正确性由 host NVIDIA 驱动保证
      → **host 驱动在信任基里**，backend 加固弥补不了

flags == 0 是 KERNEL_PRIVILEGED / RS_FLAGS_NONE
  → 直觉反了
  → 判据必须测 NON_PRIVILEGED **被置位**
  → 一个 cmd 被多 class 导出时**最严者胜**

seccomp 看不见 ioctl 参数内容
  → 命令白名单必须在应用层（backend 自己）做
  → Landlock 管"能开哪些文件"，seccomp 管"能调哪些 syscall"

四层：posture（拒 root）→ sandbox（先锁再开设备，单线程）
      → 选表（缺表拒启动）+ ABI 门 + 规则门 + 8 条 DENY
      → 配额（VMM 与 backend 双向确认；近似值）

两种失败编码在不同地方
  → rmallow 拒：hdr.status=0，参数块 status=0x56/0x22，ioctl 返回 0
  → ABI 门拒：hdr.status=-EINVAL，ioctl 返回 -1
      → 与 S3 "status 独立于返回值" 闭环
```