# 术语表

> 面向**内核/虚拟化工程师**：Linux 侧术语（virtqueue、VM exit、页表、seccomp）假定已知，不在此列。
> 本表只收 **GPU / NVIDIA 侧**术语。各术语的完整机制见对应讲次。
> 每项标注**首次出现的讲次**。

## 驱动栈分层

| 术语 | 全称 / 含义 | 讲次 |
|---|---|---|
| **UMD** | User-Mode Driver，用户态驱动。NVIDIA 的 `libcuda.so`、`libGLX_nvidia.so.0` 等，**闭源** | S1/S2 |
| **KMD** | Kernel-Mode Driver，内核态驱动。`nvidia.ko` / `nvidia-uvm.ko` 等 | S2 |
| **ICD** | Installable Client Driver，Vulkan 术语。loader 扫 `icd.d/*.json` 找到的厂商实现。**NVIDIA 的真实 ICD 是 `nvidia_icd.json` + `libGLX_nvidia.so.0`，不是 `libvulkan_nvidia.so`（后者不存在）** | S2 |
| **libcuda** | CUDA **Driver API**（`cuXxx`）。**整个用户态栈里唯一直接对内核发 ioctl 的库**，随驱动发布 | S2 |
| **libcudart** | CUDA **Runtime API**（`cudaXxx`）。libcuda 的薄封装，**随 Toolkit 发布**，版本独立 | S2 |
| **ogkm** | `NVIDIA/open-gpu-kernel-modules`，NVIDIA 开源内核模块仓库。本项目 `gen/*_extract.py` 的数据源 | S4 |
| **NVOC** | NVIDIA 的对象/类代码生成体系。产出 `src/nvidia/generated/g_*_nvoc.c`，内含导出方法表与 flags | S4 |
| **RM** | **Resource Manager**，`nvidia.ko` 的主体。**本质是内核态的对象数据库 + 命令分发器** | S3/S5 |
| **GSP** | **GPU System Processor**，GPU 上的嵌入式处理器。**Turing 及之后都有** | S4/S12 |
| **GSP-RM** | 把 RM 大部分逻辑搬进 GSP 固件的架构（515 系列起）。**开源外壳 + 闭源固件** | S12 |
| **UVM** | Unified Virtual Memory，统一虚拟内存。`nvidia-uvm.ko`，**完全开源**（与 RM 相反），独立 ioctl 世界 | S13 |
| **NVKMS** | NVIDIA Kernel Mode Setting，`nvidia-modeset.ko` + `/dev/nvidia-modeset`。NVIDIA 自造的 modesetting 子系统（不用标准 DRM KMS）。**两副面孔**：A 显示配置（桌面）；B **用 fd 命名可共享内存**（alloc/export/import NVKMS memory，图形栈共享 surface 走它）。无头 VM 里需要的是 B。ioctl 自成命名空间：**type 'm'(0x6d)，所有命令多路复用一个号**，参数块首 u32 才是真命令。CUDA 计算路径不开它（S2 strace 实证）；图形 UMD 依赖它且受 initstate 门闩控制 | S2/S9 |
| **NVML** | NVIDIA Management Library，`libnvidia-ml.so`。`nvidia-smi` 是它的命令行前端 | S2 |
| **NVENC / NVDEC** | 视频编码 / 解码硬件，**独立固定功能引擎，不占 SM**。用户态接口 `libnvidia-encode.so` / `libnvcuvid.so`。零拷贝输入须注册**真实 GPU 指针**（详见下方补充） | S1/S9 |
| **OFA** | Optical Flow Accelerator，光流加速器。RM class 后缀 `*fa` | S5 |
| **CE** | Copy Engine，复制引擎。class 如 `TURING_DMA_COPY_A`(0xc5b5)。UVM 迁移用它 | S5/S13 |

### 补充：NVENC / NVDEC（固定功能引擎）

GPU 芯片上除 SM（通用计算核心）外，还有若干**固定功能引擎**：

| 引擎 | 干什么 | 特点 |
|---|---|---|
| **NVENC** | 原始帧 → H.264/HEVC/AV1 视频流 | 专用电路，**不占 SM**，快且功耗低 |
| **NVDEC** | 视频解码 | 同上 |
| SM | 通用计算/渲染 | 也能软编码，但慢得多 |

典型场景：云游戏（渲染→编码→推流）、视频转码农场、直播、远程桌面。实验机 T4 即云上转码主力卡型。
用户态入口：Video Codec SDK（`libnvidia-encode.so`）或 FFmpeg 的 `h264_nvenc`。

**"编码需要 GPU 指针"的确切含义**：NVENC 的零拷贝输入要求帧**已在显存**，并把该显存地址注册给编码器：

```c
NvEncRegisterResource(session, &(NV_ENC_REGISTER_RESOURCE){
    .resourceType = NV_ENC_INPUT_RESOURCE_TYPE_CUDADEVICEPTR,
    .bufferToRegister = (CUdeviceptr)frame,   /* 真实 GPU 指针 */
});
```

编码器随后直接 DMA 读这块显存，全程不经 CPU。虚拟化含义（S1 约束 B）：
API 转发路线里帧在 host 拥有的 buffer 中，guest 只有影子标识、填不出这个注册调用 →
**guest 无法本地做编码管线**（除非拷回帧或再转发编码 API）。ABI 转发路线 guest 持真指针（S9 window），
guest 里的 FFmpeg 直接可编。且 `libnvidia-encode` 脚下仍是同一套 ioctl ABI → **ABI 转发免费覆盖 NVENC/NVDEC**（窄腰论点实例）。

**本机实测（2026-11-27）**：`nvidia-smi -q` 有独立 Encoder/Decoder 利用率与 Encoder Stats
（Active Sessions / Average FPS / Average Latency）；`/lib64/libnvidia-encode.so.595.99.02` 在位。

## 硬件与地址空间

| 术语 | 含义 | 讲次 |
|---|---|---|
| **BAR0** | `NV_GPU_BAR_INDEX_REGS`，MMIO 寄存器空间。**无页表**，RM 自身用。**guest 摸不到** | S2/S12 |
| **BAR1** | `NV_GPU_BAR_INDEX_FB`，**CPU 看显存的孔径**。**有页表**，默认远小于显存（本机 256 MiB vs 15360 MiB） | S2/S9 |
| **BAR2** | `NV_GPU_BAR_INDEX_IMEM`，**RM 私有**管理孔径，客户端拿不到。**注意 NVIDIA "BAR2" = PCI Region 3**（BAR1 是 64 位占 Region 1+2） | S2/S11 |
| **FB / framebuffer** | 显存。与 BAR1 **不是一回事** | S2 |
| **WPR** | **Write-Protected Region**，显存里被硬件锁成不可写的区域。GSP 固件锁在 WPR2 里，**客户端永远拿不到这块** | S12 |
| **Booter** | 签名过的微码，校验并把 GSP 固件锁进 WPR2 | S12 |
| **GPU VA** | GPU 自己的虚拟地址。pushbuffer/GPFIFO/USERD 用它寻址，走 GPU 页表 | S11 |
| **VA space** | GPU 虚拟地址空间对象，`FERMI_VASPACE_A`(0x90f1) | S5/S11 |
| **GPA** | Guest Physical Address。本项目 pin 页后发给 backend 的就是它 | S8 |
| **write-combine (WC)** | 缓存属性。MMIO 孔径（BAR1 / window）所需的映射类型，**不是可选优化** | S2/S9 |
| **write-back (WB)** | 缓存属性。普通内存（control 设备系统内存、UVM 池）用 | S9 |
| **Resizable BAR** | 把 BAR1 放大到覆盖整个 framebuffer 的机制 | S2 |

## 命令提交

| 术语 | 含义 | 讲次 |
|---|---|---|
| **pushbuffer** | 内存，客户端分配，CPU 写命令，**GPU VA 寻址**。**不在 BAR2 里** | S11 |
| **GPFIFO** | 内存，环形缓冲，条目指向 pushbuffer 片段。class `*_CHANNEL_GPFIFO_A` | S11 |
| **USERD** | 内存，**双向控制块**：CPU 写 `GP_PUT`，**GPU 回写 `GP_GET`**。Volta+ 客户端自己分配 | S11 |
| **doorbell** | **寄存器**（唯一非内存的那个），CPU 写一次通知 GPU 命令前端（HOST）。在 usermode 页里 | S11 |
| **usermode 页** | `TURING_USERMODE_A`(0xc461) / `VOLTA_USERMODE_A`(0xc361)。**映射的是真实 GPU 寄存器，不是内存** | S5/S11 |
| **channel** | 命令提交通道。建好后**提交纯用户态，不经 RM** | S11 |
| **TSG** | Time Slice Group，`KEPLER_CHANNEL_GROUP_A`(0xa06c)。一组 channel 一起调度 | S5/S11 |
| **ctxshare** | `FERMI_CONTEXT_SHARE_A`(0x9067)，占一个 subcontext/VEID 槽位。**与 vaspace 句柄不能同时有效** | S11 |
| **HOST** | GPU 的命令前端引擎，doorbell 捅的就是它 | S11 |
| **SASS** | 真实 GPU 机器码，**绑定架构**（sm_75/sm_86…） | S11 延伸 |
| **PTX** | 虚拟 ISA，**不绑定架构**，运行时 JIT 成 SASS。存在理由是前向兼容 | S11 延伸 |
| **fatbin** | 同时装 SASS 与 PTX 的容器，`__cudaRegisterFatBinary` 注册 | S11 延伸 |

## RM 对象模型与 ABI

| 术语 | 含义 | 讲次 |
|---|---|---|
| **handle** | 32 位对象名。**由调用者选定，不是内核分配**；**只在某个 open file 上下文内有意义** | S3/S5 |
| **hClient / hRoot** | 身份与权限的根，通常一进程一个 | S5 |
| **hParent** | 新对象挂在谁下面 → **对象树**，free 连带子树 | S5 |
| **hClass** | 对象类型 ID。**是 ABI，改不动**（闭源 UMD 与 GSP 固件都硬编码） | S5/S6 |
| **client** | 双重身份：**`RsClient`（容器，无 class）** + **`RmClientResource`（对象，有 class）**。`RM_ALLOC{hClass=0x41}` **一次造两样** | S5 |
| **ROOT_CLASSES** | `[0x0, 0x1, 0x41]` = `NV01_ROOT` / `NV01_ROOT_NON_PRIV` / `NV01_ROOT_CLIENT` | S5 |
| **escape** | ioctl 的 `_IOC_NR` 字段。**两套命名空间**：前端 ≥200、RM ≤0x5F，靠范围不撞 | S3 |
| **type `'F'`** | 0x46，NVIDIA 前端与 RM 共用的 ioctl type。**escape 号只在 type 'F' 内属于 NVIDIA** | S3 |
| **NVOS00/02/21/32/33/54/64** | ioctl 参数结构体。00=FREE(16B)、02=ALLOC_MEMORY、21/64=ALLOC(32/48B)、32=VID_HEAP_CONTROL(**union**)、33=MAP_MEMORY、54=CONTROL(32B) | S3/S6 |
| **status** | 参数块里 RM 写的结果字。**独立于 ioctl 返回值**（CONTROL@28、ALLOC@40）。`0x56` = `NV_ERR_NOT_SUPPORTED` | S3/S15 |
| **paramsSize==0** | UMD 经常不填，RM 按 hClass 自己知道 sizeof。**代理必须自己查表** | S6 |
| **osdesc** | `NV01_MEMORY_SYSTEM_OS_DESCRIPTOR`(0x0071)，**按 CPU 地址注册内存**。三条 route：RM_ALLOC / RM_ALLOC_MEMORY / VID_HEAP_CONTROL | S8 |
| **FINN** | RM 的 RPC 序列化格式（CPU↔GSP）。**内嵌指针在 RPC 里无意义，必须拉平** | S12 |
| **GSS-legacy** | 一类特殊转发命令，**看命令号的位模式**判定 | S12 |
| **RMCTRL_FLAGS_* / RS_FLAGS_*** | **两套**权限标志。前者在 NVOC 方法表，后者在 `resource_list.h`。**`KERNEL_PRIVILEGED` 与 `RS_FLAGS_NONE` 都是 0 → flags==0 是最特权** | S4/S15 |

## 本项目专有

| 术语 | 含义 | 讲次 |
|---|---|---|
| **ctrl_vq** | 控制 virtqueue，guest→host→guest 同步 RPC | S1/S3 |
| **event_vq** | 事件 virtqueue，**host→guest 反向**，通知描述符就绪 | S10 |
| **window** | virtio shm region **id 1**，GPU 显存的**替身孔径**（guest 看不到 host BAR1）。默认 1 GiB，三 zone（UC 32M / WC 768M / WB 224M） | S9 |
| **aperture** | virtio shm region **id 2**，UVM 信号量池专用（需"指定 host 地址"语义）。1 GiB，池上限 64 | S9/S13 |
| **WindowPlacer** | VMM 抽象 trait。**"the crate names no VMM"**。`place` / `withdraw` / `place_pool` / `withdraw_pool` | S9 |
| **stitch** | backend 把 GPA 段表用 `memfd + MAP_FIXED` 拼成**一段连续 host VA**，逐页别名 guest 物理页 | S8 |
| **page runs** | `(gpa, len)` 段表，走 deep block。sentinel `PAGE_RUNS = 0xfffffffe` | S8 |
| **SEGMENTED** | deep block 的另一个 sentinel `0xffffffff`，表示段表（常规多指针） | S7/S8 |
| **活表 / live table** | probe 期经 `GET_SYS_FILES` 从 backend 取的版本相关表（alloc_sizes / uvm_cmds / osdesc） | S6/S16 |
| **GET_SYS_FILES** | 消息类型 7，一次拉回五节（sysfs / DRI / alloc_sizes / uvm_cmds / osdesc） | S16 |
| **magic NVAL/NVUV/NVOD** | `0x4e56414c` / `0x4e565556` / `0x4e564f44`，section 3/4/5 的标识。**区分"缺失"与"count=0"** | S16 |
| **exact / drift refusal** | `select(v)` 无精确匹配时退化用最近老表 + `exact=false` → **老表没描述的 control 拒绝而非转发** | S15/S16 |
| **nesbox** | 项目实际用的 VMM（`github.com/nestrilabs/nesbox`），**不是 libkrun/QEMU**。经 PVH 入口启动 ELF vmlinux | 实验 0 |
| **rig** | `scripts/rig/`，项目自带实验编排器。课程 T2 实验复用它 | 实验 0 |
| **--caps** | backend 能力门：`graphics,compute,video,utility`。**默认不含 compute** → CUDA 报 `CUDA_ERROR_UNKNOWN` | S13/S15 |

## 三个容易搞混的对照

| 混淆 | 正解 | 讲次 |
|---|---|---|
| BAR1 = 显存 | **BAR1 是孔径**，有页表，默认 ≪ 显存 | S2 |
| NVIDIA BAR2 = PCI Region 2 | **= Region 3**（BAR1 是 64 位占 1+2） | S2 |
| flags == 0 = 无限制 | **= 最特权**（KERNEL_PRIVILEGED / RS_FLAGS_NONE） | S4/S15 |
| ioctl 返回 0 = 成功 | **要看参数块里的 status** | S3 |
| escape 号全局唯一 | **只在 type 'F' 内属于 NVIDIA** | S3 |
| `0x4` 是一个意思 | **两套命名空间**：`NVOS54_FLAGS_FINN_SERIALIZED` vs `RMCTRL_FLAGS_PRIVILEGED` | S12 |
| GSP 是 Ampere+ 才有 | **Turing 及之后都有**（本机 T4 实测活跃） | S12 |
| `libvulkan_nvidia.so` | **不存在**，真实 ICD 是 `libGLX_nvidia.so.0` | S2 |
| libcuda 与 libcudart 是一个东西 | **两层**：libcuda = Driver API（`cu*`，随驱动发布，唯一 ioctl 出口）；libcudart = Runtime API（`cuda*`，随 Toolkit 发布，默认静态链接，运行时 dlopen+dlsym 找 libcuda） | S2 |
| nvidia-smi 的 CUDA Version = 已装 Toolkit | **= 驱动最高支持的 CUDA 版本**；Toolkit 版本看 `nvcc --version`。两者来源独立（本机实测：libcuda.so.595.99.02 vs libcudart.so.13.2.86） | S2 |
| `NV_REG_STR_RM_DISABLE_GSP_FW` | **不存在**，真键名 `EnableGpuFirmware` | S12 |
| osdesc 与 managed memory 都是共享内存所以都有问题 | **osdesc 用 FOLL_LONGTERM 禁止迁移；managed 要求迁移 → 需求互斥** | S14 |