# 前置补课：GPU 驱动心智模型（零 GPU 基础，10 分钟）

> 面向**熟悉 Linux 内核/虚拟化、但没碰过 GPU 驱动**的读者。
> S3 起讲义会密集使用 escape / RM / hClass / NVOC 等术语；本文先用你已有的知识
> （文件系统、字符设备、ioctl）把它们锚定。**读完再进 S3。**
> 术语速查见 [`glossary.md`](glossary.md)；本文只建心智模型，不展开机制。

---

## 1. 为什么 GPU 驱动长成一个"私有世界"

网卡有内核子系统（netdev），块设备有 block layer——Linux 为它们定义了通用框架。
**GPU 没有这样的通用子系统**（DRM 是图形框架，NVIDIA 的计算栈不走它）：
GPU 的资源模型、命令格式、内存语义全是厂商私有的，进不了通用框架。

于是 NVIDIA 的选择是：**一个字符设备 + 一套私有协议**。
`/dev/nvidiactl`、`/dev/nvidia0`… 只是门；门后面是一个完全私有的世界。
S2 讲的"边界只能是设备节点"就是这个意思。

## 2. RM = GPU 资源的"文件系统"

**RM（Resource Manager）是 nvidia.ko 的主体。** 别把它想成"操作硬件的驱动"——
它更像一个**文件系统**：管理命名、层级、权限、生命周期，硬件细节委托给别人（GSP，见 §6）。

| 你熟悉的文件系统 | RM 里的对应物 | 讲义术语 |
|---|---|---|
| inode（文件/目录） | 一个 GPU 资源（显存块、提交通道、事件…） | **对象** |
| 文件类型 | 资源类型 ID | **hClass**（`0x0080`=device，`0x2080`=subdevice，`0x003e`=系统内存） |
| inode 号 | 对象的名字 | **handle**（**由调用者自己挑**，不是内核分配——S3 实验实证） |
| 目录树 | 对象挂在谁下面 | **hParent**（free 父对象连带整棵子树） |
| 权限位 | 谁能操作 | **flags**（陷阱：**0 = 最特权**，S15） |
| 进程 open file 上下文 | 每个 client 的命名空间 | **hClient**（handle 只在某个 open file 内有效，S7） |

**为什么必须是对象模型，而不是"分配一块显存"就完了？**
和"为什么需要文件系统而不是直接读磁盘块 N"是同一个理由：
资源要**命名**（跨进程共享）、要**层级**（销毁 context 连带回收一切）、
要**权限**（谁能映射谁的内存）、要**类型化分发**（几千种操作按 class 组织）。
这是 S5 的主题，这里先给动机。

## 3. escape = 逃出通用 syscall 表的私有子命令号

Linux syscall 表固定且通用，不可能给 GPU 几百种操作各发一个 syscall 号。
所有设备私有操作**挤进 ioctl 这一个通用入口**，靠命令号区分。
这些驱动私有的命令号就叫 **escape code**——"逃出"标准 syscall 命名空间的编号。

类比：**ioctl 是统一的 "admin" RPC 端点，escape 号是里面的 method 名。**

NVIDIA 在 ioctl type `'F'`(0x46) 内划了两段（S3 详述）：

| 段 | 范围 | 干什么 | 例子 |
|---|---|---|---|
| **前端 escape** | ≥200 | 节点级"前台事务" | CARD_INFO(200) 枚举 GPU、CHECK_VERSION_STR(210) 版本协商 |
| **RM escape** | ≤0x5F | 对象操作 | ALLOC(0x2B) 建对象、CONTROL(0x2A) 下命令、FREE(0x29) 删对象 |

S1 实验抓到的 ioctl 分布，就是这两段 method 的调用计数。
（UVM 和 NVKMS 还有各自的编码，S13/S2 补充——先记住 `'F'` 这一套即可。）

## 4. 一次 RM_ALLOC 在做什么（用 S3 的真实抓包）

```
RM_ALLOC: hRoot=0xc1d02b55 hParent=0x5c000002
          hObjectNew=0x5c000003 hClass=0x2080
```

翻译成人话：**"在 client 0xc1d02b55 的命名空间里、对象 0x5c000002 下面，
创建一个类型为 0x2080（subdevice）的新对象，名字叫 0x5c000003（我自己挑的）。"**

对照文件系统：≈ 在某个进程的会话里、某个目录下、创建一个指定类型的文件，文件名由调用者指定。
S3 实验会看到整棵树：client → device → subdevice。

## 5. NVOC = 自动生成的"类 + 方法表"

**NVOC 是 NVIDIA 的对象/类代码生成体系。** 读 ogkm 源码时不需要理解生成器本身——
把它的产物 `g_*_nvoc.c` 当成**自动生成的 class 定义**：每个 class 一张导出方法表，每行一个方法：

```c
/*flags=*/      0x8u,          ← 权限（0=最特权！）
/*methodId=*/   0x2080018du,   ← 命令号（前缀 0x2080 = class ID）
/*paramSize=*/  sizeof(...),   ← 参数块大小（表达式，要编译才知道值）
/*pFunc=*/      &subdeviceCtrlCmdGpuGetPids_IMPL,
```

S4 实验就是**读表**：数 class（resource_list.h 的 RS_ENTRY）、读权限 flags、量参数尺寸。
**表是数据，不是逻辑**——逻辑在闭源固件里（§6）。

## 6. GSP = 真正干活的"后端"，内核模块是"前台接待"

从 515 系列驱动起，RM 的大部分逻辑搬到了 **GPU 上的一颗嵌入式处理器（GSP）的固件**里。
CPU 上的内核模块收到 ioctl 后，很多操作是**打包成 RPC 发给 GPU 上的固件**执行。

类比：内核模块是前台接待（收件、登记、转发），GSP 固件是后厨（真正做菜）。
**开源的 ogkm 是前台的装修图纸，后厨的菜谱（gsp_*.bin）闭源。**
这就是 S4"开源的是外壳"的含义，S12 会真机观测。

## 7. 带着模型重读 S3/S4

| 讲义里的词 | 心智模型 |
|---|---|
| escape 表 | ioctl 端点的 method 清单 |
| RS_ENTRY | class 注册表（文件系统支持的文件类型表） |
| RMCTRL_FLAGS / RS_FLAGS | 权限位（记住 0=最特权） |
| hClass / handle / hParent | 文件类型 / inode 号 / 目录树 |
| NVOC 生成表 | 自动生成的类方法表（读表不读逻辑） |
| kernel_gsp.c / rpc.c | 前台接待的转发逻辑 |

**阅读顺序**：本文 → S1（问题）→ S2（用户态栈）→ S3（ABI 契约）→ S4（开源解剖）→ S5（对象模型）。
S1/S2 不依赖本文；S3 起建议先有本文的模型。

## 附：class 分类速查（S5/S6 基础）

**class ID = RM 对象的类型编号**（`RM_ALLOC` 的 `hClass` 字段），32 位整数，是 ABI。
全量注册表在 ogkm `resource_list.h`（620 版 228 条 RS_ENTRY）。下表是 T4 上一个 CUDA 程序实际用到的（S5 抓包）：

| 类别 | class ID | 名字 | 干什么 |
|---|---|---|---|
| 身份/骨架 | 0x0041 | NV01_ROOT_CLIENT | client，身份根 |
| | 0x0080 | NV01_DEVICE_0 | 一张 GPU |
| | 0x2080 | NV20_SUBDEVICE_0 | 子设备，查询/操作主体 |
| | 0x2081 | NV2081_BINAPI | 二进制 API |
| 内存 | 0x003e | NV01_MEMORY_SYSTEM | 系统内存对象 |
| | 0x0040 | NV01_MEMORY_LOCAL_USER | **显存**（CUDA 走这条） |
| | 0x0071 | NV01_MEMORY_SYSTEM_OS_DESCRIPTOR | 按 CPU 地址注册的内存（S8） |
| | 0x50a0 | NV50_MEMORY_VIRTUAL | GPU VA 预留 |
| 地址空间 | 0x90f1 | FERMI_VASPACE_A | GPU 虚拟地址空间 |
| 提交/引擎 | 0xc46f | TURING_CHANNEL_GPFIFO_A | GPFIFO channel（提交环，S11） |
| | 0xa06c | KEPLER_CHANNEL_GROUP_A | TSG，channel 分组 |
| | 0x9067 | FERMI_CONTEXT_SHARE_A | ctxshare |
| | 0xc5c0 | TURING_COMPUTE_A | 计算引擎 |
| | 0xc5b5 | TURING_DMA_COPY_A | 复制引擎 CE |
| 寄存器 | 0xc461 | TURING_USERMODE_A | doorbell 页（真实 GPU 寄存器，S11） |
| 事件 | 0x0079 | NV01_EVENT_OS_EVENT | 完成通知（S10） |
| 其他 | 0xcb33 | NV_CONFIDENTIAL_COMPUTE | 机密计算 |
| | 0x503c | NV50_THIRD_PARTY_P2P | 第三方 P2P |

**命名规律**：`架构代 _ 功能 _ 变体`，如 `TURING_CHANNEL_GPFIFO_A`。
架构代：FERMI/KEPLER/MAXWELL/PASCAL/VOLTA/TURING/AMPERE/HOPPER/BLACKWELL。
**同一功能在不同架构是不同 class ID**（T4 的 channel 是 0xc46f，Ampere 是 0xc56f），
但它们**共享同一个参数结构体**——所以一次结构体改动会波及整个家族（S6 实测 595→615 有 12 处全 +8）。