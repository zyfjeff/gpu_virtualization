# S15 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`。机制讲解见 [README.md](README.md)。

---

## 1. RM 怎么知道调用者是谁（整条链）

**ogkm `escape.c:304`**（另两处相同：`entry_points.c:187`、`deprecated_context.c:180`）：

```c
secInfo.privLevel = osIsAdministrator() ? RS_PRIV_LEVEL_USER_ROOT : RS_PRIV_LEVEL_USER;
```

**ogkm `nv-linux.h:536`**（经 `os.c:614-617` → `os-interface.c:377-381`）：

```c
#define NV_IS_SUSER()   capable(CAP_SYS_ADMIN)          // ★ 就是这一句
```

**ogkm `control.c:677`** `rmControlValidateClientPrivilegeAccess(cmd, ctrlFlags, pSecInfo)`：

```
:686-698   if (ctrlFlags & RMCTRL_FLAGS_PRIVILEGED /*0x4*/)
               if (privLevel < RS_PRIV_LEVEL_USER_ROOT) → INSUFFICIENT_PERMISSIONS
:702-711   if (!(ctrlFlags & (NON_PRIVILEGED|PRIVILEGED|INTERNAL)))  // flags==0 即 KERNEL_PRIVILEGED
               if (privLevel < RS_PRIV_LEVEL_KERNEL)     → INSUFFICIENT_PERMISSIONS
```

**读什么**：**`capable()` 查的是发起 syscall 那个进程**。代理架构里那是 **backend**，不是 guest。
**链上没有任何一处能读到 guest 的 uid。**

class 分配是平行另一条，**ogkm `alloc_free.c:612`** `_serverAllocValidatePrivilege()`：

```
:622-628   三个 ALLOC_* 位一个都没设 → 直接拒（NVOC 漏标，GPUSWSEC-1560）+ warning
:649-658   RS_FLAGS_ALLOC_PRIVILEGED        → 要 >= RS_PRIV_LEVEL_USER_ROOT
:662-671   RS_FLAGS_ALLOC_KERNEL_PRIVILEGED → 要 >= RS_PRIV_LEVEL_KERNEL
```

---

## 2. flags == 0 是最特权（源码证据）

**ogkm `src/nvidia/inc/kernel/rmapi/control.h`**：

```c
#define RMCTRL_FLAGS_KERNEL_PRIVILEGED                0x000000000   // :175  ← 0
#define RMCTRL_FLAGS_PRIVILEGED                       0x000000004   // :199
#define RMCTRL_FLAGS_NON_PRIVILEGED                   0x000000008   // :205
#define RMCTRL_FLAGS_PRIVILEGED_IF_RS_ACCESS_DISABLED 0x000000020   // :224
#define RMCTRL_FLAGS_INTERNAL                         0x000000080   // :236
```

**ogkm `src/nvidia/src/kernel/rmapi/resource_desc_flags.h`**：

```c
#define RS_FLAGS_NONE                      0          // :27  ← 0
#define RS_FLAGS_INTERNAL_ONLY             NVBIT(7)   // :43
#define RS_FLAGS_ALLOC_NON_PRIVILEGED      NVBIT(8)   // :50
#define RS_FLAGS_ALLOC_PRIVILEGED          NVBIT(9)   // :52
```

**本项目 `gen/rmallow_extract.py:29-31`**：

> "`RMCTRL_FLAGS_KERNEL_PRIVILEGED` and `RS_FLAGS_NONE` are **both 0**, so an entry with no bits set is **the most privileged thing in RM's table, not the least**."

**读什么**：判据必须写成
```
允许 ⟺ (flags & NON_PRIVILEGED) != 0 && (flags & 各种 PRIVILEGED/INTERNAL) == 0
```
写成 `flags == 0 → 允许` 会放行**所有最特权命令**。防护在 `rmallow_extract.py:104-110` 与 `gen/src/rmallow/mod.rs:26-29`。

---

## 3. 第 1 层 posture

**`device/src/posture.rs:5-11`**：

> "The host NVIDIA driver takes a caller's privilege from its credentials: RM treats a process with `CAP_SYS_ADMIN` as an administrator, and every guest process's RM calls are made by this process. A backend running as root therefore makes every guest process an RM administrator, which among other things **lets it map all of BAR0 read-write**."

**读什么**：BAR0 是寄存器空间且**无页表保护** —— 能读写它基本等于控制整张卡。
所以拒绝 root / CAP_SYS_ADMIN 启动，然后 `drop_all()`，设 `no_new_privs`。

本机实测日志：`privileges: uid 1001, capabilities effective 0x0, permitted 0x0, no_new_privs set`。

---

## 4. 第 2 层 sandbox：时机与单线程

**`device/src/sandbox.rs:2-4`**：

> "The backend's sandbox, entered once its listening socket is bound and **before any thread is started or any guest message is read**."

**`sandbox.rs:28-30`**：

> "Landlock has no way to reach threads that already exist, so `enter` must run while the process is single-threaded; **it checks**."

**`sandbox.rs:15-21`** —— 为什么 seccomp 帮不上 ioctl：

> "seccomp does not filter ioctl command numbers. UVM's are plain integers rather than `_IO`-encoded, so there is no namespace byte to match on, and **a filter cannot follow the pointer a command carries**. Which files an ioctl can reach is Landlock's rule instead (`FS_IOCTL_DEV` on the GPU nodes and on nothing else), and which commands reach the driver is the ABI profile's and the RM tables' job, **in the backend itself**."

**`sandbox.rs:23-26`**：

> "A kernel without one of them is **refused at start with the reason; there is no flag to go on without**."

**读什么**：**Landlock 管"能开哪些文件"，seccomp 管"能调哪些 syscall"，命令白名单必须在 backend 应用层做。**

> ⚠️ **与 TEST-ONLY 开关的矛盾**：`sandbox.rs:216-223` 的 `NVGPU_ALLOW_NO_LANDLOCK=1`
> 与上面那句"没有开关可以绕过"**直接矛盾**。注释自标 "TEST-ONLY" / "Do NOT set this in production"，
> 是 bring-up 期临时措施，不是设计的一部分。本实验环境用了它（经用户确认），
> **只演示了 seccomp 那一半（139 条指令），Landlock ABI = 0**。

---

## 5. 第 3 层：选表与 ABI 门

**`device/src/nvidia/mod.rs:524-556`**（节选）：

```rust
let Some(t) = abi::versions::table_for(v) else {
    return Err(format!("host driver {v} is older than every ABI profile"));
};
// ... rmctrl / rmallow / uvm / osdesc 逐个检查，任一缺失即 Err
```

**`device/src/nvidia/ioctl.rs:224-239`** —— 五值枚举：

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

**读什么**：只有 `SizeMismatch` 与 `UnknownEscape` 拒绝（`ioctl.rs:428`）。
**`NoProfile` 不拒** —— `CHECK_VERSION_STR` 是最早发出的几条 ioctl 之一，拒了就永远选不到表（`:424-427`）。

文档注释：

> "Without a check it surfaces as **corrupt GPU state rather than an error**."

---

## 6. 规则门的五步顺序

**`gen/src/rmallow/mod.rs:334-398`** `Selected::ctrl_rule`：

```
1. DENY 列表            ← 手写 8 条，无条件拒绝
2. deprecated 表        ← 命中即终局
3. GSS 规则             ← 位模式 + 尺寸上限
4. 导出方法表 (CTRL)
5. BINAPI catch-all 区间
```

**读什么**：**DENY 在表之前**（`mod.rs:355-357`，运行期 `ioctl.rs:85-88`），因为那 8 条在 RM 表里**是允许的**。

**catch-all**（`gen/src/rmallow/v595_71_05.rs:775-777`）：

```rust
/// Classes whose control entry point forwards whatever it is handed. The
/// privilege is the class's, and the class table above already applied it.
pub static CATCH_ALL: &[AllowRange] = &[
    AllowRange::new(0x2081), // NV2081_BINAPI
];
```

`mod.rs:387-392` 注释：

> No exported-method entry anywhere. … Permitting the range rests entirely on **the class table having permitted the class**.

**读什么**：`0x2081xxxx` 全部命中，因为 `binapiControl` 把命令原样转给 GSP，**没有导出方法条目**。
**整片命令的权限押在"class 表放不放 0x2081"一个判断上** —— 可靠是因为命令号高 16 位就是 class。

---

## 7. drift refusal

**`gen/src/rmctrl/mod.rs:163-207`** `Selected { table, exact }`：

> "`exact`: The host release has a table of its own. When false the table is an older release's, and what it says about a newer release's controls is **an assumption rather than a reading**."

**`:196-207`** `in_any_table`（实施在 `device/src/nvidia/nested.rs:276-306`）：

> "a control some release copies through is one this release may copy through too, and **forwarding it on the strength of an older table's silence is the one thing this module exists to prevent**."

**读什么**：表非 exact 时，凡被**任何** release 表描述过、却没被**当前**表描述的 control，一律拒绝。**宁可误拒，不可漏放。**

**危险场景**：host 600.x，表 595。600 新增一个带内嵌指针的 control，595 表一无所知 → backend 原样转发 → **guest 指针直接交给 RM**，破了"no guest address reaches RM"这条不变量。

---

## 8. 8 条手写 DENY

**`gen/src/rmallow/mod.rs:166-208`**。表头注释：

> "RM marks all of these non-privileged, and for RM's own purposes that is right: on a normal machine they tell a local user about **the machine they are already on**. Here the machine is the host, and the caller is a guest, so the same answers are **a different thing entirely**."

| 命令号 | 名称 | 泄露什么 |
|---|---|---|
| `0x2080018d` | `GPU_GET_PIDS` | **host 上所有打开 GPU 的进程 pid** |
| `0x2080018e` | `GPU_GET_PID_INFO` | 某 pid 详情 |
| `0x00000b02` | `GPUACCT_GET_ACCOUNTING_STATE` | 记账是否开启 |
| `0x00000b03` | `GPUACCT_GET_PROC_ACCOUNTING_INFO` | 某进程记账数据 |
| `0x00000b04` | `GPUACCT_GET_ACCOUNTING_PIDS` | 记账 pid 列表 |
| `0x00000b06` | `GPUACCT_GET_PROC_ACCOUNTING_INFO_V2` | 同上 V2 |
| `0x00000901` | `SET_SUB_PROCESS_ID` | **自称别的身份** |
| `0x00000902` | `DISABLE_SUB_PROCESS_USERD_ISOLATION` | **关掉 host 的隔离机制** |

**读什么**：这是整套权限表里**唯一手写的部分**，其余 741 control + 147 class 全生成
（`mod.rs:14-15`："**Nothing here is transcribed.**"）。

**本机实测**：`RM_CONTROL cmd 0x2080018d refused: … answers about the host, not this guest` **×12**。

---

## 9. 两种失败编码（最容易搞混）

**`device/src/nvidia/resp.rs:80-83`**：

| 拒绝来源 | `MsgHeader.status` | 参数块 status word | guest `ioctl()` |
|---|---|---|---|
| rmallow 拒的 control | **0** | NVOS54 @28 = `0x56` | **0** |
| rmallow / caps 拒的 class | **0** | NVOS64 @40 = `0x22` | **0** |
| ABI 门拒的 escape | **`-EINVAL`** | 不涉及 | **`-1`** |
| host 拒的 | **`-EPERM`** 等 | 或 status word | **`-1`** |

**guest 侧 `driver/virtio_gpu_nv.c:2243-2256`**：

```c
ret = (int)(s32)le32_to_cpu((__le32)resp->hdr.status);          // = 0
if (copy_to_user(uarg, resp_buf + sizeof(*resp), sizeof(params)))  // ← 无条件拷回
    ret = -EFAULT;
return ret;                                                      // = 0
```

**`device/src/nvidia/nested.rs:433-437`** 的踩坑记录：

> A control call routinely comes back rc=0 with a failure in the NVOS54 status word, and the caller believes the status, not the rc. **Counting non-zero rc told us every call succeeded while the ICD was reading refusals.**

**读什么**：与 S3 "status 独立于 ioctl 返回值" 闭环。

---

## 10. guest 是 root 也没用：孪生 class

**ogkm `resource_list.h:440-461`**：

```c
NV2081_BINAPI             (0x2081)   RS_FLAGS_ALLOC_NON_PRIVILEGED   // NVBIT(8)
NV2082_BINAPI_PRIVILEGED  (0x2082)   RS_FLAGS_ALLOC_PRIVILEGED       // NVBIT(9)
```

`0x2081` 在 CATCH_ALL 里；`0x2082` **五个 profile 全 0 命中**。

**`device/src/nvidia/ioctl.rs:51-56`**：

> The ioctl succeeds and RM's own status word says INVALID_CLASS, which is what RM answers for a class the GPU does not have. Drivers probe for engines that way and fall back; **an errno instead reads as a broken device**.

**读什么**：`0x22` 与"这块卡没这个引擎"是同一答案，guest 看不到 "permission denied"。
**这是设计意图**：整机级操作（persistence mode、compute mode、ECC 开关）该在 host 上做。

**55 这个数字**（ogkm 580.126.20 `resource_list.h` 实测）：209 个 RS_ENTRY 中
`ALLOC_NON_PRIVILEGED` 146（70%）、`ALLOC_PRIVILEGED` **55**、`ALLOC_KERNEL_PRIVILEGED` 5、一个特权位都没设 3。
**那 3 个不是漏标 —— 正是三个 `NV01_ROOT*`**，client 分配走 `serverAllocClient`（`rs_server.c:595-676`）到不了那个检查（S5）。

---

## 走读产出

1. `capable(CAP_SYS_ADMIN)` 查的是哪个进程？代理架构里是谁？
2. `flags == 0` 在两套标志里各是什么？正确判据怎么写？
3. sandbox 为什么必须在单线程时进入？
4. seccomp 为什么过滤不了 ioctl 命令号？
5. `check_abi` 五种结果里哪两种拒绝？为什么 `NoProfile` 不拒？
6. DENY 为什么必须在表之前检查？
7. catch-all 的权限押在哪个判断上？为什么可靠？
8. drift refusal 防的具体破口是什么？
9. rmallow 拒绝时 guest 的 `ioctl()` 返回什么？参数块里是什么？