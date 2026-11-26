# S09 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 两块 shm region

**`driver/virtio_gpu_nv.c:5763-5778`**（probe 期）：

```c
if (virtio_get_shm_region(vdev, &dev->window, NVGPU_SHM_ID)) {
  dev_info(... "window at %pa, %llu bytes", &dev->window.addr, dev->window.len);
} else { dev->window.len = 0; dev_warn(... "device memory will not be mappable"); }

if (virtio_get_shm_region(vdev, &dev->aperture, NVGPU_SHM_ID_APERTURE))
  dev_info(... "UVM aperture at %pa, %llu bytes", ...);
else dev->aperture.len = 0;
```

`NVGPU_SHM_ID = 1`、`NVGPU_SHM_ID_APERTURE = 2`。

**本机实测**：
```
window at 0x00003ff000000000, 1073741824 bytes      (1 GiB)
UVM aperture at 0x00003ff040000000, 1073741824 bytes (1 GiB)
```

---

## 2. guest mmap 的两条路

**`driver/virtio_gpu_nv.c:3012-3112`** `nvgpu_mmap`：

```c
req->size   = cpu_to_le64(vma->vm_end - vma->vm_start);
req->offset = cpu_to_le64((u64)vma->vm_pgoff << PAGE_SHIFT);
req->prot   = cpu_to_le32((vma->vm_flags & VM_WRITE) ? 3 : 1);
nvgpu_send_recv(...);

vm_flags_set(vma, VM_IO | VM_PFNMAP | VM_DONTEXPAND | VM_DONTDUMP);

if (nfd->device_type == NVGPU_DEV_UVM) {           // 路 A：aperture，write-back
  window_off = le64_to_cpu(resp->guest_phys_addr);
  if (!aperture.len || window_off + size > aperture.len) → -ERANGE
  remap_pfn_range(vma, vma->vm_start,
                  (nfd->dev->aperture.addr + window_off) >> PAGE_SHIFT,
                  size, vma->vm_page_prot);
} else {                                            // 路 B：window，write-combine
  vma->vm_page_prot = pgprot_writecombine(vma->vm_page_prot);
  window_off = le64_to_cpu(resp->guest_phys_addr);
  if (window_off + size > window.len) → -ERANGE
  remap_pfn_range(vma, vma->vm_start,
                  (nfd->dev->window.addr + window_off) >> PAGE_SHIFT,
                  size, vma->vm_page_prot);
}
vma->vm_ops = &nvgpu_vm_ops;
vma->vm_private_data = (void *)(unsigned long)le32_to_cpu(resp->mapping_id);
```

**核心是 `基址 + 偏移`**。**`:3074-3079`** 注释：

> "What the backend returns is an offset within the shared window, **not a guest physical address**. It cannot return an address: the bus decides where the window sits, and the backend is a separate process that is never told. This side knows, because the window is a region of this device and the address came out of its own PCI configuration."

**`guest_phys_addr` 这个字段名有误导性** —— 装的是偏移。

---

## 3. 一次性页表（S14 的根源）

**`driver/virtio_gpu_nv.c:3008-3010`**：

```c
static const struct vm_operations_struct nvgpu_vm_ops = {
    .close = nvgpu_vma_close,
};
```

**只有 `.close`，没有 `.fault`。** 配合 `remap_pfn_range` + `VM_PFNMAP` → **页表一次性建好，缺页不会按需填充**。

GEM 路径同样（`:3655-3660` 用 `io_remap_pfn_range`）。**四处映射入口无一例外。**

**`:2990-3006`** `nvgpu_vma_close`：取 `vma->vm_private_data` 里的 mapping_id，发 `NVGPU_MSG_MUNMAP`。

---

## 4. backend 的四条路径

**`device/src/nvidia/window.rs:16-100`** `handle_mmap`：

```
UVM 文件    → map_uvm_pool(size, offset)      (aperture)
DRM 节点    → map_unrecorded(size, offset)    (window，不查记录)
有记录的 RM → active_maps.find_by_fd_handle() (window，查记录)
无记录的 RM → map_unrecorded(size, offset)    (window，兜底)
```

**`:22-28`** 为什么 DRM 必须走 unrecorded：

> "A DRM node never takes the recorded path. Its bookkeeping is keyed by the file, and one open of a node holds every object a client ever allocates — so **the second object's mmap would find the first one's entry and hand back the first one's memory**. The objects are told apart by the offset."

**`:45-59`** 为什么无记录的 RM 也走 unrecorded：

> "`NV_ESC_RM_ALLOC_MEMORY` names a file in the same way and arms it too … **Which ioctl armed it is the driver's business, not ours.** The file either has a mapping waiting on it … or it has not, in which case the kernel says so — and **that answer is better than our records**, because the driver is the one keeping them."

**`:68-82`** recorded 路径的尺寸检查：映射很少整页（usermode aperture 是 `0xc70` 字节），
`mapped_pages = length.div_ceil(4096) * 4096`，`req.size > mapped_pages` 才拒。

---

## 5. map_unrecorded：真正分配 window 空间

**`device/src/nvidia/window.rs:107-225`**：

```rust
let pgprot = match kind {
    Some(DeviceKind::Gpu(_)) | Some(DeviceKind::Dri(_)) => PgprotKind::WriteCombine,
    _ => PgprotKind::WriteBack,          // control 设备承载系统内存
};
let fd_offset = match kind {
    Some(DeviceKind::Dri(_)) => offset,  // GEM_MAP_OFFSET 发的真实文件位置
    _ => 0,                              // RM 的 offset 是 cookie，不是位置
};
// 同一对象映射两次 → 返回同一块（dri_maps 去重）
let region = self.shm.alloc(length, pgprot)?;
window.place(region.offset, length, host_fd, fd_offset, true)?;
```

**读什么**：**缓存属性按设备类型分**（GPU/DRM → WC，control → WB）；
**`fd_offset` 只有 DRM 非 0**。

---

## 6. WindowPlacer：VMM 抽象

**`device/src/shm.rs:612-646`**：

```rust
pub trait WindowPlacer: Send {
    fn place(&self, shm_offset: u64, len: u64, fd: RawFd,
             fd_offset: u64, writable: bool) -> Result<()>;
    fn withdraw(&self, shm_offset: u64, len: u64) -> Result<()>;
    fn place_pool(&self, offset: u64, len: u64, fd: RawFd, addr: u64) -> Result<()> { Err(ENOTSUP) }
    fn withdraw_pool(&self, offset: u64, len: u64) -> Result<()> { Err(ENOTSUP) }
}
```

**`:609-611`**：

> "It is a trait for the reason every VMM concern in this crate is one: **the crate names no VMM**. A transport implements it, and a backend without one keeps its mappings to itself and says so."

**`:616-620`** `fd_offset` 语义：

> "`fd_offset` is zero for every RM mapping — the descriptor names the mapping already, and the offset is a cookie RM chose rather than a position in a file. **A DRM object is the exception**: GEM_MAP_OFFSET hands out a file offset and the memory is only reachable by mapping the node there."

**`:630-632`** `withdraw` **不是 unmap**：

> "Not an unmap: leaving a hole would let a later access reach no mapping at all in a range the memory slot still covers."

---

## 7. window 分配器：三 zone，数字来自 T4 实测

**`device/src/shm.rs:171-177`**：

```rust
pub fn default_1gib() -> Self {
    Self { uc_size: 32 * 1024 * 1024,
           wc_size: 768 * 1024 * 1024,
           wb_size: 224 * 1024 * 1024 }
}
```

**`:141-170`** 的依据 —— **Tesla T4 (580.178.04) 实测 trace**：

| workload | 峰值 WC | 最大单映射 |
|---|---|---|
| `vulkaninfo` | 15.9 MiB | 4 MiB |
| CUDA kernel launch | 67.6 MiB | 56 MiB |
| `h264_nvenc` encode | 116.4 MiB | 56 MiB |
| 三者并发 | **184.6 MiB** | 56 MiB |

旧的 128 MiB WC 被一次 encode 填到 91%、三者并发直接爆 → 改成 ~4× 观测峰值。

**两条诚实标注**：
- window 是 **memfd**，页只在 touch 时 commit，**size 是地址空间不是常驻内存**
- 这些数字是 **floor 不是 bound**：vulkaninfo 只枚举不渲染，4K 游戏会映射更多；且"zone 有足够空闲字节"仍可能因**碎片**拒绝一个大请求

---

## 8. DRM/GEM：guest driver 主动 place

**`driver/virtio_gpu_nv.c:3543-3620`** `nvgpu_gem_place_in_window` —— **两步，都在 owner 的 handle 上**：

```c
if (READ_ONCE(ng->window_valid)) return 0;        // 缓存
mutex_lock(&ng->map_lock);
if (ng->window_valid) { unlock; return 0; }       // 双重检查

mo.handle = ng->host_handle;
ret = nvgpu_ioctl_flat_h(ng->dev, ng->owner_handle,
                         NVGPU_IOCTL_GEM_MAP_OFFSET, &mo, sizeof(mo));
// → mo.offset 是 host 的文件偏移，**永不暴露给 guest 用户态**

req->hdr.handle = cpu_to_le32(ng->owner_handle);
req->size   = obj->size;
req->offset = mo.offset;
req->prot   = 3;
nvgpu_send_recv(...);

ng->window_off = window_off;
ng->mapping_id = resp->mapping_id;
smp_wmb();                                        // offset 先于 flag 可读
WRITE_ONCE(ng->window_valid, true);
```

**`:3537-3541`** 注释说明两步都在 owner handle 上，且 host 偏移不进 guest 用户态。

**`:3632-3661`** `nvgpu_gem_object_mmap` 用 **`io_remap_pfn_range`**（不是 `remap_pfn_range`）：

```c
within = (u64)(vma->vm_pgoff - node_start) << PAGE_SHIFT;
if (within + size > obj->size) return -EINVAL;
nvgpu_gem_place_in_window(ng);
vm_flags_set(vma, VM_IO|VM_PFNMAP|VM_DONTEXPAND|VM_DONTDUMP);
vma->vm_page_prot = pgprot_writecombine(vm_get_page_prot(vma->vm_flags));
return io_remap_pfn_range(vma, vma->vm_start,
                          (nvgpu_gem_phys(ng) + within) >> PAGE_SHIFT, size, ...);
```

**`:3663-3667`** 为什么用 iomem：

> "It is iomem — **there is no struct page behind a PCI window** — so it goes into the iosys_map as such and a caller that cannot handle iomem will say so rather than dereference it."

`nvgpu_gem_vmap`（`:3669-3684`）用 `ioremap_wc`。

---

## 9. aperture：UVM 池的专属区域

**`device/src/nvidia/aperture.rs:20-40`**：

```rust
pub const APERTURE_LEN: u64 = 1 << 30;        // 1 GiB，shm id 2
pub const APERTURE_ALIGN: u64 = 2 << 20;      // 每池 2 MiB 对齐
pub const POOL_MAX_LEN: u64 = APERTURE_LEN;
pub const MAX_POOLS: usize = 64;
pub const MAX_POOL_BYTES: u64 = APERTURE_LEN;
pub const HVA_MIN: u64 = 4 << 30;             // 以下是 VMM 自己的小映射
pub const HVA_MAX: u64 = 1 << 47;             // x86_64 用户 VA 上限
```

**`:3-10`** 为什么池不进 window：

> "Creating a CUDA context makes a UVM semaphore pool at an address the [program chose] … The shared window is none of that: its host address is wherever the VMM reserved it. So **a pool is never placed in the window**. The VMM maps the file at the pool's own address in its own address space and gives that range a memory slot inside a second region, the aperture."

**`:132-191`** `map_uvm_pool`：`sem_pools[(handle, offset)]` 翻译成本文件专属 host VA（避免两文件撞同一地址），
`aperture.admit` 校验，`window.place_pool(pool.offset, pool.len, host_fd, pool.addr)`。

**双重检查**：backend 查这些上限，**VMM 再查一遍**。

---

## 10. 实测印证

**draw 探针全 PASS，像素精确命中回归基准**：
```
GUEST: fence signalled              PASS
GUEST: centre is triangle (red)     PASS  rgba=255,0,0,255
GUEST: corner is clear (blue)       PASS  rgba=0,0,255,255
GUEST: triangle covers ~18%         PASS  red=11858 blue=53678 other=0
```

**曾失败与真因**：`vkCreateInstance → VkResult -9`，`VK_LOADER_DEBUG=all` 才暴露
`Could not get 'vkCreateInstance' via 'vk_icdGetInstanceProcAddr'` —— guest 缺 **libglvnd**。
详见 `labs/setup/TROUBLESHOOTING.md` D4。

---

## 走读产出

1. backend 为什么只能返回偏移？guest 从哪拿基址？
2. window 与 BAR1 是什么关系？为什么 WC 必需？
3. UVM 池为什么需要 aperture？
4. DRM 为什么不能走 recorded 路径？
5. `fd_offset` 什么时候是 0、什么时候是真实偏移？
6. zone 数字从哪来？为什么是 floor 不是 bound？
7. GEM place 为什么两步？host 偏移为什么不暴露？
8. `vm_ops` 无 `.fault` 会导致什么？