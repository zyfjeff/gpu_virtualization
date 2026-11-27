# S13｜UVM 为什么是独立世界？

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 + Tier 2 实验（已真跑）
> 承接 S12 残留问题：*UVM 也在 GSP 上吗？为什么它是独立的 ioctl 世界？*
>
> **本讲自包含**：UVM 架构、缺页触发链、ioctl 编码陷阱全部写在这里。
> 代码出处以 `文件:行` 标注（virtio-nvgpu 或 ogkm），关键代码已内嵌。
> UVM 部分全部引自 ogkm **580.126.20** —— **UVM 完全开源**，这点与 RM 正好相反。

---

## 1. 问题

前面十二讲都在讲 RM（`/dev/nvidiactl`、`/dev/nvidiaN`）。但 CUDA 还需要 **`/dev/nvidia-uvm`**，而它的 ioctl **完全是另一套编号**。

三个问题：

1. **为什么 UVM 不复用 RM 的 ioctl 命名空间？**
2. **UVM 的核心逻辑也在 GSP 固件里吗？**
3. **guest driver 怎么知道一个 UVM ioctl 的参数有多大？** S3 学过 `_IOC_SIZE`，但 UVM 把它废掉了。

---

## 2. UVM 是什么

**UVM = Unified Virtual Memory（统一虚拟内存）**，是一个**独立的内核模块 `nvidia-uvm.ko`**，与 `nvidia.ko`（RM）并列，**不是 RM 的一部分**。它让 CPU 和 GPU 共享同一个虚拟地址空间，并按需在两者之间迁移数据。

对外表现是 `cudaMallocManaged` 和 `/dev/nvidia-uvm`。

### 2.1 它解决什么问题

不用 UVM 时，你要手动管两套内存：

```c
cudaMallocHost(&h_ptr, n);      // host 内存，CPU 能访问
cudaMalloc(&d_ptr, n);          // 显存，GPU 能访问
cudaMemcpy(d_ptr, h_ptr, n, cudaMemcpyHostToDevice);   // 你自己搬
kernel<<<...>>>(d_ptr);
cudaMemcpy(h_ptr, d_ptr, n, cudaMemcpyDeviceToHost);   // 你自己搬回来
```

用 UVM：

```c
cudaMallocManaged(&ptr, n);     // 一个指针，CPU 和 GPU 都能解引用
kernel<<<...>>>(ptr);
ptr[0] = 1;                     // CPU 也能直接写
cudaDeviceSynchronize();
```

**谁访问它，数据就在谁那边**，迁移由驱动自动完成。

### 2.2 核心世界观：CPU 也是一个 processor

这是理解 UVM 的钥匙（ogkm `kernel-open/nvidia-uvm/uvm_processors.h:283-285`）：

```c
// Maximum number of GPUs/processors that can be represented with the id types
#define UVM_PARENT_ID_MAX_GPUS       NV_MAX_DEVICES
#define UVM_PARENT_ID_MAX_PROCESSORS (UVM_PARENT_ID_MAX_GPUS + 1)   // ← 那个 +1 是 CPU
```

`uvm_global.h` 也说："GPUs will have ids **offset by 1** to accommodate the `UVM_ID_CPU`"。

**所以在 UVM 的模型里，不存在"host 内存 vs 显存"的区分，只存在"这份数据当前驻留在哪个 processor 上"。** CPU 是 processor 0，GPU 从 1 开始。

### 2.3 数据模型

`uvm_va_block.h:48-62`：

```
UVM:  uvm_va_space -> uvm_va_range -> uvm_va_block
HMM:  uvm_va_space -> uvm_va_block
```

| 层 | 含义 |
|---|---|
| `uvm_va_space` | 一个进程的 UVM 地址空间（= `/dev/nvidia-uvm` 的一个 open file） |
| `uvm_va_range` | 一段 VA，有类型（managed / external / semaphore pool …） |
| `uvm_va_block` | **叶子节点，基本单位** |

关于 block 的注释：

> "the block tracks the current state of the **virtual-to-physical mappings for all VAs within that block across all processors**, along with the **physical residency location for each VA**."
>
> "The block **serializes both CPU and GPU operations** on all VAs under that block."

块大小从 `PAGE_SIZE` 到 `2^UVM_VA_BLOCK_BITS`。注释还给了实用建议："user space will get best allocation efficiency if it allocates memory in `2^UVM_VA_BLOCK_BITS` naturally-aligned chunks."

### 2.4 关键机制：GPU 可重放缺页

**这是 UVM 的心脏，也是它和虚拟化冲突的地方。**

Pascal（2016）之前的 GPU **不能缺页** —— 所以老式 UVM 只能在 kernel launch 的边界整体迁移（粗粒度）。Pascal 起 GPU 有了**可重放缺页**硬件：

```
GPU 访问一个 PTE 不可用的地址
  → 产生缺页，写进 fault buffer
  → UVM 读取 fault buffer，定位到 VA block
  → （可能需要迁移）+ 更新 GPU 页表
  → 「重放」那条访存指令，GPU 继续跑
```

**注意第四步：迁移是有条件的，映射才是必然的。** `uvm_va_block_service_locked`（`uvm_va_block.c:12451-12470`）把服务拆成 `service_copy` 和 `service_finish` 两步，而 copy 那步**可以为空**。

**→ 这正是 S14 那个失败的根源所在**：映射必须能重建，而本项目的映射是一次性的。

---

## 3. 为什么 UVM 能完全开源而 RM 不能

S4/S12 的论断：RM 核心搬进 GSP 固件（闭源），所以外壳能开源。

**UVM 没有搬。** 它整个是开源的，**包括所有架构相关的 MMU / fault buffer / CE 代码**。

**S4 实验的物证**：`kernel-open/nvidia-uvm/` **208 个文件**，含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ats_faults.c`。

推论：**知识可得性不对称** → `gen/uvm_extract.py` 可**精确提取**命令表，而 RM 某些东西要靠 `fixtures/*.tsv` 实测。

**所以回答 S12 的残留问题：UVM 的逻辑在 CPU 侧（开源），但 fault 通知有一部分来自 GSP。** 两者协作，不是"UVM 也在 GSP 上"。

---

## 4. 一次缺页的完整触发链【已核实】

从 GPU 硬件发出信号到服务函数被调用，中间有**八层**，而且有**三个独立入口**汇到同一处。

```
GPU 前端（GPC / Host / 访问计数器）
   │  ① PCIe MSI/MSI-X 中断            ② GSP-RM 的 RPC event
   ▼                                    ▼
nvidia_isr()                       _kgspRpcMMUFaultQueued()
  nv.c:2825                          kernel_gsp.c:1046
   │  :2857                            │  :1051
   ▼                                    ▼
   └────────► nv_uvm_event_interrupt(pUuid) ◄────────┘
                nv_uvm_interface.c:1194
                   │  :1214-1215  events->isrTopHalf(uuid)
                   ▼
              uvm_isr_top_half_entry → uvm_isr_top_half
                uvm_global.c:56        uvm_gpu_isr.c:218
                   │  调度至多三个 kthread_q item（:262-265）
                   ├──────────────┬──────────────────┐
                   ▼              ▼                  ▼
        replayable_faults   non_replayable_    access_counters_
        _isr_bottom_half    faults_isr_bh      isr_bottom_half
             :598                :638               :668
                   │              │                  │
                   ▼              ▼                  ▼
   service_fault_batch   service_fault_once   service_notifications_batch
   _dispatch :1946              :641                :1515
        │                        │                  │
        │  ★ 分岔点              │                  │
        ├─ va_block 命中 ─► service_fault_batch_block（经典迁移路径，不走 ATS）
        └─ 未命中且 ATS 可用 ─► service_fault_batch_ats :1892
                                   │
                    ┌──────────────┼───────────────┐
                    ▼              ▼               ▼
        service_fault_batch  service_non_    service_notification
              _ats_sub       managed_fault        _ats
              :1788             :547             :1429
                    │              │               │
                    ▼              ▼               ▼
        uvm_ats_service_faults   （同左）   uvm_ats_service_access_counters
              :577                                :741
                    │                                │
                    ▼                                ▼
        uvm_ats_service_faults_region :506      （直接调）:800
                    │  :521                        │
                    └──────► service_ats_requests :46 ◄──┘
                                  │  :111
                                  ▼
                           uvm_migrate_pageable
```

（`nv.c`、`nv_uvm_interface.c`、`nv-pci.c` 在 `kernel-open/nvidia/`；`kernel_gsp.c` 在 `src/nvidia/src/kernel/gpu/gsp/`；其余在 `kernel-open/nvidia-uvm/`。）

### 第 0 层：UVM 不自己注册中断

UVM 在模块加载时把一张**回调表**交给 RM（`uvm_global.c:48-68`）：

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

RM 侧的分发点只有一个函数（`nv_uvm_interface.c:1194`）：

```c
struct UvmOpsUvmEvents *events = getUvmEvents();

if (events && events->isrTopHalf)
    return events->isrTopHalf((const NvProcessorUuid *)pUuid);
```

上面十几行注释解释了为什么**指针只读一次**：这个函数允许与注销并发；注销方先清指针再等所有 top half 跑完，所以指针可能在函数执行中失效，但回调本身仍安全 —— 前提是 "read the pointer exactly once here so neither we nor the compiler make assumptions"。

**返回值约定**（`nv.c:2845-2856`）：
- `NV_OK` = UVM 处理了这个中断
- `NV_ERR_NO_INTR_PENDING` = 不是给 UVM 的
- `NV_WARN_MORE_PROCESSING_REQUIRED` = UVM 的 top half 没抢到锁

> **版本演化补充（对 ogkm 620.73.04 的事实核查所得）**：上面所示是 **580 形态**。
> 620 里这张表被重构了 —— 机制完全不变，但代码形态变了：
>
> | | 580 | **620** |
> |---|---|---|
> | 变量 | `g_exported_uvm_ops` | **`g_exported_uvm_events`** |
> | 类型 | `struct UvmOpsUvmEvents` | **`struct UvmEventsLinux`** |
> | 风格 | 逐字段赋值 | **static 指定初始化器** |
> | 注册函数 | `…RegisterUvmCallbacks` | **`…RegisterUvmEvents`** |
> | `startDevice`/`stopDevice=NULL` | 有 | **已移除** |
>
> 620 实际（`uvm_global.c:48-69`）：
> ```c
> static struct UvmEventsLinux g_exported_uvm_events =
> {
>     .isrTopHalf = uvm_isr_top_half_entry,
>     .suspend = uvm_suspend_entry,
>     .resume = uvm_resume_entry,
>     .drainP2P = uvm_suspend_and_drainP2P_entry,
>     .resumeP2P = uvm_resumeP2P_entry,
> };
> static bool g_ops_registered = false;
> static NV_STATUS uvm_register_callbacks(void)
> {
>     NV_STATUS status = NV_OK;
>     status = uvm_rm_locked_call(nvUvmInterfaceRegisterUvmEvents(&g_exported_uvm_events));
>     if (status != NV_OK) return status;
>     g_ops_registered = true;
>     return NV_OK;
> }
> ```
>
> **"UVM 不自己注册中断、交回调表给 RM"这条论断在两个版本都成立** ——
> 但**开源代码也会重构**，这是 S6/S16"ABI 与实现都会演化"的又一实例。
> 详见 [`reference/fact-check-620.md`](../../reference/fact-check-620.md)。

**注意 UVM 返回 `NV_OK` 之后 RM 仍然跑自己的 `rm_isr()`**（`nv.c:2861`）—— **两者不是互斥关系，UVM 只是先被问一遍。**

### 第 1 层：GSP 那条来路是一次具体的 event

`nv_uvm_event_interrupt` 有两条来路。硬件中断那条是 `nvidia_isr()`（`nv.c:2825`）在 `:2857` 调它。另一条来自 GSP 固件（`kernel_gsp.c:1037-1054`）：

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

**所以"UVM 也在 GSP 上吗"的准确答案是**：
**non-replayable fault 的处理在 GSP-RM 与 UVM 之间分工** —— GSP 把指定的 fault 拷进 UVM 的 shadow buffer 并发通知，CPU 侧的 UVM 再处理。**逻辑在 CPU（开源），通知有一条来自 GSP。**

---

## 5. UVM 的 ioctl 编码把两个字段都废掉了

这是本讲最硬的技术点，也是**为什么必须有活表**。

### 陷阱① `_IOC_SIZE` 是假的

UVM 把**每个** ioctl 的 size 字段都填 **`0x3000`**（12288）。这是"UVM 愿意读的 buffer 上界"，**不是参数结构体的 sizeof**。

早期 guest 直接信 `_IOC_SIZE(cmd)` → 给一个参数只有 20 字节的命令转发 **12288 字节**。

### 陷阱② `_IOC_NR` 会撞

`UVM_INITIALIZE = 0x30000001`，`UVM_RESERVE_VA = 0x00000001`。`_IOC_NR` 取低 8 位，**两个都是 1**。

早期 guest 用 `switch(_IOC_NR(cmd))` 分发 → 把 `UVM_RESERVE_VA` 当成 `UVM_INITIALIZE` 的 size 处理。

### 推论：guest 除了查表别无选择

而且表里必须存**完整 32 位 ioctl 号**，匹配也必须全号匹配。

`driver/virtio_gpu_nv.c:2893-2900`：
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

## 6. 表结构与 fd kind

guest `struct nvgpu_uvm_cmd`（`driver/virtio_gpu_nv.c:321-326`）：

```c
u32 num;         /* the whole ioctl number, not _IOC_NR */
u32 params_size; /* sizeof the parameter struct */
u32 fd_kind;     /* NVGPU_UVM_FD_*: which file the descriptor names */
u32 fd_at;       /* byte offset of that descriptor */
```

backend `abi::uvm::UvmCmd`（`gen/src/uvm/mod.rs:72`）**更宽**：

```rust
pub struct UvmCmd { num: u32, params_size: u32, fds: &'static [FdSlot] }
pub struct FdSlot { kind: Fd, at: usize, handle: Option<usize> }
```

**`FdSlot.handle` 不上线** —— 那是 backend 自己的校验需求（确认 guest 发回的 client handle 与 fd 对得上）。guest 只需把 fd 换成 handle，不需要知道 handle 在参数块哪个偏移。

**两边结构体是投影关系，不是镜像。**

> **这一点已被实测证实**：见 §9 的 uvmprobe 第 7 项 —— backend 正是用这个不上线的
> `handle` 偏移做校验，拒绝了 client=0 的调用。

### 三种 fd kind

`gen/src/uvm/mod.rs:43-51`：

| kind | 线上值 | 含义 | guest 行为 |
|---|---|---|---|
| `Ctl` | 1 | 参数里的 fd 指向本 VM 的 `/dev/nvidiactl` | 解析 → 换成 backend handle |
| `Uvm` | 2 | 指向本 VM 的 `/dev/nvidia-uvm` | 同上 |
| `Foreign` | 3 | backend 没打开过的东西（典型：`UVM_IMPORT_DMA_BUF` 的 dma-buf fd） | **原样转发，backend 拒绝** |

`mod.rs:38-41` 强调：kind 不只是"是不是我们的 fd"，还是"**必须是哪一种**" —— 想要 `nvidiactl` 的命令被塞了 UVM 文件，是另一个命令。

---

## 7. guest 消费流程与 InitFlags

### 消费流程（`driver/virtio_gpu_nv.c:2902-2986`）

```
nvgpu_find_uvm_cmd(dev, cmd)   ← 全 32 位号查表
  查不到 → -ENOTTY（"is not one the host release takes"）
  查到   → sz = uc->params_size

├─ arg == 0（UVM_DEINITIALIZE 这种无参调用）
│    → kzalloc 一个 sz 大小的**零 buffer** 转发
│      （copy_from_user 不能给 NULL，但 host 仍要写 rmStatus）
├─ fd_kind ∈ {CTL, UVM}
│    → nvgpu_ioctl_translate_fd(nfd, cmd, uarg, sz, uc->fd_at)
└─ 否则 → nvgpu_ioctl_simple
      （UVM_INITIALIZE 也走这里，flags 由 backend 改写）
```

### UVM_INITIALIZE：flags 由 backend 决定

guest **不再自己拼 flags**，直接透传，backend **无视 guest 要什么**，强制发（`gen/src/uvm/mod.rs:109-125`）：

```rust
pub const fn ours(&self) -> u64 {
    let mut f = self.multi_process_sharing_mode;  // 必开：backend 替所有 guest 进程持一个 UVM 文件
    if let Some(b) = self.disable_hmm            { f |= b; }  // 必关 HMM：映射的是 guest 无权主张的 host 内存
    if let Some(b) = self.disable_pageable_access{ f |= b; }  // 能关就关
    f
}
```

war story：guest 曾自己 OR 进 bit 2 当 sharing mode，但在 615.71.09 上 bit 2 是 `DISABLE_PAGEABLE_ACCESS`，且该 release 不认识 guest 拼的值 → 直接拒。

### 版本漂移在 flags 上最淋漓尽致

`gen/src/uvm/mod.rs:89-99`：

| release | mask | `DISABLE_PAGEABLE_ACCESS` | `disable_hmm` / `disable_pageable_migrations` |
|---|---|---|---|
| 535.129.03 | **`0x3`** | **不存在这个 bit** | 只有 `disable_hmm` |
| 615.71.09 | **`0x7`** | 存在 | **两个名字同一个 bit `0x1`**（重命名了含义但保留旧拼写）|

所以 `InitFlags` 里三个字段全是 `Option<u64>` —— **`None` 表示"这个 release 根本没这个 flag"，与"有但没置位"是两回事**。

535 上没法用 bit 关 pageable，backend 得走 `Selected::pageable_must_be_off` 那条别的路。

### "一条命令最多一个 fd"

backend 序列化（`device/src/nvidia/files.rs:296-318`）：线上每条只有一个 (kind, at) 位置。若某 release 出现带两个 fd 的命令，**整条被略过** → guest 查不到 → `-ENOTTY`。

`mod.rs:286` 有测试 `a_uvm_command_carries_at_most_one` 断言现有所有 release 满足 `c.fds.len() <= 1`。

**"未来 release 破坏了就显式拒绝，而不是静默错"。**

### 双侧校验

| 侧 | 校验 | 失败 |
|---|---|---|
| backend 生成期 | `mod.rs:300-315`：`FdSlot.at + 4 <= params_size`，`handle + 4 <= params_size` | cargo test 失败 |
| guest 解析期 | `:5266-5274`：`fd_kind != NONE && fd_at + 4 > params_size` | warn + **丢弃这一条**，继续下一条 |
| guest 运行期 | 查不到 cmd | `-ENOTTY` |
| backend 运行期 | cmd 不在表 / size 不对 / handle 不是本 VM 的 / kind 不匹配 | 拒绝 |

guest 那个校验防的不是 backend 作恶，是"**任何来源的错误答案**"（`:5263-5265`）—— fd_at 指向参数块外会让 guest 越界写自己的 buffer。

### 与 alloc_sizes 的对比

| | alloc_sizes (S6) | uvm_cmds |
|---|---|---|
| 核心问题 | `paramsSize==0` 时拷多少 | ioctl 号本身不携带 size/nr 信息 |
| guest fallback | **有**（595.58.03 单版本表） | **无** —— 查不到就 `-ENOTTY` |
| 额外语义 | 纯 size | size + fd 位置 + fd 种类 + init flags |
| 缺失后果 | 退回 512 保守上界 | **CUDA 完全起不来** |

**UVM 没有 fallback 是合理的**：信息维度更多，任何一维错都是静默故障，与其猜不如拒。

**特权这一维也复刻不了**：`uvm_ioctl.h` carries no flags word，能查的只有号码、精确尺寸和 fd 位置，只能靠 host 的无权身份兜底（S15 §5 的第 ⑩ 步）。

---

## 8. 实验 Tier 1：观察 UVM 的独立编号空间

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

**注意**：sniffer 只解码 `type=='F'`，**UVM 的 ioctl type 不是 'F'**，所以不会被它记录。要用 strace：

```sh
strace -f -e trace=ioctl -o /tmp/uvm.txt ./your_cuda_program
grep -v "0x46" /tmp/uvm.txt | head -20
```

对照 `gen/src/uvm/v595_71_09.rs` 的 `CMD` 表认命令。

**延伸**：写个小程序直接发 UVM ioctl，用 strace 抓完整 32 位号，验证 `_IOC_SIZE` 确实是 `0x3000`。

---

## 9. 实验 Tier 2：已真跑（2026-11-26）

### 9.1 CUDA 端到端 10/10 PASS

```
PASS  libcuda.so.1 loads
PASS  cuInit                          CUDA_SUCCESS
PASS  a device is there               CUDA_SUCCESS count=3
PASS  the device has a name           CUDA_SUCCESS Tesla T4
PASS  the device has memory           CUDA_SUCCESS 14912 MiB
PASS  cuCtxCreate                     CUDA_SUCCESS
PASS  device memory is allocated      CUDA_SUCCESS 1024 KiB
PASS  a copy to the device            CUDA_SUCCESS
PASS  a copy back from the device     CUDA_SUCCESS
PASS  what came back is what went out 0 of 1048576 byte(s) differ
cudaprobe: 0 failed
```

**精确匹配 rig 判据**："10 of 10, ending in a 1 MiB round trip with 0 bytes different"。

### 9.2 uvmprobe 6/7

```
PASS  UVM_INITIALIZE                               rc=0 rmStatus=0x0
PASS  pageable memory access is off                rc=0 pageable=0
FAIL  a control descriptor is carried through      rc=-1 errno=9
PASS  a descriptor of the wrong kind is refused    rc=-1 errno=9
PASS  a descriptor this VM never opened is refused rc=-1 errno=9
PASS  a command no release defines is refused      rc=-1 errno=25
PASS  UVM_DEINITIALIZE                             rc=0
```

| 实测 | 印证本讲 |
|---|---|
| `UVM_INITIALIZE` rmStatus=0 | 表驱动 size 正确 |
| **`pageable=0`** | **backend 强制改写 flags**（§7）—— 活体证据 |
| 错 kind / 未开的 fd → **errno 9 (EBADF)** | 三种 fd kind 校验（§6） |
| 未定义命令 → **errno 25 (ENOTTY)** | 全号查表查不到即拒（§5） |
| `UVM_DEINITIALIZE` rc=0 | **arg==0 走零 buffer 分支**（§7） |

### 9.3 第 7 项失败的真因：backend 正确拒绝

backend 日志：
```
UVM 0x25 refused: client 0x0 at byte 28 was not made on descriptor 1
```

`UVM_REGISTER_GPU`(0x25) 的参数里除 `rmCtrlFd` 外还有一个 **client handle**（byte 28）。探针 `memset(&reg, 0, ...)` 后只填了 `rmCtrlFd`，**client 留 0**。

backend 在 `device/src/nvidia/uvm.rs:324-331` 校验：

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

**client 0 从未被 RM 签发 → 拒绝。这是 backend 在做正确的事。**

> **这恰好实证了 §6 的论断**：`FdSlot.handle`（client handle 的偏移）**不上线给 guest**，
> 正是留给 backend 做这个校验的。**两边结构体是投影关系而非镜像 —— 此处得到活体验证。**

**结论**：6/7 不是环境缺陷，是**探针与 backend 的版本 skew**。

### 9.4 caps 陷阱

```sh
BACKEND_ARGS="--caps graphics,video,utility" ./scripts/rig/rig.sh probe rig-probe-cuda.sh
```
**预期**：backend 拒绝 `/dev/nvidia-uvm`，CUDA 报 **`CUDA_ERROR_UNKNOWN`**。
**这个错误名不指任何具体原因。先查 caps，再当 bug。**
`vhost-user-nvgpu --help` 实测默认值就是 `graphics,video,utility` —— **compute 默认关闭**。

---

## 10. 残留问题

UVM 的接口与版本机制清楚了。但它的**核心承诺**还没检验：

> `cudaMallocManaged` 说"CPU 和 GPU 都能访问同一块内存，页自动迁移"。
> **本项目支持它吗？**
>
> 项目自述明确列为"不能做"，症状很怪：
> **"CPU 写 managed buffer 能正确到 GPU，但 CPU 读 GPU 写过的 managed 内存，回来是陈旧值或零 —— 没有错误、没有 Xid、backend 日志里什么都没有。"**
>
> **为什么会这样？这是实现 bug 还是第一性原理的必然？**

→ **S14｜一个第一性原理的失败：为什么 `cudaMallocManaged` 不能用？**

---

## 附：本讲的第一性原理链条

```
RM 管显式资源对象；UVM 管按需分页
  → 语义完全不同（客户端知不知道页在哪）
  → 独立 ioctl 世界，不是历史包袱

UVM 世界观：CPU 也是 processor（那个 +1）
  → 不存在"host 内存 vs 显存"，只有"数据当前驻留在哪个 processor"
  → va_space → va_range → va_block，block 串行化 CPU 与 GPU 操作

Pascal 起 GPU 有可重放缺页
  → 缺页 → fault buffer → 定位 block →（可能迁移）+ 更新页表 → 重放
  → **迁移是有条件的，映射才是必然的**
      → S14 的失败根源：本项目映射不可再生

UVM 逻辑没搬进 GSP（与 RM 相反）→ 完全开源
  → 命令表可精确提取，不必靠实测
  → 但 non-replayable fault 的处理在 GSP-RM 与 UVM 之间分工
  → UVM 不自己注册中断，交回调表给 RM；两条来路（硬件 ISR / GSP RPC）

UVM 把 _IOC_SIZE 全填 0x3000（上界非真值）
     把 _IOC_NR 撞号（INITIALIZE 0x30000001 vs RESERVE_VA 1）
  → guest 无法从 ioctl 号推出任何有用信息
  → **除了查表别无选择**，且必须存/匹配完整 32 位号

init flags 的 bit 含义随 release 变（535 mask 0x3 / 615 mask 0x7，两名同 bit）
  → Option<u64>：None = 该 release 没这个 flag
  → backend 强制改写（sharing on / HMM off / pageable off）

信息维度多 + 无 flags word（特权维复刻不了）
  → **无 fallback，查不到就拒**
```