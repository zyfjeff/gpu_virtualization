# S11 源码走读

> **本文件自包含**：关键代码已内嵌，可直接读。`文件:行` 是出处标注，不是"请去别处看"。
> 仓库：`virtio-nvgpu`；**ogkm** = `NVIDIA/open-gpu-kernel-modules`（本项目 `gen/` 的数据源）。
> 机制讲解见 [README.md](README.md)，本文件只给**代码本体 + 读什么**。

---

## 1. kickoff 的 HAL 分支：Volta 前后分家

**ogkm `src/common/unix/nvidia-push/src/nvidia-push.c:1101-1141`**

```c
switch (channelClass) {
    case BLACKWELL_CHANNEL_GPFIFO_B:      // fall through
    case BLACKWELL_CHANNEL_GPFIFO_A:      // fall through（与 Hopper 兼容）
    case HOPPER_CHANNEL_GPFIFO_A:
        pHal->caps.extendedBase = TRUE;   // fall through
    case AMPERE_CHANNEL_GPFIFO_A:         // fall through
    case TURING_CHANNEL_GPFIFO_A:         // fall through
    case VOLTA_CHANNEL_GPFIFO_A:
        pHal->kickoff = DoorbellKickoff;
        pHal->caps.clientAllocatesUserD = TRUE;
        pHal->caps.voltaSemMethods = TRUE;
        break;
    case PASCAL_CHANNEL_GPFIFO_A:         // fall through
    case MAXWELL_CHANNEL_GPFIFO_A:        // fall through
    case KEPLER_CHANNEL_GPFIFO_B:
        pHal->kickoff = UserDKickoff;
        pHal->caps.clientAllocatesUserD = FALSE;
        break;
    default:
        nvAssert(!"There's no DMA HAL for this channel class");
}
```

**读什么**：`TURING_CHANNEL_GPFIFO_A` 落在 `DoorbellKickoff` 分支，且 `clientAllocatesUserD = TRUE`。
本机 T4 是 Turing → **走 doorbell 路径，USERD 由客户端自己分配**。

紧接着 `:1143-1147` 有两个例外把 `kickoff` 置 `NULL`：`amodel.config != NV_AMODEL_NONE` 与 `isTegra` —— 仿真模型与 Tegra 上没有门铃可敲。

---

## 2. DoorbellKickoff 的两步

**ogkm `nvidia-push.c:474-521`**，注释：

> "1. Write GP_PUT to USERD; 2. Write the channel's token to HOST's doorbell register."

核心两行（`:517-519`）：

```c
doorbell = (volatile NvU32 *)(pUserMode + NVC361_NOTIFY_CHANNEL_PENDING);
*doorbell = pTokenNotifier->info32;
```

**读什么**：`pUserMode` 是映射好的 usermode 页，`NVC361_NOTIFY_CHANNEL_PENDING` = `0x90`。
**写的是 MMIO，不是内存。** 这是提交路径里唯一一次非内存写。

对照 pre-Volta 的 `UserDKickoff`（`:456-471`）注释：

> "Write GP_PUT to USERD. On GPUs where HOST snoops USERD, this is all we need to do to kick off the channel."

**差异的根源：Volta 起 HOST 不再 snoop USERD。**

---

## 3. doorbell 寄存器在哪

**ogkm `class/clc361.h:27-33`**（`VOLTA_USERMODE_A`，唯一写全寄存器偏移的一代）：

```c
#define NVC361                          0x0081ffff:0x00810000
#define NVC361_NV_USERMODE__SIZE    65536
#define NVC361_TIME_0                                                     0x00000080
#define NVC361_TIME_1                                                     0x00000084
#define NVC361_NOTIFY_CHANNEL_PENDING                                     0x00000090
```

**读什么**：BAR0 里 `0x810000`–`0x81ffff` 这 **64 KiB** 是 usermode 页，doorbell 在页内 `0x90`。

**Turing+ 的 `clc461.h`/`clc561.h`/`clc661.h`/`clc761.h` 只定义 class ID，没有寄存器偏移** —— 各代沿用 `NVC361_*`，push 库里也硬编码 `NVC361_NOTIFY_CHANNEL_PENDING`。

---

## 4. token 从哪来

**ogkm `src/common/sdk/nvidia/inc/ctrl/ctrlc36f.h:59-77`**，
`NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN` = `0xc36f0108`：

> "This command returns an opaque work submit token to the caller which can be used to write to doorbell register to finish submitting work. If the client has provided an error context handle during channel allocation, and the error context is large enough to write the doorbell token, a notification at index `NV_CHANNELGPFIFO_NOTIFICATION_TYPE_WORK_SUBMIT_TOKEN` will be sent with the work submit token value."

参数结构只有一个 `NvU32 workSubmitToken`（`:82-84`）。notification index = **1**（`nvos.h:2859`）。

**RM 侧的落地**（ogkm `src/nvidia/src/kernel/rmapi/nv_gpu_ops.c:5593-5597` 注释 + `:5616-5626` 代码）：

> "In Volta+, a channel can submit work by 'ringing a doorbell' on the gpu after updating the GP_PUT. The doorbell is a register mapped in the client's address space and **can be shared by all channels in that address space**. Each channel writes a **channel-specific token** to the doorbell to trigger the work."

```c
channel->workSubmissionOffset = (NvU32 *)((NvU8*)rmSubDevice->clientRegionMapping
                                        + NVC361_NOTIFY_CHANNEL_PENDING);
channel->workSubmissionToken = params.workSubmitToken;
```

**读什么**：这两行把机制说完了 —— **偏移共用，值 per-channel**。GPU 看 token 就知道是谁在敲门。

---

## 5. GPFIFO entry 怎么打包

**ogkm `nvidia-push.c:203-218`**：

```c
static void FillGpEntry(NvPushChannelSegmentPtr segment, NvU32 putOffset,
                        NvU32 *gpEntry0, NvU32 *gpEntry1)
{
    const NvU32 length = putOffset - segment->putOffset;
    const NvU64 base = segment->gpuMapOffset + segment->putOffset;
    *gpEntry0 =
        DRF_NUM(A16F, _GP_ENTRY0, _GET, NvU64_LO32(base) >> 2);
    *gpEntry1 =
        DRF_NUM(A16F, _GP_ENTRY1, _GET_HI, NvU64_HI32(base)) |
        DRF_NUM(A16F, _GP_ENTRY1, _LENGTH, length >> 2);
```

紧跟三个 `nvAssert`（`:215-218`）：段不越过缓冲区末尾、`putOffset` 4 字节对齐、`length` 4 字节对齐且非零。

**读什么**：`>> 2` 出现两次 —— **地址与长度都以 4 字节为单位**。对齐是被断言的硬要求，不是约定。

位域定义在 **ogkm `class/cl906f.h:134-159`**（`NV906F_GP_ENTRY__SIZE 8`）。

---

## 6. Hopper 的 extended base

**ogkm `nvidia-push-init.c:769-780`** 注释：

> "Force the virtual mapping to be naturally aligned. This ensures that the allocation cannot cross a **40-bit boundary**, so we can initialize the higher bits of the VA with the `PB_EXTENDED_BASE_OPERAND` GPFIFO command **once at init time** and not worry about it being able to change between any two GPFIFO entries."

取值（`:1243-1246`）：

```c
static NvU32 GetExtendedBase(NvU64 offset)
{
    return NvU64_HI32(offset) >> 8;
}
```

**读什么**：`>> 8` 取的是 bit 40 以上（HI32 从 bit 32 起，再 >>8 = bit 40）。
`:1261-1272` 用三个 `nvAssert` 保证 main 段、progress-tracker 段、main 段最后一字节的 extended base 相同。
`:1276-1287` 写完 `SET_PB_SEGMENT_EXTENDED_BASE` 后用 `OPCODE_NOP` 补齐到 2 的倍数 —— **因为 kickoff 一次固定推进两项**。

---

## 7. USERD 的两套定义对账

**(a) 硬件位域** —— ogkm `src/common/inc/swref/published/maxwell/gm107/dev_ram.h:39-52`：

```c
#define NV_RAMUSERD_GP_GET             (34*32+31):(34*32+0)
#define NV_RAMUSERD_GP_PUT             (35*32+31):(35*32+0)
#define NV_RAMUSERD_BASE_SHIFT         9
#define NV_RAMUSERD_CHAN_SIZE          512
```

**(b) C 结构体** —— ogkm `class/clc36f.h:48-64`（`Nvc36fControl_struct`，sizeof = 512）：
`GPGet` @ `0x88`=136、`GPPut` @ `0x8c`=140。

**读什么**：`34*32 = 136`、`35*32 = 140` —— **两套定义逐位对得上**。
硬件用"dword 索引 × 32"，C 用字节偏移。

RM 的 HAL 由 shift 算尺寸（ogkm `kernel_fifo_gm107.c:1544-1556`）：
```c
*pSize = 1 << NV_RAMUSERD_BASE_SHIFT;      // = 512
```

**Blackwell 砍到只剩 GPPut** —— ogkm `class/clc96f.h:29-33`：
```c
typedef volatile struct Nvc96fControl_struct {
 NvU32 Ignored00[0x23];        /*                          0000-008b */
 NvU32 GPPut;                  /* GP FIFO put offset       008c-008f */
 NvU32 Ignored01[0x5c];
} Nvc96fControl, BlackwellAControlGPFifo;
```
`0x23` = 35 dwords = 140 字节，正好把 `GPPut` 顶到 `0x8c`。**偏移没变，只是其余字段不再可见。**

---

## 8. CPU 怎么知道 GPU 进度（反直觉）

**ogkm `nvidia-push.c:157-164`**：

```c
static NvU32 GpFifoReadGpGet(NvPushChannelPtr p, int sd)
{
    const NvU32 current = ReadProgressTrackerSemaphore(p, sd);
    const NvU32 gpGetPairs =
        DRF_VAL(_PUSH_PROGRESS_TRACKER, _SEMAPHORE, _GP_GET, current);
    /* return gpGet in gpFifo indices, not pairs of indices */
    return gpGetPairs * 2;
}
```

**读什么**：CPU 读的是 **GPU 自己写回来的 semaphore**，**不是 USERD 里的 `GP_GET`**。
USERD 的 `GP_GET`（`0x88`）由 GPU 维护，给 GPU/HOST 看。

每次 kickoff 消耗两项（`nvidia-push-priv.h:77`，`NV_PUSH_NUM_GPFIFO_ENTRIES_PER_KICKOFF 2`），
所以 `gpGetPairs * 2` 换回索引。`gpPutOffset` 永远是偶数（`:196-197` 注释："We should never see an odd index, since we always kick off two entries at a time."）。

---

## 9. 等空位与内存屏障

**ogkm `nvidia-push.c:396-397`**：
```c
nextGpPut = (gpPutOffset + 2) & (numGpFifoEntries - 1);
```
`& (n-1)` 要求环大小是 2 的幂。

**`:403-408`** 自旋等 GPU 追上：
```c
while (nextGpPut == ReadGpGetOffset(push_buffer)) {
    if (nvPushCheckChannelError(push_buffer)) {
        nvAssert(!"A channel error occurred in nvWriteGpEntry()");
        return FALSE;
    }
}
```

**`:418`** `NV_CPU_MEMFENCE()` —— x86 `sfence`、ARM `dsb sy`、PPC `lwsync`（`:373-380`）。注释：

> "Make sure all CPU writes to writecombined memory get flushed"

**读什么**：pushbuffer/GPFIFO 是 **write-combine** 映射，不刷出去 GPU 读到旧值。
→ 与 S9 "WC 是这类孔径的必需映射类型" 呼应。

---

## 10. 本项目侧：channel 对象纯转发

**`driver/virtio_gpu_nv.c:2106-2262` `nvgpu_ioctl_rm_alloc`**

channel / TSG / ctxshare / VA space 全走这条路，**guest driver 不理解 class 语义**，只：
1. 拷 `NVOS64_PARAMETERS`（48 字节）
2. `paramsSize==0` 时查 `nvgpu_host_alloc_param_size`（S6）
3. 拷 nested 参数块
4. 转发

**读什么**：找不到任何 `if (hClass == 0xc46f)` 之类的分支。**这就是 S1 说的"刻意不理解 RM 调用"。**

---

## 走读产出

1. Turing 走哪个 kickoff 分支？`clientAllocatesUserD` 是 TRUE 还是 FALSE？
2. doorbell 的偏移和值分别是什么？为什么偏移能共用？
3. `FillGpEntry` 里为什么两次 `>> 2`？
4. USERD 的 `GP_PUT` 在两套定义里各怎么表达？对得上吗？
5. CPU 判断 GPU 进度读的是什么？为什么不读 USERD 的 `GP_GET`？
6. `sfence` 为什么必需？
7. 本项目对 channel class 有没有特殊分支？