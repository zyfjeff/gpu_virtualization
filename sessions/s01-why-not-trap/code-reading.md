# S01 源码走读

> **本文件自包含**：关键代码与实测数据已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 论断本身

**`ARCHITECTURE.md:32-39`**：

> "Two things cross the boundary:
> - **ioctls**, mostly while a device is being set up
> - **memory mappings**, set up once and then used directly
>
> **The work itself doesn't cross.** The guest submits a frame by writing to memory it has already mapped, and that memory is the host's. Over **813,691 measured frames**, the backend handled **one message per 59 frames**."

813691 / 59 ≈ **13791 条消息**。若转发 API，这个数会是**数亿**。

**`ARCHITECTURE.md:8-30`** 的 "The idea" 与那张 ASCII 图给出总图景：
**UMD 不改，只换它脚下的设备节点。**

---

## 2. 为什么不是 Venus

**`ARCHITECTURE.md:41-53`**：

> "Venus forwards every Vulkan call. That means thousands of crossings per frame. **The host owns the buffers, so a compositor in the guest can't track them. And the guest never holds a real GPU pointer, so it can't encode locally.**
>
> Intel and AMD solve this with _DRM native context_: the guest runs the real driver and only submissions cross. **NVIDIA has nothing like it, and outsiders can't build one because the user-mode driver is closed source.**
>
> NVIDIA does expose a **kernel ABI**, though. gVisor's `nvproxy` already forwards it, with Vulkan, CUDA and NVENC working. We do the same thing, but across a real VM boundary."

**两个致命伤**：调用数 ∝ 工作量；**guest 无真实 GPU 指针**（能力问题，带宽再够也解决不了）。

**`README.md:7-13`** 的商业/工程动机：

> "1. Passthrough locks the whole GPU to one VM.
> 2. vGPU costs real money and only works on datacenter cards.
> 3. API forwarding (Venus, virgl) is hella slow, and doesn't support NVENC or CUDA."

---

## 3. guest driver 刻意"不理解 ABI"

**`driver/README.md:13-22`**：

> "The module copies parameter blocks and **does not interpret RM calls**. The few things it has to do itself are things only the guest kernel can do:
> - Replace a guest file descriptor inside a parameter block with the backend's handle for the same file.
> - Pin the pages behind memory a process registers by CPU address, and send their guest-physical addresses.
> - Map what the backend placed. Device memory comes from the shared window, region 1. A CUDA semaphore pool comes from the UVM aperture, region 2, mapped write-back."

**读什么**：这是**设计纪律，不是偷懒**。一旦 guest driver 开始"理解"RM 调用，它就要跟着 NVIDIA 每个 release 变 —— 而 ABI 会漂移（S6/S16）。

**三件只有 guest 内核能做的事** → S7（fd 翻译）、S8（pin 页）、S9（映射）。

**GPL 的原因**（`driver/README.md:3-4`）：内核符号访问要求 GPL。
`driver/virtio_gpu_nv.c:5945-5947`：`MODULE_LICENSE("GPL")`。

---

## 4. 路线谱系

| 路线 | 代表 | 跨界的东西 | 致命约束 |
|---|---|---|---|
| 纯模拟硬件（**解析命令**） | **无已知 NVIDIA 实现** | MMIO trap + 命令解析 | **引擎语义闭源，知识不可得** |
| 控制面模拟 + 数据面直通 | **kayfabe** | 仅 BAR0 写 trap，**命令流不解析** | 要自己模拟 GSP + RM，维护逐代 chip 模型 |
| 转发 API | Venus / virgl | 每个图形调用 | 调用数 ∝ 工作量；guest 无真实 GPU 指针 |
| **转发内核 ABI** | **virtio-nvgpu**、gVisor nvproxy | **只有设置期 ioctl** | ABI 随 release 漂移（可治，S16） |

**Prior art**（`ARCHITECTURE.md:193-203`）：
- **gVisor `nvproxy`** 先证明了转发内核 ABI 可行，其版本化表是本项目的模型
- **`nvkvm-pv`**（同作者 Reindert Pelsma）独立达到同一设计；其姊妹 **`kayfabe`** 走另一条路
- **DRM native context**（Intel/AMD）是同一思路的"官方版本"
- **`chromeos/virtio-media`** 是仓库布局的来源

> **kayfabe 的归类要精确**：上游原话是 "Its sibling kayfabe **emulates the device itself** instead"（`ARCHITECTURE.md:199`）。
> 这句容易被读成"解析命令缓冲、模拟引擎"，**但 kayfabe 不解析命令流**：
> 它让 guest 跑原厂驱动，只 trap BAR0 写，生 host 孪生 channel 让真引擎原样执行 pushbuffer
> （其 `ARCHITECTURE.md`："the guest's pushbuffer runs on the real engine **unparsed**"、`kf-chan`："**Never a CPU executor**"）。
> 它模拟的是**控制面**（假 GSP `kf-gsp` + 模拟 RM `kf-rm`/`kf-chip`/`kf-abi`，"Control plane: **authored, never forwarded**"）。
> 机制、三类 channel、"mirror never adopt" 与 PTX walk kernel diff 见 [`virt-routes.md` §1.1](../../reference/virt-routes.md)【文档自述，未本机复验】。

**路线全景与多维对比**：见 [`reference/virt-routes.md`](../../reference/virt-routes.md) §1（本课程自有）。
本项目**不是最强隔离**（S15）；三方横向对比见 [`reference/isolation-comparison.md`](../../reference/isolation-comparison.md)。

> 上游出处：七选项按隔离强度排在 `docs/nvidia-driver-primer.md:3790-3792`（§15.1），**不在** `gpu-sharing-design-comparison.md`（那份只到 §12 + 附录）。

---

## 5. 实验解码出的 ABI（与 S3 对照）

**`gen/src/ioctl.rs:5-16`** 的两套命名空间注释解释了实验里 `0x2a`/`0x2b`（RM，≤0x5F）
与 `0xc8`/`0xc9`（前端，≥200）为何不撞。

**前端常量**（`gen/src/ioctl.rs:24-38`，`NV_IOCTL_BASE=200`）对上实验：
`0xc8`=200 CARD_INFO、`0xc9`=201 REGISTER_FD、`0xce`=206 ALLOC_OS_EVENT、`0xd6`=214 SYS_PARAMS、`0xd7`=215 NUMA_INFO。

**RM 常量**（`:44-66`）对上：`0x27` ALLOC_MEMORY、`0x29` FREE、`0x2a` **CONTROL**、`0x2b` **ALLOC**、`0x4e` MAP_MEMORY。

**结构体尺寸验证**：

`driver/virtio_gpu_nv.c:366-374` `NVOS54_PARAMETERS`：
```c
__le32 hClient; __le32 hObject; __le32 cmd; __le32 flags;   // 4×4 = 16
__le64 params;                                              // +8  = 24
__le32 paramsSize; __le32 status;                           // +8  = 32
```
→ 实验测到 `nr=0x2a` 的 `size=0x20`=**32**，**逐字节吻合**。

`driver/virtio_gpu_nv.c:376-395` `NVOS64_PARAMETERS` = **48** → 实验 `nr=0x2b` 的 `size=0x30`=48 ✓
`NVOS00`（hRoot/hObjectParent/hObjectOld/status）= **16** → 实验 `nr=0x29` 的 `size=0x10`=16 ✓

**这不是猜测，是实测验证了 ABI 结构。**

---

## 6. 实测数据（本讲实验产出）

**ioctl 次数与工作量无关**：

| N | 1 | 10 | 100 | 1000 |
|---|---|---|---|---|
| A 组（只启动 kernel） | **537** | **537** | **537** | **537** |
| B 组（每次迭代都 memcpy） | **537** | **537** | **537** | **537** |

**B 组尤其值得盯**：1000 次 `cudaMemcpy` 也没产生额外 ioctl —— 小拷贝走设置期已映射好的 staging buffer。
**连数据搬运都不跨界。**

**命令号分布（N=100）**：
```
250  _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x2a, 0x20)   → NV_ESC_RM_CONTROL   (NVOS54, 32B)
126  _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x2b, 0x30)   → NV_ESC_RM_ALLOC     (NVOS64, 48B)
 31  ... 0x4e, 0x38   → NV_ESC_RM_MAP_MEMORY
 12  ... 0xc9, 0x4    → NV_ESC_REGISTER_FD
  8  ... 0xce, 0x10   → NV_ESC_ALLOC_OS_EVENT
  5  ... 0x27, 0x38   → NV_ESC_RM_ALLOC_MEMORY
  4  ... 0x29, 0x10   → NV_ESC_RM_FREE
```

**三个观察**：
1. **type 全是 `0x46` = `'F'`** —— NVIDIA 命名空间
2. **size 与结构体定义逐字节吻合**
3. **70% 是 RM_CONTROL(250) + RM_ALLOC(126)** —— 一个"什么都不做"的程序，跨界成本绝大部分花在**建对象和查属性**上

**机制解释在 S11**：提交 = 3 次内存写 + 1 次 MMIO 写 + 2 屏障，零 syscall。

---

## 7. 带宽论断的适用边界

**"单流带宽不够"不成立**：T4 裸机实测 `cudaMemcpy` **~6 GB/s**，**高于** 4K@60fps 的 **1.99 GB/s** 单流需求。所以不能把"要在 VM exit 路径上扛 ~2 GB/s"当作否证理由。

**真正成立的理由**：
1. VM 跨界把一次拷贝放大成多次 memcpy + VM exit + 序列化
2. 多 VM 聚合（项目实测 **12 VM 共享一卡**）
3. **guest 必须持真实 GPU 指针才能本地编码/合成**（能力问题，最硬）
4. 零 CPU 拷贝成本

**详见 S9 §4.1。**

---

## 8. 拓展节的代码锚点（README §5）

> 拓展节谈机制，**不在讲义里放位域**。这里是想核对字节时的落点。
> 全部相对 ogkm（`NVIDIA/open-gpu-kernel-modules`）。

### 8.1 GPFIFO entry 到底怎么填（T4 那一代）

**`kernel-open/nvidia-uvm/uvm_turing_host.c:189-208`** `uvm_hal_turing_host_set_gpfifo_entry()`：

```c
fifo_entry_value  = HWVALUE(C46F, GP_ENTRY0, GET, NvU64_LO32(pushbuffer_va) >> 2);
fifo_entry_value |= (NvU64)(HWVALUE(C46F, GP_ENTRY1, GET_HI, NvU64_HI32(pushbuffer_va)) |
                            HWVALUE(C46F, GP_ENTRY1, LENGTH, pushbuffer_length >> 2) |
                            sync_value) << 32;
*fifo_entry = fifo_entry_value;
```

**读什么**：
- 条目只有 8 字节，装的是 **pushbuffer 的 GPU VA + 长度 + 同步标志**，不是数据描述
- VA 与长度都 **>>2** 存放（4 字节为单位），有断言兜：`va % 4 == 0`、`length % 4 == 0`（`:199-200`）
- 调用方 `uvm_channel.c:984-1015` `internal_channel_submit_work()`：写完条目 → `mb()` → 写 GP_PUT。**屏障顺序是正确性的一部分**（注释明说 GPU 可能在 GP_PUT 写入后立刻改动那些数据）

**位域定义**：`kernel-open/nvidia-uvm/clc46f.h:263-280`（`NVC46F_GP_ENTRY__SIZE = 8`）

### 8.2 同 8 字节的双重解释

**`uvm_turing_host.c:210-216`** `uvm_hal_turing_host_set_gpfifo_noop()`：

```c
// A NOOP control GPFIFO does not require a GP_ENTRY0.
*fifo_entry = (NvU64)(HWVALUE(C46F, GP_ENTRY1, LENGTH, 0) |
                      HWCONST(C46F, GP_ENTRY1, OPCODE, NOP)) << 32;
```

**读什么**：正常条目里 entry1 的 `7:0` 是 **GET_HI**；控制条目里同一段是 **OPCODE**（NOP / ILLEGAL / GP_CRC / PB_CRC）。**同一个环按条目类型切换解释方式** —— 这是操作码空间，不是结构体。virtq_desc 的 INDIRECT 只是换个表，字段语义不变。

**同步语义真的在用**：`uvm_channel.c:3560` 发出 `UVM_GPFIFO_SYNC_WAIT`。

### 8.3 命令流能操作自己的调度与故障（§5.3 旁证）

**`clc46f.h:250-260`**：

- `NVC46F_YIELD_OP_RUNLIST_TIMESLICE` / `NVC46F_YIELD_OP_TSG` —— 方法：**主动让出调度时间片**
- `NVC46F_CLEAR_FAULTED`，`TYPE_PBDMA_FAULTED` / `TYPE_ENG_FAULTED` —— 方法：**清除自己的故障状态**

**读什么**：命令流不是被动的数据描述，它能操作执行它的那个引擎的调度与故障状态。→ **S11**（调度）、**S13/S14**（故障）。

### 8.4 上下文保存/恢复：per-arch 的契约（§5.4-5.5）

**`src/common/inc/swref/published/{pascal,turing,ampere,blackwell}/*/dev_ctxsw_prog.h`** —— **每代硬件各一份**。

配套：`src/nvidia/inc/kernel/gpu/gr/kernel_graphics_context_buffers.h`、`gr_ctxsw_dump_stage.h`。

**读什么**：GPU **有**保存/恢复引擎状态的机制（抢占式上下文切换）。所以热迁移难**不在能力**。难在这套契约 per-arch、随版本变、且是内部实现细节而非稳定 ABI。

### 8.5 一个读码陷阱：PBDMA_PB_HEADER 是解码态

**`src/common/inc/swref/published/turing/tu102/dev_esched_pbdma.h:43`** 的 `NV_PBDMA_PB_HEADER(i)`（偏移 `0x84 + i*8192`）**不是 pushbuffer 原始 word**，是 **PBDMA 引擎的内部寄存器**，存**已解析**的 header。

证据：**`src/nvidia/src/kernel/gpu/fifo/arch/turing/kernel_fifo_tu102.c:913-918`** 把它写进 `NV_RAMFC_PB_HEADER` —— **channel context 保存区**（`dev_ram.h`，word 33），不是命令流。

原始 pushbuffer word 是 **class 的 DMA 编码**：`clc46f.h:284-335`（`NVC46F_DMA_SEC_OP` / `INCR_ADDRESS` / `INCR_SUBCHANNEL` / `INCR_COUNT` / `TERT_OP`）。

**两者位域不同**：地址 `11:0` vs `13:2`、子通道 `15:13` vs `18:16`；操作码值 1/3/4/5/7 一致，0/2/6 名字不同（C46F 说"去看 `TERT_OP`"，PBDMA 存解析结果）。

**UVM 自己构造 method header 的地方**（完全开源，最好的对位材料）：
`kernel-open/nvidia-uvm/uvm_push_macros.h:119-129` `UVM_METHOD_INC` / `UVM_METHOD_NONINC`。

**读什么**：混淆"引擎内部解码态"与"软件写入的原始编码"会得出错误结论。`LEVEL`/`CONDITIONAL` 属于 **GPFIFO entry**，不属于 method header。

### 8.6 论据的边界：SUBROUTINE 硬件有但驱动未用

全仓 `grep -rn "LEVEL_SUBROUTINE\|FETCH_CONDITIONAL" --include=*.c` → **只命中 class 头文件，无任何实现发出它们**。

**所以"命令流有子程序/条件执行"不能当论据** —— 硬件有，读得到的驱动没用。站得住的是 §8.2 的两条。

---

## 走读产出

1. GPU 与网卡在"谁编程硬件"上的本质区别是什么？
2. 为什么**纯**模拟硬件（解析命令缓冲）对 NVIDIA 不可行（不是工程量问题）？kayfabe 怎么绕开的？
3. 转发 API 的两个致命伤分别是什么？
4. "ioctl 次数与 N 无关"这个预言从哪几个约束推出？
5. 实验里 `0x2a` 的 size=32 对应哪个结构体？怎么验证的？
6. guest driver 刻意**不**做什么？为什么？
7. 为什么"单流带宽不够"**不成立**？真正成立的四条理由是什么？

**拓展节（README §5）**：

8. "解码 → 解析引用 → 重放"三步，网卡为什么每步都平凡？GPU 每步各卡在哪？
9. "解析引用"这一步，网卡的地址和 GPU 的地址分别落在**谁掌握的地址空间**里？为什么这是根本性差异而非难度差异？
10. **自包含**和**可乱序**是一回事吗？为什么立论必须落在前者？
11. GPU 有抢占式上下文切换，说明引擎状态**可以**保存。那热迁移到底难在哪三点？
12. 为什么说"热迁移难"和"不能照搬 virtio-net"是同一个根因？这个根因怎么解释 S16 的存在？
13. 谁能做 GPU 热迁移？为什么这是知识边界而非工程能力问题？
14. §8.6：为什么 SUBROUTINE / CONDITIONAL FETCH **不能**当论据？§8.5：`NV_PBDMA_PB_HEADER` 与原始 pushbuffer word 差在哪？