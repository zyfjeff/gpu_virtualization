# S03 源码走读

> **本文件自包含**：关键代码与表已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 两套 escape 命名空间共用一个字节

**`gen/src/ioctl.rs:5-16`** 原文注释：

```
1. Frontend escapes (nv-ioctl-numbers.h) — NV_IOCTL_BASE (200) + offset.
   Used for /dev/nvidiactl and /dev/nvidia# node-level operations.

2. RM escapes (nv_escape.h) — small numbers (0x27–0x5F).
   Used for Resource Manager operations, also dispatched via the same
   /dev/nvidia* ioctl path.

Both are encoded into the _IOC_NR field (bits 7:0) of the Linux ioctl
number. They never collide because frontend escapes are ≥200 and RM
escapes are ≤0x5F (95).
```

magic 是 **`'F'`（0x46）**（`gen/src/ioctl.rs:85-87`）。

**读什么**：**靠范围不撞是"约定式"而非"机制式"隔离** —— 没有任何东西阻止未来某个 RM escape 超过 200，只是目前不会。

---

## 2. 前端 escape 全表

**`gen/src/ioctl.rs:24-38`**：

```rust
const NV_IOCTL_BASE: u32 = 200;

pub const NV_ESC_CARD_INFO: u32            = NV_IOCTL_BASE + 0;  // 200 = 0xC8
pub const NV_ESC_REGISTER_FD: u32          = NV_IOCTL_BASE + 1;  // 201 = 0xC9
pub const NV_ESC_ALLOC_OS_EVENT: u32       = NV_IOCTL_BASE + 6;  // 206 = 0xCE
pub const NV_ESC_FREE_OS_EVENT: u32        = NV_IOCTL_BASE + 7;  // 207 = 0xCF
pub const NV_ESC_STATUS_CODE: u32          = NV_IOCTL_BASE + 9;  // 209 = 0xD1
pub const NV_ESC_CHECK_VERSION_STR: u32    = NV_IOCTL_BASE + 10; // 210 = 0xD2
pub const NV_ESC_IOCTL_XFER_CMD: u32       = NV_IOCTL_BASE + 11; // 211 = 0xD3
pub const NV_ESC_ATTACH_GPUS_TO_FD: u32    = NV_IOCTL_BASE + 12; // 212 = 0xD4
pub const NV_ESC_QUERY_DEVICE_INTR: u32    = NV_IOCTL_BASE + 13; // 213 = 0xD5
pub const NV_ESC_SYS_PARAMS: u32           = NV_IOCTL_BASE + 14; // 214 = 0xD6
pub const NV_ESC_NUMA_INFO: u32            = NV_IOCTL_BASE + 15; // 215 = 0xD7
pub const NV_ESC_EXPORT_TO_DMABUF_FD: u32  = NV_IOCTL_BASE + 17; // 217 = 0xD9
pub const NV_ESC_WAIT_OPEN_COMPLETE: u32   = NV_IOCTL_BASE + 18; // 218 = 0xDA
```

**`NV_ESC_REGISTER_FD`** 的参数 `nv_ioctl_register_fd_t.ctl_fd` 在 **offset 0**。
**`NV_ESC_CHECK_VERSION_STR`** 是版本协商 —— 本项目把它变成**发现 host 版本的手段**（S15/S16）。

---

## 3. RM escape 全表

**`gen/src/ioctl.rs:44-66`**：

```rust
pub const NV_ESC_RM_ALLOC_MEMORY: u32          = 0x27;  // NVOS02，内嵌 fd 在 offset 48
pub const NV_ESC_RM_ALLOC_OBJECT: u32          = 0x28;  // 老接口
pub const NV_ESC_RM_FREE: u32                  = 0x29;  // NVOS00
pub const NV_ESC_RM_CONTROL: u32               = 0x2A;  // NVOS54
pub const NV_ESC_RM_ALLOC: u32                 = 0x2B;  // NVOS64 / NVOS21
pub const NV_ESC_RM_DUP_OBJECT: u32            = 0x34;  // 跨 client 共享的基础
pub const NV_ESC_RM_SHARE: u32                 = 0x35;
pub const NV_ESC_RM_I2C_ACCESS: u32            = 0x39;
pub const NV_ESC_RM_IDLE_CHANNELS: u32         = 0x41;  // 等 GPU 排空
pub const NV_ESC_RM_VID_HEAP_CONTROL: u32      = 0x4A;  // NVOS32，Vulkan/GL 取显存走这条
pub const NV_ESC_RM_ACCESS_REGISTRY: u32       = 0x4D;
pub const NV_ESC_RM_MAP_MEMORY: u32            = 0x4E;  // NVOS33
pub const NV_ESC_RM_UNMAP_MEMORY: u32          = 0x4F;
pub const NV_ESC_RM_GET_EVENT_DATA: u32        = 0x52;
pub const NV_ESC_RM_MAP_MEMORY_DMA: u32        = 0x57;
pub const NV_ESC_RM_UNMAP_MEMORY_DMA: u32      = 0x58;
pub const NV_ESC_RM_BIND_CONTEXT_DMA: u32      = 0x59;
pub const NV_ESC_RM_EXPORT_OBJECT_TO_FD: u32   = 0x5C;
pub const NV_ESC_RM_IMPORT_OBJECT_FROM_FD: u32 = 0x5D;
pub const NV_ESC_RM_UPDATE_DEVICE_MAPPING_INFO:u32 = 0x5E;
pub const NV_ESC_RM_LOCKLESS_DIAGNOSTIC: u32   = 0x5F;
```

---

## 4. escape 号只在 type 'F' 内属于 NVIDIA

**这是最容易搞错的点**：escape 号本身不是全局唯一的，它只是 `_IOC_NR` 那一个字节。

| 复用者 | type | 复用的号 | 出处 |
|---|---|---|---|
| `nvidia-drm` | `'d'` | **`0x4f`** 作为 `DMABUF_SUPPORTED` | `device/src/nvidia/ioctl.rs:525-531` |
| modeset (NVKMS) | **`'m'`（0x6d）** | **所有子命令多路复用在同一个 ioctl 号里** | `device/src/nvidia/ioctl.rs:437-447` |
| DRM | `'d'` | 嵌套 ioctl 号 `0x41`/`0x49`/`0x4d` | `device/src/nvidia/ioctl.rs:487-491` |

**所以任何按 ioctl 号分发的代码必须同时看 type，不能只看 nr。**

**本机实测**：537 条 ioctl 中 **445 条 type='F'（RM）**，其余 84+ 条 type=0（**UVM 的**，不是"非 NVIDIA"——初版误判，见 S1 §4.5 自我纠错）：
```
26  _IOC(_IOC_NONE, 0, 0x49, 0)
26  _IOC(_IOC_NONE, 0, 0x21, 0)
20  _IOC(_IOC_NONE, 0, 0x1b, 0)
 9  _IOC(_IOC_NONE, 0, 0x17, 0)
 ...
```
注意 `nr=0x49` 在这里 type=0（`UVM_CREATE_EXTERNAL_RANGE`），而 DRM 用 type `'d'` 时也有 `0x49` —— **同号不同 type，不同操作**。

---

## 5. 参数结构本体

**`driver/virtio_gpu_nv.c:366-374`** `NVOS54_PARAMETERS`（RM_CONTROL，32 字节）：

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

**`driver/virtio_gpu_nv.c:376-395`** `NVOS64_PARAMETERS`（RM_ALLOC，48 字节）：

```c
struct NVOS64_PARAMETERS {
  __le32 hRoot;             //  0
  __le32 hObjectParent;     //  4
  __le32 hObjectNew;        //  8
  __le32 hClass;            // 12
  __le64 pAllocParms;       // 16
  __le64 pRightsRequested;  // 24  ← 通常 NULL。**易被误读成 paramsSize**
  __le32 paramsSize;        // 32
  __le32 flags;             // 36
  __le32 status;            // 40
  __le32 reserved;          // 44  ← 尾部填充，是 ABI 的一部分
} __packed;                 // = 48
```

**`reserved` 的 war story**（`:386-393`）：

> "NVIDIA's NVOS64_PARAMETERS is naturally aligned, and its NvP64 members give the struct 8-byte alignment, so the compiler rounds 44 up to 48. **`__packed` here removed that, and the guest sent 44-byte RM_ALLOCs to a host driver expecting 48** — confirmed against a capture of **463 calls on 615.71.09, every one of them 48 bytes**."

**读什么**：**结构体尾部填充是 ABI，不是编译器产物。**

---

## 6. status 独立于 ioctl 返回值

**`device/src/nvidia/mod.rs:20-25`**：

> "`status` is the one that matters and the one that is easy to miss: it is written by RM on the way out and is **independent of the ioctl return value**."

位置：`NVOS54`(CONTROL) 的 **offset 28**，`NVOS64`(ALLOC) 的 **offset 40**。

**本机实测抓到的真实例**：
```
[161] fd=8 cmd=0xc020462a dir=3 type=0x46('F') nr=0x2a size=32 ret=0
    bytes: 03 59 d4 c1 03 00 00 5c 2a 18 80 20 00 00 00 00
           a0 24 84 19 fd 7f 00 00 70 00 00 00 56 00 00 00
    NVOS54 RM_CONTROL: hClient=0xc1d45903 hObject=0x5c000003 cmd=0x2080182a
                       paramsSize=112 status=0x00000056
```

**`0x56` = `NV_ERR_NOT_SUPPORTED`** —— 正是 `device/src/nvidia/osdesc.rs:34` 定义的常量：

```rust
/// `NV_ERR_NOT_SUPPORTED` (nvstatuscodes.h).
pub(super) const NV_ERR_NOT_SUPPORTED: u32 = 0x56;
```

逐字节核对：最后 4 字节 `56 00 00 00` 在 **offset 28**，与 `NVOS54.status` 位置一致。

**为什么 backend 拒绝时写 status 而非 errno**（`osdesc.rs:24-29`）：

> "an errno makes NVIDIA's userspace **retry or hang**, and a status is an answer it already knows how to read."

---

## 7. 命令号里编码 class ID

**本机实测**：失败的 `cmd=0x2080182a`，前缀 `0x2080` = **subdevice 的 class ID**，
而 `hObject=0x5c000003` 正是树里的 subdevice。**自洽。**

拆解：
```
0x2080182a
  └─┬─┘└─┬─┘
 0x2080  0x182a
 class   该 class 内的命令序号
```

收益：**分发免查表**（高位直接告诉 RM 路由到哪类对象）、**自描述**（抓包一眼看出归属）、**命名空间天然隔离**。
代价：class 不能重编号（S6）。

---

## 8. 本课程自己踩的同类坑

本讲 sniffer 初版把 `paramsSize` 读在 offset **24**（实为 `pRightsRequested`，恒 NULL），
于是"paramsSize==0"的计数**看似成立却是假象**。

对照 `driver/virtio_gpu_nv.c:376-395` 与 `device/src/nvidia/tests.rs:1016-1022`
（`A_PARAMS_SIZE = 32`）修正后重跑，**120 次这个结论依然成立**，但这次是按正确偏移验证的。

**教训**：**解码 ABI 必须对着结构体定义逐字段核偏移，不能靠猜。**
这与 `__packed` 那个 bug 同类。本项目用 `offsetof`/`sizeof` 编译探针生成表正是为了杜绝它。

---

## 走读产出

1. Linux ioctl 号四个字段各占几位？为什么 nr 不足以标识操作？
2. 两套 escape 靠什么不撞？这是机制还是约定？
3. `0x4f` 在 type 'F' 与 type 'd' 下分别是什么？
4. `NVOS54.status` 与 `NVOS64.status` 各在哪个偏移？
5. 为什么 ioctl 返回 0 不等于 RM 成功？举出实测实例。
6. backend 拒绝时为什么写 status 而非 errno？
7. `0x2080182a` 怎么拆？前缀是什么？
8. `NVOS64` 的 `reserved` 4 字节能删吗？有什么实测证据？