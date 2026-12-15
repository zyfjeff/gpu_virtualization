# S5｜RM 为什么是"对象管理器"而不是"设备驱动"？

> **Part II — 开源驱动与 RM 对象模型** · 约 2h · Tier 1 实验（裸机，已验证可跑）
> 承接 S4 残留问题：*RM 为什么用"对象 + class + handle 树"？client 到底是不是对象？*
> **本讲自包含**：所需事实与代码全部写在这里。出处以 `文件:行` 标注（ogkm = `NVIDIA/open-gpu-kernel-modules`）。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S3 的实验抓到了这棵树：

```
0xc1d4592f  hClass=0x0041  NV01_ROOT_CLIENT
├── 0x5c000001  hClass=0xcb33
├── 0x5c000002  hClass=0x0080  NV01_DEVICE_0
│   └── 0x5c000003  hClass=0x2080  NV20_SUBDEVICE_0
│       └── 0x5c000004  hClass=0x2081  NV2081_BINAPI
```

S1 的残留问题是"为什么一个什么都不做的 CUDA 程序要建 126 个对象"。现在问题更尖锐：

> **分配一块显存，为什么不是"给我一个指针"，而是要先建 client、再建 device、再建 subdevice，最后才建 memory？**

这看起来是巨大的仪式开销。一个 `cudaMalloc` 背后是四级 `RM_ALLOC`。为什么？

还有一个 S4 留下的具体疑问：`ROOT_CLASSES = [0x0, 0x1, 0x41]` 被注释为"建 client 而不是对象"。但 `resource_list.h` 里 `NV01_ROOT_CLIENT` 明明是一条 `RS_ENTRY`，Internal Class 是 `RmClientResource`。

> **client 到底是不是对象？**

---

## 2. 第一性原理

### 2.1 "给个指针"为什么不够

假设 RM 就是个普通设备驱动，`cudaMalloc` 直接返回一个指针。会缺什么？

| 需求 | 裸指针能满足吗 | 为什么 |
|---|---|---|
| **命名** | ✗ | 指针是地址，不是名字。地址会因映射变化而变；名字要稳定 |
| **跨进程引用** | ✗ | 指针在别的进程无意义（S3 §2.4）。需要一个**与地址无关**的标识 |
| **权限** | ✗ | 指针不携带"谁能用它"。需要把资源挂到一个**身份**下 |
| **生命周期级联** | ✗ | 进程退出/设备拔出时，要能**一次清理一整批**相关资源 |
| **共享与撤销** | ✗ | compositor 要用 client 的 buffer，需要"复制一个引用"而非"复制内存" |

**推论：需要一个"对象"抽象** —— 有稳定名字（handle）、有类型（class）、有归属（parent）、有身份根（client）。

这不是 NVIDIA 的品味，是**任何需要跨进程共享、按身份授权、级联清理的资源管理器**的必然形态。

### 2.2 为什么是"树"，而不是平表

四个 handle 字段各自解决一件事：

| 字段 | 解决什么 |
|---|---|
| `hClient` | **身份与权限的根**。RM 的权限模型问的是"这个 client 能不能做这件事" |
| `hParent` | **归属与级联**。free 父对象连带 free 整棵子树 |
| `hObject` | **稳定名字**。由**调用者选定**，与地址无关 |
| `hClass` | **类型**。决定参数布局、权限规则、RM 内部走哪条路径 |

树结构的关键收益是**级联清理**：`NV_ESC_RM_FREE`(0x29) 释放一个对象时连带子树。进程崩溃时，只要 free 掉 client，它名下所有 device/subdevice/channel/memory 全部回收。

**平表做不到这件事** —— 你得自己维护"谁属于谁"，等于重新实现一棵树。

### 2.3 handle 为什么由调用者选定，且只在 open file 内有意义

**handle 是调用者自己挑的数字，且只在某一个 open file 的上下文里有意义。**

`ARCHITECTURE.md:80-84`：

> "**Handles.** NVIDIA handles belong to one open file. When a compositor uses a client's buffer, the handle is translated to the file that owns it."

为什么这样设计？因为**命名空间必须隔离**。两个进程都挑 `0x1000` 当 handle，互不冲突 —— 各自在自己的 open file 上下文里解释。

**推论（对虚拟化致命）**：handle 跨 open file 就失效。compositor 拿到 client 的 buffer handle，必须**翻译成自己文件下的等价 handle**。这就是 `NV_ESC_RM_DUP_OBJECT`(0x34) 存在的理由，也是本项目必须做 handle 翻译的理由（→ S7）。

S3 实验里两种 handle 风格共存正是证据：
- `0xc1d4592e/0xc1d4592f` —— 看似随机（client 根）
- `0x5c000001/2/3/4` —— 规整递增（子对象）

> ⚠️ **修正（2026-11-28，rm_hello 真机实证）**：初版说"都是调用者挑的，RM 不分配"——**对 client 根不成立**。
> 手写程序传 `hObjectNew=0x1000` 建 client，RM 返回 `0xc1d02cdc`：**client handle 由 RM 赋值，必须读回**；
> 普通对象（device/subdevice/memory）的调用者 handle 原样保留。
> 所以 `0xc1d0xxxx` 系列是 RM 分配器的输出，`0x5c00000x` 系列才是调用者风格。
> 完整例子与八个调试坑见 [walkthrough.md](walkthrough.md)。

### 2.4 client 的双重身份：是对象，也不是

这件事可以拆得很清楚：

| | `RsClient` | `RmClientResource` |
|---|---|---|
| 是什么 | **容器**：拥有一个 handle 命名空间、携带身份（uid / `privLevel`）、是一棵树的根 | **对象**：一个 `RsResource`，有 handle、有 class、能被 `RM_FREE`、能挂子节点 |
| 有 class ID 吗 | **没有**。它不在 `resource_list.h` 里 | **有**，就是 `NV01_ROOT*` 那三个 |
| 谁造它 | `serverAllocClient` | 同一次调用里一起造出来 |

所以 `RM_ALLOC{hClass=0x41}` 干的是**一次造两样**：一个新的 `RsClient` 容器，加上一个代表它的根资源。

**判据在 ogkm 源码里**【已核实，580.126.20】（`rs_server.c:728-731`）：

```c
NvBool bClientAlloc = (pParams->externalClassId == NV01_ROOT ||
                       pParams->externalClassId == NV01_ROOT_CLIENT ||
                       pParams->externalClassId == NV01_ROOT_NON_PRIV);
```

**这就是为什么它必须走一条和普通对象分配完全不同的路径。**

本项目对应实现：`device/src/nvidia/mod.rs:31-32`

```rust
/// RM_ALLOC classes that make a client rather than an object in one.
const ROOT_CLASSES: [u32; 3] = [0x0, 0x1, 0x41];
```

**S4 实验的物证**：ogkm `resource_list.h` 前 3 条 `RS_ENTRY` 的 Internal Class **全是 `RmClientResource`** —— 与这张表完全对应。

---

## 3. 代码印证

### 3.1 最短分配链：四级 RM_ALLOC

**目标是 2 MiB 显存，escape 号全程 `0x2b`，变的只有 `hClass` 和 `hObjectParent`**：

```
open("/dev/nvidiactl")  → fd_ctl        ← 身份从这里来（uid / cap_effective）
open("/dev/nvidia0")    → fd_gpu

① hClass=0x41   NV01_ROOT_CLIENT        hParent=0          → hClient
② hClass=0x80   NV01_DEVICE_0           hParent=hClient    → hDevice
③ hClass=0x2080 NV20_SUBDEVICE_0        hParent=hDevice    → hSubdevice
④ hClass=0x40   NV01_MEMORY_LOCAL_USER  hParent=hSubdevice → hMemory   ★ 那 2 MiB
```

四次 ioctl 的外壳**是同一个** `NVOS64_PARAMETERS`（48 字节）。

### 3.2 仓库里有一条真实 T4 抓包 —— 与本机同款卡

`device/src/nvidia/tests.rs:998-1008`：

> "The chain below is the shortest one a **Tesla T4** was observed using before its first successful `NV_ESC_RM_MAP_MEMORY`, taken from a captured trace:
>
> ```
> NV01_ROOT_CLIENT (0x41)   -> hClient
> NV01_DEVICE_0    (0x80)   -> hDevice
> NV20_SUBDEVICE_0 (0x2080) -> hSubdevice
> TURING_USERMODE_A(0xc461) -> hMemory, mapped at 64 KiB
> ```
>
> **TURING_USERMODE_A is the usermode doorbell aperture, so this maps real GPU registers, not system memory.**"

**本讲实验会验证：本机（也是 T4）活体抓到的链与这条记录一致。** 这是课程里少见的"文档记录 vs 活体复现"直接对照机会。

注意第 ④ 级是 `0xc461`（doorbell 孔径）而非显存 —— 因为这条链的目的是**第一次成功 MAP_MEMORY**，映射的是 GPU 寄存器。→ S11 讲 doorbell。

### 3.3 代表性 class 与它们的 params size

代表性 class 一览（取自 `gen/src/rmallow/v615_71_09.rs`）：

| class ID | 符号名 | params | 说明 |
|---|---|---|---|
| `0x0041` | `NV01_ROOT_CLIENT` | — | client 根 |
| `0x0080` | `NV01_DEVICE_0` | 56, 可选 | **一张 GPU 设备** |
| `0x2080` | `NV20_SUBDEVICE_0` | 4, 可选 | **子设备**，硬件查询主体 |
| `0x2081` | `NV2081_BINAPI` | 4, 可选 | 二进制 API |
| `0x003e` | `NV01_MEMORY_SYSTEM` | 128, 必需 | 系统内存对象 |
| `0x0040` | `NV01_MEMORY_LOCAL_USER` | 128, 必需 | **显存**，CUDA 走这条 |
| `0x0071` | `NV01_MEMORY_SYSTEM_OS_DESCRIPTOR` | 40, 必需 | **按 CPU 地址命名的系统内存**（osdesc → S8） |
| `0x90f1` | `FERMI_VASPACE_A` | 56, 必需 | **GPU 虚拟地址空间** |
| `0x9067` | `FERMI_CONTEXT_SHARE_A` | 12, 必需 | **ctxshare** |
| `0x906f` | `GF100_CHANNEL_GPFIFO` | 376, 必需 | **GPFIFO channel**（→ S11） |
| `0xa06c` | `KEPLER_CHANNEL_GROUP_A` | 28, 必需 | **TSG**，channel 分组调度 |
| `0xc0b5` | `PASCAL_DMA_COPY_A` | 8, 可选 | **复制引擎 CE** |
| `0xc361` | `VOLTA_USERMODE_A` | 0, 可选 | **usermode/doorbell 页** |
| `0x00e0` | `NV_MEMORY_EXPORT` | 244, 必需 | dma-buf 导出（→ S9） |

**S3 实验的 hClass 分布正好落在这张表上**：`0x003e` 26 次、`0x0040` 15 次、`0x0079` 8 次、`0xa06c` 4 次、`0x90f1` 4 次、`0xc461` 2 次。

→ **"空程序建 126 个对象"的答案**：它要建 client/device/subdevice/binapi 骨架，再建大量内存对象、事件对象、VA 空间、channel 组、doorbell 页。**这些是 CUDA context 的必需基础设施，不是浪费。**

### 3.4 生命周期：本项目怎么跟着这棵树走

`driver/virtio_gpu_nv.c:2569 nvgpu_pin_release`：

```c
/* Release a registration this file made, by the handle RM gave it. */
list_for_each_entry_safe(pin, tmp, &nfd->pins, link) {
  if (pin->hclient == hclient && pin->hmemory == hmemory) { ... }
}
```

**pin 以 `(hclient, hmemory)` 为键**，注释（`:727-733`）：

> "Keyed by what RM called the object, because that is all a later free names it by."

`NV_ESC_RM_FREE` 的处理（`:2861-2873`）：

```c
/* Whatever RM makes of it, the object is not ours to hold pages for any longer.
 * NVOS00: hRoot at 0, hObjectOld at 8. */
long rc = nvgpu_ioctl_simple(...);
nvgpu_pin_release(nfd, free_params[0], free_params[2]);
```

**即使 RM 拒绝了这个 free，guest 也照样 unpin。** 因为对象树的生命周期由 RM 说了算，guest 只是跟随。

backend 侧对称：`device/src/nvidia/osdesc.rs:309 release_registrations`，且 `client == object` 时释放整个 client 名下全部。

---

## 4. 实验（Tier 1，裸机，已验证）

> **完整端到端例子**：[walkthrough.md](walkthrough.md) + [`rm_hello.c`](../../labs/baremetal/s05-object-tree/rm_hello.c) ——
> 不用 CUDA，亲手 open→client→device→subdevice→显存→map→CPU 写读→级联 free，真机 PASS，含八个调试坑的完整复盘。

脚本：[`labs/baremetal/s05-object-tree/run.sh`](../../labs/baremetal/s05-object-tree/run.sh)
判读：[`lab/expected.md`](lab/expected.md)

复用 S3 的 sniffer，把 hClass 翻成名字并重建树。

```sh
cd labs/baremetal/s05-object-tree
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

### 4.1 实测结果（2026-11-26，Tesla T4 / 595.99.02）

**活体抓到的链**（修正 paramsSize 偏移后）：

```
hObjectNew=0xc1d4592e hClass=0x0041 hRoot=0x00000000 hParent=0x00000000
hObjectNew=0xc1d4592f hClass=0x0041 hRoot=0x00000000 hParent=0x00000000
hObjectNew=0x5c000001 hClass=0xcb33 hRoot=0xc1d4592f hParent=0xc1d4592f
hObjectNew=0x5c000002 hClass=0x0080 hRoot=0xc1d4592f hParent=0xc1d4592f
hObjectNew=0x5c000003 hClass=0x2080 hRoot=0xc1d4592f hParent=0x5c000002
hObjectNew=0x5c000004 hClass=0x2081 hRoot=0xc1d4592f hParent=0x5c000003
```

翻成名字（查 `gen/src/rmallow/` 表，156 条 lookup）：

```
0xc1d45956  NV01_ROOT_CLIENT (0x41)
├── 0x5c000001  NV_CONFIDENTIAL_COMPUTE (0xcb33)
├── 0x5c000002  NV01_DEVICE_0 (0x80)
│   ├── 0x5c000003  NV20_SUBDEVICE_0 (0x2080)
│   │   ├── 0x5c000004  NV2081_BINAPI (0x2081)
│   │   ├── 0x5c000005  TURING_USERMODE_A (0xc461)      ← doorbell 孔径
│   │   ├── 0x5c000006  GF100_SUBDEVICE_MASTER (0x90e6)
│   │   └── 0x5c000007  RM_USER_SHARED_DATA (0x00de)
│   └── 0x5c000008  FERMI_VASPACE_A (0x90f1)            ← GPU 虚拟地址空间
```

**与 `tests.rs:998-1008` 记录的 T4 抓包对照：四个 class 全部出现，各 2 次**

```
0x0041: 2      0x0080: 2      0x2080: 2      0xc461: 2
```

**各 2 次是因为本机有 2 张 T4，CUDA 两张都初始化。** 记录里那条链（`0x41 → 0x80 → 0x2080 → 0xc461`，终点是第一次成功 `MAP_MEMORY`）在本机**完整复现**。

> ⚠️ **复测修正（2026-11-28，3 张 T4 全可见）**：上面"各 2 次因为 2 张卡"的解释**对 0x41 不成立**。
> 实测计数：`0x0041: 2`，`0x0080/0x2080/0xc461: 3`。
> **client 是进程/context 的身份根，数量与 GPU 数无关**（2 卡时代 client 恰也是 2，纯属巧合）。
> 进一步实测：`CUDA_VISIBLE_DEVICES=0` 时 `cudaGetDeviceCount=1`，但 RM 层 device/subdevice/usermode
> **仍各建 3 套**——**可见性过滤发生在 runtime 层，UMD 在 RM 层仍枚举全部物理卡**。
> 不变性质：**per-GPU 对象数 = 物理卡数；client 数与卡数解耦**。

本机抓到的全部 20 个 class（实验 ② 输出）：

| class | 符号名 | 角色 |
|---|---|---|
| `0x0041` | `NV01_ROOT_CLIENT` | client 根 |
| `0x0080` | `NV01_DEVICE_0` | GPU 设备 |
| `0x2080` | `NV20_SUBDEVICE_0` | 子设备，硬件查询主体 |
| `0x2081` | `NV2081_BINAPI` | 二进制 API |
| `0xcb33` | `NV_CONFIDENTIAL_COMPUTE` | 机密计算 |
| `0xc461` | `TURING_USERMODE_A` | **usermode/doorbell 页**（→ S11） |
| `0x90e6` | `GF100_SUBDEVICE_MASTER` | 子设备 master |
| `0x00de` | `RM_USER_SHARED_DATA` | RM 共享数据 |
| `0x90f1` | `FERMI_VASPACE_A` | **GPU 虚拟地址空间** |
| `0x9067` | `FERMI_CONTEXT_SHARE_A` | ctxshare |
| `0xa06c` | `KEPLER_CHANNEL_GROUP_A` | **TSG**，channel 分组 |
| `0xc46f` | `TURING_CHANNEL_GPFIFO_A` | **GPFIFO channel**（→ S11） |
| `0xc5b5` | `TURING_DMA_COPY_A` | **复制引擎 CE** |
| `0xc5c0` | `TURING_COMPUTE_A` | **计算引擎** |
| `0x50a0` | `NV50_MEMORY_VIRTUAL` | GPU VA 预留 |
| `0x503c` | `NV50_THIRD_PARTY_P2P` | 第三方 P2P |
| `0x003e` | `NV01_MEMORY_SYSTEM` | 系统内存对象（26 次） |
| `0x0040` | `NV01_MEMORY_LOCAL_USER` | **显存**（15 次） |
| `0x0079` | `NV01_EVENT_OS_EVENT` | OS 事件（8 次） |
| `0x83de` | `GT200_DEBUGGER` | 调试器对象 |

**这就是"空程序建 126 个对象"的完整答案**：client/device/subdevice/binapi 骨架 + VA 空间 + ctxshare + TSG + GPFIFO channel + CE + 计算引擎 + doorbell 页 + 大量内存对象 + 事件对象。**全是 CUDA context 的必需基础设施。**

注意 `TURING_*` 前缀 —— **本机是 Turing，所以拿到的是 Turing 版 class**（`0xc46f` 而非 `0x906f` GF100_CHANNEL_GPFIFO）。这正是 S6 要讲的"class ID 与架构绑定"。

**`paramsSize` 分布**（修正偏移后）：

```
131  paramsSize=0     （其中 120 次 pAllocParms!=NULL → S6 的陷阱）
 42  paramsSize=16
 33  paramsSize=12
 32  paramsSize=4
 32  paramsSize=24
 10  paramsSize=1028
  9  paramsSize=40
```

### 4.2 判读要点

- **handle 具体数值每次运行都不同**（调用者随机选）；不变的是**层级关系与 class 序列**
- 第四级及之后的 class **依程序行为而变**；不变的是**前三级 client→device→subdevice**
- `0xcb33` 这类架构特定 class 的名字需查对应 release 的表；**不要跨版本硬套名字**

---

## 5. 残留问题

对象模型清楚了：树是为了命名、权限、级联清理；handle 由调用者选定且只在 open file 内有意义；client 一次造两样。

但 S3 还留了一个观察没解释：

> 那个 `status=0x56` 的失败，命令号是 **`0x2080182a`**。
> 前缀 `0x2080` 正好是 **subdevice 的 class ID**。
>
> **为什么命令号里要编码 class ID？**
> 而且 `hClass` 本身（`0x0080`、`0x2080`、`0x906f`…）为什么是**改不动**的常量？
> NVIDIA 每个 release 都在改结构体，为什么不顺手把这些号重新编一遍？

→ **S6｜class ID 为什么改不动？**

---

## 附：本讲的第一性原理链条

```
GPU 资源需要：命名 / 跨进程引用 / 权限 / 级联清理 / 共享撤销
  → 裸指针全不满足
  → 必须"对象"抽象：稳定名字(handle) + 类型(class) + 归属(parent) + 身份根(client)

级联清理要求"谁属于谁"可表达
  → 树，而非平表（平表得自己重新实现一棵树）
  → RM_FREE 连带子树；进程崩溃只需 free client

命名空间必须隔离（两进程都可挑 0x1000）
  → handle 只在 open file 内有意义
  → 跨文件必须翻译（DUP_OBJECT 0x34）→ S7

client 既是容器(RsClient，无 class)又是对象(RmClientResource，有 class)
  → RM_ALLOC{hClass=0x41} 一次造两样
  → 判据 rs_server.c:728-731；本项目 ROOT_CLASSES=[0x0,0x1,0x41]
  → 物证：resource_list.h 前 3 条 Internal Class 全是 RmClientResource
```