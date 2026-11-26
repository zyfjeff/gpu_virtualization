# S13 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`
> **primer §7 引 ogkm 580.126.20，且 UVM 完全开源**（与 RM 相反）

## 1. UVM 是什么、为什么独立（15 min）

| 位置 | 读什么 |
|---|---|
| **primer `:1715-2038`** | §7.1 UVM 是什么（**本节出处与其余各节不同：全部引自 ogkm 580.126.20，UVM 完全开源**） |
| **primer `:2025`** | **"RM 核心逻辑已搬到 GSP 固件（闭源），开源的只是外壳；而 UVM 整个是开源的"** |
| primer `:3695-3710` | §14.1 **UVM 是一个独立的 ioctl 世界** |
| `ARCHITECTURE.md:96-109` | UVM aperture、CUDA opt-in（`--caps ...,compute`） |

## 2. 缺页触发链（20 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2039-2409`** | §7.2 **一次缺页的完整触发链** |
| primer `:2049-2052` | **两条来路**：① PCIe MSI/MSI-X → `nvidia_isr()`（`nv.c:2825`）② GSP-RM RPC event → `_kgspRpcMMUFaultQueued()`（`kernel_gsp.c:1046`） |
| primer `:2128-2136` | **"Non-replayable fault handling is split between GSP-RM and the UVM driver"** |
| ogkm `kernel-open/nvidia-uvm/` | **208 个文件**，含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ats_faults.c`（S4 实测） |

## 3. 两个编码陷阱（15 min，本讲最硬的技术点）

| 位置 | 读什么 |
|---|---|
| **`driver/virtio_gpu_nv.c:653-662`** | UVM 把 `_IOC_SIZE` 全填 **0x3000**（上界非真值）；`_IOC_NR` 分不清 `UVM_INITIALIZE(0x30000001)` 与 `UVM_RESERVE_VA(1)` |
| **`device/src/nvidia/files.rs:275-281`** | backend 侧同一论述：曾转发 12288 字节给参数只有 20 字节的命令；手写三个例外表还是错 |
| `:321-326` | `nvgpu_uvm_cmd { num, params_size, fd_kind, fd_at }`，**num 是完整 32 位号** |
| `:2893-2900 nvgpu_find_uvm_cmd` | **全号匹配**，不是 nr |
| `:2909-2921` | 查不到 → `-ENOTTY` |

## 4. 表结构与 fd kind（20 min）

| 位置 | 读什么 |
|---|---|
| **`gen/src/uvm/mod.rs:43-87`** | `Fd{Ctl,Uvm,Foreign}`、`FdSlot{kind,at,handle}`、`UvmCmd{num,params_size,fds}` |
| `mod.rs:38-41` | **kind 不只是"是不是我们的"，还是"必须是哪一种"** |
| `device/src/nvidia/files.rs:288-344` | `write_uvm_section`；**`FdSlot.handle` 不上线**（backend 自用） |
| `files.rs:296-318` | **一条命令最多一个 fd**；超了整条略过 → 拒绝 |
| `gen/src/uvm/mod.rs:286` | 测试 `a_uvm_command_carries_at_most_one` |
| `gen/src/uvm/v595_71_09.rs` | `CMD` 表实例（`UVM_RESERVE_VA` 24B、`UVM_MAP_EXTERNAL_ALLOCATION` 9264B 等） |

## 5. InitFlags 版本漂移（15 min）

| 位置 | 读什么 |
|---|---|
| **`gen/src/uvm/mod.rs:89-134`** | `InitFlags`；**535 mask=0x3 无 pageable bit；615 两个名字同一 bit 0x1**；`ours()` 强制策略 |
| `driver/virtio_gpu_nv.c:2978-2985` | guest 不再自己拼 flags 的 war story（bit 2 在 615 是 DISABLE_PAGEABLE_ACCESS） |
| primer `:3722-3733` | §14.3 **`UVM_INITIALIZE`：flags 由 backend 决定** |

## 6. guest 消费与校验（15 min）

| 位置 | 读什么 |
|---|---|
| **`:2902-2986 nvgpu_uvm_ioctl`** | 三分支：arg==0 零 buffer / fd_kind CTL\|UVM 翻译 / 其余 simple |
| `:2924-2963` | **arg==0 的 UVM_DEINITIALIZE**：copy_from_user 不能给 NULL，但 host 仍要写 rmStatus |
| `:5240-5278` | 解析期校验：**`fd_at + 4 > params_size` → 丢弃这一条** |
| `:5263-5265` | **"The backend is not the thing being defended against here; a wrong answer from anywhere is"** |
| `gen/src/uvm/mod.rs:300-315` | 生成期测试：`at+4 <= params_size`、`handle+4 <= params_size` |

## 7. 本讲不要读

- managed memory 为什么不行 → **S14**
- aperture 映射机制 → **S9**
- osdesc → **S8**

---

## 走读产出

1. UVM 与 RM 解决的问题有何本质不同？为什么导致独立 ioctl 世界？
2. UVM 也在 GSP 上吗？缺页通知的两条来路各是什么？
3. `_IOC_SIZE` 为什么不可信？`_IOC_NR` 为什么会撞？举出具体两个命令。
4. 为什么表里存完整 32 位号？
5. `FdSlot.handle` 为什么不上线？
6. 三种 fd kind 各怎么处理？Foreign 为什么原样转发？
7. 535 与 615 的 InitFlags mask 各是多少？`Option<u64>` 的 None 意味着什么？
8. backend 强制哪些 flags？为什么？
9. 为什么 uvm_cmds 没有 fallback 而 alloc_sizes 有？