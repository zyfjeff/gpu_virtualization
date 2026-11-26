# S05 源码走读

> **本文件自包含**：关键代码与表已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`。机制讲解见 [README.md](README.md)。

---

## 1. 四个 handle 字段

每次 `RM_ALLOC` 涉及四个 32 位 handle：

| 字段 | 含义 |
|---|---|
| `hClient` | 谁在操作。**client 是权限与生命周期的根**，通常一进程一个 |
| `hParent` | 新对象挂在谁下面 → **对象构成一棵树** |
| `hObject` | 新对象自己的 handle，**由调用者选定，不是内核分配** |
| `hClass` | 新对象的类型 |

**`ARCHITECTURE.md:80-84`**：

> "**Handles.** NVIDIA handles belong to one open file. When a compositor uses a client's buffer, the handle is translated to the file that owns it."

**读什么**：handle 是**进程本地命名**（S3/S7 的核心）。两个进程都挑 `0x1000` 互不冲突。

---

## 2. 三个核心 escape 与参数结构

| escape | 号 | 参数结构 | size | 作用 |
|---|---|---|---|---|
| `NV_ESC_RM_ALLOC` | `0x2B` | `NVOS64_PARAMETERS`（也接受 NVOS21） | **48**（NVOS21 是 32） | 创建对象 |
| `NV_ESC_RM_CONTROL` | `0x2A` | `NVOS54_PARAMETERS` | **32** | 对已有对象下命令 |
| `NV_ESC_RM_FREE` | `0x29` | `NVOS00` | **16** | 释放对象（连带子树） |

**`driver/virtio_gpu_nv.c:376-395`** `NVOS64_PARAMETERS` 完整布局：

```c
struct NVOS64_PARAMETERS {
  __le32 hRoot;             //  0
  __le32 hObjectParent;     //  4
  __le32 hObjectNew;        //  8
  __le32 hClass;            // 12
  __le64 pAllocParms;       // 16  ← 用户态指针
  __le64 pRightsRequested;  // 24  ← 通常 NULL，易被误读成 paramsSize
  __le32 paramsSize;        // 32
  __le32 flags;             // 36
  __le32 status;            // 40  ← RM 写，独立于 ioctl 返回值
  __le32 reserved;          // 44  ← 尾部填充，是 ABI 的一部分
} __packed;                 // = 48
static_assert(sizeof(struct NVOS64_PARAMETERS) == 48, ...);
```

**`device/src/nvidia/mod.rs:20-25`** 的警告：

> "`status` is the one that matters and the one that is easy to miss: it is written by RM on the way out and is **independent of the ioctl return value**."

---

## 3. client 的双重身份

| | `RsClient` | `RmClientResource` |
|---|---|---|
| 是什么 | **容器**：拥有一个 handle 命名空间、携带身份（uid/`privLevel`）、是一棵树的根 | **对象**：一个 `RsResource`，有 handle、有 class、能被 `RM_FREE`、能挂子节点 |
| 有 class ID 吗 | **没有**，不在 `resource_list.h` 里 | **有**，就是三个 `NV01_ROOT*` |
| 谁造它 | `serverAllocClient` | 同一次调用里一起造出来 |

**源码判据**（ogkm `src/nvidia/src/libraries/resserv/src/rs_server.c:728-731`）：

```c
NvBool bClientAlloc = (pParams->externalClassId == NV01_ROOT ||
                       pParams->externalClassId == NV01_ROOT_CLIENT ||
                       pParams->externalClassId == NV01_ROOT_NON_PRIV);
```

**本项目对应**（`device/src/nvidia/mod.rs:31-32`）：

```rust
/// RM_ALLOC classes that make a client rather than an object in one.
const ROOT_CLASSES: [u32; 3] = [0x0, 0x1, 0x41];
```

**ogkm `resource_list.h` 前 3 条 RS_ENTRY**（本机实测）：

```c
RS_ENTRY(
    /* External Class         */ NV01_ROOT,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_NON_PRIV,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_CLIENT,
    /* Internal Class         */ RmClientResource,
```

**读什么**：三条的 Internal Class **全是 `RmClientResource`** —— 与上表完全对应。
`RM_ALLOC{hClass=0x41}` **一次造两样**，所以必须走与普通对象不同的路径。

**一个特例**：`NV01_ROOT`(0x0) 是唯一带 `RS_FLAGS_ALLOC_GSP_PLUGIN_FOR_VGPU_GSP` 的
（ogkm `resource_desc_flags.h:70`，`NVBIT(13)`，注释 "GSP-RM, SRIOV, vGPU-GSP enabled, VF context"）。
0x0 与 0x1 的区别只在**不经 `escape.c` 的内核内部调用**里才有意义。

> ⚠️ **两套 flags 撞名**：`RS_FLAGS_ALLOC_GSP_PLUGIN_FOR_VGPU_GSP` = `NVBIT(13)`（class 用），
> 而 `RMCTRL_FLAGS_GSP_PLUGIN_FOR_VGPU_GSP` = `0x10000`（control 用，`control.h:290`）。
> 同后缀、两命名空间、两个值。→ S12/S15

---

## 4. 最短分配链：四级 RM_ALLOC

**目标 2 MiB 显存，escape 号全程 `0x2b`，变的只有 `hClass` 与 `hObjectParent`**：

```
open("/dev/nvidiactl")  → fd_ctl        ← 身份从这里来（uid / cap_effective）
open("/dev/nvidia0")    → fd_gpu

① hClass=0x41   NV01_ROOT_CLIENT        hParent=0          → hClient
② hClass=0x80   NV01_DEVICE_0           hParent=hClient    → hDevice
③ hClass=0x2080 NV20_SUBDEVICE_0        hParent=hDevice    → hSubdevice
④ hClass=0x40   NV01_MEMORY_LOCAL_USER  hParent=hSubdevice → hMemory   ★ 那 2 MiB
```

四次 ioctl 的外壳**是同一个** `NVOS64_PARAMETERS`（48 字节）。

### 仓库里有一条真实 T4 抓包

**`device/src/nvidia/tests.rs:998-1008`**：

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

**本机活体复现**（S5 实验，同为 T4）：四个 class 全部出现。第四级本机走到 `0x2081`(BINAPI) 等更后面的对象。

**偏移常量**（`tests.rs:1016-1022`）：
```rust
const A_ROOT: usize = 0;   const A_PARENT: usize = 4;
const A_NEW: usize = 8;    const A_CLASS: usize = 12;
const A_PARAMS_SIZE: usize = 32;   const A_STATUS: usize = 40;
const ALLOC_OUTER: usize = 48;
```

---

## 5. 代表性 class 表

取自 `gen/src/rmallow/v615_71_09.rs`，格式 `AllowClass::new(class_id, params_size, params_required)`：

| class ID | 符号名 | params | 说明 |
|---|---|---|---|
| `0x0000` | `NV01_ROOT` | 4, 可选 | client 根，内核内部用 |
| `0x0001` | `NV01_ROOT_NON_PRIV` | 4, 可选 | 用户态请求它会被改写成 `0x41` |
| `0x0041` | `NV01_ROOT_CLIENT` | — | client 根 |
| `0x0080` | `NV01_DEVICE_0` | 56, 可选 | **一张 GPU 设备** |
| `0x2080` | `NV20_SUBDEVICE_0` | 4, 可选 | **子设备**，硬件查询主体 |
| `0x2081` | `NV2081_BINAPI` | 4, 可选 | 二进制 API（catch-all，S15） |
| `0x003e` | `NV01_MEMORY_SYSTEM` | 128, 必需 | 系统内存对象 |
| `0x0040` | `NV01_MEMORY_LOCAL_USER` | 128, 必需 | **显存**，CUDA 走这条 |
| `0x0071` | `NV01_MEMORY_SYSTEM_OS_DESCRIPTOR` | 40, 必需 | **按 CPU 地址命名的系统内存**（osdesc，S8） |
| `0x0070` | `NV01_MEMORY_VIRTUAL` | 24, 必需 | GPU VA 预留 |
| `0x50a0` | `NV50_MEMORY_VIRTUAL` | 128, 必需 | GPU VA 预留 |
| `0x90f1` | `FERMI_VASPACE_A` | 56, 必需 | **GPU 虚拟地址空间** |
| `0x9067` | `FERMI_CONTEXT_SHARE_A` | 12, 必需 | **ctxshare** |
| `0x906f` | `GF100_CHANNEL_GPFIFO` | 376, 必需 | **GPFIFO channel**（S11） |
| `0xa06c` | `KEPLER_CHANNEL_GROUP_A` | 28, 必需 | **TSG**，channel 分组调度 |
| `0xc0b5` | `PASCAL_DMA_COPY_A` | 8, 可选 | **复制引擎 CE** |
| `0xc361` | `VOLTA_USERMODE_A` | 0, 可选 | **usermode/doorbell 页** |
| `0x00e0` | `NV_MEMORY_EXPORT` | 244, 必需 | dma-buf 导出（S9） |
| `0x83de` | `GT200_DEBUGGER` | 12, 必需 | 调试器对象 |

**本机实测抓到的 20 个 class**（S5 实验②，查 `gen/src/rmallow/` 得 156 条 lookup）：
`0x003e` NV01_MEMORY_SYSTEM(26次)、`0x0040` NV01_MEMORY_LOCAL_USER(15)、`0x0041` NV01_ROOT_CLIENT、
`0x0079` NV01_EVENT_OS_EVENT(8)、`0x0080` NV01_DEVICE_0、`0x00de` RM_USER_SHARED_DATA、
`0x2080` NV20_SUBDEVICE_0、`0x2081` NV2081_BINAPI、`0x503c` NV50_THIRD_PARTY_P2P、
`0x50a0` NV50_MEMORY_VIRTUAL、`0x83de` GT200_DEBUGGER、`0x9067` FERMI_CONTEXT_SHARE_A、
`0x90e6` GF100_SUBDEVICE_MASTER、`0x90f1` FERMI_VASPACE_A、`0xa06c` KEPLER_CHANNEL_GROUP_A、
`0xc461` TURING_USERMODE_A、`0xc46f` TURING_CHANNEL_GPFIFO_A、`0xc5b5` TURING_DMA_COPY_A、
`0xc5c0` TURING_COMPUTE_A、`0xcb33` NV_CONFIDENTIAL_COMPUTE。

**规律**：3D class 是 `0x9097`…`0xce97` 一大片；视频 class 后缀 `*b7`=NVENC、`*b0`=NVDEC、`*d1`=NVJPG、`*fa`=OFA。
这些区间列在 **`device/src/caps.rs:104-122`**，用于 `video`/`graphics` cap 门控。

**注意 `TURING_*` 前缀** —— 本机是 Turing，拿到的是 Turing 版 class（`0xc46f` 而非 `0x906f`）。

---

## 6. 生命周期：本项目怎么跟随这棵树

**`driver/virtio_gpu_nv.c:727-741`** `struct nvgpu_pin` 注释：

> "Keyed by what RM called the object, because **that is all a later free names it by**. The address is kept only for the log: a process may map the same pages at two addresses and RM would still see one object."

**`:2569-2585`** `nvgpu_pin_release`：
```c
list_for_each_entry_safe(pin, tmp, &nfd->pins, link) {
  if (pin->hclient == hclient && pin->hmemory == hmemory) {
    list_del(&pin->link); ... nvgpu_pin_free(pin); return;
  }
}
```

**`:2861-2873`** `NV_ESC_RM_FREE` 处理：
```c
/* Whatever RM makes of it, the object is not ours to hold pages for any longer.
 * NVOS00: hRoot at 0, hObjectOld at 8. */
long rc = nvgpu_ioctl_simple(nfd, cmd, uarg, sz);
u32 free_params[4];
if (sz >= sizeof(free_params) && !copy_from_user(free_params, uarg, sizeof(free_params)))
  nvgpu_pin_release(nfd, le32_to_cpu(free_params[0]), le32_to_cpu(free_params[2]));
```

**读什么**：**即使 RM 拒绝了这个 free，guest 也照样 unpin。** 对象树生命周期由 RM 说了算，guest 只跟随。

**backend 侧对称**（`device/src/nvidia/osdesc.rs:309-318`）：`release_registrations`，`client == object` 时释放整个 client 名下全部。

**双方一致的已知缺口**（`osdesc.rs:303-308`）：RM free 父对象连带子对象，但两边都不跟踪级联，靠 close 兜底。
> "The guest driver has the same gap, so the two halves agree, and the file's close closes it."

---

## 走读产出

1. 四个 handle 各解决什么？为什么必须是树而不是平表？
2. `NVOS64` 的 `paramsSize` 在哪个偏移？为什么 24 不是它？
3. `RsClient` 与 `RmClientResource` 各是什么？哪个有 class ID？
4. `RM_ALLOC{hClass=0x41}` 为什么走不同路径？源码判据在哪？
5. 拿 2 MiB 显存的最短链是哪四级？escape 号变吗？
6. 仓库那条 T4 抓包第四级为什么是 `0xc461` 而不是显存 class？
7. 本项目为什么用 `(hclient, hmemory)` 而非地址作 pin 的键？
8. RM 拒绝 free 时 guest 还 unpin 吗？为什么？