# GPU 虚拟化路线全景 —— 从 API remoting 到 ABI 转发

> S1 的延伸阅读。S1 讲义聚焦"三条路推导"；本文把坐标系补全：
> **路线全景（含 kayfabe 的控制面模拟路线）、CUDA API remoting 深潜、多维对比**。
> 来源标注沿用课程纪律：【已核实】= 本机实测或逐条核对源码；【通用背景】；【文献自述】= 论文/文档声称，未本机复验。

---

## 0. 坐标系：跨界接口选在哪一层

所有路线的本质区别只有一个：**guest/host 边界切在栈的哪一层**。

```
应用
 │  ① CUDA / GL / Vulkan API          ← API remoting 切这里（逐 API）
 ▼
闭源 UMD（libcuda / libGLX_nvidia / venus…）
 │  ② ioctl + mmap（内核 ABI）         ← ABI 转发切这里（唯一窄腰）
 ▼
KMD（nvidia.ko / 假驱动 / guest 真驱动）
 │  ③ MMIO / DMA / 中断                ← 纯模拟硬件、kayfabe（仅 BAR0 写）、vGPU 切这里
 ▼
GPU 硬件                              ← 直通 / MIG 不切，直接分硬件
```

**越往上切，接口面越宽、越逐 API、越要追演化；越往下切，越需要闭源知识或硬件支持。**
② 是唯一"窄腰"：所有 API 汇聚于此，且开源内核模块暴露了它（S4）。

容器层 hook（HAMi）切在 ① 但**不跨 VM/机器边界**——目标是配额，不是虚拟化，单列。

---

## 1. 路线总览

| # | 路线 | 代表 | 边界位置 | 一句话 |
|---|---|---|---|---|
| 0 | **直通** | VFIO passthrough | 不切 | 整卡给一个 VM，无共享。基线 |
| 1a | **纯模拟硬件** | **无已知 NVIDIA 实现** | ③ | host 假装是 GPU 并**解析命令缓冲**。引擎语义闭源 → 知识不可得（S1 §5） |
| 1b | **控制面模拟 + 数据面直通** | **kayfabe** | ③（仅 BAR0 写） | guest 跑**原厂驱动**；假 GSP + 模拟 RM **自己答**控制面，孪生 channel 让 pushbuffer **原样上真引擎、不解析**。§1.1 |
| 2 | **API remoting·图形** | virgl / Venus | ① | guest 假 UMD 序列化图形 API，host 重放。Mesa 开源才可行 |
| 3 | **API remoting·计算** | rCUDA / vCUDA / GVirtuS / BitFusion / cricket | ① | guest 拦截 CUDA API，RPC 到 host 真驱动。§2 深潜 |
| 4 | **容器层 hook** | HAMi / libvgpu.so | ①（进程内） | 同内核同驱动，hook 只为配额/节流/虚拟视图。不是 VM 虚拟化 |
| 5 | **内核 ABI 转发** | gVisor nvproxy / **virtio-nvgpu** | ② | 闭源 UMD 原样跑，只转发 ioctl+mmap。本课程主线 |
| 6 | **中介直通** | NVIDIA vGPU（GRID） | ③（部分） | guest 跑**真 guest 驱动**，host vGPU manager 中介 MMIO/调度；新卡 SR-IOV 硬件辅助 |
| 7 | **硬件分区** | MIG（Ampere+） | 硬件 | 物理切分 SM/显存/带宽，硬件隔离。**T4 不支持** |

注意 5 与 6 的关键区别：**谁在 guest 里跑内核驱动**。ABI 转发跑的是本项目写的假驱动（不理解 RM）；
vGPU 跑的是 NVIDIA 官方 guest 驱动（NVIDIA 自己维护 guest/host 协议）。
vGPU 是商业正解但闭源且绑定授权；ABI 转发是外部可自建的路线（gVisor nvproxy 已证明可行）。

**1b 与 5 的关键区别：控制面谁答。** 两者都让真引擎跑 guest 的命令流、都不解析 pushbuffer。
kayfabe **自己模拟 GSP + RM** 来答控制面（所以要维护逐代 chip 模型与 RPC 布局）；
virtio-nvgpu **把控制面转发给 host 真 RM**（所以只需要一张 ABI 表）。见 §1.1。

---

## 1.1 kayfabe：控制面模拟 + 数据面直通

> **【文档自述】** 来源为 kayfabe 仓库 `README.md` 与 `ARCHITECTURE.md`（v3），
> **未本机复验**。项目自述状态为 **RESEARCH**，无安装器/稳定接口，未完成安全审计。
> 仓库：<https://github.com/reindertpelsma/kayfabe>

**它不是"模拟硬件"那一档。** 本课程早期把它归为"trap doorbell + 解析命令缓冲 → ISA 闭源所以堵死"，**这是错的**：

> guest 的 user channel（CUDA / Vulkan / NVENC/NVDEC）→ kayfabe 在 host 侧生一个**孪生 channel**
> （一个 host TSG 对应一个 guest TSG），**"the guest's pushbuffer runs on the real engine unparsed"**。
> `kf-chan` 的设计原则是 **"Never a CPU executor"** —— 没有 CPU 侧的 GPU 工作执行器。

**它从来不解析命令缓冲**，所以"ISA 闭源"这条论证根本没落在它身上。

### 它理解的是"原厂驱动期望被告知什么"

guest 里跑**原厂 NVIDIA 驱动**（Linux 580.159.04 / Windows 580.88），不需要装任何模块。
原厂驱动会初始化 GSP、发 RPC、建对象、读寄存器。kayfabe 的立场是：

> **"Control plane: authored, never forwarded."**
> guest 的 RM 对着一个**假 GSP**（`kf-gsp`）+ **模拟 RM**（`kf-rm` / `kf-chip` / `kf-abi`）说话。
> **"Nothing the guest sends is replayed to the host."**

答案来自三处，且**每个字段都记录自己来自哪一类**：

| 来源 | 内容 |
|---|---|
| **(a) host 真事实** | 通过**非特权** RM control 从真卡读回 |
| **(b) 生成规则** | family 规则与寄存器偏移，**从 NVIDIA 开源驱动头文件生成**（`kf-chip` / `kf-abi`） |
| **(c) 编造值** | **"values that it fabricates so that RM's own code accepts them"** |

**这就是知识边界的另一种划法**：需要的不是"GPU 拿命令干什么"（引擎语义，不可得），
而是"**原厂驱动期望听到什么回答才会继续往下走**"（驱动期望，部分可从开源头生成，其余靠编造 + 让 RM 自己校验）。

### 三类 channel

| 类型 | 谁 | kayfabe 做什么 |
|---|---|---|
| **Passthrough** | guest **user** channel（CUDA/Vulkan/NVENC…） | 生 host 孪生 channel，pushbuffer **不解析**上真引擎 |
| **Translated** | guest **kernel** channel（RM 的 CeUtils scrubber、UVM 的 CE） | 把物理地址的 CE 工作改写到自己的 window，再敲 host ring |
| **Emulated** | 背后没有 GPU 工作的 channel | 直接在 VMM 里执行 |

### 内存：mirror, never adopt

- **一块 store**：guest 显存就是 host 上的一块分配（`fb-mb=` 指定），guest FB 偏移**即**该分配的偏移；guest sysmem 是 hypervisor 的共享 memfd
- **"Mirror, never adopt"**：**绝不把 host 指向 guest 的页表**，host 孪生 channel 的 VA 空间用 kayfabe 自己的 host 映射填充
- **diff 机制**：一个 **PTX walk kernel** 在显存里**就地读 guest 的活页表**，只发出与"host 已确认放置"之间的 **diff**；host 批量 map/unmap（带 TLB-defer 标志、一次 invalidate），逐段 ack（**commit-on-ack**）；被拒的 map 留作差异并重试

> 对照 virtio-nvgpu：本项目是 guest 内核 pin 页 → 发 GPA runs → backend stitch 别名 → 重写一个地址字段（S8）。
> kayfabe 是**在 GPU 上跑一个 kernel 去读 guest 页表再求 diff**。两条路解决同一个"GPU MMU 只有一级、PTE 吃物理地址"的问题（S1 §5.2）。

### 现状与一处有意思的收敛

- **跑通了**：Turing（TU106/TU116）、Ampere（GA102/104/106）、Ada（AD102/104）、Blackwell（GB205/206，GB202 间歇）均有记录；Windows + Linux guest；RTX 4090 上 70 个 Linux 应用 host 全过、guest 过 66
- **trap 面极窄**：**只 trap BAR0 的写**，BAR1/BAR2 从不 trap；vCPU 从不阻塞在 host 工作上
- **一个进程**：QEMU + kayfabe core 链接在一起，没有自己的沙箱子进程（要沙箱就约束整个 hypervisor 进程）
- **不支持 UVM demand paging**：`UnifiedMemoryStreams` / `UnifiedMemoryPerf` / `conjugateGradientUM` 等明确列为 `unsupported (UVM)`

> **两个独立项目在同一个地方失败** —— kayfabe 与 virtio-nvgpu 都不支持 managed memory。
> 这是 **S14 第一性原理论断的旁证**：不是实现没做到，是那条路本身与一次性映射互斥。

---

## 2. CUDA API remoting 深潜（路线 3）

### 2.1 架构与调用流

```
guest                                    host
─────                                    ─────
应用 / cuBLAS / NCCL
  ▼
拦截层（假 libcuda.so 或 hook）
  │  每个 cu*/cuda* 调用 → 序列化 → RPC
  ▼
传输（TCP / IB / RDMA / VM 共享内存）────►  remoting server
                                            ▼
                                          真 libcuda + 真驱动
                                            ▼
                                          GPU
```

三个典型调用的完整旅程：

**`cudaMalloc(&p, n)`**
1. guest stub 发 `ALLOC(n)` RPC
2. host 真 `cuMemAlloc` 得到 **host 侧 device 指针** `p_host`
3. server 建映射表 `guest_handle ↔ p_host`，返回一个 guest 可用的**假指针/句柄**
4. 此后 guest 里所有拿 `p` 做算术、比较、传给 cuBLAS 的代码，操作的都是这个假值

**`cudaMemcpy(h, p, n, D2H)`**
1. `h` 是 **guest 进程的 host 内存**，server 无法解引用
2. 只能：server 从 `p_host` 拷到 server 自己的缓冲 → **数据过传输通道** → guest stub 写进 `h`
3. 每次 memcpy 都是真数据搬运 + 至少一次往返。**裸机上这次拷贝是 DMA，remoting 里是网络包**

**`kernel<<<g,b>>>(p, n)`（最难的一个）**
1. `<<<>>>` 被 nvcc 编译成 `cudaLaunchKernel(func_ptr, ...)`，`func_ptr` 指向 guest 二进制里的 fatbin 注册项
2. host 必须有**同一份 module**：所以 `cudaRegisterFatBinary`/`cudaRegisterFunction` 也要转发，server 侧加载同一 fatbin，建立 `guest func_ptr ↔ host function handle` 映射
3. launch RPC 带 handle + 打包的参数（参数里的指针还要按 2.1 的映射表翻译）
4. host `cuLaunchKernel` 真执行

**结论：remoting 不是"转发一个调用"，是转发一整套对象生命周期 + 在两侧维护影子映射表。**
对照路线 5：这些映射根本不需要存在——guest UMD 自己建对象，handle 翻译只在 ioctl 边界做一次（S7）。

### 2.2 拦截点：三个位置，两个陷阱【已核实，本机 CUDA 13.2】

在实验机对 S1 的 `cudaloop` 二进制实测：

```
$ nm cudaloop | grep " T cudaLaunchKernel"
00000000004773b0 T cudaLaunchKernel        ← 静态链进二进制（nvcc 默认 -cudart static）

$ ldd cudaloop | grep cuda
（空）                                      ← 连 libcuda.so 都不动态依赖！

$ nm -D cudaloop | grep -E "dlopen|dlsym"
U dlopen@@GLIBC_2.2.5
U dlsym@@GLIBC_2.2.5                        ← cudart 运行时 dlopen("libcuda.so.1")+dlsym 解析驱动 API
```

由此，三种拦截方式的成败：

| 拦截方式 | 结果 | 原因 |
|---|---|---|
| `LD_PRELOAD` 覆盖 `cuda*` 符号 | **失败** | cudart 静态链接，符号已在二进制内部解析，不走动态符号表 |
| `LD_PRELOAD` 覆盖 `cu*` 符号 | **不够** | cudart 用 `dlsym(handle, ...)` 在 libcuda 自己的作用域里找符号，绕过全局 interposition |
| **替换整个 `libcuda.so.1`**（rCUDA 式） | 可行 | dlopen 打开的就是你的假库 |
| **hook `dlsym` 本身**（HAMi 式） | 可行 | 在符号解析的源头劫持。上游对比文档证实 HAMi 正是这么做的 |

这解释了为什么 HAMi 的机制是"hook dlsym"而不是简单的 LD_PRELOAD 符号覆盖——
**拦截点必须跟着被测对象的解析方式走**，而解析方式本身随 CUDA 版本演化（见 2.3④）。

### 2.3 五个硬问题

**① 指针语义破裂（能力问题，不是性能问题）**
device 指针是 host 侧地址；guest 拿假值。指针算术、`cudaIpcGetMemHandle`、P2P、
任何"把指针当整数传"的库内部约定都要逐一适配。managed memory 更糟：
缺页发生在**使用指针的机器**上，guest 侧没有真驱动处理缺页（对照 S13/S14：连 ABI 转发都搞不定 managed，remoting 只能直接不支持）。

**② kernel 注册与 module 生命周期**
fatbin 注册、JIT（PTX→SASS 在 host 发生，guest 的 `cuModuleLoadData` 语义要重建）、
`__device__` 全局符号地址、cooperative groups 的 launch 约束……每个都要影子协议。

**③ 异步与错误语义**
裸机上 launch 立即返回、错误在下一个同步点报。remoting 里要么每次 launch 等往返（延迟爆炸），
要么客户端先返回成功（**错误延迟暴露，语义改变**）。stream 顺序、event 计时都要两侧对表。

**④ API 面演化，永远在追**
CUDA 每个 release 加新入口：`cuGetProcAddress`（11.3+，动态查入口——连"拦截哪些符号"本身都变成动态问题）、
CUDA graphs、stream-ordered allocator、`cudaLaunchKernelEx`……stub 覆盖面永远落后于真库。
对照路线 5 的 drift 问题（S16）：ioctl ABI 也漂移，但它是**一个窄腰、有结构、可从开源内核提取**；
CUDA API 面是**宽面、逐符号、闭源文档驱动**。

**⑤ 生态保真度**
`cuda-gdb`、Nsight、compute-sanitizer 需要本地真驱动栈；NCCL 依赖 IPC/P2P/自有传输；
cuBLAS/cuDNN 的某些路径用未公开入口。remoting 对"应用只用公开 runtime API 的干净子集"最友好——
这正是它在 HPC  niche 成立、在通用云桌面不成立的原因。

### 2.4 代表系统【文献自述，未本机复验】

| 系统 | 出处 | 传输 | 拦截层 | 特点 |
|---|---|---|---|---|
| **rCUDA** | UPV，~2011 起 | TCP / InfiniBand | 替换 libcuda | 最成熟；HPC 集群真实部署；学术免费、闭源。对比论文中性能领先 |
| **vCUDA** | Shi et al., IEEE TC 2012 | VMM 辅助共享内存 | runtime API hook | 面向 VM，guest/host 共享内存通道降低传输成本 |
| **GVirtuS** | Montella et al., 2016/2017 | TCP / VM socket / 共享内存 | 前端 stub 库 | 开源（GPL）；ARM/x86 都做过 |
| **DS-CUDA** | NTNU | TCP | runtime API | 分布式共享 CUDA |
| **BitFusion** | VMware Research, USENIX ATC'18 | RDMA | driver API | 细粒度 GPU 聚合（把多卡碎片拼给一个任务），µs 级传输 |
| **cricket** | RWTH Aachen | TCP / RDMA | driver API | 开源；附带 checkpoint/迁移能力 |
| **HAMi-core** | 容器生态 | 无（进程内） | hook dlsym | **不是 remoting**：同内核配额/节流。见上游对比文档【已核实】 |

**为什么 HAMi 与 remoting 同拦截层却分列两条路线**：分类轴不是"在哪拦"，而是**拦下之后调用去哪**。
remoting 的 hook 是**替代者**——序列化发 RPC，执行在远端，本地无 GPU 执行；
HAMi 的 hook 是**收费员**——记账/节流后**调本进程里的真 libcuda**，执行从未离开本机（上游文档："无跨界，hook 开销在进程内"【已核实】）。
推论：HAMi 没有 guest/host 之分，不是虚拟化；且 hook 库在应用自己地址空间里，
恶意进程可解析真符号绕过——**协作式治理，不是安全边界**（上游称其"边界最弱"）。
两者机制同源可互改：把"调真函数"换成"发 RPC"即成 remoting stub。

文献共识【文献自述】：性能高度依赖传输（RDMA/共享内存 ≫ TCP）与 workload 的调用密度；
rCUDA 在公开对比中总体领先（Prades et al., Cluster 2015；及 2026 年 vGPU/NGS/rCUDA 对比）。
**没有任何一篇声称解决了 2.3① 的指针能力问题——它被绕开（不支持相关 API），不是被解决。**

### 2.5 缓解手段与极限（诚实对待 O(N)）

| 手段 | 摊薄了什么 | 摊不掉什么 |
|---|---|---|
| 批处理 / 异步环 | 传输次数、VM exit/网络往返 | 逐调用的序列化 + host 重放 |
| **CUDA graphs** | 把 N 次 launch 录成一张图，**一次 RPC 重放整图** —— remoting 的最强缓解 | 图外的调用；首次录制仍逐调用；指针问题原样 |
| RDMA / 共享内存通道 | 单次传输延迟（µs 级） | 两侧影子对象管理、API 追新 |

**CUDA graphs 本机实测（T4 / CUDA 13.2）**：

| 方案 | 每 kernel 提交成本 | 加速 |
|---|---|---|
| 普通 launch | 3.3~3.6 µs | 基线 |
| 单节点 graph 重放 | 3.5 µs | **0.95x，无收益** |
| 100 节点 graph 重放 | **1.05 µs** | **3.22x** |
| ioctl 总数（2 万次迭代） | **621，恒定** | 与 S1 一致 |

判读：graphs 摊薄的是**每次提交的固定成本**（单节点图无收益），100 节点时 CPU 成本被分摊到
低于 GPU 执行时间，瓶颈移回 GPU。ioctl 恒定说明它优化的是 **UMD 内部 CPU 工作**，不是内核跨界。
remoting 里同一机制的作用对象换成 RPC：N 次 launch RPC → 1 次 graph launch RPC。
与 Vulkan 命令缓冲同源（录制一次提交多次），差别在翻译时机：Vulkan 录制时逐步翻译，
CUDA 把翻译集中到 `cudaGraphInstantiate` 一次烘焙。

所以准确表述是：**O(N) 的"传输成本"可缓解，O(N) 的"重放成本"与逐 API 竖井不可缓解。**
注意 **Venus 与 remoting 都用环批处理**，所以准确的说法是"逐调用的序列化与重放"，不是"每个调用一次 VM exit"。

### 2.6 为什么本项目不选它（收束）

1. 跨界成本：设置+运行都 O(N)（vs ABI 转发运行期 O(1)，S1 实测 622 恒定）
2. 指针能力：guest 无真实 GPU 指针（vs ABI 转发 guest 持真指针，S9）
3. 覆盖面：只覆盖 CUDA，逐 API 竖井（vs 窄腰一套机制覆盖 CUDA/GL/Vulkan/NVENC，S2）
4. 演化面：追闭源宽 API 面（vs 可从开源内核提取的窄腰表，S4/S16）

它成立的生态位：**API 使用面窄、延迟可容忍、要跨机器池化 GPU** 的 HPC/渲染农场。
本项目目标是**单机多 VM 共享 + 全生态保真**，被路线 5 支配。

---

## 3. 横切轴：内存所有权方向（传统 virtio vs ABI 转发）

一条容易被忽略、但决定数据面成本的轴：**buffer 归谁分配，设备能不能直接 DMA 到它。**

**传统 virtio（net/blk）【通用背景】**：guest 分配 buffer，描述符带 GPA；设备 DMA 只认 host 物理/IOVA。
所有权与可达性分离 → 软件 backend（vhost/tap、QEMU block）必须 bounce 一次 memcpy。
演化方向是消除 bounce：vDPA（IOMMU 把 GPA→HPA 映给设备，硬件直接 DMA guest buffer）、virtio-fs DAX（映射代拷贝）。

**但"拷贝 vs 不拷贝"不是 NIC 与 GPU 的本质差别** —— NIC 在好路径上同样零拷贝。
本质是**数据在谁的地盘上**：

| | NIC | GPU |
|---|---|---|
| 工作数据在哪 | **系统内存**（guest RAM 的 packet buffer） | **显存**（设备本地内存） |
| 谁是主人 | guest 内存是主人，**设备是访客** | 设备内存是主人，**guest 是访客** |
| 访问方向 | 设备 → guest 内存 | guest → 设备内存 |

**guest RAM 里根本没有 framebuffer** —— GPU 的问题不是"把数据搬过去"，而是"guest 怎么访问一块不在自己内存图里的内存"。

于是两者需要的东西完全不同：

- **NIC 要"设备侧的地址翻译"**：GPA→HPA 这张表 **VMM 本来就有**（guest 内存图是它建的），IOMMU/vDPA 直接可用。
- **GPU 要"guest 侧的映射建立"**：显存由 host RM 分配管理，**不在 VMM 的内存图里，没有现成表可查**；guest 拿到偏移/句柄后必须新建映射（window/aperture，S9）。

> **NIC 虚拟化是把已有的翻译能力接给设备；GPU 虚拟化是凭空建立一条 guest 到设备内存的通路。**

**GPU 为什么不能照搬 vDPA**：NIC 的 DMA 翻译在 IOMMU（标准公开）；NVIDIA GPU 的 DMA 翻译在
**GPU 自己的 MMU**，页表由闭源 RM/GSP 管理，IOMMU 管不到。任意 guest 页必须经驱动 ABI 注册/pin/映射
才设备可达——"guest 分配、设备直读"走不通（除非 vGPU/SR-IOV 式官方硬件+驱动栈）。

**本项目 = 反转所有权**：设备能在谁的地址空间 DMA，就由谁分配，另一方映射。
数据面（VRAM/pushbuffer/USERD）backend 经真 RM 分配、guest 映射 window（S9）；
反向（guest 内存注册给 RM）pin + GPA runs + stitch 别名（S8），两个方向都零拷贝。

各路线的所有权方向：

| 路线 | 数据面 buffer 归谁 | 到设备的路径 |
|---|---|---|
| 传统 virtio（软件 backend） | guest | **bounce copy** → 设备 DMA host 缓冲 |
| vDPA / virtio-fs DAX | guest | IOMMU/映射直达，零拷贝 |
| 直通 / vGPU / MIG | guest（真驱动） | 设备直 DMA（IOMMU/官方栈） |
| API remoting | host（真 UMD 分配） | 设备直达；但 guest 数据要过 RPC 通道 |
| 容器 hook | guest（同内核） | 设备直达（本来就是 host 进程） |
| **ABI 转发（本项目）** | **host 分配 guest 映射 / guest 注册 pin+stitch** | **设备直达，两个方向零拷贝** |

---

## 4. 多维对比总表

| 维度 | 直通 | 纯模拟硬件 | **kayfabe（1b）** | 图形 remoting | CUDA remoting | 容器 hook | **ABI 转发** | vGPU | MIG |
|---|---|---|---|---|---|---|---|---|---|
| 运行期跨界 | 无 | 每次提交 | **仅 BAR0 写 trap**（命令流不跨界） | 每 API 调用* | 每 CUDA 调用* | 无 | **仅设置期** | 提交走硬件，调度中介 | 无 |
| 数据面内存所有权（§3） | guest | host | **host 一块 store**，guest FB 偏移即其偏移 | host | host | guest | **host 分配 guest 映射 / pin+stitch** | guest | guest |
| guest 持真实 GPU 指针 | ✓ | ✗ | **✓** | ✗ | ✗ | ✓ | **✓** | ✓ | ✓ |
| 生态覆盖 | 全 | 假硬件 | **全（原厂驱动）** | 图形 | 仅 CUDA | 仅 CUDA | **全（窄腰）** | 全 | 全 |
| 追演化的面 | 无 | 硬件 ISA | **GSP RPC + RM 对象图 + 逐代 chip 模型**（部分从 ogkm 头生成） | 图形协议 | CUDA API 面 | CUDA 符号 | **ioctl ABI（可提取）** | NVIDIA 内部协议 | 无 |
| 隔离边界 | VM+IOMMU | host 进程 | VM + 一个非特权 host RM session；**无自己的沙箱** | host 进程 | host 进程 | **无（同内核）** | VM + GPU MMU + 权限重放（S15） | host 驱动 + 硬件 | **硬件** |
| 多厂商 | ✓ | ✗ | ✗ | Mesa 系 | 逐厂商 | **✓（HAMi 卖点）** | ✗（逐厂商内核 ABI） | ✗ | ✗ |
| guest 内核驱动 | 真 | 假 | **真（原厂，无需装模块）** | 假（Mesa） | 无 | 真（host 注入） | **假（本项目）** | 真（官方 guest 驱动） | 真 |
| 硬件要求 | IOMMU | 无 | 无 | 无 | 无 | 无 | 无 | 授权+支持列表 | Ampere+ |
| T4 可用 | ✓ | 理论 | Turing 有记录（TU106/116；**T4=TU104 未列**） | ✓ | ✓ | ✓ | ✓ | ✓（时间片） | ✗ |
| managed memory | ✓ | — | **✗ 明确 unsupported** | — | — | ✓ | **✗（S14）** | ✓ | ✓ |

\* 可批处理摊薄传输，摊不掉重放（§2.5）。

**两个常被忽略的取舍**：
- **多厂商**是高层路线的真实优势：HAMi 一套 hook 思路可套 Ascend/Cambricon；ABI 转发必须逐厂商建模内核 ABI（virtio-nvgpu README 第一条局限就是 "NVIDIA only"）。【已核实，上游文档】
- **隔离**上没有任何软件路线达到硬件级：ABI 转发的 host 驱动仍在信任基里（S15），MIG 才是真硬件隔离。

---

## 5. 与课程各讲的锚点

| 本文论点 | 课程锚点 |
|---|---|
| 窄腰：所有 API 汇聚 ioctl | S2（cudaMalloc 路径）、S3（ABI 契约） |
| 指针/fd/handle 归属 | S7 |
| 内存所有权方向与零拷贝（§3） | S7（三层翻译）、S8（pin+stitch）、S9（window） |
| remoting 被迫重建内存注册 | S8（guest pin 页） |
| guest 持真指针 + 共享帧 | S9（window/aperture） |
| 提交零跨界机制 | S11（GPFIFO+doorbell） |
| managed memory 两条路线都难 | S13/S14 |
| 隔离与权限重放 | S15 |
| ABI drift vs API 面追新 | S16（活表与 drift refusal） |

## 6. 来源

**本机实测（47.95.243.244，CUDA 13.2 / 595.99.02）**：
`nm`/`ldd`/`nm -D` 于 S1 `cudaloop` 二进制 —— cudart 静态链接、无 libcuda 动态依赖、dlopen/dlsym 解析（§2.2）。

**本地已核实文档**：`/root/code/virtio-nvgpu/docs/gpu-sharing-design-comparison.md`
（HAMi hook dlsym 机制、多厂商论点、三方案隔离/开销对比）。

**kayfabe（§1.1，【文档自述】，未本机复验）**：
- 仓库 <https://github.com/reindertpelsma/kayfabe> —— `README.md`（状态 RESEARCH、各代 die 覆盖记录、UVM unsupported 清单）
- `ARCHITECTURE.md`（v3）—— "Control plane: authored, never forwarded"、
  "the guest's pushbuffer runs on the real engine unparsed"、"Never a CPU executor"、三类 channel、
  "Mirror, never adopt" 与 PTX walk kernel diff / commit-on-ack、只 trap BAR0 写
- 设计权威文档为其 `docs/design/THE_ARCHITECTURE_v3.md` 与 `THE_DESIGN.md`（本文未逐篇核对）
- 站点 <https://kayfabe.dev/>

**文献（未本机复验）**：
- Prades et al., *Performance comparison among three different GPU virtualization solutions*（gVirtuS/DS-CUDA/rCUDA），Cluster 2015 及作者版 PDF（riunet.upv.es）
- *A Performance Comparison of CUDA Remote GPU Virtualization Frameworks*（rCUDA 领先结论）
- Montella et al., *On the Virtualization of CUDA Based GPU Remoting on ARM and X86 Machines in the GVirtuS Framework*, 2016/2017
- Prades et al., *Enhancing the performance of GPU acceleration in virtual environments: …mediated device passthrough*, Future Generation Computer Systems, 2026（vGPU/NGS vs rCUDA）
- Shi et al., *vCUDA: GPU-Accelerated High-Performance Computing in Virtual Machines*, IEEE Trans. Computers, 2012
- *BitFusion: Fine-Grained GPU Aggregation for Deep Learning*, USENIX ATC 2018