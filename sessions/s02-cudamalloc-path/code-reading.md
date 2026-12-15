# S02 源码走读

> **本文件自包含**：关键代码与事实已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`。机制讲解见 [README.md](README.md)。

---

## 1. 三个必须先建立的事实

### (1) 用户态与内核态必须同版本

NVIDIA **不承诺内核 ABI 稳定**。gVisor 的设计提案把这条写成核心难点：

> "Nvidia requires that the kernel and userspace components of the driver match versions… and does not guarantee kernel ABI stability."
> —— gVisor `g3doc/proposals/nvidia_driver_proxy.md`

驱动启动时用 **`NV_ESC_CHECK_VERSION_STR`（210 / `0xD2`）** 核对版本串，不匹配直接拒绝。

**对虚拟化的致命约束**：不能让 guest 里的 `libcuda.so` 和 host 上的 `nvidia.ko` 各说各话。
本项目怎么解决 → S16（backend 用这条 ioctl **发现** host 版本，再选整套表）。

### (2) 真正干活的接口是 ioctl，不是 read/write

`/dev/nvidia*` 是字符设备，但几乎所有交互走 `ioctl(2)` 与 `mmap(2)`。

**一个 CUDA context 的建立过程是几十次 ioctl；之后每帧渲染一次 ioctl 都不需要。**

→ **S1 实测的 537 恒定正是这条的量化**；机制解释在 S11。

### (3) RM 是跑在内核里的对象数据库

你向 RM "申请一个对象"（`RM_ALLOC`）得到一个 handle；之后所有操作都是"对某个 handle 下某条命令"（`RM_CONTROL`）。GPU 设备、显存、地址空间、命令通道，全是这个数据库里的对象。→ S5

---

## 2. 用户态库分层（关键：只有一个库对内核说话）

**`libcuda.so` 是整个用户态栈里唯一直接对 `/dev/nvidiactl`、`/dev/nvidiaN`、`/dev/nvidia-uvm` 发 ioctl 的库。**

| 库 | SONAME | 作用 | 随什么发布 |
|---|---|---|---|
| **`libcuda.so`** | `.so.1` | **CUDA Driver API**（`cuXxx`）。唯一对内核说话的库 | **驱动** |
| `libcudart.so` | `.so.12` 等 | **CUDA Runtime API**（`cudaXxx`）。libcuda 的薄封装：隐式 context 管理、模块加载、友好错误 | **Toolkit**（不在驱动 manifest 里） |
| `libnvidia-ptxjitcompiler.so` | `.so.1` | PTX → SASS 的运行时 JIT | 驱动 |
| `libnvidia-nvvm70.so` | **`.so.4`** | libNVVM，CUDA C++ → PTX，NVRTC 的底层。**SONAME 主版本与驱动版本无关** | 驱动 |
| `libnvidia-ml.so` | `.so.1` | NVML，查询与管理统一入口 | 驱动 |
| `nvidia-smi` | —（**二进制，不是库**） | NVML 的命令行前端。**文件名不带版本号** | 驱动 |
| `libGLX_nvidia.so` | **`.so.0`** | GLX vendor 库，**同时也是 Vulkan ICD 实现** | 驱动 |
| `nvidia_icd.json` | —（JSON） | Vulkan ICD 清单，告诉 loader 去哪加载 ICD | 驱动 |
| `libnvidia-glcore.so` / `libnvidia-eglcore.so` | 驱动版本 | OpenGL / EGL 核心实现 | 驱动 |
| `libnvidia-encode.so` | `.so.1` | NVENC 用户态接口 | 驱动 |
| `libnvcuvid.so` | `.so.1` | NVDEC 解码接口 | 驱动 |
| `gsp_*.bin` / `ucodes_*.bin` | **Firmware** | GSP 固件与微码，**HOST ONLY，绝不进 guest** | 驱动 |
| `nvidia-modprobe` | setuid 二进制 | 通过加载真内核模块创建 `/dev/nvidia*`。**HOST ONLY** | 驱动 |

**为什么分层是必然**：对内核说话的那层必须与内核**同发布、同版本**。`libcudart` 随 Toolkit 走（版本独立），所以它**不能**直接对内核说话，必须经 `libcuda` 转手。

**分类依据**：NVIDIA 驱动自带 manifest 的 `category` 字段。
本项目 `device/src/userspace.rs:837` 的测试 fixture 显示 `libcuda` 同属 `cuda`/`optix`/`vulkan` 三个 category —— 它也是 OptiX 和 Vulkan 的底层依赖。

---

## 3. 一处文档错误：`libvulkan_nvidia.so` 不存在

`ARCHITECTURE.md:10` 写 "the real `libvulkan_nvidia.so`" —— **NVIDIA 没有叫这个名字的库**。

真实 ICD 是 **`nvidia_icd.json` + `libGLX_nvidia.so.0`**（历史上 NVIDIA 把 GL 和 Vulkan 实现放在同一个库里）。

**本项目代码证据**：`device/src/userspace.rs:840, 918-929`。

**本机实测**：
```
ldconfig -p | grep -c libvulkan_nvidia   → 0
find / -name "libvulkan_nvidia*"         → (空)
/etc/vulkan/icd.d/nvidia_icd.json:
    "library_path": "libGLX_nvidia.so.0"
```

**ICD 落地路径必须保留 `vulkan/icd.d/` 这个目录尾巴**，否则 loader 找不到。
有专门测试守着：`device/src/userspace.rs:916-933`，断言失败信息是
> "an ICD landed at {:?}, where the Vulkan loader will not look"

**另一个故意不搬的库**：`libGLX_indirect.so.0` **不是 NVIDIA 的**（指向 Mesa 的 GLX），任何 NVIDIA manifest 都不列它。本项目故意不搬（`device/bin/nvgpu-userspace.rs:225-235`），因为搬过去只会得到悬空符号链接：
> "something that looks present, resolves to nothing, and is found much later."

---

## 4. 三个 BAR：孔径不是内存

**ogkm `kernel-open/common/inc/nv.h:284-287`**：

```c
#define NV_GPU_NUM_BARS                 3
#define NV_GPU_BAR_INDEX_REGS           0    // 寄存器
#define NV_GPU_BAR_INDEX_FB             1    // framebuffer 孔径
#define NV_GPU_BAR_INDEX_IMEM           2    // instance memory 孔径
```

| | NVIDIA 内部名 | 作用 | 有页表吗 | 谁用 |
|---|---|---|---|---|
| **BAR0** | `REGS` | MMIO 寄存器（PMC/PBUS/PFIFO/PGRAPH 等 "P" 引擎） | 否，直接映射 | RM 自身 |
| **BAR1** | `FB` | **数据面孔径 → 显存** | **有** | 用户态客户端的显存映射 |
| **BAR2** | `IMEM` | **数据面孔径 → 显存** | **有** | **只有 RM 自己**的内部结构 |

**BAR1 和 BAR2 的区别不在"映射到哪里"（都到 framebuffer），而在"谁用"。**

**BAR1 是孔径的证据**（ogkm）：
- `src/nvidia/interface/nvrm_registry.h:1147` —— "Overrides the size of the **BAR1 aperture**. Used to shrink BAR1."
- `src/nvidia/src/kernel/gpu/bus/arch/maxwell/kern_bus_gm107.c:323` —— "rather than BAR0 to set up the **BAR1 page table**"
- `src/nvidia/src/kernel/mem_mgr/gpu_vaspace.c:5038` —— "Failed to sparsify reserved **BAR1 page tables**"

**推论：BAR1 默认远小于物理显存。** 24 GiB 的卡 BAR1 可能只有 256 MiB —— RM 通过 BAR1 页表把当时需要 CPU 访问的那部分 FB 映射进窗口，用完换出。

**本机实测**：T4 显存 **15360 MiB**，BAR1 **256 MiB** = **1/60**。

Resizable BAR / large BAR 可放大到覆盖整个 framebuffer：`kernel-open/nvidia/nv-pci.c:189-235` 用 `pci_rebar_get_possible_sizes()` + `pci_resize_resource()`。

> **`RM_MAP_MEMORY`（`0x4E`）返回的 CPU 地址，本质是 BAR1 孔径内的一个偏移。**
> 所以 **write-combine 不是可选优化，而是 BAR1 这段 MMIO 窗口所需的映射类型**。→ S9

### BAR2 也是孔径，且 RM 私有

ogkm 证据：
- `kern_bus_gm107.c:1521` —— "Setup **BAR2 aperture** for CPU access"
- `kern_bus_gm107.c:2587` —— "Third level of RmAperture support. This routine writes **BAR2 PTEs**"
- `nvrm_registry.h:1171-1172` —— "Overrides the size of the **BAR2 aperture**…"

**bootstrap 层次**（`kern_bus_gp100.c:1012`）："NULL if BAR2 aperture not set up yet: **BAR2 instance block using BAR0 window**"

即启动顺序：**BAR0（无页表，直接可用）→ 用它建 BAR2 页表与 instance block → BAR2 可用 → 再用 BAR2 建 BAR1 页表**（`kern_bus_gm107.c:323` 那句 "rather than BAR0 to set up the BAR1 page table" 说的就是这个提速）。

### 命名陷阱：NVIDIA "BAR2" = PCI Region 3

**BAR1 是 64 位 BAR，占 PCI Region 1 和 2。**

**ogkm `kernel-open/common/inc/nv-pci.h:30-31`**：

```c
#define NV_GPU_BAR1 1
#define NV_GPU_BAR3 3
```

`nv-pci.c:225-235` 对 **Region 1 和 Region 3** 做 `pci_release_resource`/`pci_resize_resource`。

**所以 `lspci -v` 里看到 Region 0 / 1 / 3，没有 Region 2** —— 不是缺了一个 BAR，是 64 位 BAR 占掉两格。
**读 NVIDIA 代码看到 "BAR2" 要立刻换算成 PCI Region 3。**

**本机实测**：
```
41:00.0 3D controller: NVIDIA Corporation TU104GL [Tesla T4] (rev a1)
  Memory at b5000000     (32-bit, non-prefetchable) [size=16M]   ← Region 0 = BAR0
  Memory at 38be80000000 (64-bit, prefetchable)     [size=256M]  ← Region 1 = BAR1
  Memory at 38beb0000000 (64-bit, prefetchable)     [size=32M]   ← Region 3 = BAR2
```

---

## 5. 设备节点表（guest 要伪造的就是这张）

| 节点 | 属于哪个模块 | 作用 |
|---|---|---|
| `/dev/nvidiactl` | `nvidia.ko` | **控制节点**，RM 总入口，建 client / 枚举 GPU / 全局查询。每个进程先开它 |
| `/dev/nvidiaN` | `nvidia.ko` | **每卡节点**，N = minor 号 |
| `/dev/nvidia-uvm` | `nvidia-uvm.ko` | 统一内存，CUDA 必需，**独立 ioctl 编号空间** |
| `/dev/nvidia-uvm-tools` | `nvidia-uvm.ko` | UVM 调试/profiling |
| `/dev/nvidia-modeset` | `nvidia-modeset.ko` | NVKMS。**不是显示输出** |
| `/dev/nvidia-caps/nvidia-cap{1,2}` | `nvidia.ko` | MIG 等"特殊能力"授权节点 |
| `/dev/dri/renderD128…` | `nvidia-drm.ko` | DRM render node。**Vulkan/EGL 靠它枚举 GPU** |
| `/proc/driver/nvidia/**` | `nvidia.ko` | 版本串、每卡 `information`、`params` |

**本项目 probe 期把这张表全部伪造出来**：

| 入口 | 位置 |
|---|---|
| cdev 注册（nvidia0..N / ctl / uvm / modeset / caps） | `driver/virtio_gpu_nv.c:5649-5751` |
| DRM render node | `:4660 nvgpu_dri_init` |
| procfs | `:4301 nvgpu_proc_init` |
| 假 PCI | `:4863 nvgpu_pci_init` |
| 假 `/sys/module/nvidia*` | `:5409 nvgpu_module_sysfs_init` |

**minor 号来自 backend，不是自己数卡**（`:5602-5614` 读 `gpu_slots[i].minor`）。
本机实测：**3 张卡**，但曾出现 4 个 nvidiaN 节点（陈旧节点，见 `labs/setup/TROUBLESHOOTING.md` D3）。

### 为什么连 `initstate` 都要造

**`driver/virtio_gpu_nv.c:5371-5378`**：

> "This is a gate, not decoration. NVIDIA's userspace reads `/sys/module/nvidia_modeset/initstate` before it will go near `/dev/nvidia-modeset`, and with the file absent it never opens the device and never issues an NVKMS call. **Nothing fails visibly when that happens: the Vulkan ICD simply stops short and reports that it found no driver.**"

**静默失败，不是报错。**

---

## 6. 搬运方对库"毫无理解"

**`device/src/userspace.rs:222`** 的 `Compute` 能力说明只有一行：

> "CUDA, OpenCL and **the PTX JIT**."

也就是说搬运方对 PTX JIT 这个库**毫无理解**，只是按 manifest 把它搬进 guest。

**这与 guest driver "刻意不理解 RM 调用" 是同一条设计纪律**：搬运工不需要理解内容，只需保证内容完整到位。理解 ABI 的责任在 backend（它对着 host 真驱动）。

---

## 7. `ldd` 为什么看不见 GPU 栈

两个独立原因叠加：
1. **`nvcc` 默认静态链接 cudart**（`-cudart static`）→ libcudart 进了可执行文件，不是动态依赖
2. **`libcuda.so` 由 cudart 运行时 `dlopen`** → 不是 `DT_NEEDED` 条目

`ldd` 只读 `DT_NEEDED`，所以两者都看不见。

**本机实测**：
```
ldd ./prog  → 只有 librt/libpthread/libdl/libstdc++/libm/libgcc_s/libc，无 cuda/nvidia
LD_DEBUG=libs → find library=libcuda.so.1
                calling init: /lib64/libcuda.so.1
```

**通用教训**：`ldd` ≠ "运行时用了什么库"。对任何 dlopen 型栈（GPU、插件、JIT）都成立。

---

## 8. 拓展节的字节级证据（README §5）

> 实验脚本：[`labs/baremetal/s02-userland-stack/deep/`](../../labs/baremetal/s02-userland-stack/deep/)。
> 全部实测于 T4 / 595.99.02 / CUDA 13.2。

### 8.1 三条 VMA 原文 —— 权限位与 backing 才是判据

```
cudaMalloc        0x7f0b5d000000
  7f0b56200000-7f0b5d200000 ---p 00000000 00:00 0
cudaMallocHost    0x7f0b5d200000
  7f0b5d200000-7f0b5d400000 rw-s 00000000 00:01 10522  /dev/zero (deleted)
cudaMallocManaged 0x7f0b56000000
  7f0b56000000-7f0b56200000 rw-s 7f0b56000000 00:05 1470  /dev/nvidia-uvm
```

**读什么**：
- `---p` = 无读/无写/无执行、private、**无 backing file** → 纯占位，CPU 不可访问
- `cudaMallocHost` 的起始地址 `7f0b5d200000` **恰好等于保留区的结束地址** → 分配器在避开已圈走的数值
- managed 的 backing 是 **`/dev/nvidia-uvm`**，不是匿名内存

### 8.2 保留区是 arena 级，不是每次分配一个

另一次运行：`7f0e22000000-7f0e28400000 ---p` = **0x6400000 = 100 MiB**，而只分配了 1 MiB。
**`cudaFree` 之后该 VMA 完全不变。**

**读什么**：驱动一次性圈下一大段数值，之后在里面切分。**登记粒度在 libcuda 的用户态表里，不在内核 VMA 里。**

### 8.3 属性查询的三条证伪判据

| 查询对象 | 结果 | 所在 VMA |
|---|---|---|
| 普通 `malloc` 指针 | `type=0` 未登记 | `rw` 匿名 |
| `cudaMalloc` 后的指针 | `type=2` device | `7f0e22000000-7f0e28400000 ---p` |
| **同区内未分配地址**（`d - 1MiB`） | **`type=0` 未登记** | **同一个 VMA、同样 `---p`** |
| **`cudaFree` 之后**的原指针 | **`type=0` 未登记** | **VMA 一字未变** |

`cudaPointerGetAttributes` 返回 `cudaPointerAttributes.type`：`0`=未登记 / `1`=host / `2`=device。

**syscall 计数**：20 万次查询，`strace -c -e trace=ioctl` 报 **618 次**（= 初始化固定开销），**零增长**。

> **CUDA 13 API 变更**：`cudaPointerAttributes.memoryType` 已移除，改用 **`.type`**。照旧字段写会编译失败。

### 8.4 ioctl 号对照与计数方法

| ioctl | `_IOC_NR` | 含义 |
|---|---|---|
| `RM_ALLOC` | `0x2b` | 建 RM 对象 |
| `RM_MAP_MEMORY` | `0x4e` | 建立 CPU 侧映射（BAR1 / window） |
| `RM_ALLOC_MEMORY` | `0x27` | 分配内存对象 |
| `RM_FREE` | `0x29` | 释放对象 |

计数：`strace -f -e trace=ioctl -o FILE ./prog`，再 `grep -c "0x46, 0x2b" FILE`（`0x46` = type `'F'`）。

**分配次数 vs 映射次数**（每次 1 MiB，无 kernel / 无 memcpy）：

| N | `0x2b` | `0x4e` | `0x27` | 总数 |
|---|---|---|---|---|
| 1 | 136 | **33** | 5 | 622 |
| 10 | 140 | **33** | 5 | 650 |
| 100 | 185 | **33** | 5 | 965 |

**`0x2b` 次线性增长**（N=1→10 只 +4）→ 驱动内部有子分配/池化。

**同步 vs 流序分配**（N=2000，先做一次 warmup 分配排除初始化）：

| | `0x2b` | `0x29` | ioctl 总数 | 每次耗时 |
|---|---|---|---|---|
| `cudaMalloc`/`cudaFree` | 2136 | 2005 | 14623 | 189.8 µs |
| `cudaMallocAsync`/`cudaFreeAsync` | 138 | **6** | **633** | **7.4 µs** |

### 8.5 managed 的 offset == VMA 起始地址

```
7f0b56000000-7f0b56200000 rw-s 7f0b56000000 00:05 1470 /dev/nvidia-uvm
                              ^^^^^^^^^^^^ offset 等于起始地址
```

普通文件映射的 offset 是**文件内偏移**；这里等于**虚拟地址本身**。

**读什么**：UVM 要求映射落在**它指定的那个地址**上。这正是 **S9 §2.4** 里 aperture 存在的理由
（window 只能给"window 内某偏移"，给不了这种语义），也是 S9 那个 `SEMPOOL_STRIDE` 平移机制的由来。

### 8.6 一个实验方法陷阱：fork 会污染 managed 的结果

首轮测试在**fork 出的子进程**里读三种指针，managed 也报 SIGSEGV —— **假象**。
改为在**父进程**直接读写：managed **完全正常**（写 3.5 读回 3.5）。

**读什么**：UVM 映射**不能跨 fork 使用**。测 CPU 可访问性时，device 指针要用子进程（防真段错误杀掉父进程），
但 **managed / host 必须在父进程测**，否则会把 fork 的限制误读成内存类型的限制。

---

## 走读产出

1. 为什么 `libcudart` 不能直接对内核说话？
2. 三个 BAR 各是什么？哪个有页表？BAR1 与 BAR2 的区别在哪？
3. `lspci` 里没有 Region 2 是 bug 吗？
4. `RM_MAP_MEMORY` 返回的是什么？为什么 WC 是必需的？
5. `libvulkan_nvidia.so` 存在吗？真实 ICD 是什么？
6. 为什么连 `/sys/module/nvidia_modeset/initstate` 都要伪造？不造会怎样？
7. `ldd` 为什么看不见 GPU 栈？两个原因分别是什么？

**拓展节（README §5）**：

8. 同一个指针值 CPU 段错误、GPU 读写正常，说明它在哪套 MMU 里解释？
9. UVA 统一的是什么、不统一的是什么？那段 `---p` 保留区的作用是什么，粒度是每次分配还是 arena？
10. 哪三条判据证明属性查询不查 VMA？为什么它必须零 syscall？
11. `cudaMalloc` 的 ①②③ 分别是什么？为什么 ⑤（BAR1 映射）不在其中？哪个实测数字证明了这点？
12. `cudaMallocAsync` 稳态下省掉了哪几步？为什么"只省物理分配、还要建页表"是错的？
13. managed 那条 VMA 的 offset 等于起始地址，说明 UVM 有什么要求？通向 S9 的哪个机制？