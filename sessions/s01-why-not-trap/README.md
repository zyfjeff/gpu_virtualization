# S1｜你会虚拟化网卡，那你会虚拟化 GPU 吗？

> **Part 0 — 问题的提出** · 约 2h · Tier 1 实验（裸机，已验证可跑）
> 受众：内核/虚拟化工程师。本讲假设你熟悉 virtio、描述符环、doorbell、VM exit。
> **本讲自包含**：所需论断与实测数据全部写在这里。出处以 `文件:行` 标注。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

你虚拟化过网卡。virtio-net 那套你闭着眼能写：guest 填描述符环，敲 doorbell，host 端收包发包，中断回注。

现在有人告诉你：**GPU 也是"描述符环 + 门铃"**。GPU 的命令提交就是往一个环形缓冲（GPFIFO）里写条目，然后写一个 doorbell 寄存器通知硬件。结构上和 virtio-net 高度相似。

那么问题来了：

> **既然结构相似，为什么不能照搬 virtio-net 的思路虚拟化 GPU？**

更尖锐的版本。业界确实有照搬的思路，而且已经实现了：

- **Venus / virgl**：把每个图形 API 调用（`vkCmdDraw`、`vkCmdBindPipeline`…）序列化，送到 host，host 端重放。这就是"转发 API"。
- **virtio-gpu 的 2D/3D 模式**：guest 发命令，host 端的 virglrenderer 翻译成宿主 GL 调用。

这些都能跑。那为什么本项目不走这条路，而是选了一条看起来很奇怪的路 —— **转发内核驱动 ABI**？

还有一个更基础的疑问：如果 GPU 真是"描述符环 + 门铃"，那**模拟硬件**（trap doorbell 的 MMIO 写，host 端解析命令缓冲）为什么也不行？

本讲要从第一性原理回答这三个"为什么不行"，并用一个可测量的实验证明正解为什么成立。

---

## 2. 第一性原理

**先不看任何代码。** 从三个约束推导。

### 约束 A：帧数据的量级

一帧 4K RGBA：

```
3840 × 2160 × 4 B = 33.2 MB / 帧
60 fps          → 1.99 GB/s
```

这是**必须被 GPU 读到、且必须被显示/编码链路读到**的数据量。

推论：任何要求"帧数据每次提交都跨 VM 边界拷贝"的方案，都要在 VM exit 路径上反复搬运这个量级。

> ⚠️ **本推论在 S9 被实测修正过，务必连着读。**
> S9 在 T4 上实测裸机 `cudaMemcpy` 带宽 **~6 GB/s**，**高于** 1.99 GB/s 的单流需求。
> 所以"单流带宽不够"**不是**成立的理由 —— 本讲这里的表述过强。
>
> **真正成立的理由是**：① VM 跨界把一次拷贝放大成多次 memcpy + VM exit + 序列化；
> ② 多 VM 聚合需求（项目实测 **12 个 VM 共享一张卡**）；
> ③ **guest 必须持有真实 GPU 指针才能本地编码/合成**（能力问题，带宽再够也解决不了）；
> ④ 零 CPU 拷贝成本。
>
> 详见 S9 §4.1。**这是课程方法论的示范：推导必须接受实测检验，包括本课程自己的推导。**

→ **帧数据应当共享，而非逐帧搬运。** 而共享的前提是两边映射到**同一批物理页**。

### 约束 B：谁在编程硬件

这是 GPU 与网卡**最本质**的区别，也是最容易被忽略的。

| | 网卡 | GPU |
|---|---|---|
| 谁填描述符/命令缓冲 | **guest 内核**（virtio-net 驱动） | **闭源用户态库**（`libcuda.so`、`libvulkan_nvidia.so`） |
| 命令缓冲的内容谁定义 | virtio 规范（公开） | NVIDIA 硬件 ISA（**闭源**） |
| host 端能否理解内容 | 能，规范公开 | **不能**，除非重写 NVIDIA 驱动 |

推论 1：**模拟硬件这条路堵死。** trap doorbell 之后，host 拿到的是一个命令缓冲指针。要解析它，你得知道 NVIDIA 的硬件命令格式 —— 那是闭源的。你等于要在 host 重写一个 GPU 驱动。这不是工程量问题，是**知识不可得**问题。

推论 2：**转发 API 这条路代价极高。** 既然命令缓冲是闭源 UMD 建的，那让 UMD 跑在 host、guest 只发 API 调用，似乎可行（这就是 Venus）。但代价是：

```
一帧的 Vulkan 调用数：数千个 vkCmd*
每个调用 → 一次跨界（序列化 + VM exit + host 重放）
60 fps → 每秒数十万次跨界
```

而且更致命的：**host 拥有 buffer，guest 拿不到真实 GPU 指针**。于是 guest 里的 compositor 无法追踪 buffer，guest 也无法本地做 NVENC 编码（编码需要 GPU 指针）。`ARCHITECTURE.md:43-45` 记的就是这个。

**路线②的计算侧变体：CUDA API remoting（libcuda 拦截）**

Venus/virgl 是图形界的故事。计算界同一思路有更直接的实现：**在 guest 里拦截 CUDA API，RPC 到 host 执行**（rCUDA、vCUDA、GVirtuS 等）——把 `libcuda.so` 换成 stub（或 `LD_PRELOAD` 劫持），每个 `cu*`/`cuda*` 调用转发给 host 的真驱动。容器界的 HAMi/libvgpu.so hook 的也是这一层（目标是配额/节流，不是 VM 虚拟化；上游 `docs/gpu-sharing-design-comparison.md` 有详细对比）。

注意它与"模拟硬件"的关键区别：**拦截面是公开、有文档的 CUDA API，不是闭源硬件 ISA**。所以闭源 UMD 不妨碍这条路**可行**——不需要理解命令缓冲，真 libcuda 在 host 跑。"NVIDIA 世界无法转发 API"是过强表述：无法自建的是*说硬件协议的假 UMD*，不是*公开 API 边界上的 RPC stub*。

但它继承路线②的全部代价，还多两条自己的：

1. **跨界 ∝ 调用数**：每个 `cudaLaunchKernel`/`cudaMemcpy` 一次 RPC（批处理可摊薄传输，摊不掉逐调用的序列化与重放）。
2. **指针语义破裂**：`cudaMalloc` 返回的 device 指针是 host 侧地址，guest 里无意义；`cudaMemcpy` 的 host 指针要求 host 读 guest 内存——要么数据逐次跨界，要么自建内存注册机制（等于重新发明 S8）。
3. **追 API 面**：CUDA API 每个 release 演化（`cuGetProcAddress`、graphs、stream-ordered 分配……），stub 要永远追。
4. **逐 API 竖井（结构性致命伤）**：CUDA remoting 对 Vulkan/GL/NVENC/NVDEC 毫无作用，每个 API 要一个自己的拦截器。而**所有 API 都收敛到同一套 ioctl ABI**（S2 验证）——转发这个"窄腰"，一套机制让全部 API 工作，包括你没听说过的闭源 API。

所以这条路在"HPC 集群、API 使用面窄、延迟可容忍"的生态位里成立（rCUDA 的真实生态），但对本项目的目标（多 VM 共享、全生态保真、O(1) 跨界），被路线③支配。

> **深潜**：拦截点陷阱（本机实测：cudart 静态链接 + dlopen/dlsym 解析，LD_PRELOAD 覆盖符号为何失败）、kernel 注册旅程、五个硬问题、代表系统（rCUDA/vCUDA/GVirtuS/BitFusion/cricket）、CUDA graphs 缓解、以及含直通/vGPU/MIG/容器 hook 的**七路线全景对比**，见 [`reference/virt-routes.md`](../../reference/virt-routes.md)。

### 约束 C：那还剩什么？

把两条堵死的路划掉，剩下的空间是：

> **让闭源 UMD 原封不动跑在 guest 里**（它自己建命令缓冲、自己写 GPU 内存），
> **只把它脚下的内核接口虚拟化**。

UMD 与内核之间唯一的契约是什么？`/dev/nvidia*` 上的 **ioctl + mmap**。这套接口是 NVIDIA 的**内核 ABI** —— 它虽然也闭源于用户态库，但**开源内核模块暴露了它**，且 gVisor 的 `nvproxy` 已经证明转发它可行。

于是得到本项目的核心论断：

> **GPU 的"工作"是写内存，不是发消息。**
> 网卡的工作是发包（必须过 host）；GPU 的工作是往**已映射的内存**里写命令（不必过 host）。
> 所以虚拟化 GPU 的正解不是"虚拟化设备"，而是**虚拟化 ABI**。

### 这个论断的可检验预言

如果上述推导成立，那么它必须给出一个**可测量的预言**：

> **设置期**（建 context、分配对象、映射内存）会产生 ioctl；
> **运行期**（提交命令、搬数据）**不产生 ioctl**，因为它们走已映射的内存。
>
> 因此：**ioctl 次数应当与工作量无关。**

这不是修辞，是可以拿 strace 验的。第 4 节就验它。

---

## 3. 代码印证

推导完了，现在看代码是否印证。

### 3.1 实测的跨界比例

`ARCHITECTURE.md:38-39`：

> "The work itself doesn't cross. The guest submits a frame by writing to memory it has already mapped, and that memory is the host's. Over **813,691 measured frames**, the backend handled **one message per 59 frames**."

813691 帧 / 59 ≈ 13791 条消息。若转发 API，这个数字会是**数亿**。

### 3.2 guest driver 刻意"不理解 ABI"

`driver/README.md:13-14`：

> "The module copies parameter blocks and **does not interpret RM calls**."

这是设计纪律，不是偷懒。guest driver 只做三件**只有 guest 内核能做**的事（`driver/README.md:16-22`）：

1. 把参数块里的 guest fd 换成 backend 的 handle
2. pin 住进程按 CPU 地址注册的内存，把 guest-physical 地址发过去
3. 把 backend 放好的内存映射进用户进程

**其余全部原样搬运。** 为什么？因为一旦 guest driver 开始"理解"RM 调用，它就要跟着 NVIDIA 每个 release 变 —— 而 ABI 是会漂移的（S6/S16 会量化这件事）。

### 3.3 三条路的谱系

> **总览图**：[`assets/s1-routes-map.md`](../../assets/s1-routes-map.md) —— 按栈层次给全部八条路线归位（含直通/vGPU/MIG/容器 hook），mermaid 渲染。

`docs/gpu-sharing-design-comparison.md` §15.1 列了七个选项按隔离强度排序。本讲只需记住三档：

| 路线 | 代表 | 跨界的东西 | 致命约束 |
|---|---|---|---|
| 模拟硬件 | kayfabe | MMIO trap + 命令解析 | 硬件 ISA 闭源，知识不可得 |
| 转发 API（图形） | Venus / virgl | 每个图形调用 | 调用数 ∝ 工作量；guest 无真实 GPU 指针 |
| 转发 API（计算） | rCUDA / vCUDA / GVirtuS（libcuda 拦截） | 每个 CUDA 调用 | 同上，另加：逐 API 竖井、追 API 面演化 |
| **转发内核 ABI** | **virtio-nvgpu**、gVisor nvproxy | **只有设置期 ioctl** | ABI 随 release 漂移（可治，见 S16） |

Intel/AMD 的 **DRM native context** 是同一思路的"官方版本"：guest 跑真驱动，只有提交跨界。NVIDIA 没有对应物，且因为 UMD 闭源，外部无法自建 —— 所以只能转发内核 ABI。（`ARCHITECTURE.md:47-53`）

---

## 4. 实验（Tier 1，裸机，已验证）

### 4.1 要验的预言

> ioctl 次数与工作量 N 无关。

### 4.2 怎么跑

实验机 `<LAB_HOST>`（3× Tesla T4，驱动 595.99.02，CUDA 13.2）。**T1 无需任何安装** —— nvcc 已装但不在 PATH。

```sh
# 本地或远程均可
cd labs/baremetal/s01-ioctl-count
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

材料：
- [`cudaloop.cu`](../../labs/baremetal/s01-ioctl-count/cudaloop.cu) — 分配一次显存，然后启动 N 次 kernel；可选每次迭代做 4 字节 D2H 拷贝
- [`run.sh`](../../labs/baremetal/s01-ioctl-count/run.sh) — 编译、对多个 N 跑 strace、统计 ioctl、导出命令号分布

### 4.3 实测结果（2026-11-26，Tesla T4 / 595.99.02 / CUDA 13.2）

**A 组：每次迭代只启动 kernel，最后拷一次**

| N | ioctl 数 | 程序输出 |
|---|---|---|
| 1 | **537** | `result=1.0 PASS` |
| 10 | **537** | `result=10.0 PASS` |
| 100 | **537** | `result=100.0 PASS` |
| 1000 | **537** | `result=1000.0 PASS` |

**B 组：每次迭代都做一次 4 字节 D2H 拷贝**

| N | ioctl 数 | 程序输出 |
|---|---|---|
| 1 | **537** | `result=1.0 PASS` |
| 10 | **537** | `result=10.0 PASS` |
| 100 | **537** | `result=100.0 PASS` |
| 1000 | **537** | `result=1000.0 PASS` |

**工作量翻 1000 倍，ioctl 次数一个不增。**

B 组尤其值得盯：1000 次 `cudaMemcpy` **也没有产生任何额外 ioctl**。说明小拷贝走的是设置期就已映射好的 staging buffer —— **连数据搬运都不跨界**。

预言成立。

### 4.4 那 537 个 ioctl 是什么？

strace 不认识 NVIDIA 的 ioctl 名，只打印 `_IOC(...)`。但字段够我们解码。N=100 时的分布：

| `_IOC_NR` | size | 次数 | 解码 |
|---|---|---|---|
| `0x2a` | `0x20`=32 | **250** | `NV_ESC_RM_CONTROL` |
| `0x2b` | `0x30`=48 | **126** | `NV_ESC_RM_ALLOC` |
| `0x4e` | `0x38`=56 | 31 | `NV_ESC_RM_MAP_MEMORY` |
| `0xc9` | 4 | 12 | `NV_ESC_REGISTER_FD` (201) |
| `0xce` | `0x10`=16 | 8 | `NV_ESC_ALLOC_OS_EVENT` (206) |
| `0x27` | `0x38`=56 | 5 | `NV_ESC_RM_ALLOC_MEMORY` |
| `0x29` | `0x10`=16 | 4 | `NV_ESC_RM_FREE` |
| `0xd7` | `0x230`=560 | 2 | `NV_ESC_NUMA_INFO` (215) |
| `0xd6` | 8 | 2 | `NV_ESC_SYS_PARAMS` (214) |
| `0xc8` | `0x900`=2304 | 2 | `NV_ESC_CARD_INFO` (200) |

三个观察，每个都通向后面的讲次：

**① type 字段全是 `0x46`，即 ASCII `'F'`。**
这不是巧合，是 NVIDIA 的 ioctl 命名空间。`gen/src/ioctl.rs:5-16` 说明存在两套 escape（前端 ≥200、RM ≤0x5F），都编码在 `_IOC_NR` 里，靠范围不撞。→ **S3**

**② size 与 driver 里的结构体定义逐字节吻合。**
`0x2a` size=32 ↔ `NVOS54_PARAMETERS`（`driver/virtio_gpu_nv.c:366-374`：4×u32 + u64 + 2×u32 = 32）
`0x2b` size=48 ↔ `NVOS64_PARAMETERS`（`:376`）
`0x29` size=16 ↔ `NVOS00`（hRoot / hObjectParent / hObjectOld / status）
→ 这不是猜测，是**实测验证了 ABI 结构**。→ **S3**

**③ 70% 的 ioctl 是 RM_CONTROL(250) + RM_ALLOC(126)。**
即：一个"什么都不做"的 CUDA 程序，跨界成本的绝大部分花在**建对象和查属性**上，而不是干活。这正是"设置期密集、运行期稀疏"的微观证据。→ **S5/S6**

### 4.5 判读要点

- 若你的 ioctl 数**随 N 增长** → 说明该 CUDA 版本/路径每次提交都过内核，本讲论断在该配置下不成立，值得深挖（这本身是好研究题）
- 537 这个绝对值**依赖驱动版本与 CUDA 版本**，不要当常数背；**不变的是"与 N 无关"这个性质**（2026-11-27 同机复测：总 622 = RM type='F' 528 + UVM ~94，N=1..10000 恒定，性质不变）
- 另有少量 `_IOC(_IOC_NONE, 0, ...)`（type=0）的 ioctl。**它们也是 NVIDIA 的 —— 是 `/dev/nvidia-uvm` 上的 UVM ioctl**。UVM 故意不用 `'F'` 编码（两套编码陷阱见 S13）。解码 RM 时按 type 过滤是对的，但不能把它们当"无关噪声"

> ⚠️ **自我纠错（2026-11-27，第四处）**：初版把 type=0 判为"不是 NVIDIA 的，来自其他 fd，忽略"——**错了**。
> 复测时追了 fd 全生命周期：fd 9 先开 sysfs 文件，关闭后同号被 `/dev/nvidia-uvm` 拿走；
> 95 条 type=0 ioctl 全部落在该 fd、全部返回 0，第一条就是 `_IOC(_IOC_NONE, 0, 0x1, 0x3000)` = **0x30000001 = `UVM_INITIALIZE`**。
> 对照 ogkm `uvm_ioctl.h`（Linux 下 `UVM_IOCTL_BASE(i)=i`），raw 号全部可命名：
> `0x17`=CREATE_RANGE_GROUP、`0x1b`=REGISTER_CHANNEL、`0x21`=MAP_EXTERNAL_ALLOCATION、
> `0x25`=REGISTER_GPU（本机恰出现 3 次，每卡一次）、`0x49`=CREATE_EXTERNAL_RANGE……
> S13 本就正确写了"UVM 的 type 不是 'F'"，S1/S3 此前未与之对齐，现已统一修正。

---

## 5. 残留问题

本讲证明了：**转发内核 ABI 的跨界成本是 O(1)，转发 API 是 O(N)**。

但它把一个问题推到了台前：

> **那 537 个 ioctl 构成的"内核 ABI"，到底是什么？**
>
> 我们已经看到它的编号规则（type `'F'`、两套 escape 命名空间）和几个结构体的大小。
> 但 `NV_ESC_RM_CONTROL` 那 250 次调用在查什么？`NV_ESC_RM_ALLOC` 那 126 次在建什么对象？
> 为什么一个空程序要建 126 个对象？

要回答这个，得先知道**应用调 `cudaMalloc` 时到底发生了什么** —— 那条从用户态库到 `/dev/nvidia*` 的路径。

→ **S2｜应用调 `cudaMalloc` 时，到底发生了什么？**

---

## 附：本讲的第一性原理链条（供复习）

```
帧数据 ~2 GB/s
  → 不能每次拷贝 → 必须共享物理页
      → 两边映射同一批页 → 需要"一次握手换永久共享"（S9）

命令缓冲由闭源 UMD 写、格式闭源
  → host 无法解析 → 模拟硬件堵死
  → 让 UMD 跑 host 则每个 API 调用跨界 → 转发 API 代价 O(N)
      → 且 guest 拿不到真实 GPU 指针 → 无法本地编码/合成

剩下唯一空间：UMD 留在 guest，虚拟化它脚下的 ioctl + mmap
  → 工作 = 写已映射内存 → 运行期零跨界
  → 预言：ioctl 次数与 N 无关
      → 实测 537 恒定（N=1..1000）✓
```