# S3｜闭源 UMD 和开源 KMD 之间唯一的契约是什么？

> **Part I — 下降到用户态** · 约 2h · Tier 1 实验（裸机，已验证可跑）
> 承接 S2 残留问题：*参数块里的指针、handle、fd 是什么？为什么恰好是不能过界的三件？*
> **本讲自包含**：所需事实与代码全部写在这里。出处以 `文件:行` 标注。
> **没有 GPU 驱动背景？** 本讲起术语密集（escape/RM/hClass/NVOC）。先读 [`reference/gpu-driver-primer.md`](../../reference/gpu-driver-primer.md)（10 分钟，用文件系统/ioctl 锚定心智模型）再进来。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S2 确定了 `libcuda.so` 是那 537 个 ioctl 的发出者。现在看这份契约本身。

三个具体的困惑：

1. **ioctl 号够用吗？** S1 解码出 `nr=0x2a` 是 `RM_CONTROL`。但 `nvidia-drm` **也**用 `0x4f`，modeset 用 type `'m'` 把**所有**子命令塞进**一个** ioctl 号。那 `nr` 到底能不能唯一标识一个操作？
2. **`ioctl()` 返回 0 就是成功吗？** 一个 CUDA 程序跑完，`strace` 显示所有 ioctl 都 `= 0`。但程序真的每步都成功了吗？
3. **参数块里为什么有指针、handle、fd？** `NVOS64_PARAMETERS` 里有 `pAllocParms`（一个用户态指针）、`hRoot`/`hObjectNew`（handle）、`NVOS02` 里还内嵌一个 fd。这三样东西有什么共同点？

本讲用**真读参数块字节**回答，而不是靠文档转述。

---

## 2. 第一性原理

### 2.1 契约为什么只能是 ioctl ABI

闭源 UMD 与开源 KMD 由**同一厂商同版本发布**（S2 §2.2），但它们是两个独立编译的二进制。两个独立二进制之间要协作，必须有一份**双方都实现的接口约定**。

候选只有三种：
- 共享内存结构 → 仍需一个"通知对方"的机制 → 回到 syscall
- 函数调用 → 跨用户态/内核态不可能
- **syscall** → 唯一通道，而 GPU 无专用 syscall（S2 §2.1）→ 只剩字符设备 `ioctl`

所以契约 = **ioctl 号 + 参数块布局**。没有别的可能。

**推论：这份契约的"形状"主要在参数块里，不在 ioctl 号里。** ioctl 号只选了一个"入口"，入口后面的结构才承载语义。这解释了为什么本项目 guest driver 刻意"不理解 RM 调用"却仍必须知道**参数块大小**（S6）。

### 2.2 为什么 nr 不足以标识操作

Linux ioctl 号是 32 位，四个字段：

```
 bits 31-30   29-16        15-8         7-0
 ┌────────┬──────────────┬────────────┬──────────┐
 │  dir   │    size      │   type     │    nr    │
 └────────┴──────────────┴────────────┴──────────┘
```

`nr` 只有 **8 位 = 256 个值**。而一个驱动栈要表达的操作远超 256 个。

于是厂商必然**复用**：
- NVIDIA 用 **type** 区分命名空间：`'F'`(0x46) 是前端+RM，`'m'`(0x6d) 是 modeset，`'d'` 是 DRM
- modeset 更进一步：**所有 NVKMS 子命令多路复用在同一个 ioctl 号里**，靠参数块里的子命令号区分（`device/src/nvidia/ioctl.rs:437-447`）
- `nvidia-drm` 复用 `0x4f` 作为 `DMABUF_SUPPORTED`（`device/src/nvidia/ioctl.rs:525-531`）—— 与 `NV_ESC_RM_UNMAP_MEMORY` 的 `0x4f` **同号不同 type**

**推论：任何按 ioctl 号分发的代码必须同时看 type，不能只看 nr。**

而 NVIDIA 自己在**一个 type 内**又塞了两套命名空间（`gen/src/ioctl.rs:5-16`）：

| 命名空间 | 范围 | 来源头文件 | 用途 |
|---|---|---|---|
| 前端 escape | **≥200**（`NV_IOCTL_BASE + offset`） | `nv-ioctl-numbers.h` | 节点级操作（枚举 GPU、注册 fd、版本协商） |
| RM escape | **≤0x5F**(95) | `nv_escape.h` | Resource Manager 操作 |

**靠范围不撞**：200 > 95。这是个"约定式"而非"机制式"的隔离 —— 没有任何东西阻止未来某个 RM escape 超过 200，只是目前不会。

### 2.3 为什么 ioctl 返回值不足以判断成功

这是**双层结果**问题。

`ioctl` 的返回值表达的是**"内核有没有处理这个请求"**。
RM 的 `status` 字段表达的是**"RM 执行这个命令的结果"**。

两者独立。RM 完全可能"正常处理了一个请求，然后告诉你它拒绝了"。

`device/src/nvidia/mod.rs:20-25` 专门警告：

> "`status` is the one that matters and the one that is easy to miss: it is written by RM on the way out and is **independent of the ioctl return value**."

位置：`NVOS54`(CONTROL) 的 **offset 28**，`NVOS64`(ALLOC) 的 **offset 40**。

**推论：代理必须从参数块的 status 字读结果，而不是从 ioctl 返回值读。** 本项目 backend 拒绝一个注册时，正是把 `NV_ERR_NOT_SUPPORTED`(0x56) 写进 status 字段、当正常应答发回，**而不是返回 errno**（`device/src/nvidia/osdesc.rs:24-29`：errno 会让 NVIDIA 用户态重试或挂死，status 是它本来就会读的答案）。

**本讲实验会抓到一个真实的 `ret=0 但 status=0x56` 实例。**

### 2.4 指针、handle、fd 的共同点

看这三个字段：

| 字段 | 出现在 | 它命名的是什么 |
|---|---|---|
| `pAllocParms` | NVOS64 offset 16 | **调用进程地址空间**里的一块内存 |
| `hRoot`/`hObjectNew` | NVOS64 offset 0/8 | **某个 open file 上下文**里的一个 RM 对象 |
| 内嵌 fd | NVOS02 offset 48 | **调用进程 fd 表**里的一个文件 |

共同点：**三者都是"进程本地命名"**。它们的意义完全依赖于"在哪个进程/哪个 open file 里解释"。

推论：**换一个进程解释，它们就指向别的东西 —— 而且往往不报错。**

- 指针 → backend 进程里那个地址的内存（可能是 backend 自己的数据）
- fd → backend 进程 fd 表里那个号码的文件（可能是个无关文件）
- handle → 另一个 open file 的对象命名空间（可能不存在，或指向别的对象）

这就是 S1 说的"三件不能原样过界的事"的**第一性原理根据**：不是 NVIDIA 的特殊设计，而是**任何进程本地命名跨进程都会失效**。S7 会逐条看本项目怎么翻译。

---

## 3. 代码印证

### 3.1 三个核心 escape 与它们的参数结构

三个核心 escape：

| escape | nr | 参数结构 | size | 作用 |
|---|---|---|---|---|
| `NV_ESC_RM_ALLOC` | `0x2B` | `NVOS64_PARAMETERS`（也接受 NVOS21） | **48**（NVOS21 是 32） | 创建对象 |
| `NV_ESC_RM_CONTROL` | `0x2A` | `NVOS54_PARAMETERS` | **32** | 对已有对象下命令 |
| `NV_ESC_RM_FREE` | `0x29` | `NVOS00` | **16** | 释放对象（连带子树） |

对照 `driver/virtio_gpu_nv.c:366-374`：

```c
struct NVOS54_PARAMETERS {
  __le32 hClient;      //  0
  __le32 hObject;      //  4
  __le32 cmd;          //  8
  __le32 flags;        // 12
  __le64 params;       // 16  ← 用户态指针
  __le32 paramsSize;   // 24
  __le32 status;       // 28  ← RM 写，独立于 ioctl 返回值
} __packed;            // = 32
```

**S1 实验测到 `nr=0x2a` 的 `size=0x20`=32，逐字节吻合。**

`NVOS64_PARAMETERS` 的完整布局（`driver/virtio_gpu_nv.c:376-395`）——**注意 `paramsSize` 在 32，不是 24**：

```c
struct NVOS64_PARAMETERS {
  __le32 hRoot;             //  0
  __le32 hObjectParent;     //  4
  __le32 hObjectNew;        //  8
  __le32 hClass;            // 12
  __le64 pAllocParms;       // 16  ← 用户态指针
  __le64 pRightsRequested;  // 24  ← 通常 NULL。**易被误读成 paramsSize**
  __le32 paramsSize;        // 32
  __le32 flags;             // 36
  __le32 status;            // 40  ← RM 写，独立于 ioctl 返回值
  __le32 reserved;          // 44  ← 尾部填充，**是 ABI 的一部分**
} __packed;                 // = 48
```

`reserved` 那 4 字节有一段 war story（`:386-393`）：

> "NVIDIA's NVOS64_PARAMETERS is naturally aligned, and its NvP64 members give the struct 8-byte alignment, so the compiler rounds 44 up to 48. **`__packed` here removed that, and the guest sent 44-byte RM_ALLOCs to a host driver expecting 48** — confirmed against a capture of **463 calls on 615.71.09, every one of them 48 bytes**."

→ **结构体尾部填充是 ABI，不是编译器产物。** S6 主线。

> **方法论插曲（本课程真实踩过的坑）**：本讲的 sniffer 初版把 `paramsSize` 读在 offset **24**，
> 那其实是 `pRightsRequested`（恒为 NULL）。于是"paramsSize==0"的计数**看似成立却是假象**。
> 对照 `driver/virtio_gpu_nv.c:376-395` 与 `device/src/nvidia/tests.rs:1016-1022`
> （`A_PARAMS_SIZE = 32`）修正后重跑，**120 次这个结论依然成立**，但这次是按正确偏移验证的。
>
> 教训：**解码 ABI 必须对着结构体定义逐字段核偏移，不能靠猜。**
> 这正是本项目为什么用 `offsetof`/`sizeof` 编译探针生成表，而不是手抄（S4 §2.3、S6）。

### 3.2 四个 handle 字段

四个 handle 字段：

| 字段 | 含义 |
|---|---|
| `hClient` | 谁在操作。**client 是权限与生命周期的根**，通常一个进程一个 |
| `hParent` | 新对象挂在谁下面 → **对象构成一棵树** |
| `hObject` | 新对象自己的 handle，**由调用者选定，不是内核分配**（**client 根例外：RM 赋值**，见 S5 walkthrough 真机实证） |
| `hClass` | 新对象的类型 |

`ARCHITECTURE.md:80-84`：

> "**Handles.** NVIDIA handles belong to one open file. When a compositor uses a client's buffer, the handle is translated to the file that owns it."

**本讲实验会看到调用者自选的 handle 长什么样**（提示：不是 1、2、3 这种递增数）。

### 3.3 两套命名空间的完整表

前端（`gen/src/ioctl.rs:26-38`）：`CARD_INFO` 200 / `REGISTER_FD` 201 / `ALLOC_OS_EVENT` 206 / `CHECK_VERSION_STR` **210** / `IOCTL_XFER_CMD` 211 / `SYS_PARAMS` 214 / `NUMA_INFO` 215 / `EXPORT_TO_DMABUF_FD` 217 …

RM（`gen/src/ioctl.rs:44-66`）：`ALLOC_MEMORY` 0x27（NVOS02，**内嵌 fd 在 offset 48**）/ `FREE` 0x29 / `CONTROL` 0x2A / `ALLOC` 0x2B / `DUP_OBJECT` 0x34 / `VID_HEAP_CONTROL` 0x4A（NVOS32，Vulkan/GL 取显存走这条）/ `MAP_MEMORY` 0x4E（NVOS33）/ `EXPORT_OBJECT_TO_FD` 0x5C / `IMPORT_OBJECT_FROM_FD` 0x5D …

**S1 实验的分布正好落在这两张表上**：`0xc8`=200 CARD_INFO、`0xc9`=201 REGISTER_FD、`0xce`=206 ALLOC_OS_EVENT、`0xd6`=214 SYS_PARAMS、`0xd7`=215 NUMA_INFO；`0x27`/`0x29`/`0x2a`/`0x2b`/`0x4e` 是 RM。

---

## 4. 实验（Tier 1，裸机，已验证）

`strace` 只告诉你"发了 ioctl"，不告诉你参数块里装了什么。本讲用一个**自包含的 LD_PRELOAD 拦截器**真读字节。

工具：[`labs/common/nv-ioctl-sniff.c`](../../labs/common/nv-ioctl-sniff.c)（不依赖外部 sniffer 仓库，只需 libc）
脚本：[`labs/baremetal/s03-abi-contract/run.sh`](../../labs/baremetal/s03-abi-contract/run.sh)
判读：[`lab/expected.md`](lab/expected.md)

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

### 4.1 实测结果（2026-11-26，Tesla T4 / 595.99.02 / CUDA 13.2）

**① type 过滤：537 条 ioctl 里 445 条是 RM 的（type='F'）**

```
总 ioctl:  537
type='F':  445
非 'F'（全部 type=0）:
     26  _IOC(_IOC_NONE, 0, 0x49, 0)
     26  _IOC(_IOC_NONE, 0, 0x21, 0)
     20  _IOC(_IOC_NONE, 0, 0x1b, 0)
      9  _IOC(_IOC_NONE, 0, 0x17, 0)
      2  _IOC(_IOC_NONE, 0, 0x25, 0)
      1  _IOC(_IOC_NONE, 0, 0x4b, 0)
```

→ **印证 §2.2：必须看 type。** 只看 nr 会把 84 条 **UVM ioctl** 误当 RM 的 —— 它们也是 NVIDIA 的，但属于 `/dev/nvidia-uvm` 的命名空间（type=0 是 UVM 的刻意编码，见 S13）。注意 `nr=0x49` 在这里 type=0（`UVM_CREATE_EXTERNAL_RANGE`），而 DRM 用 type `'d'` 时也有 `0x49` —— **同号不同 type，不同操作**。

> ⚠️ **自我纠错（2026-11-27）**：初版称这 84 条为"无关 ioctl（非 NVIDIA）"——错了，它们是 UVM 的。fd 生命周期追踪与逐号解码证据见 S1 §4.5。

**② `ret=0` 但 `status≠0` 的真实实例**

```
[161] fd=8 cmd=0xc020462a dir=3 type=0x46('F') nr=0x2a size=32 ret=0
    bytes: f1 58 d4 c1 03 00 00 5c 2a 18 80 20 00 00 00 00
           00 89 fc 0c fd 7f 00 00 70 00 00 00 56 00 00 00
    NVOS54 RM_CONTROL: hClient=0xc1d458f1 hObject=0x5c000003
                       cmd=0x2080182a flags=0x0 params=0x7ffd0cfc8900
                       paramsSize=112 **status=0x00000056**
    !! ioctl 返回 0 但 RM status=0x56 —— **两者独立**
```

**`0x56` = `NV_ERR_NOT_SUPPORTED`** —— 正是 `device/src/nvidia/osdesc.rs:34` 定义的那个常量。

逐字节核对：最后 4 字节 `56 00 00 00` 在 **offset 28**，与 `NVOS54.status` 的位置完全一致。

→ **印证 §2.3：ioctl 说成功，RM 说不支持。** 若代理只看返回值，会把这个拒绝当成功转发。

**③ handle 由调用者选定，且 client→device→subdevice 树肉眼可见**

```
NVOS64 RM_ALLOC: hRoot=0x00000000 hParent=0x00000000
                 hObjectNew=0xc1d45902 **hClass=0x0041** pAllocParms=0x0 paramsSize=0 status=0x0
NVOS64 RM_ALLOC: hRoot=0x00000000 hParent=0x00000000
                 hObjectNew=0xc1d45903 **hClass=0x0041** pAllocParms=0x0 paramsSize=0 status=0x0
NVOS64 RM_ALLOC: hRoot=0xc1d45903 hParent=0xc1d45903
                 hObjectNew=0x5c000001 **hClass=0xcb33** pAllocParms=0x7ffd198439a8 paramsSize=0 status=0x0
NVOS64 RM_ALLOC: hRoot=0xc1d45903 hParent=0xc1d45903
                 hObjectNew=0x5c000002 **hClass=0x0080** pAllocParms=0x7ffd19841cc0 paramsSize=0 status=0x0
NVOS64 RM_ALLOC: hRoot=0xc1d45903 hParent=0x5c000002
                 hObjectNew=0x5c000003 **hClass=0x2080** pAllocParms=0x7ffd19841c9c paramsSize=0 status=0x0
```

把 class 号翻成名字（`gen/src/rmallow/v595_71_05.rs`），树就出来了：

```
0xc1d45903  hClass=0x0041  NV01_ROOT_CLIENT      ← client（权限与生命周期的根）
├── 0x5c000001  hClass=0xcb33                    ← 架构特定类
├── 0x5c000002  hClass=0x0080  NV01_DEVICE_0     ← device
│   └── 0x5c000003  hClass=0x2080  NV20_SUBDEVICE_0  ← subdevice
```

四个观察：
- `hObjectNew=0xc1d45902/0xc1d45903` —— **不是递增小整数，是调用者挑的数**（印证 §2.4）。而子对象用 `0x5c000001/2/3` 这种**调用者自定义的规整序列**，两种风格共存，进一步说明 handle 由调用者决定。
- `hClass=0x0041` = **`NV01_ROOT_CLIENT`**，属于 `ROOT_CLASSES = [0x0, 0x1, 0x41]`（`device/src/nvidia/mod.rs:31-32`）→ **这两次是在建 client，不是建普通对象**（→ S5）
- `hParent` 逐层指向上一层 → **对象树肉眼可见**，且正是 **client → device → subdevice** 经典三层（S5 展开）
- **与 ② 完全自洽**：那个 `status=0x56` 的失败发生在 `hObject=0x5c000003`，即 **subdevice**；`cmd=0x2080182a` 的前缀 `0x2080` 正是 subdevice 的 class ID → **命令号里编码着 class ID**（S6 的核心论断，这里提前看到了实证）

**④ `paramsSize==0` 但 `pAllocParms!=NULL`：120 次**

```
grep -c "需按 hClass 查 size" sniff.log  →  120
```

→ **印证 S6 的核心问题**：UMD 大量不填 size，RM 按 `hClass` 自己知道。guest driver 必须自己查表才能知道拷多少字节。

**⑤ hClass 分布（一个"空"程序建了什么）**

```
     26  hClass=0x003e   NV01_MEMORY_SYSTEM
     20  hClass=0xc5b5
     20  hClass=0xc46f
     15  hClass=0x0040   NV01_MEMORY_LOCAL_USER
      8  hClass=0xc5c0
      8  hClass=0x0079   NV01_EVENT_OS_EVENT
      4  hClass=0xa06c
      4  hClass=0x90f1
      2  hClass=0xc461
      2  hClass=0x90e6
      ...
```

→ S1 残留问题"为什么空程序要建 126 个对象"有了具体答案：**大量内存对象（0x3e/0x40）+ 事件对象（0x79）+ 架构特定类**。S5/S6 展开。

**⑥ 参数块内嵌 fd**

```
NV_ESC_REGISTER_FD: **ctl_fd=8** (offset 0)
```

→ **印证 §2.4：fd 是进程本地命名。** 这个 `8` 在 backend 进程里指向完全不同的文件。S7 讲翻译。

### 4.2 判读要点

- 445 / 537 这个比值**依赖 CUDA 版本与程序行为**，不是常数；**不变的是"必须按 type 过滤"**
- `status=0x56` 这个具体实例**可能因驱动版本而变**（某些 release 支持该命令则 status=0）；**不变的是"ret 与 status 可以不一致"**
- handle 的具体数值每次运行都不同（调用者随机选）；**不变的是"不是内核递增分配"**

---

## 5. 残留问题

现在契约的形状清楚了：

- ioctl 号 = dir + size + **type** + nr，type 决定命名空间
- 参数块承载真正语义，含 **status**（独立于返回值）
- 参数块里有三类**进程本地命名**：指针、handle、fd

S1 说这三样"不能原样过界"，本讲给出了第一性原理根据（进程本地命名跨进程失效）。

但还有一个更基础的问题没答：

> **`hClass=0x0041` 建的是 "client"，`0x003e` 建的是 "memory"，`0xcb33` 建的是别的东西。**
> **RM 为什么要用"对象 + class + handle 树"这套模型，而不是简单地"分配一块显存"？**
>
> 而且：`open-gpu-kernel-modules` 号称开源，那这套对象模型的**实现**在开源部分里吗？
> S3 看到 `hClass` 是个 ABI 常量，但**谁在解释它**？

→ **S4｜开源驱动里到底开源了什么？**

---

## 附：本讲的第一性原理链条

```
两个独立编译的二进制要协作 → 必须有双方都实现的接口约定
  → 跨用户态/内核态唯一通道是 syscall
  → GPU 无专用 syscall → 只剩字符设备 ioctl
      → 契约 = ioctl 号 + 参数块布局
      → 语义主要在参数块里，不在号里

nr 只有 8 位 = 256 值，操作数远超
  → 必然复用 → 用 type 分命名空间
  → NVIDIA 在一个 type 内又塞两套（前端≥200 / RM≤0x5F），靠范围不撞
      → 分发必须同时看 type

ioctl 返回值 = "内核处理了请求吗"
RM status   = "RM 执行结果如何"
  → 两者独立（实测 ret=0 / status=0x56）
      → 代理必须读 status，不能读返回值
      → backend 拒绝时写 status 而非 errno（避免 UMD 重试/挂死）

指针 / handle / fd 都是"进程本地命名"
  → 换进程解释即失效，且往往不报错
      → 这就是"三件不能原样过界的事"的根据（S7）
```