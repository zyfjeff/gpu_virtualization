# S13 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`（UVM 部分引 580.126.20，**UVM 完全开源**）。
> 机制讲解见 [README.md](README.md)。

---

## 1. UVM 是独立模块，不是 RM 的一部分

**ogkm `kernel-open/nvidia-uvm/`** —— **208 个文件**（本机实测），含架构相关代码：
`uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ada_fault_buffer.h`、`uvm_ats_faults.c`。

**读什么**：与 RM 对照 —— RM 核心在闭源 GSP 固件，**UVM 整个在开源树里**。
所以 `gen/uvm_extract.py` 能**精确提取**命令表，而 RM 某些东西要靠 `gen/fixtures/*.tsv` 实测。

---

## 2. 核心世界观：CPU 也是 processor

**ogkm `kernel-open/nvidia-uvm/uvm_processors.h:283-285`**：

```c
// Maximum number of GPUs/processors that can be represented with the id types
#define UVM_PARENT_ID_MAX_GPUS       NV_MAX_DEVICES
#define UVM_PARENT_ID_MAX_PROCESSORS (UVM_PARENT_ID_MAX_GPUS + 1)   // ← 那个 +1 是 CPU
```

`uvm_global.h`："GPUs will have ids **offset by 1** to accommodate the `UVM_ID_CPU`"。

**读什么**：**不存在"host 内存 vs 显存"，只有"数据当前驻留在哪个 processor"**。CPU 是 0，GPU 从 1 起。

---

## 3. 数据模型三层

**ogkm `uvm_va_block.h:48-62`**：

```
UVM:  uvm_va_space -> uvm_va_range -> uvm_va_block
HMM:  uvm_va_space -> uvm_va_block
```

block 的注释：

> "the block tracks the current state of the **virtual-to-physical mappings for all VAs within that block across all processors**, along with the **physical residency location for each VA**."
>
> "The block **serializes both CPU and GPU operations** on all VAs under that block."

**读什么**：block 是叶子与基本单位，**跨所有 processor 追踪映射与驻留**，并**串行化 CPU 与 GPU 操作**。
块大小 `PAGE_SIZE` 到 `2^UVM_VA_BLOCK_BITS`；注释建议用户态按 `2^UVM_VA_BLOCK_BITS` 自然对齐分配以获得最佳效率。

---

## 4. 缺页服务：迁移是有条件的，映射才是必然的

**ogkm `uvm_va_block.c:12451-12470`** `uvm_va_block_service_locked` 把服务拆成
`service_copy` 与 `service_finish` 两步，而 **copy 那步可以为空**（`:4078-4080`）。

**读什么**：这是 S14 失败的根源所在 —— **映射必须能重建**。本项目的映射是一次性的（`remap_pfn_range` + 无 `.fault`）。

---

## 5. UVM 不自己注册中断

**ogkm `kernel-open/nvidia-uvm/uvm_global.c:48-68`**：

```c
g_exported_uvm_ops.suspend     = uvm_suspend_entry;
g_exported_uvm_ops.resume      = uvm_resume_entry;
g_exported_uvm_ops.startDevice = NULL;
g_exported_uvm_ops.stopDevice  = NULL;
g_exported_uvm_ops.isrTopHalf  = uvm_isr_top_half_entry;
g_exported_uvm_ops.drainP2P    = uvm_suspend_and_drainP2P_entry;
g_exported_uvm_ops.resumeP2P   = uvm_resumeP2P_entry;

status = uvm_rm_locked_call(nvUvmInterfaceRegisterUvmCallbacks(&g_exported_uvm_ops));
```

表结构 `struct UvmOpsUvmEvents`（`kernel-open/common/inc/nv_uvm_types.h:874-888`）。
接收端 `nvUvmInterfaceRegisterUvmCallbacks` 在 `nv_uvm_interface.c:1051`，`EXPORT_SYMBOL` 在 `:1075`。

**RM 侧唯一分发点**（`nv_uvm_interface.c:1194`）：

```c
struct UvmOpsUvmEvents *events = getUvmEvents();

if (events && events->isrTopHalf)
    return events->isrTopHalf((const NvProcessorUuid *)pUuid);
```

**读什么**：`:1195-1212` 的注释解释为什么**指针只读一次** —— 允许与注销并发，注销方先清指针再等所有 top half 跑完，所以指针可能在执行中失效但回调仍安全，前提是 "read the pointer exactly once here so neither we nor the compiler make assumptions"。

**返回值约定**（`nv.c:2845-2856`）：`NV_OK` = UVM 处理了；`NV_ERR_NO_INTR_PENDING` = 不是给 UVM 的；`NV_WARN_MORE_PROCESSING_REQUIRED` = top half 没抢到锁。

**注意 UVM 返回 `NV_OK` 后 RM 仍跑自己的 `rm_isr()`**（`nv.c:2861`）—— **不互斥，UVM 只是先被问一遍**。

---

## 6. GSP 那条来路

**ogkm `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c:1037-1054`**：

```c
/*!
 * Receive MMU fault queue notification from GSP-RM.
 *
 * Non-replayable fault handling is split between GSP-RM and the UVM driver.
 * GSP-RM copies designated faults to the UVM driver's shadow buffer,
 * and sends a notification.  CPU-RM, in turn, needs to notify the UVM
 * driver ...
 */
```

**读什么**：**"UVM 也在 GSP 上吗"的准确答案** —— non-replayable fault 的处理在 GSP-RM 与 UVM 之间**分工**：
GSP 把指定 fault 拷进 UVM 的 shadow buffer 并发通知，CPU 侧 UVM 再处理。
**逻辑在 CPU（开源），通知有一条来自 GSP。**

三个 bottom half 入口（`uvm_gpu_isr.c`）：`replayable_faults_isr_bottom_half:598`、
`non_replayable_faults_isr_bh:638`、`access_counters_isr_bottom_half:668`，
由 `uvm_isr_top_half`（`:218`）调度至多三个 kthread_q item（`:262-265`）。

**★ 分岔点**（`service_fault_batch_dispatch:1946`）：
- va_block 命中 → `service_fault_batch_block`（经典迁移路径，不走 ATS）
- 未命中且 ATS 可用 → `service_fault_batch_ats:1892` → 最终 `uvm_migrate_pageable`

---

## 7. 两个编码陷阱的代码出处

**`driver/virtio_gpu_nv.c:653-662`** 注释：

> UVM puts `0x3000` in the size field of every one of them — an upper bound, not a struct — and `_IOC_NR` cannot tell `UVM_INITIALIZE` (`0x30000001`) from `UVM_RESERVE_VA` (`1`).

**`device/src/nvidia/files.rs:275-281`** 同一论述：曾转发 12288 字节给参数只有 20 字节的命令；手写三个例外表还是错。

**全号匹配**（`driver/virtio_gpu_nv.c:2893-2900`）：

```c
static const struct nvgpu_uvm_cmd *
nvgpu_find_uvm_cmd(struct nvgpu_device *dev, unsigned int cmd) {
  for (i = 0; i < dev->num_uvm_cmds; i++)
    if (dev->uvm_cmds[i].num == cmd)      // ← 全号，不是 nr
      return &dev->uvm_cmds[i];
  return NULL;
}
```

---

## 8. 表结构：两边是投影关系

**guest**（`driver/virtio_gpu_nv.c:321-326`）：
```c
struct nvgpu_uvm_cmd { u32 num; u32 params_size; u32 fd_kind; u32 fd_at; };
```

**backend**（`gen/src/uvm/mod.rs:72-87`）：
```rust
pub struct UvmCmd { pub num: u32, pub params_size: u32, pub fds: &'static [FdSlot] }
pub struct FdSlot { pub kind: Fd, pub at: usize, pub handle: Option<usize> }
```

**读什么**：**`FdSlot.handle` 不上线**。线上每条只有 `(num, params_size, fd_kind, fd_at)` 四个 u32。
handle 偏移是 backend 自用的校验信息。

**这个设计已被实测证实** —— `device/src/nvidia/uvm.rs:324-331`：

```rust
// UVM hands the pair to RM, and RM resolves the client through the file.
// A client made on another of this VM's files, or one RM never issued here
// at all, is a different call than the one checked above.
if let Some(at) = slot.handle {
    let client = u32::from_le_bytes(params[at..at + 4].try_into().unwrap());
    if !self.vram.issued(guest, client) {
        return Err(format!("client {client:#x} at byte {at} was not made on descriptor {guest}"));
    }
}
```

本机实测：`UVM 0x25 refused: client 0x0 at byte 28 was not made on descriptor 1`。

---

## 9. 三种 fd kind

**`gen/src/uvm/mod.rs:43-51`**：

```rust
pub enum Fd {
    /// `/dev/nvidiactl`, the RM control device.
    Ctl,
    /// `/dev/nvidia-uvm` itself.
    Uvm,
    /// Something this backend did not open -- a dma-buf. There is no handle
    /// of ours behind it and nothing to translate it to.
    Foreign,
}
```

`mod.rs:38-41`：kind 不只是"是不是我们的"，还是"**必须是哪一种**"。

**guest 分发**（`driver/virtio_gpu_nv.c:2975-2985`）：
```c
if (uc->fd_kind == NVGPU_UVM_FD_CTL || uc->fd_kind == NVGPU_UVM_FD_UVM)
  return nvgpu_ioctl_translate_fd(nfd, cmd, uarg, sz, uc->fd_at);
return nvgpu_ioctl_simple(nfd, cmd, uarg, sz);
```

---

## 10. InitFlags 的版本漂移

**`gen/src/uvm/mod.rs:89-107`**：

```rust
/// `None` is a flag the release does not have, which is a different thing from
/// a flag it has and leaves clear. 535.129.03 has no
/// `UVM_INIT_FLAGS_DISABLE_PAGEABLE_ACCESS` at all -- its mask is `0x3`, not
/// `0x7` ...
/// `disable_hmm` and `disable_pageable_migrations` are the same bit under two
/// names. ... 615.71.09 defines both as `0x1`, having renamed what the bit
/// means while keeping the old spelling.
pub struct InitFlags {
    pub disable_hmm: Option<u64>,
    pub multi_process_sharing_mode: u64,
    pub disable_pageable_access: Option<u64>,
    pub disable_pageable_migrations: Option<u64>,
    pub mask: u64,
}
```

**backend 强制策略**（`:116-125`）：

```rust
pub const fn ours(&self) -> u64 {
    let mut f = self.multi_process_sharing_mode;
    if let Some(b) = self.disable_hmm { f |= b; }
    if let Some(b) = self.disable_pageable_access { f |= b; }
    f
}
```

**读什么**：`Option` 的 `None` ≠ 未置位。535 上没有 pageable bit，得走 `pageable_must_be_off` 别的路。

---

## 11. 校验与"最多一个 fd"

**生成期测试**（`gen/src/uvm/mod.rs:300-315`）：`f.at + 4 <= c.params_size`、`handle + 4 <= params_size`。
**`:286`** 测试 `a_uvm_command_carries_at_most_one`：`c.fds.len() <= 1`。

**guest 解析期**（`driver/virtio_gpu_nv.c:5266-5274`）：
```c
if (uc->fd_kind != NVGPU_UVM_FD_NONE &&
    (u64)uc->fd_at + 4 > (u64)uc->params_size) {
  dev_warn(... "refusing the call");
  p += 16; continue;      // 丢弃这一条，继续下一条
}
```
`:5263-5265` 注释："The backend is not the thing being defended against here; **a wrong answer from anywhere is**."

**backend 序列化**（`device/src/nvidia/files.rs:296-318`）：`fds` 为空 → NONE；一个 → 映射 kind；**多个 → warn + 整条略过**。

---

## 走读产出

1. UVM 与 RM 的开源程度差异导致提取策略有何不同？
2. `UVM_PARENT_ID_MAX_PROCESSORS` 那个 `+1` 是什么？
3. block 追踪什么？串行化什么？
4. 缺页服务里哪步可以为空？这对 S14 意味着什么？
5. UVM 怎么收到中断？两条来路各是什么？
6. 为什么 `getUvmEvents()` 的指针只能读一次？
7. `FdSlot.handle` 为什么不上线？实测怎么证明的？
8. `InitFlags` 的 `None` 与"未置位"有何区别？