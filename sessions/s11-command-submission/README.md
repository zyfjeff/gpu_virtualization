# S11｜命令怎么到 GPU？—— 写内存 + 敲门铃

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 实验
> 承接 S10 残留问题：*命令到底怎么提交？为什么运行期零 ioctl？*
>
> **本讲自包含**：所需机制全部写在这里，不需要打开任何外部文档。
> 代码出处以 `文件:行` 标注（属 virtio-nvgpu 或其数据源 open-gpu-kernel-modules，下称 **ogkm**），
> 关键代码已内嵌，可直接读。

---

## 1. 问题

S1 实测：**工作量翻 1000 倍，ioctl 次数一个不增（恒 537）**。当时把这当作"工作不跨界"的证据，但**没解释机制**。

现在必须回答：

> **一次 kernel launch / 一帧绘制，如果不发 ioctl，那它到底做了什么？**

S5 抓到了相关对象：`TURING_CHANNEL_GPFIFO_A`(0xc46f)、`KEPLER_CHANNEL_GROUP_A`(0xa06c, TSG)、`TURING_USERMODE_A`(0xc461, doorbell 页)、`FERMI_VASPACE_A`(0x90f1)、`FERMI_CONTEXT_SHARE_A`(0x9067)。

**它们各自是什么？怎么协作？** 本讲最后会用**一次提交的逐字节走查**把答案钉死。

---

## 2. 第一性原理

### 2.1 GPU 是协处理器，不"接收调用"

CPU 与 GPU 之间没有"函数调用"通道。GPU 有自己的指令流、自己的页表、自己的调度器。

推论：**CPU 能做的只有两件事** ——
1. 把命令**写进一块 GPU 能读到的内存**
2. **通知 GPU** "有新命令了"

第 1 件是普通内存写（DMA 可达）。第 2 件必须是一个**GPU 硬件能感知的信号** —— MMIO 寄存器写（doorbell）。

**所以提交路径必然是"几次内存写 + 一次 MMIO 写"，不可能有 syscall。** 这就是 S1 论断的机制根据。

### 2.2 四样东西，不是同一类

提交路径上常被并列提起的四个名字，其实分属两类：

> **架构图**：[`assets/s11-submission-map.md`](../../assets/s11-submission-map.md) —— 对象层级图 + 提交数据流图（mermaid），把 GPFIFO/channel/USERD/doorbell/pushbuffer 一次看清。

| 名字 | 内存还是寄存器 | 谁分配 | 谁写 | 用什么地址寻址 |
|---|---|---|---|---|
| **pushbuffer** | 内存 | 客户端 | CPU（UMD） | **GPU VA** |
| **GPFIFO** | 内存 | 客户端 | CPU | **GPU VA** |
| **USERD** | 内存 | **Volta+ 客户端自己分配** | CPU 写 `GP_PUT`；**GPU 回写 `GP_GET`** | GPU VA，**CPU 另有一份映射** |
| **doorbell** | **寄存器** | GPU 的 usermode 页 | CPU 写一次 | **CPU VA（MMIO）** |

**前三块是普通内存，GPU 通过 DMA 读，寻址走 GPU 自己的页表。只有 doorbell 是 MMIO。**

两个常见混淆必须澄清：

- **pushbuffer 不在 BAR2 里。** BAR1 是 CPU 看显存的孔径；pushbuffer 若放显存，CPU 通过 BAR1 写它。**BAR2 是 RM 私有的管理孔径，客户端拿不到**（S2 已讲）。
- **提交不经过 RM。** RM 只在**建 channel** 时出场。channel 建好后，提交是纯用户态的内存写 + MMIO 写。

### 2.3 三个句柄是一条链，不是并列

建 channel 要交 `hContextShare` 和 `hVASpace`，但它们**不能同时有效**。ogkm `src/nvidia/src/kernel/gpu/fifo/kernel_channel.c:306-312`：

> "Context share and vaspace handles can't be active at the same time."

进了 TSG 更严格 —— **只能用 ctxshare**（`:421-427`）：

> "TSG channel should specify a context share object, rather than vaspace directly"
> "TSG channels can't use an explicit vaspace"

真实套嵌关系：

```
VA space    (FERMI_VASPACE_A,       0x90f1)
    ▲ 由下面这层持有它的句柄
ctxshare    (FERMI_CONTEXT_SHARE_A, 0x9067)  ← 占一个 subcontext / VEID 槽位
    ▲ 由下面这层持有它的句柄
channel     (…_CHANNEL_GPFIFO_A,    0xc46f 等)
    ▲ 可选：channel 先归入 TSG
TSG         (KEPLER_CHANNEL_GROUP_A, 0xa06c)  ← 一组 channel 一起调度
```

RM 内部就是这么取的（`kernel_channel.c:692`）：

```c
pKernelChannel->pVAS = pKernelChannel->pKernelCtxShareApi->pShareData->pVAS;
```

然后把 VA space 句柄缓存到 channel 上（`:1036-1037`）。

**S5 抓到的那棵树不是随意的，它正是这条链的实例化。**

---

## 3. 建 channel 要交什么

`NV_CHANNEL_ALLOC_PARAMS`（ogkm `src/common/sdk/nvidia/inc/alloc/alloc_channel.h:296-342`，别名 `NV_CHANNELGPFIFO_ALLOCATION_PARAMETERS`）。**实测 `sizeof` = 368（580.126.20）**：

| 字段 | 偏移 | 类型 | 作用 |
|---|---|---|---|
| `hObjectError` | 0 | `NvHandle` | error context DMA；**也是 doorbell token 的落地处** |
| `gpFifoOffset` | 8 | `NvU64` | **GPFIFO 环的 GPU VA** |
| `gpFifoEntries` | 16 | `NvU32` | 环的**项数**（不是字节数） |
| `flags` | 20 | `NvU32` | bit 24 = `CLIENT_MAP_FIFO` |
| `hContextShare` | 24 | `NvHandle` | 与 `hVASpace` 互斥 |
| `hVASpace` | 28 | `NvHandle` | |
| `hUserdMemory[8]` | 32 | `NvHandle[8]` | **每个 subdevice 一个 USERD 内存对象** |
| `userdOffset[8]` | 64 | `NvU64[8]` | USERD 在该对象内的偏移 |
| `engineType` | 128 | `NvU32` | `NV2080_ENGINE_TYPE_*` |

`NV_MAX_SUBDEVICES = 8`。**数组化的原因是 SLI**：一个 channel 在每张卡上都有一份 USERD，kickoff 时对每个 subdevice 各写一次。

> **注意这里没有任何 pushbuffer 字段。** GPFIFO 环的地址和项数交给 RM，pushbuffer 的地址却不用 —— 因为 **pushbuffer 的地址是写在 GPFIFO entry 里的**，RM 不需要预先知道。

**USERD 归属有明文**（`alloc_channel.h:227-235`，`NVOS04_FLAGS_CHANNEL_CLIENT_MAP_FIFO` 注释）：

> "This flag specifies that the client is expected to map USERD themselves and RM need not do so."

**ABI 漂移的第三个数据点**：S6 测到 `0x906f GF100_CHANNEL_GPFIFO` 在 595.58.03 是 **368**、615.71.09 是 **376**。这里对 580.126.20 头文件编探针也得 **368** —— 说明 368 至少稳定了 580→595 两个大版本，**漂移发生在 595→615 之间**。

---

## 4. GPFIFO entry 那 64 位

一个 entry 是 **8 字节**（ogkm `class/cl906f.h:135`，`NV906F_GP_ENTRY__SIZE 8`），分两个 32 位字：

| 字段 | 位 | 含义 |
|---|---|---|
| `GP_ENTRY0_FETCH` | `0:0` | `UNCONDITIONAL`(0) / `CONDITIONAL`(1) |
| `GP_ENTRY0_NO_CONTEXT_SWITCH` | `1:1` | 取这段时不切上下文 |
| `GP_ENTRY0_GET` | `31:2` | pushbuffer 段地址的**低 32 位 >> 2** |
| `GP_ENTRY1_GET_HI` | `7:0` | 地址的**高 8 位** |
| `GP_ENTRY1_PRIV` | `8:8` | `USER`(0)/`KERNEL`(1) —— **Turing 起消失**（见下方代际表与事实核查） |
| `GP_ENTRY1_LEVEL` | `9:9` | `MAIN`(0) / `SUBROUTINE`(1) |
| `GP_ENTRY1_LENGTH` | `30:10` | 段长度 **>> 2**（21 位，最大 8 MiB） |
| `GP_ENTRY1_SYNC` | `31:31` | `PROCEED`(0) / `WAIT`(1) |
| `GP_ENTRY1_OPCODE` | `7:0` | `NOP`/`ILLEGAL`/`GP_CRC`/`PB_CRC` |

**地址 = `GET_HI:GET` 拼出 38 位，左移 2 位 = 40 位 GPU VA 上限（1 TiB）。长度同样以 4 字节为单位**，所以 pushbuffer 每段必须 4 字节对齐。

NVIDIA 自己的打包代码（ogkm `src/common/unix/nvidia-push/src/nvidia-push.c:203-214`）：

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

紧跟其后是三个 `nvAssert`：段不越过缓冲区末尾、`putOffset` 4 字节对齐、`length` 4 字节对齐且非零。**对齐不是约定，是被断言的硬要求。**

### 代际差异

| 代 | 头文件 | 变化 |
|---|---|---|
| Volta | `clc36f.h:269` | **最后一个带 `PRIV` 的**（`NVC36F_GP_ENTRY1_PRIV 8:8`） |
| **Turing** | `clc46f.h:270-271` | **`GP_ENTRY1_PRIV` 已消失** —— bit 8 整个跳过：`GET_HI 7:0` 直接接 `LEVEL 9:9` |
| Ampere | `clc56f.h:272-273` | 同样无 `PRIV` |
| **Hopper** | `clc86f.h:169-189` | 新增 `GP_ENTRY0_PB_EXTENDED_BASE_OPERAND 24:8` 与 `OPCODE_SET_PB_SEGMENT_EXTENDED_BASE = 0x4` |
| Blackwell A/B | `clc96f.h` / `clca6f.h` | 沿用 Hopper |

**extended base 的意义，源码给了明确理由**（`nvidia-push-init.c:769-780`）：

> "Force the virtual mapping to be naturally aligned. This ensures that the allocation cannot cross a **40-bit boundary**, so we can initialize the higher bits of the VA with the `PB_EXTENDED_BASE_OPERAND` GPFIFO command **once at init time** and not worry about it being able to change between any two GPFIFO entries."

即：38 位（左移后 40 位）覆盖不到 VA 更高位，Hopper 起把高位拆出来，用一条**单独的、不指向 pushbuffer 的 entry**（opcode `0x4`）在建 channel 时设一次，之后所有 entry 相对这个基址。取值就是 bit 40 以上（`nvidia-push-init.c:1243-1246`）：

```c
static NvU32 GetExtendedBase(NvU64 offset)
{
    return NvU64_HI32(offset) >> 8;
}
```

代价是必须保证整个 pushbuffer 落在同一个 40-bit 区间，`nvidia-push-init.c:1261-1272` 用三个 `nvAssert` 盯着。**这是 GPFIFO entry 格式十几年来唯一一次结构性扩张。**

---

## 5. USERD：同一个偏移的两套定义

USERD 有两份独立定义，**必须一致** —— 这是理解"硬件 ABI 怎么被表达"的好样本。

**(a) 硬件位域**（ogkm `src/common/inc/swref/published/maxwell/gm107/dev_ram.h:39-52`）：

```c
#define NV_RAMUSERD_GP_GET             (34*32+31):(34*32+0)
#define NV_RAMUSERD_GP_PUT             (35*32+31):(35*32+0)
#define NV_RAMUSERD_BASE_SHIFT         9
#define NV_RAMUSERD_CHAN_SIZE          512
```

**(b) C 结构体**（`class/clc36f.h:48-64`，`Nvc36fControl_struct` / `VoltaAControlGPFifo`），实测 `sizeof` = **512**：

| 字段 | 偏移 |
|---|---|
| `Put` | `0x40` = 64 |
| `Get` | `0x44` = 68 |
| `GPGet` | `0x88` = **136** |
| `GPPut` | `0x8c` = **140** |

**两套对得上**：`NV_RAMUSERD_GP_GET` = `34*32` = **136** = `0x88`；`GP_PUT` = `35*32` = **140** = `0x8c`。
硬件位域用"dword 索引 × 32"，C 结构体用字节偏移 —— **同一个东西的两种表达**。

`sizeof` = 512 也与 `NV_RAMUSERD_CHAN_SIZE 512` 一致；RM 的 HAL 直接由 shift 算尺寸（`kernel_fifo_gm107.c:1544-1556`）：

```c
*pSize = 1 << NV_RAMUSERD_BASE_SHIFT;      // = 512
```

**Blackwell 把客户端可见字段砍到只剩 `GPPut`**（`class/clc96f.h:29-33`）：

```c
typedef volatile struct Nvc96fControl_struct {
 NvU32 Ignored00[0x23];        /*                          0000-008b */
 NvU32 GPPut;                  /* GP FIFO put offset       008c-008f */
 NvU32 Ignored01[0x5c];
} Nvc96fControl, BlackwellAControlGPFifo;
```

`Ignored00[0x23]` = 35 dwords = 140 字节，正好把 `GPPut` 顶到 `0x8c` —— **偏移没变，只是其余字段对客户端不再可见**。

> **USERD 里没有 doorbell 字段。** token 是通过 error context 的 notification 槽位送达的（见下节）。

---

## 6. doorbell：Volta 前后分家，token 从哪来

kickoff 有两套实现，HAL 按 channel class 选（ogkm `nvidia-push.c:1101-1141`）：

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

**本机 T4 是 Turing → 走 `DoorbellKickoff` 分支，且 `clientAllocatesUserD = TRUE`。**

**pre-Volta（`UserDKickoff`）**：只写 USERD 就完事，注释很直白：

> "Write GP_PUT to USERD. On GPUs where HOST snoops USERD, this is all we need to do to kick off the channel."

**Volta+（`DoorbellKickoff`）**：HOST 不再 snoop USERD，所以要两步：

> "1. Write GP_PUT to USERD; 2. Write the channel's token to HOST's doorbell register."

实现是先调 `UserDKickoff`，插一个内存屏障，然后（`nvidia-push.c:517-519`）：

```c
doorbell = (volatile NvU32 *)(pUserMode + NVC361_NOTIFY_CHANNEL_PENDING);
*doorbell = pTokenNotifier->info32;
```

doorbell 寄存器在 usermode 页里。`VOLTA_USERMODE_A`（class `0xc361`）是唯一把头文件写全的一代（`class/clc361.h:27-33`）：

```c
#define NVC361_NV_USERMODE__SIZE    65536
#define NVC361_NOTIFY_CHANNEL_PENDING    0x00000090
```

即：BAR0 里 `0x810000`–`0x81ffff` 这 **64 KiB** 是 usermode 页，**doorbell 在页内偏移 `0x90`**。

> 这解释了 S5 抓到的 `TURING_USERMODE_A`(0xc461) 为什么"mapped at 64 KiB"，
> 以及 `tests.rs` 那句 **"maps real GPU registers, not system memory"**。
> Turing+ 的 `clc461.h`/`clc561.h` 等**只定义 class ID，没有寄存器偏移** —— 各代沿用 `NVC361_*` 常量。

### token 是一次 control 调用换来的

`NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN` = **`0xc36f0108`**。注释（`ctrl/ctrlc36f.h:59-77`）：

> "This command returns an opaque work submit token … If the client has provided an error context handle during channel allocation, and the error context is large enough … a notification at index `NV_CHANNELGPFIFO_NOTIFICATION_TYPE_WORK_SUBMIT_TOKEN` will be sent with the work submit token value."

参数结构只有一个 `NvU32 workSubmitToken`。notification index 是 **1**。

RM 侧把整件事讲清楚了（ogkm `src/nvidia/src/kernel/rmapi/nv_gpu_ops.c:5593-5597`）：

> "In Volta+, a channel can submit work by 'ringing a doorbell' on the gpu after updating the GP_PUT. The doorbell is a register mapped in the client's address space and **can be shared by all channels in that address space**. Each channel writes a **channel-specific token** to the doorbell to trigger the work."

紧接着（`:5616-5626`）：

```c
channel->workSubmissionOffset = (NvU32 *)((NvU8*)rmSubDevice->clientRegionMapping
                                        + NVC361_NOTIFY_CHANNEL_PENDING);
channel->workSubmissionToken = params.workSubmitToken;
```

**这两行把 doorbell 的全部机制说完了**：
**偏移 `0x90` 是一个寄存器，所有 channel 共用；值是 token，每 channel 不同 —— 所以 GPU 一看就知道是谁在敲门。**

Hopper 起 usermode 页多了可选分配参数（`nvos.h:3320-3336`）：`bBar1Mapping`（走 GMMU/BAR1 还是 BAR0）、`bPriv`（PRIV 页还是普通 VF 页）。**即 doorbell 那页 MMIO 默认走 BAR0，Hopper 起可选改走 BAR1。**

---

## 7. 一次提交的字节级走查 ★ 本讲核心

**场景**：Ampere（`0xc56f`），Volta+ 路径。已建立的状态：

| 项 | 值 |
|---|---|
| pushbuffer（main 段）GPU VA | `0x0000_0007_0000_0000` |
| GPFIFO 环 GPU VA | `0x0000_0007_0001_0000`，1024 项 |
| progress-tracker 段 GPU VA | `0x0000_0007_0001_2000` |
| 当前 `gpPutOffset` | `4`（项索引，**必须是偶数**） |
| main 段当前 `putOffset` | `0` |
| doorbell token | `0x0000_0abc`（RM 之前通过 `0xc36f0108` 给的） |

### 第 1 步：往 pushbuffer 写命令

驱动写了 12 个 dword 的 method（48 字节），`putOffset` 从 `0` 变成 `0x30`。
**这一步纯粹是往映射好的内存里写字。**

### 第 2 步：填 GPFIFO entry[4]

`FillGpEntry` 算：

```
base   = 0x700000000 + 0x0  = 0x700000000
length = 0x30 - 0x0         = 0x30

gpEntry0: GET(31:2)     = LO32(base) >> 2 = 0x00000000 >> 2 = 0     → 0x00000000
gpEntry1: GET_HI(7:0)   = HI32(base)      = 0x00000007
          LENGTH(30:10) = 0x30 >> 2       = 0xC  → 0xC << 10 = 0x00003000
          其余位 = 0                                              → 0x00003007
```

写进内存（小端）：
```
GPFIFO[4]  = 00 00 00 00   07 30 00 00
             └ gpEntry0 ┘   └ gpEntry1 ┘
```

**反向解码验证**（把 `FillGpEntry` 倒着做）：
```
地址 = (GET_HI << 32) | (gpEntry0 & ~3)
     = (0x07 << 32) | 0x00000000 = 0x700000000   ✓
长度 = ((gpEntry1 >> 10) & 0x1fffff) << 2
     = ((0x00003007 >> 10) & 0x1fffff) << 2 = 0xC << 2 = 0x30   ✓
```

### 第 3 步：填 GPFIFO entry[5] —— progress tracker

**这是 NVIDIA 自带 push 库的做法，不是硬件要求**：每次 kickoff 固定消耗**两个** entry
（`nvidia-push-priv.h:77`，`NV_PUSH_NUM_GPFIFO_ENTRIES_PER_KICKOFF 2`），
第二个指向一小段只做 semaphore release 的 pushbuffer，让 CPU 知道 GPU 跑到哪了。

tracker 段按 `gpPutOffset` 定位（`nvidia-push.c:291-293`）：
```
entrySize = 6 dword = 24 字节   （Volta+：1 header + 5 method）
entry     = gpPutOffset >> 1 = 4 >> 1 = 2
putOffset = 24 * 2 = 0x30
```
写完 6 个 dword 后 `buffer - base = 0x30 + 0x18 = 0x48`：
```
base   = 0x700012000 + 0x30 = 0x700012030
length = 0x48 - 0x30        = 0x18
gpEntry0 = 0x00012030
gpEntry1 = GET_HI 0x07 | LENGTH (0x18>>2 = 6) << 10 = 0x1800  → 0x00001807

GPFIFO[5]  = 30 20 01 00   07 18 00 00
```

payload 编码两个进度值（位域 `GET 17:0`、`GP_GET 31:18`）：
```
GET    (17:0)  = putOffset / 4   = 0x30 / 4 = 12   （pushbuffer 消费到第 12 dword）
GP_GET (31:18) = gpPutOffset / 2 = 4 / 2    = 2    （GPFIFO 消费到第 2 对 entry）
payload = 12 | (2 << 18) = 0x0008000C
```

GPU 执行到这段时把 `0x0008000C` 写进一块 **CPU 可见的 semaphore 内存**。CPU 读它并解码（`nvidia-push.c:157-164`）：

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

> **一个反直觉的结论：Volta+ 上 CPU 不读 USERD 里的 `GP_GET` 来判断进度**，
> 而是读这个 **GPU 自己写回来的 semaphore**。USERD 的 `GP_GET`（`0x88`）由 GPU 维护，
> 是给 GPU/HOST 看的。这也是 Blackwell 能把 USERD 砍到只剩 `GPPut` 的一半理由。

### 第 4 步：算新指针，等空位

```
nextGpPut = (gpPutOffset + 2) & (numGpFifoEntries - 1) = (4 + 2) & 1023 = 6
```
（`& (n-1)` 要求环大小是 2 的幂。）然后自旋等 GPU 追上（`nvidia-push.c:403-408`）：

```c
while (nextGpPut == ReadGpGetOffset(push_buffer)) {
    if (nvPushCheckChannelError(push_buffer)) {
        nvAssert(!"A channel error occurred in nvWriteGpEntry()");
        return FALSE;
    }
}
```

`gpPutOffset` 永远是偶数，因为一次推进 2。

### 第 5 步：内存屏障

`NV_CPU_MEMFENCE()` —— x86 上 `sfence`，ARM 上 `dsb sy`，PPC 上 `lwsync`。注释说明原因：

> "Make sure all CPU writes to writecombined memory get flushed"

**pushbuffer 和 GPFIFO 通常是 write-combine 映射，不刷出去 GPU 会读到旧值。**
→ 这与 S9 讲的"WC 是这类孔径的必需映射类型"直接呼应。

### 第 6 步：kickoff

`hal.kickoff(p, oldGpPut=4, newGpPut=6)`。Volta+ 走 `DoorbellKickoff`：

```
① USERD[0x8c] = 6                              ← GPPut，每个 subdevice 各写一次
② 屏障（ARM: dsb sy）
③ *(volatile NvU32*)(pUserMode + 0x90) = 0xabc  ← doorbell，每个 subdevice 各写一次
```

### 第 7 步：更新本地状态

`gpPutOffset = 6`。

### 总计

> **3 次内存写**（pushbuffer 12 dword、GPFIFO 2 entry、USERD 1 dword）
> **+ 1 次 MMIO 写**（doorbell）**+ 2 个屏障**。
> **零次 syscall，零次 ioctl。**

RM 上一次出场是在**建 channel** 时，以及那次**换 token** 的 control 调用 —— **都在提交之前**。

**这就是 S1 那个"537 恒定"的完整机制解释。**

> **SLI 下每步都是循环**：① 和 ③ 都"每个 subdevice 各一次"，因为 `hUserdMemory[8]` 是数组。单卡时循环退化。
>
> **区分两件事**：CUDA kernel 的**代码**怎么来的（PTX→SASS 的 JIT）是纯用户态 codegen，不走 ioctl；**启动**才是这里走查的七步。

---

## 8. 内存布局：四样东西，六次分配

§2.2 分的四类，落到实际对象上是**六次独立的 RM 分配**：

| | 对象 | RM class | 位置 | CPU 怎么写 | GPU 怎么读 |
|---|---|---|---|---|---|
| ① | pushbuffer + GPFIFO 环 + tracker | `NV01_MEMORY_SYSTEM` `0x3e` | **系统内存** | 直接写，write-combine | HOST 按 **GPU VA** DMA 读 |
| ② | ① 那块的 GPU VA | `NV50_MEMORY_VIRTUAL` `0x50a0` | 只是地址，无物理页 | — | — |
| ③ | USERD | `NV01_MEMORY_LOCAL_USER` `0x40` | **显存** | 写 `GPPut`，uncached | **ESCHED 按物理地址读** |
| ④ | progress semaphore | `NV01_MEMORY_SYSTEM` | 系统内存 | 读（进度） | GPU 写 |
| ⑤ | notifier 数组 | `NV01_MEMORY_SYSTEM` | 系统内存 | 读（token/错误） | RM 写 |
| ⑥ | doorbell | `VOLTA_USERMODE_A` `0xc361` | **不是内存** | 写 MMIO `+0x90` | — |

两条值得记住的分工：

- **CPU 高频写的流式数据（pushbuffer）在系统内存**，write-combine 映射，物理上是散页 —— 所以 1 MiB pushbuffer **不需要 1 MiB 连续物理内存**。这就是第 5 步 `sfence` 存在的原因。
- **GPU 前端每次调度都要碰的状态（USERD）在显存**，而且 **ESCHED 按物理地址访问它，不经 GPU 页表**。

**pushbuffer、GPFIFO 环、progress tracker 不是三块内存，是一块内存的三段**（`nvidia-push-init.c:1379-1392`）。

**这些 class 正是 S5 实验抓到的那些**：`0x3e`(26 次)、`0x40`(15 次)、`0x50a0`、`0xc461`、`0xc46f`、`0xa06c`。

---

## 9. 本项目怎么处理这些对象

| 对象 | 本项目怎么处理 |
|---|---|
| channel / TSG / ctxshare / VA space | **纯转发 RM_ALLOC**，guest driver 不理解（S1 的设计纪律） |
| pushbuffer / GPFIFO / tracker / semaphore / notifier | 走 **window 映射**（S9），guest 与 GPU 共享同一批页 |
| USERD（在显存） | 走 window 映射 |
| doorbell 页（`TURING_USERMODE_A`） | 走 window 映射，但背后是 **GPU 寄存器** |
| **提交本身** | **完全不跨界** —— guest UMD 写已映射内存 + 写 doorbell |

**这就是"one message per 59 frames"的机制来源。**

---

## 10. 实验（Tier 1）

### 10.1 确认 channel 相关 class 全部出现

```sh
cd labs/baremetal/s05-object-tree
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

**实测已确认**（S5）：`0xc46f TURING_CHANNEL_GPFIFO_A`、`0xa06c KEPLER_CHANNEL_GROUP_A`、`0x9067 FERMI_CONTEXT_SHARE_A`、`0x90f1 FERMI_VASPACE_A`、`0xc461 TURING_USERMODE_A`、`0xc5b5 TURING_DMA_COPY_A`、`0xc5c0 TURING_COMPUTE_A` 全部出现，且 `hParent` 关系符合 §2.3 的链。

### 10.2 用机制解释 S1 的恒定 ioctl

```sh
cd labs/baremetal/s01-ioctl-count
NS="1 10 100 1000" ./run.sh
```

| 阶段 | 能说什么 |
|---|---|
| S1 时 | "ioctl 次数与 N 无关" —— **只有现象** |
| **S11 后** | "因为提交 = **3 次内存写 + 1 次 MMIO 写 + 2 个屏障**，全程不经内核。RM 只在建 channel 与换 token 时出场，那部分已含在 537 里" —— **有机制** |

### 10.3 延伸（学生自己做）

1. **手工复算 §7 的 entry[4]/[5]**，再反向解码验证。改一个 `putOffset` 重算，看位域怎么变。
2. `cuobjdump -all ./your_cuda_program` 看嵌入的 SASS/PTX 段 —— 区分"代码怎么来"与"怎么启动"。
3. **开放研究题**：若把 doorbell 页也放进 window，guest 写它会发生什么？window 背后是 VMM 贴的映射（`MAP_SHARED` 到 guest RAM 的 memfd），**MMIO 写能否穿透到真实 GPU 寄存器**？读 `device/src/nvidia/window.rs` 的 `map_unrecorded` 与 `WindowPlacer::place`，看 `fd` 是什么。答案不在讲义里。

---

## 11. 残留问题

提交路径清楚了：RM 只在建 channel 时出场，之后纯用户态。

但 S4 埋了一个长线问题一直没回收：

> S4 发现 **RM 的核心逻辑不在开源部分**，`kernel_gsp.c` 有 6726 行、`rpc.c` 在 **`vgpu/` 目录下**、`RPC_QUEUE_COUNT = 1`。
> 本机 host 上有 **`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin`（29 MiB）**。
>
> **RM 的逻辑到底在哪跑？CPU 侧那 6726 行在做什么？**
> **哪些调用被转发到固件？参数怎么过去（指针在两边地址空间不同）？**
> **为什么 guest 里绝不需要 `gsp_*.bin`？**

→ **S12｜RM 的逻辑在哪跑？—— GSP-RM**（回收 S4 长线残留）

---

## 附：本讲的第一性原理链条

```
GPU 是协处理器，有自己的指令流/页表/调度器
  → CPU 与 GPU 之间无"函数调用"通道
  → CPU 只能：① 写命令进 GPU 可读内存 ② 通知 GPU
      → ① 普通内存写（DMA 可达，走 GPU VA）
      → ② 必须硬件可感知 → MMIO 寄存器写（doorbell）
      → **提交 = 3 次内存写 + 1 次 MMIO 写 + 2 屏障，零 syscall**
          → S1 的 537 恒定得到机制解释

四样东西不同类：pushbuffer/GPFIFO/USERD 是内存，doorbell 是寄存器
  → BAR1 是 CPU 看显存的孔径；BAR2 是 RM 私有，客户端拿不到
  → **pushbuffer 不在 BAR2；提交不经过 RM**

ctxshare 与 vaspace 不能同时有效；TSG 只能用 ctxshare
  → VA space ← ctxshare ← channel ← TSG 是一条链

GPFIFO entry 只有 38 位地址（左移 2 = 40 位）
  → Hopper 起用 extended base 补高位，建 channel 时设一次
  → 代价：整个 pushbuffer 必须落在同一 40-bit 区间（三个 nvAssert 盯着）

Volta+ HOST 不再 snoop USERD
  → 必须写 GP_PUT **再**敲 doorbell
  → doorbell 偏移 0x90 所有 channel 共用，值是 per-channel token
      → GPU 一看 token 就知道是谁在敲门

CPU 高频写的流式数据在系统内存（WC，散页）
GPU 前端每次调度碰的状态（USERD）在显存，ESCHED 按物理地址读
  → WC 不刷出去 GPU 读到旧值 → 第 5 步 sfence 必需
```