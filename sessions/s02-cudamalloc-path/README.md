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

所以 `RM_MAP_MEMORY`（`0x4E`，S1 实验里出现 31 次）返回的 CPU 地址，**本质是 BAR1 孔径内的一个偏移**。这也解释了为什么 **write-combine 不是可选优化，而是 BAR1 这段 MMIO 窗口所需的映射类型**（→ S9）。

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

### 4.1 实测结果（2026-11-26，Tesla T4 / 595.99.02 / CUDA 13.2）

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
/dev/nvidiactl  /dev/nvidia0  /dev/nvidia1  /dev/nvidia2  /dev/nvidia3
/dev/nvidia-uvm  /dev/nvidia-uvm-tools  /dev/nvidia-modeset
/dev/nvidia-caps/nvidia-cap1  /dev/nvidia-caps/nvidia-cap2
/dev/dri/renderD129  /dev/dri/renderD130
```

注意：**只有 2 张卡，却有 nvidia0..3 四个节点**。minor 号不是 GPU 序号 —— 这正是本项目 guest driver 要按 backend 给的 `gpu_slots[i].minor` 建节点、而非自己数卡的原因（`driver/virtio_gpu_nv.c:5602-5614`）。

### 4.2 判读要点

- `ldd` 无 GPU 库 **是预期**，不是编译出错
- BAR1 ≪ VRAM **是预期**，不是 BAR 配置错误
- Region 2 缺失 **是预期**，不是 PCI 枚举 bug
- `libvulkan_nvidia.so` 找不到 **是预期** —— 文档写错了

---

## 5. 残留问题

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