# S07 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 三件翻译的总述

**`ARCHITECTURE.md:76-84`**：

> "Three things can't cross unchanged:
> - **Pointers.** A guest address means nothing on the host. The memory it points to travels with the request, and the backend points the call at its own copy.
> - **Handles.** NVIDIA handles belong to one open file. When a compositor uses a client's buffer, the handle is translated to the file that owns it.
> - **File descriptors.** An fd number from the guest would point at some random file in the backend. The guest driver swaps it for a handle, and the backend swaps in its own fd."

**三者失效模式不同**（本讲核心论断）：

| | 在 backend 里解释会怎样 | 会报错吗 |
|---|---|---|
| **指针** | guest 栈地址，backend 里可能没映射，也可能是 backend 自己的数据 | **可能不报** |
| **handle** | 命名空间不同 | **通常报** `NV_ERR_OBJECT_NOT_FOUND` |
| **fd** | backend 的 fd 8 是**某个无关文件** | **几乎不报** —— 号码存在、文件存在、类型可能都对 |

**fd 最危险：几乎总是"合法地错"。**

---

## 2. fd 翻译表：backend 预先告知

**`driver/virtio_gpu_nv.c:328-331`**：

```c
struct nvgpu_fd_translation_entry {
  __le32 nr;               // 哪个 escape
  __le32 payload_offset;   // fd 在参数块的哪个偏移
} __packed;
```

probe 期从 config space 读入 `dev->fd_translations[16]`（`:5617-5633`）。

**读什么**：**哪些 ioctl 带 fd、fd 在哪，由 backend 按 host release 告知** —— 活表的又一例。
本机实测 guest dmesg：`5 fd-translation ioctl(s) registered`。

**查找与分发**（`:2758-2765`、`:2851-2854`）：

```c
static const struct nvgpu_fd_translation_entry *
nvgpu_find_fd_translation(struct nvgpu_device *dev, unsigned int nr) {
  for (i = 0; i < dev->num_fd_translations; i++)
    if (le32_to_cpu(dev->fd_translations[i].nr) == nr)
      return &dev->fd_translations[i];
  return NULL;
}
// 分发：
fdt = nvgpu_find_fd_translation(nfd->dev, nr);
if (fdt)
  return nvgpu_ioctl_translate_fd(nfd, cmd, uarg, sz, le32_to_cpu(fdt->payload_offset));
```

**位置很重要**：在 osdesc 检查**之后**、switch **之前**（S8）。

---

## 3. 翻译的机械过程

**`driver/virtio_gpu_nv.c:2272-2371`** `nvgpu_ioctl_translate_fd`：

```c
if (sz < payload_offset + sizeof(guest_fd)) return -EINVAL;

req_buf = kmalloc(sizeof(*req) + sz, GFP_KERNEL);
copy_from_user(req_buf + sizeof(*req), uarg, sz);              // 整块拉进来
memcpy(&guest_fd, req_buf + sizeof(*req) + payload_offset, sizeof(guest_fd));

if (guest_fd >= 0) {
  other_file = fget(guest_fd);                                 // guest fd 表 → struct file
  if (!other_file) { ret = -EBADF; goto out; }
  other_nfd = other_file->private_data;                        // file → nvgpu_fd
  if (!other_nfd) { fput(other_file); ret = -EINVAL; goto out; }
  host_handle = other_nfd->handle;                             // nvgpu_fd → backend handle
  fput(other_file);
  memcpy(req_buf + sizeof(*req) + payload_offset, &host_handle, sizeof(host_handle));
}
// 组 hdr → nvgpu_send_recv → 应答原样 copy_to_user
```

**读什么**：**`fget` 只能在 guest 内核做** —— backend 无从访问 guest 的 fd 表。
所以翻译必须在 guest 侧，backend 只收它自己认识的 handle。

---

## 4. `-1` 特例：真实踩过的坑

**`driver/virtio_gpu_nv.c:2306-2316`**：

> "A descriptor in these parameters is optional, and **-1 is how a caller says it is not using one**. `NV_ESC_RM_ALLOC_MEMORY` carries -1 for every ordinary allocation — only one that is to be mapped through another open file names that file — and the driver on the other side accepts it and allocates.
>
> Resolving it is meaningless and refusing it is worse: **this path returned -EBADF from `fget(-1)` before the request was ever sent**, so the call failed with nothing recorded anywhere on the far side. **The value only keeps its meaning if it is forwarded unchanged.**"

**读什么**：**sentinel 值必须原样保留**。`-1` 不是"坏 fd"，是"没有 fd"。翻译它等于把"无"变成"错误"。

---

## 5. 内嵌 fd：翻译表覆盖不到的地方

**`driver/virtio_gpu_nv.c:2195-2236`** 长注释：

> "An event object names the file the event will be delivered on, and it names it **inside these parameters** rather than at a fixed place in the ioctl — so **the translation the device publishes for whole ioctls never sees it**, and the backend was handed a descriptor number that means nothing in its process. RM looks it up, finds no event registered under it, and answers `NV_ERR_OBJECT_NOT_FOUND`.
>
> Userspace reports that as **'Failed to allocate semaphore event'** and abandons the device, which is what ended every run here after enumeration started working: four allocations of these two classes fail, and nothing else in the run does."

**解法**（`:2216-2235`）：

```c
u32 hclass = le32_to_cpu(params.hClass);
if ((hclass == NVGPU_CLASS_EVENT || hclass == NVGPU_CLASS_EVENT_OS_EVENT) &&
    nested_size >= NVGPU_NV0005_DATA_OFFSET + sizeof(u32)) {
  int event_fd;
  memcpy(&event_fd, nested + NVGPU_NV0005_DATA_OFFSET, sizeof(event_fd));
  if (event_fd >= 0) {
    struct file *ev_file = fget(event_fd);
    if (ev_file) {
      struct nvgpu_fd *ev_nfd = ev_file->private_data;
      if (ev_nfd) {
        u32 handle = ev_nfd->handle;
        memcpy(nested + NVGPU_NV0005_DATA_OFFSET, &handle, sizeof(handle));
      }
      fput(ev_file);
    }
  }
}
```

**读什么**：`NV0005_ALLOC_PARAMETERS` 把 descriptor 放在 **`data` 偏移 16**。
**症状是"对象找不到"，错误信息指向完全错误的方向** —— 这是 fd 最危险的具体体现。

另一处内嵌 fd：`NV_ESC_RM_ALLOC_MEMORY`(0x27) = NVOS02，**内嵌 fd 在 offset 48**；
`NV_ESC_REGISTER_FD`(0xC9) 的 `ctl_fd` 在 **offset 0**。

---

## 6. 指针翻译：deep block

**`driver/virtio_gpu_nv.c:219-241`**：

```c
struct nvgpu_ioctl_req {
  struct nvgpu_msg_hdr hdr;
  __le32 cmd;
  __le32 data_len;
  __le32 nested_offset;
  __le32 nested_len;
  __le32 deep_ptr_offset;
  __le32 deep_len;
  /* followed by: data_len bytes top-level struct,
   *              nested_len bytes nested data,
   *              deep_len bytes of what a pointer inside the nested data
   *                  points at, at deep_ptr_offset within it       */
} __packed;
```

**读什么**：guest 把指针指向的**内容**拷进消息，backend 指向自己的副本。

**两个 sentinel**（`deep_ptr_offset` 取真实偏移不可能的值）：

| 常量 | 值 | 含义 | 出处 |
|---|---|---|---|
| `SEGMENTED` | `0xffffffff` | deep block 是 segment 表（常规多指针） | `protocol/src/segments.rs:26` |
| `PAGE_RUNS` | `0xfffffffe` | deep block 是 page-run 表（osdesc 注册） | `protocol/src/pageruns.rs:29` |

`protocol/src/pageruns.rs:24-29`：

> "One less than `SEGMENTED`, and for the same reason: **a parameter block is a few hundred bytes at most, so no genuine offset comes anywhere near either value.**"

`protocol/src/pageruns.rs:183-187` 有测试断言两 sentinel 不碰撞且都 > u16::MAX。

**常规用法**在 `nvgpu_ioctl_rm_control`（`driver/virtio_gpu_nv.c:1720-2105`），
v1→v2 重写表在 `:1693-1719`（`nvgpu_deep_only_table` / `nvgpu_find_deep_rewrite`）。

---

## 7. handle 翻译与回程的已知简化

**`driver/virtio_gpu_nv.c:1649-1692`** `nvgpu_handle_for_fd`：guest fd → handle 的另一入口。

**`:691-725`** `struct nvgpu_fd`：`handle`（OPEN 应答分配）、`device_type`、`node`（挂 `dev->fds`）。

**`:3138-3193`** `nvgpu_open_common`：发 `NVGPU_MSG_OPEN`，从 `resp->hdr.handle` 取 handle。

**NVIDIA 原生的跨 client 引用复制**：`NV_ESC_RM_DUP_OBJECT = 0x34`（`gen/src/ioctl.rs:49`）。

**回程的已知简化**（`driver/virtio_gpu_nv.c:2264-2270`）：

> "copy_to_user on the way back writes the **VMM handle value (not a host fd number)** back into the guest's buffer. That's fine — nvidia-smi doesn't read the payload back after REGISTER_FD, it only checks the return code. **If a future fd-carrying ioctl does need the response payload, the VMM would need to translate back from host fd → handle before returning.**"

**读什么**：**诚实标注的局限** —— 回程翻译没做，因为当前没有调用方读它。知道边界在哪，而非假装完备。

---

## 8. 实测印证（T2 已跑）

| 翻译 | 实证 |
|---|---|
| **fd → handle** | `cudaprobe` **10/10 PASS**（含 cuCtxCreate、显存分配、1 MiB 往返）；backend `open=36`、`ioctl=582` |
| **指针 → 共享页** | `osdescprobe` 的 `RM_ALLOC_MEMORY` / `VID_HEAP_CONTROL` **注册成功并读回**（S8） |
| **handle 跨文件校验** | backend `client 0x0 … was not made on descriptor` 拒绝生效（S13） |

guest dmesg：`5 fd-translation ioctl(s) registered`。

---

## 走读产出

1. 三者失效模式有何不同？哪个最安静？为什么？
2. 为什么翻译必须在 guest 侧？backend 缺什么信息？
3. `guest_fd == -1` 为什么必须原样转发？早期怎么错的？
4. 事件对象的 fd 为什么整 ioctl 级翻译表抓不到？症状是什么？
5. 两个 sentinel 各是什么值？为什么真实偏移取不到？
6. 回程翻译做了什么简化？为什么当前可接受？