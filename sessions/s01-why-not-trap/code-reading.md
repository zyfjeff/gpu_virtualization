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

## 走读产出

1. GPU 与网卡在"谁编程硬件"上的本质区别是什么？
2. 为什么**纯**模拟硬件（解析命令缓冲）对 NVIDIA 不可行（不是工程量问题）？kayfabe 怎么绕开的？
3. 转发 API 的两个致命伤分别是什么？
4. "ioctl 次数与 N 无关"这个预言从哪几个约束推出？
5. 实验里 `0x2a` 的 size=32 对应哪个结构体？怎么验证的？
6. guest driver 刻意**不**做什么？为什么？
7. 为什么"单流带宽不够"**不成立**？真正成立的四条理由是什么？
