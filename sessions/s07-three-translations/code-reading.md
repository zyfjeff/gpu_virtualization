# S7 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. 三件翻译的总述（10 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `ARCHITECTURE.md:76-84` | "Three things can't cross unchanged"：Pointers / Handles / File descriptors | 本讲骨架 |
| primer `:2798-2868` | §10.1 指针、§10.2 handle、§10.3 fd | 逐条展开 |
| primer `:2869-2928` | §10.4 设备节点与 `--caps` | S15 伏笔 |

## 2. fd 翻译（25 min，本讲重点）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:328-331` | `nvgpu_fd_translation_entry { nr, payload_offset }` | **哪些 ioctl 带 fd、fd 在哪，由 backend 告知**（活表） |
| `:5617-5633` | probe 期从 config space 读 `fd_translations[16]` | 表的来源 |
| `:2758-2765 nvgpu_find_fd_translation` | 按 nr 线性查 | |
| `:2851-2854` | 分发：命中则走 `nvgpu_ioctl_translate_fd` | **在 osdesc 检查之后、switch 之前** |
| **`:2272-2371 nvgpu_ioctl_translate_fd`** | 全过程：copy_from_user → 按 offset 取 fd → `fget` → `private_data` → `handle` → 原位替换 | **只有 guest 内核能 fget** |
| **`:2306-2316`** | **`-1` 特例的 war story**：`fget(-1)` 曾在发请求前就返回 -EBADF，远端无记录 | sentinel 必须原样保留 |
| `:2264-2270` | **诚实标注的局限**：回程写的是 handle 不是 host fd；当前无调用方读它 | 知道边界在哪 |

## 3. 内嵌 fd：翻译表覆盖不到的地方（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`:2195-2236`** | 长注释：事件对象把 fd 放在 **nested 参数里**，整 ioctl 级翻译表看不到 → RM 答 `NV_ERR_OBJECT_NOT_FOUND` → 用户态报 **"Failed to allocate semaphore event"** 并放弃设备 | **错误信息指向完全错误的方向** |
| `:2216-2235` | 解法：对 `NVGPU_CLASS_EVENT` / `EVENT_OS_EVENT`，在 `NVGPU_NV0005_DATA_OFFSET`(16) 处取 fd 并替换 | 按 class 专门处理 |
| primer `:987` | `NV_ESC_RM_ALLOC_MEMORY`(0x27) = NVOS02，**内嵌 fd 在 offset 48** | 另一处内嵌 fd |

## 4. 指针翻译：deep block（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:219-241` | `nvgpu_ioctl_req` / `resp` 的 `nested_offset/len`、`deep_ptr_offset/len` 与注释 | 三层布局 |
| `:1693-1719` | `nvgpu_deep_only_table` / `nvgpu_find_deep_rewrite` | v1→v2 重写 |
| `:1720-2105 nvgpu_ioctl_rm_control` | deep pointer 的常规用法 | 与 S8 的 PAGE_RUNS 复用对照 |
| `protocol/src/segments.rs:3-26` | `SEGMENTED` sentinel 的理由 | **真实偏移不可能的值** |
| `protocol/src/pageruns.rs:24-29` | `PAGE_RUNS = u32::MAX-1`，与 SEGMENTED 不碰撞 | S8 伏笔 |

## 5. handle 翻译（10 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:1649-1692 nvgpu_handle_for_fd` | guest fd → handle 的另一入口 | |
| `:691-725 struct nvgpu_fd` | `handle`（OPEN 应答分配）、`device_type`、`node`（挂 dev->fds） | handle 的归属 |
| `:3138-3193 nvgpu_open_common` | OPEN 请求怎么拿到 handle | |
| primer `:2838-2854` | §10.2 handle 翻译 | compositor 用 client buffer 的场景 |
| `gen/src/ioctl.rs:49` | `NV_ESC_RM_DUP_OBJECT = 0x34` | NVIDIA 原生的跨 client 引用复制 |

## 6. 本讲不要读

- osdesc / pin / stitch → **S8**
- `nvgpu_ioctl_rm_control` 的 rmctrl 表与版本选择 → **S16**
- backend 侧 ioctl 分发全貌 → S8/S15

---

## 走读产出

1. 指针、handle、fd 三者跨边界失效时，哪个最安静？为什么？
2. 为什么翻译必须在 guest 侧做？backend 为什么不能自己推断？
3. `guest_fd == -1` 为什么必须原样转发？早期怎么错的？
4. 事件对象的 fd 为什么整 ioctl 级翻译表抓不到？症状是什么？
5. deep block 的两个 sentinel 各是什么值？为什么真实偏移不可能取到？
6. 回程翻译做了什么简化？为什么当前可接受？