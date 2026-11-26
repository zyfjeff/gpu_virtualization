# S9 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. guest mmap（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:243-267` | `nvgpu_mmap_req/resp`、`munmap_req/resp` | **`guest_phys_addr` 字段名有误导性，实为偏移** |
| **`:3012-3112 nvgpu_mmap`** | 两条路：UVM→aperture(WB)、设备→window(WC) | 核心 |
| **`:3074-3079`** | **"backend 不能返回地址：总线决定 window 位置，它是独立进程从未被告知"** | §2.2 的出处 |
| `:3045-3049` | UVM 池为什么不在 window（需"指定地址"语义） | |
| `:3043` | `VM_IO\|VM_PFNMAP\|VM_DONTEXPAND\|VM_DONTDUMP` | **S14 伏笔** |
| **`:3008-3010`** | **`nvgpu_vm_ops` 只有 `.close`，无 `.fault`** | S14 根源 |
| `:2990-3006 nvgpu_vma_close` | 发 MUNMAP{mapping_id} | |
| `:5763-5778` | probe 期 `virtio_get_shm_region` 取 window/aperture | 基址来源 |

## 2. backend 四条路径（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`device/src/nvidia/window.rs:16-100 handle_mmap`** | 按 handle_kind 分流 | |
| `:22-28` | **DRM 为什么必须走 unrecorded**（按 file 键会撞对象） | |
| `:45-59` | **无记录也走 unrecorded**："that answer is better than our records" | 让内核回答 |
| `:68-82` | recorded 路径；**映射很少整页**（usermode aperture 0xc70 字节），按页向上取整放行 | |
| **`:107-225 map_unrecorded`** | pgprot 按设备类型；**`fd_offset`：DRM=offset，其余=0**；`dri_maps` 去重 | |
| `:227+ handle_munmap` | 释放 | |

## 3. WindowPlacer 与 zone（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`device/src/shm.rs:605-646`** | `WindowPlacer` trait；**"the crate names no VMM"**；`place`/`withdraw`/`place_pool`/`withdraw_pool` | VMM 抽象 |
| `:616-620` | **`fd_offset` 语义**：RM 一律 0（cookie），DRM 例外（真文件位置） | |
| `:630-632` | **`withdraw` 不是 unmap**（留洞会让后续访问落到无映射） | |
| **`:141-177`** | **`ZoneConfig::default_1gib` 的数字来自 Tesla T4 实测 trace** | 本机同款卡 |
| `:161-170` | **memfd：size 是地址空间非常驻**；**floor 不是 bound**；碎片问题 | 诚实标注 |
| `:291-326` | `ShmAllocator::alloc/free` | |

## 4. DRM/GEM 路径（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`:3543-3620 nvgpu_gem_place_in_window`** | **两步都在 owner handle 上**：GEM_MAP_OFFSET → MMAP；`window_valid` 缓存 + `map_lock` | guest driver **主动** place |
| `:3537-3541` | **host 偏移永不进 guest 用户态** | |
| `:3623-3625 nvgpu_gem_phys` | `window.addr + window_off` | |
| `:3632-3661 nvgpu_gem_object_mmap` | **`io_remap_pfn_range`**；`vm_pgoff` 减 `node_start` | PCI window 后无 struct page |
| `:3669-3691` | `vmap` 用 `ioremap_wc`，标 iomem | |
| `:3702-3786` | dma-buf map/unmap/export | compositor 共享 |

## 5. aperture（10 min）

| 位置 | 读什么 |
|---|---|
| `device/src/nvidia/aperture.rs:1-40` | 为什么池不进 window；`APERTURE_LEN=1GiB`、`ALIGN=2MiB`、`MAX_POOLS=64`、`HVA_MIN=4GiB`、`HVA_MAX=2^47` |
| `:132-191 map_uvm_pool` | `sem_pools` 翻译（避免两文件撞同一 host VA）；`admit` 校验；`place_pool` |
| primer `:3500-3569` | §12.8 地址怪癖、**§12.9 每 UVM file 一个 slot 的多 GPU bug**（本机 2 卡可复现） |

## 6. 本讲不要读

- `nvgpu_dri_init` / 假 PCI / 假 sysfs 的实现细节 → 选读（S2 已列入口）
- stitch / osdesc → **S8**
- event/poll → **S10**

---

## 走读产出

1. backend 为什么只能返回偏移？guest 从哪拿到基址？
2. window 与 BAR1 是什么关系？为什么 WC 是必需而非优化？
3. UVM 池为什么需要 aperture 而非 window？
4. DRM 为什么不能走 recorded 路径？
5. `fd_offset` 什么时候是 0、什么时候是真实偏移？
6. zone 划分的数字从哪来？为什么是 floor 不是 bound？
7. GEM place 为什么是两步？host 偏移为什么不暴露给 guest？
8. `vm_ops` 无 `.fault` 会导致什么？（S14 预告）