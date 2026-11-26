# S08 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 灾难描述（先读这个）

**`device/src/nvidia/osdesc.rs:3-7`**：

> "RM takes an address and a length and pins what is there for the GPU. The address is read in the caller's address space, and **the caller is this backend**: a guest that writes an address of its own has RM pin **whatever of *this* process's memory sits at that number**. **Nothing about the call says it came from a guest, so nothing about RM's answer would look wrong.**"

**`driver/virtio_gpu_nv.c:2382-2386`**：

> "The pages behind a user address are known to this kernel and nowhere else, and they have to be pinned before they are named: an unpinned page can be migrated or swapped, and the GPU would then be reading whatever took its place. **`FOLL_LONGTERM` because RM holds them for the life of the object, not for the length of the call.**"

---

## 2. 三条 route 的识别

**`driver/virtio_gpu_nv.c:2536-2566`**：

```c
static const struct nvgpu_osdesc_route *
nvgpu_registration_route(struct nvgpu_device *dev, unsigned int nr,
                         u32 class_id, const void *params, u32 len) {
  const struct nvgpu_osdesc *d = &dev->osdesc;
  if (!d->valid) return NULL;

  switch (nr) {
  case NV_ESC_RM_ALLOC:
    if (class_id == d->class_id && len >= d->alloc.params_size)
      return &d->alloc;
    return NULL;
  case NV_ESC_RM_ALLOC_MEMORY:
    if (len >= d->alloc_memory_class_at + 4 &&
        nvgpu_read32(params, d->alloc_memory_class_at) == d->class_id &&
        len >= d->alloc_memory.params_size)
      return &d->alloc_memory;
    return NULL;
  case NV_ESC_RM_VID_HEAP_CONTROL:
    /* The parameters are a union, so the function has to be read before
     * anything else in the block means what it looks like. */
    if (len >= d->vid_heap_function_at + 4 &&
        nvgpu_read32(params, d->vid_heap_function_at) == d->vid_heap_function &&
        len >= d->vid_heap.params_size)
      return &d->vid_heap;
    return NULL;
  default: return NULL;
  }
}
```

**读什么**：**VID_HEAP 那条最阴险** —— NVOS32 参数是 union，同一偏移在不同 function 下是不同字段。
**必须先读 function 号**，否则按 `address_at` 读出来的可能是别的 function 的无关字段。
每条都三重长度检查（判别字段偏移、判别值、params_size）。

**两个入口**：
- `:2180-2193`（RM_ALLOC 路）—— **等 nested 拷进来才查**，因为地址在 allocation params 里
- `:2838-2849` → `:2777-2817 nvgpu_ioctl_maybe_register`（扁平两条路）——
  **必须在 fd 翻译与 switch 之前**，否则 `RM_ALLOC_MEMORY` 被 fd-translation 抢走、`VID_HEAP_CONTROL` 落到 plain forwarder

---

## 3. osdesc 表结构

**`driver/virtio_gpu_nv.c:296-318`**：

```c
struct nvgpu_osdesc_route {
  u32 params_size; /* sizeof the block this route carries */
  u32 address_at;  /* byte offset of the NvP64 CPU address */
  u32 limit_at;    /* byte offset of the NvU64 limit, which is length - 1 */
  u32 type_at;     /* byte offset of the descriptor type, or ~0 for none */
};

struct nvgpu_osdesc {
  bool valid;
  u32 class_id;              /* NV01_MEMORY_SYSTEM_OS_DESCRIPTOR */
  u32 vid_heap_function;     /* NVOS32_FUNCTION_ALLOC_OS_DESCRIPTOR */
  u32 vid_heap_function_at;
  u32 alloc_memory_class_at; /* NVOS02 carries its class in its parameters */
  u32 virtual_address;       /* NVOS32_DESCRIPTOR_TYPE_VIRTUAL_ADDRESS */
  u32 alloc_memory_status_at;
  u32 vid_heap_status_at;
  u32 vid_heap_hmemory_at;
  struct nvgpu_osdesc_route alloc, alloc_memory, vid_heap;
};
```

**`:667-674`** 注释：

> "Not compiled in: the three routes put it in three different places and **only the release says where**, which is the lesson the allocation sizes taught."

全部来自 backend 的 GET_SYS_FILES **Section 5**（magic `NVOD` = 0x4e564f44，22 个 word）。

---

## 4. pin 的语义

**`driver/virtio_gpu_nv.c:2407-2457`** `nvgpu_pin_region`：

```c
if (!len || (uaddr & ~PAGE_MASK) || (len & ~PAGE_MASK)) {
  dev_dbg(... "is not whole pages"); return -EINVAL;
}
npages = len >> PAGE_SHIFT;
if (npages > NVGPU_MAX_PIN_PAGES) { ... return -E2BIG; }   // 65536 = 256 MiB

pin->pages = kvmalloc_array(npages, sizeof(*pin->pages), GFP_KERNEL);
got = pin_user_pages_fast(uaddr, npages, FOLL_WRITE | FOLL_LONGTERM, pin->pages);
if (got < 0 || (unsigned long)got != npages) {
  /* A short pin is not a partial success: the registration covers the
   * whole range or it does not happen. */
  if (got > 0) unpin_user_pages(pin->pages, got);
  kvfree(pin->pages); kfree(pin);
  return got < 0 ? (int)got : -EFAULT;
}
```

**读什么**：整页对齐强制、**short pin 整体失败**（"whole range or it does not happen"）、`FOLL_LONGTERM`。

---

## 5. limit 是"最后一字节偏移"

**`driver/virtio_gpu_nv.c:2648-2654`**：

```c
addr  = nvgpu_read64(params, route->address_at);
limit = nvgpu_read64(params, route->limit_at);
/* RM's `limit` is the last byte's offset, so a one-page registration
 * carries 4095 and means 4096. */
if (limit == U64_MAX) return -EINVAL;
length = limit + 1;
```

**读什么**：差一错误高发区。`U64_MAX` 检查防 `+1` 溢出。

**描述符类型检查**（`:2639-2646`）：只接受 `virtual_address`，其余（kernel addr / file handle / dma-buf / sg-table）→ `-ENOTTY`。
**本机实测 errno=25（ENOTTY）印证。**

---

## 6. GPA 段表

**`driver/virtio_gpu_nv.c:2468-2512`** `nvgpu_emit_page_runs`：

```c
for (i = 0; i <= pin->npages; i++) {
  u64 gpa = i < pin->npages ? (u64)page_to_phys(pin->pages[i]) : 0;
  if (run_len && i < pin->npages && gpa == run_gpa + run_len) {
    run_len += PAGE_SIZE; continue;              // 连续则合并
  }
  if (run_len) {
    u32 at = 8 + runs * 16;
    if (runs == NVGPU_MAX_PAGE_RUNS || at + 16 > out_cap) {
      dev_warn(... "refusing to register them"); return -E2BIG;
    }
    // 写 (le64 gpa, le64 len)
    runs++;
  }
  run_gpa = gpa; run_len = i < pin->npages ? PAGE_SIZE : 0;
}
```

**格式**（`protocol/src/pageruns.rs:16-19`）：
```
u32 count, u32 pad
count x { u64 gpa, u64 len }
```

**`:2464-2466`** 注释：

> "past the bound the registration is **refused rather than truncated** — a truncated table describes memory the caller did not ask to register."

**`Runs::parse`**（`protocol/src/pageruns.rs:84-93`）：count 与字节数必须一致，`count == 0 || count > MAX_RUNS || bytes.len() < encoded_len(count)` → None。
注释："a malformed block is a refusal rather than something to repair: there is no way to guess what was meant, and **guessing here maps the wrong memory**."

---

## 7. deep block 复用与 sentinel

**`driver/virtio_gpu_nv.c:2694`**：`req->deep_ptr_offset = cpu_to_le32(NVGPU_DEEP_PAGE_RUNS);`（`0xfffffffe`）

**`protocol/src/pageruns.rs:9-14`**：

> "The runs travel in the deep block, the same place a second-level buffer goes, announced the same way `segments` announces itself: **a value `deep_ptr_offset` can never genuinely hold**. The deep block normally carries what a pointer inside the parameters *addresses*; here it carries **where that pointer's memory physically is**, which is a different thing about the same field, so it belongs in the same place rather than in a new one."

---

## 8. backend：stitch

**`device/src/guestmem.rs:133-247`**：

```rust
pub fn stitch(ram: &dyn GuestRam, runs: &[Run], want: u64) -> Result<Stitched, String> {
    // 预检：runs 非空、≤MAX_RUNS、want 非零且 ≤MAX_BYTES 且整页
    // 每 run：len 非零、gpa/len 页对齐、gpa+len 不溢出
    if total != want {
        // Short would have RM pin past what the guest sent; long would have it
        // pin pages the registration never covered.
        return Err(...);
    }
    // 预留一整段连续 host VA
    let base = libc::mmap(null_mut(), len, PROT_NONE,
                          MAP_PRIVATE|MAP_ANONYMOUS|MAP_NORESERVE, -1, 0);
    // 逐 run 贴进预留段
    for r in runs {
        let b = ram.backing(r.gpa)?;          // GPA → Backing{fd, offset, len}
        if r.len > b.len { return Err(...); } // run 必须落在同一 region 内
        libc::mmap((span.addr + at) as *mut _, r.len,
                   PROT_READ|PROT_WRITE, MAP_SHARED|MAP_FIXED,
                   b.fd.as_raw_fd(), b.offset as off_t);
        at += r.len;
    }
}
```

**`:214-223`** 注释：

> "Mapping across the end of one would take whatever the next region, or nothing at all, happens to be — and **the guest is the one that knows its own physical layout, so it is the one that should have split the run**."

**读什么**：`MAP_SHARED` 映射 guest RAM 的 fd → **backend 这段 host VA 与 guest 那段物理内存是同一批页。不是拷贝，是别名。**
`Stitched` 拥有映射，**析构即 munmap**。

---

## 9. 唯一的改写

**`device/src/nvidia/osdesc.rs:247-251`**：

```rust
let mut forwarded = param_in.to_vec();
let at = s.params_at + s.route.address_at;
forwarded[at..at + 8].copy_from_slice(&stitched.addr().to_le_bytes());
```

**整条链路里 backend 只改这一个字段。**

**backend 怎么认出注册**（`osdesc.rs:63-89` `registration_by_address`）—— 与 guest 的 `nvgpu_registration_route` **逐条镜像**，
三个调用点在 `device/src/nvidia/ioctl.rs:542`（ALLOC_MEMORY 扁平）、`:615`（RM_ALLOC **传 nested**）、`:637`（VID_HEAP 扁平）。

**识别不依赖 deep block**：老 guest 不发 runs 照样被认成注册，然后在 `translate`（`:140-147`）因"no page runs"被拒。

---

## 10. 生命周期与拒绝

**guest**（`driver/virtio_gpu_nv.c:2708-2748`）：RM status==0 才留 pin，键 `(hclient, hmemory)`；
`:2569 nvgpu_pin_release`、`:2588 nvgpu_pins_drain`。

**backend**（`osdesc.rs:296-331`）：`registrations.insert((client,object),(handle,stitched))`、
`release_registrations`（`client==object` 时释放整个 client）、`drop_registrations_for_file`。

**双方一致的已知缺口**（`osdesc.rs:303-308`）：

> "RM frees an object's children with it, and this does not follow that … **The guest driver has the same gap, so the two halves agree, and the file's close closes it.**"

**拒绝用 status 而非 errno**（`osdesc.rs:335-375`）：写 `NV_ERR_NOT_SUPPORTED`(0x56) 进 status 字段。
`:24-29`："an errno makes NVIDIA's userspace retry or hang, and a status is an answer it already knows how to read."

---

## 11. 实测印证（4/4 PASS）

```
PASS  RM_ALLOC by address is answered, not served        rc=0 status=0x56
PASS  RM_ALLOC_MEMORY registers the guest's own memory   rc=0 status=0x0 handle=0xc1d0012f
PASS  VID_HEAP_CONTROL registers the guest's own memory  rc=0 status=0x0 handle=0xcaf00002
PASS  a descriptor that is not a user address is refused rc=-1 errno=25 status=0x0
osdescprobe: 0 failed
```

`status=0x56` = `NV_ERR_NOT_SUPPORTED`、`errno=25` = `ENOTTY`，与代码逐字对应。

---

## 走读产出

1. 原样转发 guest 地址，RM 会成功还是失败？为什么最危险？
2. 为什么只有 guest 内核能 pin？
3. `FOLL_LONGTERM` 为什么必需？与 managed memory 为何互斥？
4. short pin 为什么整体失败？
5. `limit` 与 `length` 差多少？为什么查 `U64_MAX`？
6. 段表超限为什么拒绝而非截断？
7. stitch 为什么先 `PROT_NONE` 预留再 `MAP_FIXED`？
8. backend 怎么认出注册？从 guest 消息里学吗？
9. 两侧释放时机哪三处对齐？共同缺口是什么？