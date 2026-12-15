# S7｜指针、handle、fd —— 为什么它们过不了 VM 边界？

> **Part III — 三件不能原样过界的事** · 约 2h · Tier 1 + Tier 2 实验
> 承接 S6 残留问题：*参数块里的指针、handle、fd 具体怎么翻译？*
> **本讲自包含**：所需机制与代码全部写在这里。出处以 `文件:行` 标注。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S3 给出了第一性原理根据：指针、handle、fd 都是**进程本地命名**，跨进程即失效。S5/S6 又在真实参数块里看到了它们：

```
NVOS64 RM_ALLOC: pAllocParms=0x7ffde2376840   ← 指针
                 hRoot=0xc1d45956 hObjectNew=0x5c000002   ← handle
NV_ESC_REGISTER_FD: ctl_fd=8                  ← fd
NVOS02 RM_ALLOC_MEMORY: embedded fd (offset 48)   ← fd
```

现在要回答的是**具体怎么翻译**。但先问一个更尖锐的问题：

> **这三样东西失效时，会报错吗？**

如果都报错，那虚拟化很简单 —— 转发过去，失败了再处理。但 S1 已经反复遇到"静默失败"这个主题（`libdrm.so.2` 缺失、`initstate` 缺失、managed memory 陈旧读）。

**本讲的核心论断是：这三样东西跨边界后，危险程度不同，而最危险的那个恰恰最安静。**

---

## 2. 第一性原理

### 2.1 三者的失效模式不一样

| | 在 backend 进程里解释会发生什么 | 会报错吗 |
|---|---|---|
| **指针** `0x7ffde2376840` | 那是 guest 进程的栈地址。backend 进程里这个地址**可能没映射**，也可能映射着 backend 自己的数据 | **可能不报**：若恰好有映射，RM 就读到 backend 的内存 |
| **handle** `0x5c000002` | handle 属于某个 open file。backend 用的是**自己开的** host fd，命名空间不同 | **通常会报**：RM 查不到这个 handle → `NV_ERR_OBJECT_NOT_FOUND` |
| **fd** `8` | backend 进程的 fd 8 是**某个完全无关的文件**（可能是日志、socket、甚至另一张卡的设备节点） | **几乎不报**：fd 8 确实存在，`fget` 成功，RM 拿到一个合法但错误的文件 |

**推论：fd 最危险。** 指针可能撞上空映射而报错，handle 大概率查不到而报错，**但 fd 几乎总是"合法地错"** —— 号码存在、文件存在、类型可能都对，只是**不是那个文件**。

这解释了为什么本项目对 fd 的处理最细致（有专门的翻译表、有 `-1` 特例、有事件对象的内嵌 fd 重写）。

### 2.2 为什么不能"让 backend 猜"

一个诱人的想法：backend 能不能自己推断 guest 的 fd 8 对应哪个 host 文件？

不能。因为**信息不在消息里**。guest 的 fd 表是 guest 内核的私有状态，backend 无从访问。唯一知道"fd 8 是哪个文件"的是 **guest 内核**。

推论：**翻译必须在 guest 侧做**，因为只有 guest 内核能 `fget(fd)` 拿到 `struct file`。backend 只能收到一个**它自己认识的标识**。

这就是 handle 的作用：guest 把 fd 换成"backend 为同一个文件分配的 handle"，backend 再换成自己的 fd。

### 2.3 指针为什么不能只传地址

同理：guest 的虚拟地址在 backend 无意义。但指针指向的**内容**是可以传的。

于是有两种情况：
- **内容是要给 RM 读的数据**（如 `pAllocParms` 指向的分配参数）→ **把内容拷过来一起发**，backend 指向自己的副本
- **内容是要被 GPU 长期访问的内存**（如 osdesc 注册的用户内存）→ 拷一份不够，必须**共享物理页** → S8

**本讲讲第一种，S8 讲第二种。** 分野是：RM 只在调用期间读它，还是 GPU 之后还要访问它。

### 2.4 handle 为什么需要"跨文件翻译"而非"直接传"

S5 讲过 handle 只在 open file 内有意义。但有个具体场景让它变成必须解决的问题：

**compositor 要用 client 的 buffer。**

client 在自己的 fd 上分配了 memory 对象，handle = `0x5c000002`。compositor 拿到这个 handle，但它在**自己的 fd** 上解释 —— 查不到。

`ARCHITECTURE.md:80-84`：

> "When a compositor uses a client's buffer, the handle is translated to the file that owns it."

NVIDIA 原生解法是 `NV_ESC_RM_DUP_OBJECT`(0x34)：在目标 client 下复制一个引用。本项目则必须在转发时做等价翻译。

---

## 3. 代码印证

### 3.1 fd 翻译：backend 预先告诉 guest 哪些 ioctl 带 fd

`driver/virtio_gpu_nv.c:328-331`

```c
struct nvgpu_fd_translation_entry {
  __le32 nr;               // 哪个 escape
  __le32 payload_offset;   // fd 在参数块的哪个偏移
} __packed;
```

probe 期从 config space 读入 `dev->fd_translations[16]`（`:5617-5633`）。**这是"活表"的又一例**：哪些 ioctl 带 fd、fd 在哪，由 backend 按 host release 告知。

分发时（`:2851-2854`）：

```c
fdt = nvgpu_find_fd_translation(nfd->dev, nr);
if (fdt)
  return nvgpu_ioctl_translate_fd(nfd, cmd, uarg, sz, le32_to_cpu(fdt->payload_offset));
```

### 3.2 翻译的机械过程

`nvgpu_ioctl_translate_fd @ :2272`

```c
copy_from_user(req_buf + hdr, uarg, sz);                        // 整块拉进来
memcpy(&guest_fd, req_buf + hdr + payload_offset, 4);           // 按偏移取 fd

if (guest_fd >= 0) {
  other_file  = fget(guest_fd);                                 // guest fd 表 → struct file
  other_nfd   = other_file->private_data;                       // file → nvgpu_fd
  host_handle = other_nfd->handle;                              // nvgpu_fd → backend handle
  memcpy(req_buf + hdr + payload_offset, &host_handle, 4);       // 原位替换
}
// 转发；应答原样拷回
```

**关键：`fget` 只能在 guest 内核做。** 这印证 §2.2。

### 3.3 `-1` 特例：一个真实踩过的坑

`:2306-2316` 注释：

> "A descriptor in these parameters is optional, and **-1 is how a caller says it is not using one**. `NV_ESC_RM_ALLOC_MEMORY` carries -1 for every ordinary allocation — only one that is to be mapped through another open file names that file — and the driver on the other side accepts it and allocates.
>
> Resolving it is meaningless and refusing it is worse: **this path returned -EBADF from `fget(-1)` before the request was ever sent**, so the call failed with nothing recorded anywhere on the far side. The value only keeps its meaning if it is forwarded unchanged."

**教训： sentinel 值必须原样保留。** `-1` 不是"坏 fd"，是"没有 fd"。翻译它等于把"无"变成"错误"。

### 3.4 事件对象的内嵌 fd：翻译表覆盖不到的地方

`nvgpu_ioctl_rm_alloc @ :2195-2236` 有一段长注释：

> "An event object names the file the event will be delivered on, and it names it **inside these parameters** rather than at a fixed place in the ioctl — so **the translation the device publishes for whole ioctls never sees it**, and the backend was handed a descriptor number that means nothing in its process. RM looks it up, finds no event registered under it, and answers `NV_ERR_OBJECT_NOT_FOUND`.
>
> Userspace reports that as **'Failed to allocate semaphore event'** and abandons the device, which is what ended every run here after enumeration started working: four allocations of these two classes fail, and nothing else in the run does."

解法（`:2216-2235`）：对 `NVGPU_CLASS_EVENT` / `NVGPU_CLASS_EVENT_OS_EVENT`，在 **nested 参数块的 `NVGPU_NV0005_DATA_OFFSET`（16）** 处取 fd，`fget` → `nvgpu_fd->handle` → 原位替换。

**这是 §2.1 "fd 最危险"的具体体现**：它不报"fd 错"，而报"对象找不到"，错误信息**指向完全错误的方向**。

### 3.5 指针翻译：deep block

`nvgpu_ioctl_req`（`:219-231`）：

```c
__le32 nested_offset;   // 参数块里指针指向的内容，放在哪
__le32 nested_len;
__le32 deep_ptr_offset; // 第二层指针
__le32 deep_len;
/* followed by: data_len 字节顶层结构,
 *              nested_len 字节 nested 数据,
 *              deep_len 字节 nested 里指针指向的内容 */
```

guest 把指针指向的**内容**拷进消息，backend 指向自己的副本。`deep_ptr_offset` 还可取 sentinel 值表示特殊用途（`SEGMENTED` = `0xffffffff`，`PAGE_RUNS` = `0xfffffffe` → S8）。

### 3.6 回拷时的一个已知简化

`:2264-2270` 注释：

> "copy_to_user on the way back writes the **VMM handle value (not a host fd number)** back into the guest's buffer. That's fine — nvidia-smi doesn't read the payload back after REGISTER_FD, it only checks the return code. **If a future fd-carrying ioctl does need the response payload, the VMM would need to translate back from host fd → handle before returning.**"

**诚实标注的局限**：回程翻译没做，因为当前没有调用方读它。这是"知道边界在哪"而非"假装完备"。

---

## 4. 实验

### 4.1 Tier 1（裸机，已验证）：观察 fd 与指针在参数块里的位置

复用 S3 的 sniffer：

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
# 看 ⑥ 参数块内嵌 fd，以及 ③ 里的 pAllocParms 指针值
```

**实测（2026-11-26，T4 / 595.99.02）**：

```
NV_ESC_REGISTER_FD: **ctl_fd=8** (offset 0)
NVOS64 RM_ALLOC: ... pAllocParms=0x7ffde2376840 ...   ← guest 进程栈地址
```

**判读**：
- `ctl_fd=8` 是个**小整数** —— 在 backend 进程里 8 号几乎必然存在且是别的东西
- `pAllocParms=0x7ffd...` 是**栈地址** —— 每个进程栈布局不同，backend 里这个地址大概率无映射
- 对照 §2.1 的表：fd 是"合法地错"，指针是"可能撞空"

**延伸（学生自己做）**：在裸机上写个程序，`open("/dev/nvidiactl")` 后故意把 `REGISTER_FD` 的 `ctl_fd` 改成一个**存在但无关**的 fd（如 `open("/dev/null")` 的返回值），观察 RM 是否报错。**若不报错，就实证了"fd 最安静"。**

> ⚠️ **实测注记（2026-12-14）**：上面这个延伸实验的前提**不成立于 REGISTER_FD**——它管得极严，
> 传 `/dev/null` 和 `/dev/nvidia1` **都报 EINVAL**，只有真控制 fd 才过。三重检查：
> ① `nv_get_file_private`（nv.c:4342）校验 **major==195** + minor 合法（/dev/null major=1 挂）；
> ② `nv_verify_nvfp_control_or_put`（escape.c:947）**还必须是控制设备**（nvidia1 是卡节点挂）；
> ③ 禁止自引用/已链接 fd。
> **"fd 最安静"的真正舞台是 §3.4 的 event nested fd 与 NVOS02 内嵌 fd**——那些 fd 被当作对象/文件关联，
> 错实例不报"坏 fd"而报 `OBJECT_NOT_FOUND`（"Failed to allocate semaphore event"），**报错但指向错误方向**。
> 结论修正：不是所有 fd 入口都一样安静；REGISTER_FD 是严的，危险在把 fd 当关联用的路径。

### 4.2 Tier 2（VM，需实验 0 环境）：观察翻译发生

```sh
# 环境就绪后
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-cuda.sh
# 对照 backend 日志里的 handle 分配，与 guest 侧 fd
```

**判读**：guest 的 fd 号与 backend 日志里的 handle 是**两套编号**；同一个文件在两边有不同标识。

> T2 环境已就绪，三件翻译均已端到端实证（CUDA 10/10、osdesc 4/4）。见 [`SETUP.md`](../../SETUP.md)。

---

## 5. 残留问题

指针、handle、fd 的翻译清楚了。但 §2.3 留了一个分野没展开：

> **如果指针指向的内存不是"给 RM 读一次"，而是"GPU 之后要长期访问"呢？**
>
> 拷一份内容过去不够 —— GPU 会写它，guest 要读回结果。拷贝意味着两边不一致。
>
> 而且更根本的问题：**谁来 pin 住那些页？**
> 用户进程的页可以被迁移、被换出。GPU 正在 DMA 时页被换走会怎样？

→ **S8｜谁来 pin 页？为什么只能是 guest 内核？**

---

## 附：本讲的第一性原理链条

```
指针 / handle / fd 都是进程本地命名
  → 跨进程失效，但**失效模式不同**
      ├─ 指针：可能撞空映射 → 可能报错
      ├─ handle：命名空间不同 → 通常报 OBJECT_NOT_FOUND
      └─ fd：号码几乎总存在 → **合法地错，最安静**
  → fd 最危险，需要最细致的处理

信息不在消息里（guest fd 表是 guest 内核私有）
  → backend 无法推断
  → **翻译必须在 guest 侧做**（只有它能 fget）
  → guest fd → nvgpu_fd → backend handle → backend fd

指针指向的内容可以传
  ├─ RM 只在调用期读 → 拷内容一起发（deep block）
  └─ GPU 之后还要访问 → 必须共享物理页 → S8

sentinel 值（-1 = "没有 fd"）必须原样保留
  → 翻译它 = 把"无"变成"错误"（曾导致 fget(-1) → -EBADF，远端无记录）

内嵌在 nested 参数里的 fd，整 ioctl 级翻译表覆盖不到
  → 需按 class 专门处理（NV0005 的 data@16）
  → 否则报"对象找不到"，**错误信息指向完全错误的方向**
```