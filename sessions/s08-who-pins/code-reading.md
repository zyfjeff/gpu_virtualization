# S8 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. 先读灾难描述（5 min，必读）

| 位置 | 读什么 |
|---|---|
| **`device/src/nvidia/osdesc.rs:1-29`** | 整个模块头注释。**尤其 `:3-7`**："the caller is this backend … RM pin whatever of *this* process's memory sits at that number … **nothing about RM's answer would look wrong**" |
| `ARCHITECTURE.md:78-84` | "Pointers … The memory it points to travels with the request" |
| `driver/virtio_gpu_nv.c:2375-2387` | "Only this side can do it … **FOLL_LONGTERM because RM holds them for the life of the object**" |

## 2. 识别三条 route（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:296-318` | `nvgpu_osdesc_route` / `nvgpu_osdesc` 结构 | 22 个 word 的落点 |
| **`:2536-2566 nvgpu_registration_route`** | 三条 route 的判别；**VID_HEAP 是 union，必须先读 function** | 本讲难点 |
| `:2777-2817 nvgpu_ioctl_maybe_register` | 扁平两条路的入口；`NVGPU_NOT_A_REGISTRATION` 哨兵 | |
| **`:2838-2849`** | 为什么必须在 fd 翻译与 switch **之前**检查 | 否则被别的路径抢走 |
| `:2180-2193` | RM_ALLOC 那条路的入口（**等 nested 拷进来才查**） | 与 alloc_sizes 的依赖 |
| `device/src/nvidia/osdesc.rs:63-89` | **backend 侧 `registration_by_address`，与 guest 逐条镜像** | 回答"backend 怎么认出" |
| `device/src/nvidia/ioctl.rs:542, 615, 637` | backend 三个调用点（**615 传 nested 块**） | |

## 3. pin 与段表（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`:2407-2457 nvgpu_pin_region`** | `pin_user_pages_fast(FOLL_WRITE\|FOLL_LONGTERM)`；整页对齐强制；**short pin 整体失败** | "whole range or it does not happen" |
| `:2413-2427` | 对齐检查、`NVGPU_MAX_PIN_PAGES`(65536) | |
| **`:2468-2512 nvgpu_emit_page_runs`** | `page_to_phys` + 连续合并；**超限拒绝而非截断** | 截断描述的是没要求注册的内存 |
| `:2648-2654` | **`limit` 是最后一字节偏移**，`length = limit+1`；`U64_MAX` 防溢出 | 差一错误高发区 |
| `:2639-2646` | 只接受 `virtual_address` 类型，其余 -ENOTTY | kernel addr/file handle/dma-buf/sg 全拒 |
| `protocol/src/pageruns.rs` 全文 | 格式、`PAGE_RUNS` sentinel、`MAX_RUNS=1024`、`Runs::parse` 的校验 | **count 与字节数必须一致** |

## 4. backend stitch（20 min，本讲另一半）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`device/src/guestmem.rs:133-247 stitch`** | 预检 → `PROT_NONE` 预留 → 逐 run `MAP_SHARED\|MAP_FIXED` | **别名而非拷贝** |
| `:172-178` | **`total == want` 精确相等**；短了/长了各会怎样 | |
| `:214-223` | **run 必须落在同一 region 内**；"the guest is the one that knows its own physical layout" | |
| `:55-80` | `Backing{fd, offset, len}` / `GuestRam` trait | GPA → host fd 的翻译由 transport 提供 |
| `:88-122` | `Stitched` 拥有映射，**析构即 munmap** | |
| **`device/src/nvidia/osdesc.rs:247-251`** | **唯一的改写**：`forwarded[at..at+8] = stitched.addr()` | |
| `:128-168 translate` | 校验 `deep_ptr_offset == PAGE_RUNS`、`Runs::parse` | **识别不依赖 deep block，但翻译依赖** |

## 5. 生命周期与拒绝（15 min）

| 位置 | 读什么 |
|---|---|
| `:2708-2748` | RM status==0 才留 pin；键 `(hclient, hmemory)`；nested 答案回拷到 `pAllocParms` |
| `:2569-2603` | `nvgpu_pin_release` / `nvgpu_pins_drain` |
| `device/src/nvidia/osdesc.rs:296-331` | `registrations.insert` / `release_registrations` / `drop_registrations_for_file` |
| **`:303-308`** | **双方一致的已知缺口**：不跟踪 RM 的级联 free，靠 close 兜底 |
| `:335-375 refuse_registration` | 写 `NV_ERR_NOT_SUPPORTED`(0x56) 进 status，**不返回 errno** |
| primer `:3313-3439` | §12.2-12.5 stitch 三步 / 恰好 / 类型 / 生命周期 |

## 6. 本讲不要读

- window / mmap / ZoneConfig → **S9**
- `nvgpu_ioctl_rm_control` → S7/S16
- osdesc 表的生成（`osdesc_extract.py`）→ **S16**

---

## 走读产出

1. 原样转发 guest 地址，RM 会成功还是失败？为什么这是最危险的？
2. 为什么只有 guest 内核能 pin？backend 缺什么信息？
3. `FOLL_LONGTERM` 为什么必需？它与 managed memory 的需求为何互斥？
4. short pin 为什么必须整体失败？
5. `limit` 与 `length` 差多少？为什么要查 `U64_MAX`？
6. 段表超限为什么拒绝而非截断？
7. `stitch` 为什么先 `PROT_NONE` 预留再 `MAP_FIXED`？
8. backend 怎么认出注册调用？它从 guest 消息里学吗？
9. 两侧释放时机哪三处对齐？共同的缺口是什么？