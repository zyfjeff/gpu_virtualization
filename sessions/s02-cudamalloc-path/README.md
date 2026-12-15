# S2｜应用调 `cudaMalloc` 时，到底发生了什么？

> **Part I — 下降到用户态** · 约 2h · Tier 1 实验（裸机，已验证可跑）
> 承接 S1 残留问题：*那 537 个 ioctl 构成的"内核 ABI"到底是什么？*
> **本讲自包含**：所需事实与代码全部写在这里。出处以 `文件:行` 标注（ogkm = `NVIDIA/open-gpu-kernel-modules`）。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S1 证明了 ioctl 次数与工作量无关（恒为 537）。但那 537 个 ioctl 是**谁**发出来的？

你在应用里写的是：

```c
cudaMalloc(&d, n * sizeof(float));
```

这一行里没有任何 `ioctl`、没有任何 `/dev/nvidia*`、没有任何 syscall。

> **从 `cudaMalloc` 到 `/dev/nvidiactl` 上的 ioctl，中间经过什么？**

而且有三个具体的困惑，本讲都要回答：

1. **`ldd` 为什么看不见 GPU 栈？** 对一个编译好的 CUDA 程序跑 `ldd`，输出里**没有 libcudart、没有 libcuda**。那它们从哪来的？
2. **`libvulkan_nvidia.so` 在哪？** `ARCHITECTURE.md:10` 明写 "the real `libvulkan_nvidia.so`"。你在机器上找得到吗？
3. **`cudaMalloc` 分配的显存，CPU 怎么访问？** 一张 15 GiB 的卡，`lspci` 显示的 BAR 只有 256 MiB。差的 60 倍去哪了？

---

## 2. 第一性原理

### 2.1 为什么应用不直接 syscall GPU

用户态到内核态**唯一的通道是 syscall**。Linux 没有"GPU syscall"，也不可能有 —— GPU 的命令格式、资源模型、内存语义都是厂商私有的，无法进通用 syscall 表。

于是只剩一个通用机制：**字符设备 + `ioctl` + `mmap`**。

推论：任何 GPU 用户态栈，最终都必须落到"打开某个设备节点，对它发 ioctl"。**这是边界，不可绕过。** 虚拟化 GPU  therefore 只需要虚拟化这个边界 —— 这正是 S1 推出的结论，现在看到了它的机制基础。

### 2.2 库为什么分层，以及为什么只有一层对内核说话

从 `cudaMalloc` 往下：

```
应用
  ↓  cudaXxx（Runtime API）
libcudart.so        ← 随 CUDA Toolkit 发布，不在驱动 manifest 里
  ↓  cuXxx（Driver API）
libcuda.so          ← 随驱动发布，**唯一直接对内核发 ioctl 的库**
  ↓  ioctl / mmap
/dev/nvidiactl, /dev/nvidiaN, /dev/nvidia-uvm
  ↓
nvidia.ko / nvidia-uvm.ko
```

**为什么必须只有 `libcuda` 对内核说话？** 因为第一条硬性约束：

> **用户态和内核态驱动必须同版本。** NVIDIA 不承诺内核 ABI 稳定。驱动启动时用 `NV_ESC_CHECK_VERSION_STR` 核对版本串，不匹配直接拒绝。

gVisor 的设计提案把这条写成核心难点：

> "Nvidia requires that the kernel and userspace components of the driver match versions… and does not guarantee kernel ABI stability."

推论：**对内核说话的那一层必须与内核同发布、同版本**。`libcudart` 随 Toolkit 走（版本独立），所以它**不能**直接对内核说话，必须经 `libcuda` 转手。分层不是设计品味，是版本约束的必然结果。

> 这对虚拟化是**致命约束**：你不能让 guest 里的 `libcuda.so` 和 host 上的 `nvidia.ko` 各说各话。本项目怎么解决 → S16。

### 2.3 为什么 `ldd` 看不见

两个独立原因叠加：

1. **`nvcc` 默认静态链接 cudart**（`-cudart static` 是默认）→ libcudart 进了可执行文件，不是动态依赖
2. **`libcuda.so` 由 cudart 在运行时 `dlopen`** → 不是 `DT_NEEDED` 条目

`ldd` 只读 `DT_NEEDED`，所以两者都看不见。**要看真实加载，得用 `LD_DEBUG=libs` 或 `/proc/PID/maps`。**

这是个通用教训：**`ldd` 不等于"运行时用了什么库"**。对任何 dlopen 型栈（GPU、插件、JIT）都成立。

### 2.4 BAR 是孔径，不是内存

第三个困惑的答案。权威定义取自 ogkm 580.126.20，`kernel-open/common/inc/nv.h:284-287`：

```c
#define NV_GPU_NUM_BARS         3
#define NV_GPU_BAR_INDEX_REGS   0   // 寄存器
#define NV_GPU_BAR_INDEX_FB     1   // framebuffer 孔径
#define NV_GPU_BAR_INDEX_IMEM   2   // instance memory 孔径
```

| | 作用 | 有页表吗 | 谁用 |
|---|---|---|---|
| **BAR0** | MMIO 寄存器（PMC/PBUS/PFIFO/PGRAPH） | 否，直接映射 | RM 自身 |
| **BAR1** | 数据面孔径 → 显存 | **有** | 用户态客户端的显存映射 |
| **BAR2** | 数据面孔径 → 显存 | **有** | **只有 RM 自己**的内部结构 |

**关键推论：BAR1 默认远小于物理显存。** RM 通过 BAR1 页表把"当时需要 CPU 访问的那部分 FB"映射进这个窗口，用完换出。

所以 `RM_MAP_MEMORY`（`0x4E`，S1 实验里出现 31 次）返回的 CPU 地址，**本质是 BAR1 孔径内的一个偏移**。

#### 为什么 BAR1 必须 write-combine

| 类型 | 读 | 写 | 用于 |
|---|---|---|---|
| **WB** | 命中 cache 不下总线 | 留在 cache，晚点写回 | RAM |
| **UC** | 每次下总线 | 每个 store 立刻一笔总线事务，强序 | 设备寄存器 |
| **WC** | 每次下总线（**不缓存**） | 攒进 WC buffer（一个 cache line），攒满或遇 fence 才**整行突发** | 批量数据孔径 |

**不能 WB**：显存是 **GPU 也在写**的内存，PCIe 上 CPU 与显存**非 cache coherent**。WB 两头错 —— CPU 读命中自己的 cache，看不到 GPU 刚写的像素；CPU 写留在 cache 里，GPU 看不到。**所以至少必须 UC，这是正确性。**

**但 UC 对 BAR1 慢到不可用**：BAR1 是**数据面孔径**，通过它写的是几十 MB 像素，不是偶尔戳寄存器。UC 下每个 store 一笔独立 PCIe 事务 —— 4 字节载荷配十几字节 TLP 头，且强序基本串行。一帧 33 MB 就是八百多万笔小事务。

**WC 是唯一既正确又可用的**：读不缓存（看得到 GPU 写的），写攒成整行突发（摊掉事务头、允许多笔 outstanding）。

> 严格说 UC 也*正确*，只是慢到不可用 —— "必需"是实用意义上的。

**代价：WC 弱序。** "我写完了" ≠ "设备看到了"，敲 doorbell 前必须 `sfence` 把 WC buffer 逼下去。**这就是 S11"两次屏障"的来历** —— 不是保险，是 WC 语义要求的。

**虚拟化侧的同一条约束**：EPT 有自己的内存类型位（IPAT/EMT）。直通设备 BAR 时 VMM 必须在 EPT 里标对 UC/WC，否则 guest 的 WB 语义盖过来 —— 症状是"寄存器读到陈旧值"或"写了设备没反应"。

**命名陷阱**：BAR1 是 64 位 BAR，占 PCI Region 1 **和** 2。所以 NVIDIA 内部的 "BAR2" 对应 **PCI Region 3**（`kernel-open/common/inc/nv-pci.h:30-31`：`NV_GPU_BAR1 1` / `NV_GPU_BAR3 3`）。

→ `lspci -v` 里看到 **Region 0 / 1 / 3，没有 Region 2**，不是缺了一个 BAR，是 64 位 BAR 占掉两格。**读 NVIDIA 代码看到 "BAR2" 要立刻换算成 PCI Region 3。**

---

## 3. 代码印证

### 3.1 设备节点：guest 侧要伪造的就是这张表

设备节点全表：

| 节点 | 模块 | 作用 |
|---|---|---|
| `/dev/nvidiactl` | nvidia.ko | **控制节点**，RM 总入口，建 client / 枚举 GPU。每个进程先开它 |
| `/dev/nvidiaN` | nvidia.ko | 每卡节点，N = minor |
| `/dev/nvidia-uvm` | nvidia-uvm.ko | 统一内存，CUDA 必需，**独立 ioctl 编号空间** |
| `/dev/nvidia-uvm-tools` | nvidia-uvm.ko | UVM 调试/profiling |
| `/dev/nvidia-modeset` | nvidia-modeset.ko | NVKMS，**不是显示输出** |
| `/dev/nvidia-caps/nvidia-cap{1,2}` | nvidia.ko | MIG 等特殊能力授权 |
| `/dev/dri/renderD128…` | nvidia-drm.ko | DRM render node，**Vulkan/EGL 靠它枚举 GPU** |
| `/proc/driver/nvidia/**` | nvidia.ko | 版本串、每卡 information、params |

本项目 guest driver 在 probe 期把这张表**全部伪造出来**：`driver/virtio_gpu_nv.c:5649-5751`（cdev 注册）、`:4660 nvgpu_dri_init`（render node）、`:4301 nvgpu_proc_init`、`:4863 nvgpu_pci_init`（假 PCI）、`:5409 nvgpu_module_sysfs_init`（假 `/sys/module/nvidia`）。

**为什么连 `/sys/module/nvidia/initstate` 都要造？** `:5371-5378` 注释：

> "This is a gate, not decoration. NVIDIA's userspace reads `/sys/module/nvidia_modeset/initstate` before it will go near `/dev/nvidia-modeset`, and with the file absent it never opens the device... Nothing fails visibly when that happens: the Vulkan ICD simply stops short and reports that it found no driver."

**静默失败**，不是报错。这是本讲第二个主题（见 3.2）。

### 3.2 一处文档错误：`libvulkan_nvidia.so` 不存在

本项目代码里有一处明确标注：

> ⚠️ **一处仓库文档的不准确表述。** `ARCHITECTURE.md:10` 写 "the real `libvulkan_nvidia.so`" —— 但 NVIDIA **没有**叫这个名字的库。实际的 Vulkan ICD 是 `nvidia_icd.json` + `libGLX_nvidia.so.0`（`device/src/userspace.rs:840, 918-929`）。这是行文上的简称，照它去找文件会找不到。

**本讲实验会真机验证这一点。** 这是课程的方法论示范：**文档也是待验证的断言，不是权威。**

### 3.3 搬运方对库"毫无理解"

代码里有一句很诚实的话：

> 与 PTX JIT 相关的只有一行注释：`device/src/userspace.rs:222` 的 `Compute` 能力说明 —— "CUDA, OpenCL and the PTX JIT." 也就是说搬运方对这个库**毫无理解**，只是按 manifest 把它搬进 guest。

这与 guest driver "刻意不理解 RM 调用"（S1 §3.2）是**同一条设计纪律**：搬运工不需要理解内容，只需要保证内容完整到位。理解 ABI 的责任在 backend（它对着 host 真驱动）。

---

## 4. 实验（Tier 1，裸机，已验证）

脚本：[`labs/baremetal/s02-userland-stack/run.sh`](../../labs/baremetal/s02-userland-stack/run.sh)
判读：[`lab/expected.md`](lab/expected.md)

```sh
cd labs/baremetal/s02-userland-stack
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

### 4.1 实测结果（Tesla T4 / 595.99.02 / CUDA 13.2）

**① `ldd` 看不见 GPU 栈**

```
linux-vdso.so.1
librt.so.1        => /lib64/librt.so.1
libpthread.so.0   => /lib64/libpthread.so.0
libdl.so.2        => /lib64/libdl.so.2
libstdc++.so.6    => /lib64/libstdc++.so.6
libm.so.6         => /lib64/libm.so.6
libgcc_s.so.1     => /lib64/libgcc_s.so.1
libc.so.6         => /lib64/libc.so.6
```

**没有 libcudart，没有 libcuda。** 印证 §2.3。

**② `LD_DEBUG=libs` 暴露真实加载**

```
find library=libcuda.so.1
calling init: /lib64/libcuda.so.1
```

→ `libcuda.so.1` 是**运行时 dlopen** 进来的。这就是那 537 个 ioctl 的发出者。

**③ `libvulkan_nvidia.so` 不存在**

```
ldconfig -p | grep -c libvulkan_nvidia   → 0
find / -name "libvulkan_nvidia*"         → (空)
```

**④ 真实 ICD**

`/etc/vulkan/icd.d/nvidia_icd.json`（注意在 `/etc`，不在 `/usr/share`）：

```json
{
    "file_format_version" : "1.0.1",
    "ICD": {
        "library_path": "libGLX_nvidia.so.0",
        "api_version" : "1.4.329"
    }
}
```

→ **`libGLX_nvidia.so.0`**，与本项目代码（`device/src/userspace.rs:840, 918-929`）一致，与 `ARCHITECTURE.md:10` 不一致。**文档错误已真机确认。**

**⑤ BAR 与显存的 60 倍差**

```
41:00.0 3D controller: NVIDIA Corporation TU104GL [Tesla T4] (rev a1)
  Memory at b5000000     (32-bit, non-prefetchable) [size=16M]   ← Region 0 = BAR0
  Memory at 38be80000000 (64-bit, prefetchable)     [size=256M]  ← Region 1 = BAR1
  Memory at 38beb0000000 (64-bit, prefetchable)     [size=32M]   ← Region 3 = BAR2
```

| | 值 |
|---|---|
| 物理显存 | **15360 MiB** |
| BAR1 | **256 MiB** |
| 比值 | **1/60** |
| Region 2 | **不存在**（被 64 位 BAR1 占掉） |

→ §2.4 全部印证：BAR1 是孔径不是显存；NVIDIA "BAR2" = PCI Region 3。

**⑥ 设备节点清单**

```
/dev/nvidiactl  /dev/nvidia0  /dev/nvidia1  /dev/nvidia2
/dev/nvidia-uvm  /dev/nvidia-uvm-tools  /dev/nvidia-modeset
/dev/nvidia-caps/nvidia-cap1  /dev/nvidia-caps/nvidia-cap2
/dev/dri/renderD128  /dev/dri/renderD129  /dev/dri/renderD130
```

本机 **3 张 T4**，节点 `nvidia0..2`、render node `renderD128..130`，此处恰好一一对应。

**但 guest driver 不能假设这种对应。** minor 号由 host 驱动分配，不保证从 0 连续（历史上出现过卡数与节点数不一致的情形），所以本项目按 backend 给的 `gpu_slots[i].minor` 建节点，**而非自己数卡**（`driver/virtio_gpu_nv.c:5602-5614`）。render node 的编号同理是 DRM 全局递增，不是 GPU 序号。

### 4.2 判读要点

- `ldd` 无 GPU 库 **是预期**，不是编译出错
- BAR1 ≪ VRAM **是预期**，不是 BAR 配置错误
- Region 2 缺失 **是预期**，不是 PCI 枚举 bug
- `libvulkan_nvidia.so` 找不到 **是预期** —— 文档写错了

---

## 5. 拓展｜`cudaMalloc` 到底做了什么

> **本节是第一遍的深化。** 第一遍回答了"库怎么分层"（cudart → libcuda → ioctl），
> 但标题问的"到底发生了什么"在 **GPU 侧**没答。本节补上，全部结论有本机实测支撑。
> 实验脚本见 [`labs/baremetal/s02-userland-stack/deep/`](../../labs/baremetal/s02-userland-stack/deep/)，
> VMA 原文与 ioctl 号等字节细节见 [code-reading.md](code-reading.md) §8。

### 5.1 device 指针不是 CPU 地址

`cudaMalloc` 返回的值长得和 CPU 指针一模一样（同位宽、同数量级）。但：

> **同一个数值：CPU 解引用 → SIGSEGV；GPU kernel 读写 → 完全正常，结果正确。**

实测（T4 / 595.99.02 / CUDA 13.2）：一个 kernel 往该指针写 `p[i] = i`，`cudaMemcpy` 读回
`h[0]=0 h[1]=1 h[1023]=1023` **PASS**；而 CPU 直接读同一地址被子进程信号 11 杀死。

**所以它是 GPU 虚拟地址，在 GPU 自己的 MMU 里解释。** CPU 的 load/store 查进程页表，
那里这段地址**不可访问** —— 不是权限设错了，是**这条通路根本没建**（见 §5.4）。

### 5.2 UVA：统一的是数值编排，不是翻译机制

CUDA 的 **UVA（Unified Virtual Addressing）** 让 host 指针与 device 指针**共用一套数值空间、永不冲突**。
好处是**从指针值本身就能判断种类** —— `cudaMemcpy` 自动判方向靠的就是它。

**但翻译是两套独立的 MMU**：

| | 翻译者 | 查什么 |
|---|---|---|
| CPU load/store | **CPU MMU** | 进程页表 |
| GPU 访存 | **GPU MMU（GMMU）** | **GPU 页表**（RM / UVM 建） |

驱动在进程地址空间里圈下一段**不可访问的保留区**，唯一目的是**防止 host 分配器把同一数值分给别人**。
实测该保留区是 **arena 级**（一次圈约 100 MiB），`cudaFree` 之后**依然存在** —— 不是每次分配建一个映射。

> **这条结论直接通向 S8**：两套 MMU 独立，且 **GPU PTE 里存的是物理地址、只有一级翻译**（S1 §5.2），
> 所以 **guest 的 GPA 不能填进 GPU 页表** —— GPU 不会替你再走一遍 EPT。
> **地址数值可以协调，翻译机制不能合并。**

### 5.3 属性查询查的是 libcuda 自己的表，不是 VMA

`cudaPointerGetAttributes` 怎么从指针查出种类？**不是查 VMA 权限**，三条判据证伪：

1. **普通 `malloc` 的指针**（合法 CPU 地址、可读可写）→ 报"未登记"
2. **同一个保留区 VMA、同样权限**：已分配的地址报 device，**区内未分配的地址报未登记**
3. **`cudaFree` 之后 VMA 一字未变**，答案从 device 变成未登记

真实机制：**libcuda 是发分配 ioctl 的那一方，它自己维护一张已分配区间的登记表**，查询就是在表里做区间查找。

**纯用户态，零 syscall**：实测 **20 万次查询，整个进程 ioctl 总数仍是初始化的 618**（一个没增）。
这也解释了它为什么必须快 —— `cudaMemcpy` 每次都要靠它判方向。

### 5.4 `cudaMalloc` 的三步分解 —— BAR1 映射不在其中

| 步骤 | 是什么 | 每次 `cudaMalloc` 都做？ |
|---|---|---|
| ① **GPU VA space 里分配一段范围** | 拿到"地址" | ✓ |
| ② **物理显存分配** | 拿到"内存" | ✓ |
| ③ **建 GPU 页表，把 ① 映到 ②** | 让地址指向内存 | ✓ |
| ④ 进程 VA 空间的 UVA 占位 | 防数值冲突 | **arena 级**，非每次 |
| ⑤ **BAR1 映射 + mmap** | 让 **CPU** 能访问 | **✗ 不在其中**，按需另做 |

**决定性实测**：让 `cudaMalloc` 次数变，看哪个 ioctl 跟着涨（每次 1 MiB，无 kernel、无 memcpy）：

| N | `RM_ALLOC` | **`RM_MAP_MEMORY`** | `RM_ALLOC_MEMORY` | ioctl 总数 |
|---|---|---|---|---|
| 1 | 136 | **33** | 5 | 622 |
| 10 | 140 | **33** | 5 | 650 |
| 100 | 185 | **33** | 5 | 965 |

**分配 100 块显存，映射 ioctl 一次没增 —— 恒定 33。** 那 33 次是**设置期的固定映射**
（channel / USERD / pushbuffer / 信号量池之类），与用户分配多少块显存无关。

> **这解释了 S1 那个比例**：126 次 `RM_ALLOC` vs 31 次 `RM_MAP_MEMORY` ——
> **alloc 随分配走，map 是设置期固定的少数几次**，不是"每次分配都映射"。
>
> 也解释了 §5.1：`cudaMalloc` 的指针 CPU 不能解引用，**因为压根没做 ⑤**。
> S5 的 `rm_hello` 里手工做过 ⑤（`alloc` → `MAP_MEMORY` → `mmap`），当时那些 mmap 坑正是因为它是独立一步。

**另一个观察**：`RM_ALLOC` 增长是**次线性**的（N=1→10 只 +4）。100 次 1 MiB 分配没产生 100 个新 RM 对象
—— **驱动内部本来就有子分配/池化**。这条线索通向 §5.5。

### 5.5 `cudaMallocAsync`：稳态下 ①②③ 全省

同样 2000 次"分配 + 释放"，两种 API 对照：

| N=2000 | `cudaMalloc` | `cudaMallocAsync` |
|---|---|---|
| **每次耗时** | **189.8 µs** | **7.4 µs**（~26×） |
| **ioctl 总数** | **14623** | **633** |
| `RM_ALLOC` | 2136 | **138** |
| `RM_FREE` | **2005** | **6** |

**633 ≈ 初始化的 622 —— 2000 次分配释放几乎零 ioctl。**

**所以不是"省掉物理分配、还要建页表"，而是 ①②③ 全免。** 若每次仍建页表就会有每次的 ioctl。机制：

- **池子同时保留物理内存和 VA→物理映射**
- `cudaFreeAsync` **不把内存还给驱动**，只还给池子 → `RM_FREE` 从 2005 掉到 6（池收尾）
- 下次从池里拿一块**已映射好**的块 → 一步都不用做
- 昂贵的物理分配 + 建页表 + TLB 失效，**只在池增长时发生一次**

> **S1 预言的又一次实证**：ioctl 次数与工作量无关。2000 次分配释放，633 恒定。
>
> **判读纪律**：**耗时随机器负载波动**（复测得 262 µs vs 8.1 µs，量级与倍数关系不变），
> **ioctl 计数才是稳定判据** —— 复测逐项完全一致（14623 / 633、2136 / 138、2005 / 6）。

**为什么 `cudaMalloc` 慢**（对照 `malloc` 纯用户态 arena、零 syscall）：

- ①②③ 都要进内核，且 **RM 逻辑在 GSP 上 → 每步 GSP RPC 往返**（S12）
- **② 物理显存分配要 scrub 清零** —— 防下一个 client 读到上一个的数据。
  **S5 亲手测到过**：free 后读那个 mmap 指针得到 `0x0` 而非 `0xdead0000`，就是这个机制
- **③ 建页表后 GPU 侧 TLB 要 invalidate**
- `cudaMalloc` 是**同步点**，可能与整个设备隐式同步；`cudaMallocAsync` 是 **stream-ordered**，只在流内排序

---

## 6. 残留问题

现在知道了：`libcuda.so` 是那 537 个 ioctl 的发出者，它经 `/dev/nvidia*` 与内核对话，用的是 `ioctl` + `mmap`。

S1 已经解码出这些 ioctl 的编号（type `'F'`、两套 escape 命名空间）和几个结构体的大小（NVOS54=32B、NVOS64=48B）。

但还没回答：

> **这套 ioctl 的参数块里到底装了什么？**
>
> 为什么 `NVOS64_PARAMETERS` 里有一个 `pAllocParms` **指针**、一个 `hClass`、几个 `hRoot`/`hObjectNew` **handle**？
> 为什么有的 ioctl 参数里还带 **fd**？
>
> 这三样东西 —— 指针、handle、fd —— 为什么恰好是 S1 说的"不能原样过界"的三件？

要回答，得先看清这份契约的完整形状。

→ **S3｜闭源 UMD 和开源 KMD 之间唯一的契约是什么？**

---

## 附：本讲的第一性原理链条

```
用户态→内核态唯一通道是 syscall
  → Linux 无 GPU syscall（厂商私有，无法进通用表）
  → 只剩字符设备 + ioctl + mmap
      → 这是不可绕过的边界 → 虚拟化只需虚拟化它（S1 结论的机制基础）

内核 ABI 不保证稳定 + 用户态/内核态必须同版本
  → 对内核说话的那层必须与内核同发布
  → libcudart（随 Toolkit）不能直接说话，必须经 libcuda（随驱动）
      → 分层是版本约束的必然，不是品味

nvcc 默认静态 cudart + libcuda 靠 dlopen
  → ldd 看不见 GPU 栈
      → 要 LD_DEBUG / /proc/maps

BAR1 有页表、是孔径
  → BAR1 ≪ VRAM（实测 256M vs 15360M）
  → RM_MAP_MEMORY 返回的是 BAR1 内偏移
      → write-combine 是必需而非优化（S9）
  → BAR1 是 64 位占 Region 1+2 → NVIDIA "BAR2" = PCI Region 3
```

**拓展链条（§5）**：

```
cudaMalloc 返回的值长得像 CPU 指针
  → 实测：CPU 解引用 SIGSEGV，GPU kernel 读写正常
  → 它是 GPU VA，在 GPU 自己的 MMU 里解释

UVA 统一数值编排（host/device 指针不冲突）
  → 但翻译是两套独立 MMU
  → 进程里那段不可访问保留区是 arena 级占位，防数值冲突
  → 通 S8：GPU PTE 吃物理地址、只有一级 → guest GPA 不能进 GPU 页表

属性查询不查 VMA（同 VMA 同权限答案不同 / free 后 VMA 不变答案变）
  → 查 libcuda 自己的用户态区间表 → 20 万次查询零 ioctl

cudaMalloc = ①GPU VA 分配 + ②物理显存 + ③建 GPU 页表
  → ⑤BAR1 映射不在其中（100 次分配，RM_MAP_MEMORY 恒 33）
  → 解释 S1 的 126 ALLOC vs 31 MAP，也解释 CPU 为何不能解引用

cudaMallocAsync 池保留物理内存 + 映射
  → 稳态下 ①②③ 全免（2000 次分配释放，ioctl 633 恒定，26× 快）
  → cudaMalloc 慢在：GSP RPC 往返 + scrub 清零 + TLB 失效 + 同步点
```