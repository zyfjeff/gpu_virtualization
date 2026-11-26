# S11｜命令怎么到 GPU？—— 写内存 + 敲门铃

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 实验
> 承接 S10 残留问题：*命令到底怎么提交？为什么运行期零 ioctl？*
> 复用来源：primer §6.1-6.9（尤其 §6.2 四样东西、§6.3 三个句柄谁套谁、§6.8 字节级走查）
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S1 实测：**工作量翻 1000 倍，ioctl 次数一个不增（恒 537）**。当时把这当作"工作不跨界"的证据，但**没解释机制**。

现在必须回答：

> **一次 kernel launch / 一帧绘制，如果不发 ioctl，那它到底做了什么？**

S5 抓到了相关对象：`TURING_CHANNEL_GPFIFO_A`(0xc46f)、`KEPLER_CHANNEL_GROUP_A`(0xa06c, TSG)、`TURING_USERMODE_A`(0xc461, doorbell 页)、`FERMI_VASPACE_A`(0x90f1)、`FERMI_CONTEXT_SHARE_A`(0x9067)。

**它们各自是什么？怎么协作？**

还有一个常见混淆要澄清：**pushbuffer 在 BAR2 里吗？提交经过 RM 吗？**

---

## 2. 第一性原理

### 2.1 GPU 是协处理器，不"接收调用"

CPU 与 GPU 之间没有"函数调用"通道。GPU 有自己的指令流、自己的页表、自己的调度器。

推论：**CPU 能做的只有两件事** ——
1. 把命令**写进一块 GPU 能读到的内存**
2. **通知 GPU** "有新命令了"

第 1 件是普通内存写（DMA 可达）。第 2 件必须是一个**GPU 硬件能感知的信号** —— 那就是 MMIO 寄存器写（doorbell）。

**所以提交路径必然是"三次内存写 + 一次 MMIO 写"，不可能有 syscall。** 这就是 S1 论断的机制根据。

### 2.2 四样东西，不是同一类

primer §6.2 的表是本讲的核心：

| 名字 | 内存还是寄存器 | 谁分配 | 谁写 | 用什么地址寻址 |
|---|---|---|---|---|
| **pushbuffer** | 内存 | 客户端 | CPU（UMD） | **GPU VA** |
| **GPFIFO** | 内存 | 客户端 | CPU | **GPU VA** |
| **USERD** | 内存 | **Volta+ 客户端自己分配** | CPU 写 `GP_PUT`；**GPU 侧回写 `GP_GET`** | GPU VA，**CPU 另有一份映射** |
| **doorbell** | **寄存器** | GPU 的 usermode 页 | CPU 写一次 | **CPU VA（MMIO）** |

**前三块是普通内存，GPU 通过 DMA 读，寻址走 GPU 自己的页表。只有 doorbell 是 MMIO。**

推论：前三块可以在**系统内存或显存**里，位置由客户端决定；doorbell 必须在 GPU 的寄存器空间。

### 2.3 两个常见混淆的澄清

primer §6.2 明确指出：

> **pushbuffer 不在 BAR2 里，提交也不经过 RM。**
> - **BAR1** 是 CPU 看显存的孔径。pushbuffer 若放在显存里，CPU 就是通过 BAR1 写它的。
> - **BAR2** 是 **RM 私有**的管理孔径，**客户端拿不到**。
>
> **RM 只在建立 channel 时出场**；channel 建好之后，提交是纯用户态的三次内存写 + 一次 MMIO 写。

**这解释了 S1 的 537 恒定**：那 537 次里包含了建 channel 的开销（设置期），之后每次提交都不再碰 RM。

### 2.4 USERD 为什么是"双向"的

`GP_PUT` 由 CPU 写（"我放到这里了"），`GP_GET` 由 **GPU 回写**（"我读到这里了"）。

推论：USERD 是**CPU 与 GPU 共享的控制块**，两边都写它。所以它必须对两边都可访问 —— 这就是为什么"CPU 另有一份映射"。

**在 VM 场景下这意味着什么？** USERD 若落在 window 里，guest 与 host GPU 看到的是同一份 → `GP_GET` 的回写 guest 直接可见。**这是 S9 共享映射的一个具体收益。**

### 2.5 三个句柄是一条链，不是并列

primer §6.3：建 channel 要交 `hContextShare` 和 `hVASpace`，但它们**不能同时有效**（ogkm `kernel_channel.c:306-312`）：

> "Context share and vaspace handles can't be active at the same time."

进了 TSG 更严格 —— **只能用 ctxshare**（`:421-427`）。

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

**推论：S5 抓到的那棵树不是随意的，它正是这条链的实例化。**

---

## 3. 代码印证

### 3.1 USERD 归属有明文

ogkm `src/common/sdk/nvidia/inc/alloc/alloc_channel.h:227-235`，`NVOS04_FLAGS_CHANNEL_CLIENT_MAP_FIFO` 注释：

> "This flag specifies that the client is expected to map USERD themselves and RM need not do so."

NVIDIA 自带 push 库把它做成 HAL 能力位（`src/common/unix/nvidia-push/src/nvidia-push.c`）：
- **Volta 及以后**：`pHal->caps.clientAllocatesUserD = TRUE`（`:1120`）
- Kepler B / Maxwell / Pascal：`FALSE`（`:1134`），USERD 由 RM 安排

**本机 T4 是 Turing（Volta 之后）→ 客户端自己分配 USERD。**

### 3.2 doorbell：Volta 前后分家

primer §6.7 讲 doorbell token 从哪来。**Turing 属"之后"那一侧**，与 Kepler/Maxwell/Pascal 的机制不同。

S5 抓到的 `TURING_USERMODE_A`(0xc461) 就是 **usermode/doorbell 页**。`device/src/nvidia/tests.rs:1006-1007` 的注释：

> "**TURING_USERMODE_A is the usermode doorbell aperture, so this maps real GPU registers, not system memory.**"

**这是全课程唯一一处"guest 映射到真实 GPU 寄存器"的地方** —— 其余 window 映射的都是内存。

### 3.3 本项目怎么处理这些对象

| 对象 | 本项目怎么处理 |
|---|---|
| channel / TSG / ctxshare / VA space | **纯转发 RM_ALLOC**，guest driver 不理解（S1 的设计纪律） |
| pushbuffer / GPFIFO / USERD 所在内存 | 走 **window 映射**（S9），guest 与 GPU 共享同一批页 |
| doorbell 页（`TURING_USERMODE_A`） | 走 window 映射，但背后是 **GPU 寄存器**（`tests.rs:998-1008` 那条 T4 链的终点，mapped at 64 KiB） |
| 提交本身 | **完全不跨界** —— guest UMD 写已映射内存 + 写 doorbell |

**这就是 `ARCHITECTURE.md:38-39` "one message per 59 frames" 的机制来源。**

### 3.4 class ID 与架构绑定（S6 的延续）

S6 实测：`TURING_CHANNEL_GPFIFO_A`(0xc46f) 的 params sizeof 在 595→615 从 **368 涨到 376**。而**整个 GPFIFO 家族跨 8 个架构都涨了 8 字节**。

**说明 channel 参数结构体是共享的**，改一处波及所有架构的 class。这正是 S6 "一次改动波及 12 个 class" 的实例。

---

## 4. 实验（Tier 1）

### 4.1 观察 channel 建立

复用 S5 的 sniffer 输出，筛出 channel 相关 class：

```sh
cd labs/baremetal/s05-object-tree
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
# 在 ② 的 class 列表里找：
#   0xc46f TURING_CHANNEL_GPFIFO_A
#   0xa06c KEPLER_CHANNEL_GROUP_A (TSG)
#   0x9067 FERMI_CONTEXT_SHARE_A
#   0x90f1 FERMI_VASPACE_A
#   0xc461 TURING_USERMODE_A (doorbell)
# 在 ③ 的树里看它们的 hParent 关系
```

**实测已确认这些 class 全部出现**（S5 实验 ②）。

### 4.2 验证"提交不产生 ioctl"

**这就是 S1 的实验**，现在有了机制解释：

```sh
cd labs/baremetal/s01-ioctl-count
NS="1 10 100 1000" ./run.sh
```

**判读升级**：S1 时只知道"恒定 537"；现在能解释**为什么** —— 因为提交是三次内存写 + 一次 MMIO 写，全程不经内核。

### 4.3 延伸（学生自己做）

1. 用 `cuobjdump -all` 看可执行文件里嵌的 GPU 代码段（primer §1.3），确认 SASS/PTX
2. 对照 primer §6.8 的**字节级提交走查**，手工推演一次提交写了哪四处
3. 思考：**若把 doorbell 页也放进 window，guest 写它会发生什么？** （提示：window 背后是 VMM 贴的映射，MMIO 写能否穿透？这是本项目一个值得深挖的边界）

---

## 5. 残留问题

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
  → CPU 只能：① 写命令进 GPU 可读的内存 ② 通知 GPU
      → ① 是普通内存写（DMA 可达，走 GPU VA）
      → ② 必须是硬件可感知的信号 → MMIO 寄存器写（doorbell）
      → **提交 = 三次内存写 + 一次 MMIO 写，不可能有 syscall**
          → S1 的 537 恒定得到机制解释

四样东西不同类：pushbuffer / GPFIFO / USERD 是内存，doorbell 是寄存器
  → 前三块可在系统内存或显存，客户端决定位置
  → BAR1 是 CPU 看显存的孔径；BAR2 是 RM 私有，客户端拿不到
  → **pushbuffer 不在 BAR2；提交不经过 RM**

USERD 双向：CPU 写 GP_PUT，GPU 回写 GP_GET
  → 是共享控制块，两边都写 → CPU 另有一份映射
  → VM 下落进 window 则 GP_GET 回写 guest 直接可见

ctxshare 与 vaspace 不能同时有效；TSG 只能用 ctxshare
  → VA space ← ctxshare ← channel ← TSG 是一条链
  → S5 抓到的树正是这条链的实例化

Volta+ 客户端自己分配 USERD（HAL 能力位）
  → T4 是 Turing，属"之后" → 客户端自分配
  → doorbell 机制也与 Volta 前不同
```