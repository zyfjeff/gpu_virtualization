# S9｜为什么帧不能拷贝？

> **Part IV — 数据面** · 约 2h · Tier 1 + Tier 2 实验
> 承接 S8 残留问题：*帧数据不是显式注册的，它怎么从 guest 到达 GPU？*
> **本讲自包含**：所需机制与代码全部写在这里。出处以 `文件:行` 标注。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S1 用带宽论证推出"帧数据必须共享，不能搬运"。S8 展示了共享**用户内存**的机制（pin + GPA + stitch）。

但帧数据走的**不是** osdesc 那条路。渲染一帧时没人调注册 ioctl。而且 S1 实测：**ioctl 次数与工作量无关**，说明帧提交根本不产生 ioctl。

三个问题：

1. **guest 进程 `mmap` 出来的地址，凭什么能读到 host 显存里的字节？** BAR1 是 host 的 PCI 孔径，guest 看不到它。
2. **backend 为什么只能返回"偏移"而不是地址？**
3. **S2 实测 BAR1 只有 256 MiB 而显存 15360 MiB。** 那 15 GiB 怎么被访问？

---

## 2. 第一性原理

### 2.1 带宽论证的兑现

S1 算过：4K RGBA 一帧 33.2 MB，60 fps → **1.99 GB/s**。

若每帧跨界拷贝，VM exit 路径要扛 ~2 GB/s。这不是优化问题，是量级问题。

推论：**必须让两边映射到同一批物理页。** 一次握手，之后零拷贝、零消息。

`ARCHITECTURE.md:38-39` 的实测兑现了这个推论：

> "Over **813,691 measured frames**, the backend handled **one message per 59 frames**."

813691 / 59 ≈ 13791 条消息。若转发 API，这个数会是**数亿**。

**对照传统 virtio：内存所有权方向决定有没有拷贝**【通用背景】

传统 virtio（net/blk）的 buffer 由 **guest 分配**，描述符里是 GPA；而设备 DMA 只认 host 物理地址/IOVA，
不认 GPA。**所有权与可达性分离** → 软件 backend（vhost/tap、QEMU block）必须在 guest 页与设备可达缓冲
之间 bounce 一次 memcpy。拷贝不是实现瑕疵，是结构性必然。

生态的演化方向恰是消除 bounce：**vDPA**（硬件 virtio 环 + IOMMU 把 GPA→HPA 映给设备，NIC 直接 DMA guest buffer）、
**virtio-fs DAX**（映射代替拷贝）。

**所以"拷贝 vs 不拷贝"不是 NIC 与 GPU 的本质差别** —— NIC 在好路径上同样零拷贝。
本质差别是**数据在谁的地盘上**：

| | NIC | GPU |
|---|---|---|
| 工作数据在哪 | **系统内存**（guest RAM 里的 packet buffer） | **显存**（设备本地内存：framebuffer / texture / pushbuffer / 计算结果） |
| 谁是主人 | guest 内存是主人，**设备是访客** | 设备内存是主人，**guest 是访客** |
| 访问方向 | 设备 → guest 内存（NIC 作为 DMA master 来取/放） | guest → 设备内存（guest 要去看设备上的东西） |

**guest RAM 里根本没有 framebuffer。** 所以 GPU 的问题不是"把数据搬过去"，
而是"**guest 怎么访问一块不在自己内存图里的内存**"。

由此推出**两种完全不同的虚拟化需求**：

- **NIC：需要"设备侧的地址翻译"。** 描述符里是 GPA，设备 DMA 只认 HPA/IOVA，
  而 **VMM 本来就有 GPA→HPA 这张表**（guest 内存图是它建的）→ IOMMU/vDPA 能直接解决，**翻译能力是现成的**。
- **GPU：需要"guest 侧的映射建立"。** 显存由 **host RM 分配和管理**，**不在 VMM 的内存图里**，
  VMM **没有现成表可查**。guest 拿到的是偏移/句柄，必须**新建一个映射**才能访问 → 这就是 window/aperture。

> **NIC 虚拟化是把已有的翻译能力接给设备；GPU 虚拟化是凭空建立一条 guest 到设备内存的通路。**
> 前者有表可用，后者没有。

本项目把零拷贝做到 GPU，但 GPU 还有个 NIC 没有的障碍 —— **连"设备侧翻译"这条路也被堵了**：

| | NIC | NVIDIA GPU |
|---|---|---|
| DMA 地址翻译在哪 | IOMMU（标准、公开） | **GPU 自己的 MMU（GMMU）** |
| 页表谁管 | 内核 IOMMU 子系统 | **闭源 RM/GSP** |
| 任意 guest 页能否直接设备可达 | 能（建 IOMMU 映射即可） | **不能**——必须经驱动 ABI 注册/pin/映射 |

所以"guest 分配、设备直读"（vDPA 式）在 NVIDIA 上走不通。本项目的解法是**反转所有权**：

- 数据面内存（VRAM/pushbuffer/USERD）由 **backend 经真 RM 分配**，guest 映射 window → GPU 直接 DMA，零拷贝
- 反向（guest 进程内存注册给 RM）也不拷贝：guest 内核 pin → GPA runs → backend stitch 别名（S8），同一批物理页

> **传统 virtio = guest 拥有、host bounce；本项目 = 设备能在谁的地址空间 DMA，就由谁分配，另一方映射。**
> 这是 S7"三层翻译"与 S8"只能 guest 内核 pin"的硬件侧根源。全景对比见 `reference/virt-routes.md` §3。

### 2.2 为什么 backend 只能返回偏移

约束：**backend 不知道 window 在哪。**

- window 是 VMM 在 guest 物理地址空间铺的一段
- 它的基址由**总线/PCI 配置**决定
- backend 是 host 上一个独立进程，**从未被告知**这个地址

而 guest driver **知道** —— 因为 window 是它自己设备的 virtio shm region，基址从自己的 PCI 配置读出来（`virtio_get_shm_region`）。

推论：**分工必然是"backend 给偏移，guest 加基址"。**

`driver/virtio_gpu_nv.c:3074-3079`：

> "What the backend returns is an offset within the shared window, **not a guest physical address**. It cannot return an address: the bus decides where the window sits, and the backend is a separate process that is never told. This side knows, because the window is a region of this device and the address came out of its own PCI configuration."

### 2.3 BAR1 是孔径 → window 是它的替身

S2 实测 BAR1 = 256 MiB ≪ VRAM 15360 MiB。RM 通过 BAR1 页表把"当时需要 CPU 访问的那部分 FB"映射进窗口。

**在 VM 里，guest 看不到 host 的 BAR1。** 所以本项目造了一个**替身孔径**：window。

| | 裸机 | VM |
|---|---|---|
| CPU 访问显存的窗口 | **BAR1**（host PCI 孔径，有页表） | **window**（virtio shm region） |
| 谁建页表 | host RM | backend 通过 `WindowPlacer` 让 VMM 贴映射 |
| 窗口大小 | 256 MiB（可 Resizable BAR 放大） | **1 GiB**（创建 VM 时固定） |
| 映射类型 | write-combine（MMIO 必需） | write-combine（同理） |

**判据不是"哪块内存"，而是"这块内存设备是否也在写、是否 coherent"**：

- **window** 映射的是**显存替身** —— GPU 也在写、PCIe 上非 coherent → **WC**
- **aperture** 映射的是 **host 内核的普通内存**（UVM 信号量池）—— coherent → **WB**

代码注释原话（`driver/virtio_gpu_nv.c:3045-3049`）："It is the host kernel's ordinary memory, so it is mapped write-back."

WC 为什么必需、以及它的代价（弱序、敲 doorbell 前必须 `sfence`）见 **S2 §2.4**。

### 2.4 为什么 UVM 信号量池需要第二块区域

window 只能给"window 内某偏移"。但 CUDA 的信号量池要求映射在**程序选定的那个 host 地址**上，UVM 只接受恰好在那里的映射。

推论：window 给不了这种语义 → 需要第二块区域 **aperture**，VMM 给每个池一个专属 memory slot，映射在它要求的地址上。

`ARCHITECTURE.md:98-106`。池上限 64 个、总量 1 GiB（= aperture 大小，也是单池上限），**backend 查一遍、VMM 再查一遍**。

---

## 3. 代码印证

### 3.1 两块 shm region

probe 期（`:5763-5778`）：

```c
virtio_get_shm_region(vdev, &dev->window,   NVGPU_SHM_ID);          // id 1
virtio_get_shm_region(vdev, &dev->aperture, NVGPU_SHM_ID_APERTURE); // id 2
```

window 没有 → 设备内存可映射但 guest 够不着；aperture 没有 → CUDA 建不了 context。

### 3.2 guest mmap 的两条路

`nvgpu_mmap @ :3012`

```
发 MMAP{size, offset=vm_pgoff<<PAGE_SHIFT, prot}
vm_flags_set(VM_IO | VM_PFNMAP | VM_DONTEXPAND | VM_DONTDUMP)

路 A — UVM 文件（aperture，write-back）:
  window_off = resp.guest_phys_addr      // 实为 aperture 内偏移
  校验 aperture.len && window_off+size <= aperture.len
  remap_pfn_range(vma, vm_start,
                  (aperture.addr + window_off) >> PAGE_SHIFT, size, vm_page_prot)

路 B — 设备内存（window，write-combine）:
  vm_page_prot = pgprot_writecombine(...)
  window_off = resp.guest_phys_addr
  校验 window_off+size <= window.len
  remap_pfn_range(vma, vm_start,
                  (window.addr + window_off) >> PAGE_SHIFT, size, vm_page_prot)
```

**关键就是 `基址 + 偏移` 这一步**，印证 §2.2。

### 3.3 `VM_PFNMAP` + 无 `.fault`：一次性页表

`nvgpu_vm_ops @ :3008` **只有 `.close`**：

```c
static const struct vm_operations_struct nvgpu_vm_ops = { .close = nvgpu_vma_close };
```

配合 `remap_pfn_range` + `VM_PFNMAP` → **页表一次性建好，之后缺页不会按需填充**。

**这正是 S14 要讲的 managed memory 缺陷的机制根源。** 本讲先埋下。

### 3.4 backend 的四条路径

`device/src/nvidia/window.rs:16 handle_mmap`

```
UVM 文件    → map_uvm_pool(size, offset)      (aperture)
DRM 节点    → map_unrecorded(size, offset)    (window，不查记录)
有记录的 RM → active_maps.find_by_fd_handle() (window，查记录)
无记录的 RM → map_unrecorded(size, offset)    (window，兜底)
```

**为什么 DRM 必须走 unrecorded**（`:22-28`）：DRM bookkeeping 按 file 键，一次 open 持有该 client 所有对象 → 第二个对象的 mmap 会撞第一个的 entry，**把第一个对象的内存交回去**。所以 DRM 改用 **offset 区分对象**。

**为什么无记录的 RM 也走 unrecorded**（`:45-59`）：`RM_ALLOC_MEMORY` 也会 arm 映射，而 backend 记录只覆盖 `RM_MAP_MEMORY`。与其猜哪个 ioctl arm 了它，不如**让内核回答**：

> "Which ioctl armed it is the driver's business, not ours. … that answer is **better than our records**, because the driver is the one keeping them."

### 3.5 `WindowPlacer`：VMM 抽象

`device/src/shm.rs:612`

```rust
pub trait WindowPlacer: Send {
    fn place(&self, shm_offset: u64, len: u64, fd: RawFd,
             fd_offset: u64, writable: bool) -> Result<()>;
    fn withdraw(&self, shm_offset: u64, len: u64) -> Result<()>;
    fn place_pool(&self, offset: u64, len: u64, fd: RawFd, addr: u64) -> Result<()>;
    fn withdraw_pool(&self, offset: u64, len: u64) -> Result<()>;
}
```

`:609-611`：**"It is a trait for the reason every VMM concern in this crate is one: the crate names no VMM."**

`fd_offset` 语义（`:616-620`）：**RM 映射一律 0**（offset 是 cookie 不是文件位置）；**只有 DRM 例外**（GEM_MAP_OFFSET 发的是真文件偏移）。

`withdraw` **不是 unmap**（`:630-632`）："leaving a hole would let a later access reach no mapping at all in a range the memory slot still covers"。

### 3.6 window 分配器：三 zone 的 memfd，数字来自 T4 实测

`device/src/shm.rs:171-177`

| zone | 默认 | 用途 |
|---|---|---|
| UC | 32 MiB | 实测从未用到 |
| **WC** | **768 MiB** | 所有实测映射都落这里 |
| WB | 224 MiB | control 设备的系统内存 |

`:141-170` 的数字来自 **Tesla T4 (580.178.04) 实测 trace**：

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

### 3.7 DRM/GEM 路径：guest driver 主动 place

`nvgpu_gem_place_in_window @ :3543` —— **两步，都在 owner 的 handle 上**：

```
① nvgpu_ioctl_flat_h(owner_handle, GEM_MAP_OFFSET, {handle=host_handle})
     → mo.offset（host 的文件偏移，**永不暴露给 guest 用户态**）
② MMAP{size=obj->size, offset=mo.offset, prot=3}
     → backend map_unrecorded，fd_offset=mo.offset
③ 缓存 ng->window_off / mapping_id；smp_wmb；window_valid=true
```

然后 `nvgpu_gem_object_mmap @ :3632` 用 **`io_remap_pfn_range`**（不是 `remap_pfn_range`），因为 PCI window 后面**没有 struct page**，是 iomem。`nvgpu_gem_vmap` 用 `ioremap_wc`，标成 iomem 让不能处理的调用方自己说。

`window_valid` 缓存 + `map_lock` 双重检查 → **一个对象只 place 一次**，node 自己的 mmap 与 dma-buf 导入方的 mmap 共用同一块 window。

---

## 4. 实验

### 4.1 Tier 1（裸机）：量化拷贝带宽

```sh
cd labs/baremetal/s09-bandwidth
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

**实测结果（Tesla T4，256 MiB buffer，20 次迭代）**：

| 路径 | 耗时 | 带宽 |
|---|---|---|
| H2D pageable | 47.389 ms | **5.66 GB/s** |
| H2D pinned | 43.257 ms | **6.21 GB/s** |
| D2H pageable | 44.649 ms | **6.01 GB/s** |
| D2H pinned | 40.665 ms | **6.60 GB/s** |
| CPU memcpy | 44.998 ms | **5.97 GB/s** |

**对照帧需求**：4K RGBA 一帧 33.2 MB，60 fps → **1.99 GB/s**

#### 判读：单流带宽不是瓶颈

**6 GB/s > 1.99 GB/s。** 单条 4K 流的拷贝带宽**在这台机器上并不是瓶颈**。

所以"任何要求帧数据每次提交都跨界拷贝的方案，都要在 VM exit 路径上扛 ~2 GB/s，这不是优化问题而是量级问题"——**这个说法不成立**，不能当作否证理由。

**那为什么仍然必须共享？真正的理由有四条，且都不是"单流带宽不够"：**

1. **VM 跨界不是裸机拷贝。** 上表是**裸机上界**。VM 里一次"拷贝"要变成：guest 用户态 → guest 内核 → virtqueue → backend → host 拷贝，**多次 memcpy + VM exit + 序列化**。有效带宽远低于 6 GB/s，且延迟大增。

2. **聚合需求，不是单流。** `README.md` 实测 **12 个 VM 共享一张卡**，各自编码 720p60。12 条流聚合起来远超单流；再叠加每个 VM 的多缓冲、readback、compositor 合成，总需求是单流的数倍。

3. **能力论证（比带宽更硬）。** `ARCHITECTURE.md:43-45`：转发 API 时 **host 拥有 buffer，guest 拿不到真实 GPU 指针** → guest 里的 compositor 无法追踪 buffer，**guest 无法本地做 NVENC 编码**。这是**能不能做**的问题，不是快不快的问题。带宽再够也解决不了。

4. **延迟与 CPU 成本。** `README.md` 强调 "**Same CPU cost** as running on the host"。逐帧拷贝要烧 CPU 做 memcpy；共享映射则零 CPU 拷贝成本。S10 会看到 CPU 成本如何成为真正的约束。

**论断**：

> 共享物理页的理由**不是"单流拷贝带宽不够"**（实测够），
> 而是 **① VM 跨界放大成本 ② 多 VM 聚合需求 ③ guest 必须持有真实 GPU 指针才能本地编码/合成 ④ 零 CPU 拷贝成本**。
> 其中 **③ 是能力问题，最硬** —— 它无法靠提升带宽解决。

### 4.2 Tier 2（VM，需实验 0 环境）：四条 mmap 路径 + 渲染回归

**复用项目探针**：

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe guest-probe-draw.sh guest-probe-vulkan.sh rig-probe-cuda.sh
```

**`guest-probe-draw.sh` 的通过判据极其严格**（`scripts/rig/README.md`）：

> "every line PASS, and **`red=11858 blue=53678 other=0`**. The regression check for rendering: **those numbers do not move**."

这是**像素级回归基准** —— 共享映射若错一页，颜色计数就会变。

| 观察点 | 预期 |
|---|---|
| window 基址与大小 | guest dmesg `window at %pa, %llu bytes` |
| 四条路径各自的缓存属性 | GPU/DRM → WC；control/UVM → WB |
| `guest_phys_addr` 是偏移 | 加上 `window.addr` 才是 GPA |
| 渲染回归 | `red=11858 blue=53678 other=0` |

> T2 环境状态见 [`SETUP.md`](../../SETUP.md)。

---

## 5. 残留问题

数据面清楚了：一次握手换永久共享，帧不跨界。

但 S1 的论断还有一半没兑现：

> **GPU 画完一帧，guest 怎么知道？**
>
> 中断是 **host 的** —— GPU 的 MSI/MSI-X 打到 host 内核。guest 收不到。
> 而 NVIDIA UMD 在帧末要**等 GPU 完成**。
>
> 如果 guest 不知道何时完成，它只能**轮询**。轮询一个永远"就绪"的描述符会怎样？

→ **S10｜中断在 host，guest 怎么等？**

---

## 附：本讲的第一性原理链条

```
帧数据 ~2 GB/s（S1）
  → 但 S9 实测裸机拷贝 ~6 GB/s **高于**单流需求
  → **"单流带宽不够"不成立**
  → 真正理由：① VM 跨界放大成本 ② 多 VM 聚合（实测 12 VM 共享一卡）
             ③ **guest 必须持真实 GPU 指针才能本地编码/合成**（能力问题，最硬）
             ④ 零 CPU 拷贝成本
  → 共享物理页 → 一次握手换永久共享 → 813691 帧 / 59 帧一条消息

backend 不知道 window 基址（总线决定，它是独立进程从未被告知）
  → 只能返回偏移
  → guest 从自己 PCI 配置读到基址 → 相加 → remap_pfn_range

BAR1 是 host 的孔径，guest 看不到
  → 造替身孔径 window（virtio shm region）
  → write-combine 是这类孔径的必需映射类型，不是优化

UVM 池要求"指定 host 地址"语义
  → window 给不了 → 第二块区域 aperture + 每池专属 slot
  → write-back（host 普通内存，非显存）

remap_pfn_range + VM_PFNMAP + vm_ops 无 .fault
  → 页表一次性 → 缺页不能按需填充
      → S14 的 managed memory 缺陷根源

window 大小固定、是 memfd（地址空间非常驻）
  → zone 划分靠实测（T4 trace），且是 floor 不是 bound
  → 碎片可能让"总空闲够"仍拒绝大请求
```