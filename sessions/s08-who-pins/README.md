# S8｜谁来 pin 页？为什么只能是 guest 内核？

> **Part III — 三件不能原样过界的事** · 约 2h · Tier 2 实验（需实验 0 环境）
> 承接 S7 残留问题：*GPU 要长期访问的内存怎么共享？谁 pin 页？*
> 复用来源：primer §12.2-12.5、`ARCHITECTURE.md:78-84`
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S7 解决了"RM 读一次"的指针。但有一类调用是**把一段用户内存注册给 GPU 长期访问**：

```
RM_ALLOC{hClass=0x0071 NV01_MEMORY_SYSTEM_OS_DESCRIPTOR}
RM_ALLOC_MEMORY (NVOS02)
RM_VID_HEAP_CONTROL (NVOS32) 的 ALLOC_OS_DESCRIPTOR function
```

参数里带一个 **guest 进程的 CPU 虚拟地址**。

三个问题：

1. **如果把这个地址原样转发给 host RM，会发生什么？** RM 会成功还是失败？
2. **谁来 pin 住那些页？** 为什么不能是 backend？
3. **三条不同的 ioctl 都能注册内存，其中一条的参数还是 union。** guest 怎么认出"这是注册"？

---

## 2. 第一性原理

### 2.1 原样转发地址：一个静默的灾难

`device/src/nvidia/osdesc.rs:3-7` 把这件事讲得极其清楚：

> "RM takes an address and a length and pins what is there for the GPU. The address is read in the caller's address space, and **the caller is this backend**: a guest that writes an address of its own has RM pin **whatever of *this* process's memory sits at that number**. **Nothing about the call says it came from a guest, so nothing about RM's answer would look wrong.**"

推演一遍：

```
guest 进程有地址 A，指向它自己的 buffer
  → 原样转发 A
  → host RM 在 **backend 进程**里解释 A
  → backend 的 A 处可能有它自己的内存（日志缓冲、handle 表、…）
  → RM pin 住 **backend 的那块内存**，注册成功，返回 NV_OK
  → GPU 之后 DMA 到 **backend 进程的内存**上
```

**没有 errno、没有 Xid、没有日志。** 这是整条链路里最危险的静默故障：它不是"失败"，是"成功地做错了事"，而且错的对象是**backend 自己的内存** —— 可能破坏 backend 状态，可能泄露给 GPU。

**所以 osdesc 机制存在的唯一理由就是杜绝它。**

### 2.2 为什么只能是 guest 内核 pin

约束：**页表归属**。

- guest 进程的页表由 **guest 内核**管理
- backend 是 host 上的一个普通进程，**看不到 guest 的页表**
- host 内核看到的是 guest 物理内存（作为 VMM 分配的一段），但**不知道哪个 GPA 对应 guest 进程的哪个 VA**

推论：**只有 guest 内核能把"guest 进程的 VA"降解成"物理页"。**

而且必须 **pin**（钉住），因为：
- 未 pin 的页可能被**迁移**（compaction、NUMA balancing）或**换出**
- GPU 正在 DMA 时页被换走 → GPU 读到**别的进程的数据**

`driver/virtio_gpu_nv.c:2382-2386`：

> "The pages behind a user address are known to this kernel and nowhere else, and they have to be pinned before they are named: an unpinned page can be migrated or swapped, and the GPU would then be reading whatever took its place. **`FOLL_LONGTERM` because RM holds them for the life of the object, not for the length of the call.**"

### 2.3 于是分工必然如此

```
guest 内核：VA → pin → 物理页 → GPA 列表        （只有它能做）
backend   ：GPA 列表 → 在自己进程里建别名映射 → host VA   （只有它能调 host RM）
host RM   ：在 backend 的 host VA 上 pin → 注册给 GPU
```

**两边各做唯一能做的那一半。** 这不是设计选择，是页表归属与 ioctl 归属共同决定的。

### 2.4 为什么 GPA 列表要合并成"段"

发逐页 GPA 太贵。一个 2 MiB buffer = 512 页 = 512 个 8 字节地址 = 4 KiB 元数据。

而 guest allocator 给出的 buffer **常常物理连续**。合并成 `(gpa, len)` 段后，2 MiB 连续 = **1 段 16 字节**。

推论：**段表大小取决于碎片程度，不取决于 buffer 大小。** 于是要设上限，且**超限必须拒绝而非截断** —— 截断的段表描述的是"调用者没要求注册的内存"。

---

## 3. 代码印证

### 3.1 三条 route 的识别

`nvgpu_registration_route @ :2537`

```c
if (!d->valid) return NULL;
switch (nr) {
case NV_ESC_RM_ALLOC:
  if (class_id == d->class_id && len >= d->alloc.params_size) return &d->alloc;
case NV_ESC_RM_ALLOC_MEMORY:
  if (len >= d->alloc_memory_class_at + 4 &&
      read32(params, d->alloc_memory_class_at) == d->class_id &&
      len >= d->alloc_memory.params_size) return &d->alloc_memory;
case NV_ESC_RM_VID_HEAP_CONTROL:
  /* The parameters are a union, so the function has to be read before
   * anything else in the block means what it looks like. */
  if (len >= d->vid_heap_function_at + 4 &&
      read32(params, d->vid_heap_function_at) == d->vid_heap_function &&
      len >= d->vid_heap.params_size) return &d->vid_heap;
}
```

**VID_HEAP 那条最阴险**：NVOS32 参数是 union，同一偏移在不同 function 下是不同字段。**必须先读 function 号**，否则按 `address_at` 读出来的可能是别的 function 的无关字段。

每条都三重长度检查（判别字段偏移、判别值、params_size），防越界读。

### 3.2 osdesc 表：22 个 word

guest `struct nvgpu_osdesc`（`:305-318`）/ backend `OsDesc`（`gen/src/osdesc/mod.rs:95`）：

```
判别: class_id(0x0071) / vid_heap_function / vid_heap_function_at
      alloc_memory_class_at / virtual_address
回报: alloc_memory_status_at / vid_heap_status_at / vid_heap_hmemory_at
3 × Route { params_size, address_at, limit_at, type_at }
```

**全部来自 backend 的 GET_SYS_FILES Section 5**（magic `NVOD` = 0x4e564f44）。`:667-674` 注释：

> "Not compiled in: the three routes put it in three different places and **only the release says where**, which is the lesson the allocation sizes taught."

### 3.3 pin 的语义

`nvgpu_pin_region @ :2407`

```c
pin_user_pages_fast(uaddr, npages, FOLL_WRITE | FOLL_LONGTERM, pin->pages);
```

- **整页对齐强制**：`uaddr & ~PAGE_MASK` 或 `len & ~PAGE_MASK` 非零 → `-EINVAL`
- **short pin = 彻底失败**（`:2442-2453`）：`got != npages` 时把已 pin 的退掉、返回错误。注释："**the registration covers the whole range or it does not happen.**"
- 上限 `NVGPU_MAX_PIN_PAGES = 65536`（256 MiB）

### 3.4 limit 是"最后一字节偏移"

`:2648-2654`

```c
addr  = read64(params, route->address_at);
limit = read64(params, route->limit_at);
/* RM's `limit` is the last byte's offset, so a one-page registration
 * carries 4095 and means 4096. */
if (limit == U64_MAX) return -EINVAL;
length = limit + 1;
```

**差一错误的高发区。** `U64_MAX` 检查防 `+1` 溢出。

### 3.5 GPA 段表

`nvgpu_emit_page_runs @ :2468`，格式（`protocol/src/pageruns.rs:16-19`）：

```
u32 count, u32 pad
count × { u64 gpa, u64 len }
```

`page_to_phys(pages[i])` 拿 GPA，相邻连续合并。超 `NVGPU_MAX_PAGE_RUNS = 1024` → `-E2BIG`，注释（`:2464-2466`）：

> "past the bound the registration is **refused rather than truncated** — a truncated table describes memory the caller did not ask to register."

### 3.6 deep block 的复用与 sentinel

`:2694`：`req->deep_ptr_offset = NVGPU_DEEP_PAGE_RUNS`（`0xfffffffe`）

`protocol/src/pageruns.rs:9-14`：

> "The runs travel in the deep block, the same place a second-level buffer goes, announced the same way `segments` announces itself: **a value `deep_ptr_offset` can never genuinely hold**. The deep block normally carries what a pointer inside the parameters *addresses*; here it carries **where that pointer's memory physically is**, which is a different thing about the same field, so it belongs in the same place rather than in a new one."

两个 sentinel：`SEGMENTED = 0xffffffff`、`PAGE_RUNS = 0xfffffffe`。参数块最多几百字节，**没有真实偏移能接近这两个值**。

### 3.7 backend：stitch 把 GPA 变成一个 host 地址

`device/src/guestmem.rs:133 stitch`

```
预检（映射前全查，拒绝不留痕迹）:
  runs 非空、≤ MAX_RUNS(1024)
  want 非零、≤ MAX_BYTES、整页
  每 run: len 非零、gpa/len 页对齐、gpa+len 不溢出
  **total == want 精确相等**
    短了 → RM 会 pin 到 guest 没发的页
    长了 → 会 pin 注册没覆盖的页

预留一整段连续 host VA:
  mmap(NULL, want, PROT_NONE, MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE, -1, 0)

逐 run 贴进预留段:
  b = ram.backing(r.gpa)        // GPA → Backing{fd, offset, len}
  if (r.len > b.len) 拒          // run 必须落在同一个 RAM region 内
  mmap(span.addr + at, r.len, PROT_READ|WRITE,
       MAP_SHARED|MAP_FIXED, b.fd, b.offset)
```

**`MAP_SHARED` 映射 guest RAM 的 fd → backend 这段 host VA 与 guest 那段物理内存是同一批页。不是拷贝，是别名。**

`:214-223` 注释解释为什么 run 不能跨 region：

> "Mapping across the end of one would take whatever the next region, or nothing at all, happens to be — and **the guest is the one that knows its own physical layout, so it is the one that should have split the run**."

### 3.8 唯一的改写

`device/src/nvidia/osdesc.rs:247-251`

```rust
let mut forwarded = param_in.to_vec();
let at = s.params_at + s.route.address_at;
forwarded[at..at+8].copy_from_slice(&stitched.addr().to_le_bytes());
```

**整条链路里 backend 只改这一个字段**：把 guest 的地址换成自己 stitch 出来的 host VA。RM 于是 pin 到正确的页。

### 3.9 backend 怎么认出注册调用

**它不从 guest 消息里"学"，而是自带一份同源 osdesc 表独立再认一遍。**

`registration_by_address @ osdesc.rs:63` 与 guest 的 `nvgpu_registration_route` **逐条镜像**：同样三个 escape、同样 class/function 判别、同样"VID_HEAP 先读 function"。

三个调用点（`device/src/nvidia/ioctl.rs`）：`:542`（ALLOC_MEMORY，扁平）、`:615`（RM_ALLOC，**传 nested 块**）、`:637`（VID_HEAP，扁平）。

**识别在 deep block 校验之前，且不依赖它。** 老 guest 不发 deep block，照样被认成注册，然后在 `translate` 里因"no page runs"被拒（`osdesc.rs:140-147`）—— 这正是对老 guest 的正确行为。

### 3.10 生命周期：三处对齐

| 时刻 | guest | backend |
|---|---|---|
| 注册成功 | pin 挂 `nfd->pins`，键 `(hclient,hmemory)` | `registrations.insert((client,object),(handle,stitched))` |
| 注册失败 | `nvgpu_pin_free(pin)` | `stitched` 析构 → munmap |
| `RM_FREE` 成功 | `nvgpu_pin_release` | `note_registrations` → `release_registrations` |
| free 整个 client | 同上 | `client==object` → 释放该 client 全部 |
| `close(fd)` | `nvgpu_pins_drain` | `drop_registrations_for_file` |

`osdesc.rs:16-20`：**"the same three moments the guest driver releases its own pin."**

**双方一致的已知缺口**（`osdesc.rs:303-308`）：RM free 父对象连带子对象，但两边都不跟踪级联，靠 close 兜底。"The guest driver has the same gap, so the two halves agree."

### 3.11 拒绝用 status 而非 errno

`refuse_registration @ osdesc.rs:335`：写 `NV_ERR_NOT_SUPPORTED`(0x56) 进 status 字段，当正常应答发回。

`:24-29`：**"an errno makes NVIDIA's userspace retry or hang, and a status is an answer it already knows how to read."**

→ **S3 实验抓到的那个 `status=0x56` 正是这个常量。**

---

## 4. 实验（Tier 2，需实验 0 环境）

**复用项目自带探针**，不另造：

```sh
# 环境就绪后
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-osdesc.sh
```

探针：`scripts/rig/guest/rig-probe-osdesc.sh` + `osdescprobe.c`
**通过判据**（`scripts/rig/README.md`）："memory registered by CPU address, read back"

### 4.1 要观察什么

| 观察点 | 在哪看 | 预期 |
|---|---|---|
| guest 认出注册 | guest dmesg `virtio-gpu-nv: registered N page(s) as object %#x/%#x` | 有输出 |
| GPA 段数 | guest dmesg `N pages in M run(s)` | 连续 buffer → M 很小 |
| backend stitch | backend 日志 `guest address 0x..+0x.. is host address 0x..` | 地址被改写 |
| 读回一致 | 探针输出 | 写入的字节原样读回 |
| 拒绝路径 | 故意发不带 page runs 的注册 | backend 写 `status=0x56`，**不是 errno** |

### 4.2 延伸实验（学生自己做）

1. **改 buffer 大小与对齐**，观察段数变化 → 验证 §2.4
2. **故意用非整页地址**注册 → 应得 `-EINVAL`（`:2413`）
3. **注册超大 buffer**（>256 MiB）→ 应得 `-E2BIG`（`NVGPU_MAX_PIN_PAGES`）
4. **注册后不 free 就 close** → 观察 `nvgpu_pins_drain` 与 `drop_registrations_for_file` 都触发

> **T2 已真跑通过**：`osdescprobe` **4/4 PASS**（`status=0x56`、`errno=25` 与本讲论断逐字对应）。见 [`SETUP.md`](../../SETUP.md) 与 [`lab/expected.md`](lab/expected.md)。

---

## 5. 残留问题

osdesc 解决了"guest 用户内存交给 GPU"。但它是**显式注册** —— 应用主动说"这段内存给 GPU 用"。

**帧数据不是这样走的。** 渲染一帧时，没有人调 osdesc 注册那块 framebuffer。

> S2 实测 BAR1 只有 256 MiB，显存 15360 MiB。
> S1 实测 ioctl 次数与工作量无关 —— 说明**帧提交不产生 ioctl**。
>
> **那帧数据到底怎么从 guest 到达 GPU？**
> 如果每帧都拷 33 MB，60 fps 就是 2 GB/s 的跨界拷贝。S1 说这不可行。
> **不拷贝的话，靠什么？**

→ **S9｜为什么帧不能拷贝？**

---

## 附：本讲的第一性原理链条

```
原样转发 guest 地址 → RM 在 backend 进程里解释它
  → pin 到 backend 自己的内存，**返回 NV_OK**
  → GPU DMA 到 backend 内存
  → 无 errno / 无 Xid / 无日志 —— **成功地做错了事**

页表归属：guest 进程页表只有 guest 内核管
  → 只有它能把 VA 降解成物理页
  → backend 看不到 guest 页表
      → 分工必然：guest pin+GPA / backend 别名映射+调 RM

未 pin 的页可被迁移/换出
  → GPU DMA 时页被换走 = 读到别的进程数据
  → 必须 pin，且 FOLL_LONGTERM（对象生命周期级，非调用级）
  → short pin 必须整体失败（"whole range or it does not happen"）

逐页 GPA 太贵，而 buffer 常物理连续
  → 合并成 (gpa,len) 段
  → 段数取决于碎片而非大小 → 设上限
  → **超限拒绝而非截断**（截断描述的是没要求注册的内存）

deep block 复用 + sentinel（0xfffffffe）
  → "指针指向什么" vs "那内存物理在哪" 是同一字段的两种事实
  → 不新增协议字段

backend 自带同源 osdesc 表，独立再认一遍
  → 识别不依赖 deep block → 老 guest 也被认出并正确拒绝
```