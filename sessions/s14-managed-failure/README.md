# S14｜一个第一性原理的失败：为什么 `cudaMallocManaged` 不能用？

> **Part VI — 收束：失败、边界、演化** · 约 2h · Tier 1 + Tier 2 实验
> 承接 S13 残留问题：*managed memory 的症状为什么那么怪？是 bug 还是必然？*
> 复用来源：`ARCHITECTURE.md:111-118, 173-185`、`docs/managed-memory-coherence.md`（2025 行，含 §0.11）
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

`ARCHITECTURE.md:173-185` 把 unified memory 列为"不能做"，而且措辞很特别：

> "**Unified memory is the quiet one, which is what makes it dangerous**: a CPU write to a managed buffer reaches the GPU correctly, but a CPU read of what the GPU wrote comes back **stale or zero**, with **no error from the driver, no `Xid` and nothing in the backend's log**."

三个问题：

1. **为什么"写能到、读不回"？** 这个不对称从哪来？
2. **为什么一点错误都没有？** 前面十几讲见了很多静默失败，但这个尤其安静。
3. **这是实现 bug，还是第一性原理的必然？** 换句话说：**修得好吗？**

第 3 问是本讲的核心。答案会决定你怎么看待整个项目的边界。

---

## 2. 第一性原理

### 2.1 managed memory 的承诺要求什么

`cudaMallocManaged` 承诺：一个指针，CPU 和 GPU 都能访问，**页在两边之间按需迁移**。

要实现它，必须支持：

```
GPU 访问一个当前在 CPU 侧的页
  → GPU MMU 缺页
  → UVM 把页迁移到显存
  → **撤销 CPU 侧对该页的映射**（否则 CPU 还能读到旧副本）
  → GPU 写它

CPU 随后读该页
  → CPU 缺页
  → UVM 把页迁回系统内存
  → **重建 CPU 侧映射**
  → CPU 读到新值
```

**关键在最后两步：CPU 侧映射必须能被撤销、且能按需重建。**

### 2.2 本项目的映射是怎么建的

S9 讲过：`nvgpu_mmap` 用 **`remap_pfn_range`** + **`VM_PFNMAP`**，而 `nvgpu_vm_ops` **只有 `.close`，没有 `.fault`**（`:3008-3010`）。

```c
static const struct vm_operations_struct nvgpu_vm_ops = {
    .close = nvgpu_vma_close,
};
```

推论链：

```
remap_pfn_range 一次性建好页表
  + VM_PFNMAP（告诉内核这是 PFN 映射，不要管 struct page）
  + vm_ops 无 .fault
  → **缺页时内核不会调用任何 handler 来重建映射**
  → 映射是 up-front 的、不可再生的
```

`ARCHITECTURE.md:113-118`：

> "When the GPU later takes a page, UVM revokes the backend's mapping of it and **nothing revokes the guest's**, and the guest **cannot ask for the page back** — its mappings are all built up front (`remap_pfn_range`, and its `vm_ops` has no `.fault`). So a managed page the GPU has written is never brought back."

### 2.3 于是不对称是必然的

| 方向 | 发生什么 | 结果 |
|---|---|---|
| **CPU 写 → GPU 读** | 页还在 CPU 侧（或已映射进 aperture），GPU 通过 backend 的别名映射读到 | **正确** |
| **GPU 写 → CPU 读** | UVM 把页迁到显存，撤销 **backend** 的映射；**guest 的映射没人撤销也没法重建** | guest 仍指向旧物理页 → **陈旧值或零** |

**而且没有任何一方认为出了错**：
- guest 内核：页表还在，读操作合法完成
- backend：UVM 正常撤销了它的映射，这是预期行为
- host RM / UVM：迁移成功，返回 NV_OK
- GPU：写成功

**四方都"成功"，但语义错了。** 这就是为什么无 errno、无 Xid、无日志。

### 2.4 为什么"只在 CPU 填"的 sample 能过

`ARCHITECTURE.md:177-180`：

> "Samples that only fill managed memory on the CPU and copy results back explicitly pass; ones that read GPU-written managed memory directly (`systemWideAtomics`, `UnifiedMemoryPerf`) **compute with wrong values**."

- **只 CPU 填 + 显式 `cudaMemcpy` 读回**：走的是 S7 的"拷内容"路径或显式拷贝，不依赖按需重建 → **过**
- **直接读 GPU 写过的 managed 内存**：依赖 §2.1 的最后两步 → **算错**

**所以"测试通过"不代表功能正确。** 这是本讲最重要的方法论教训。

### 2.5 修得好吗

`docs/managed-memory-coherence.md`（2025 行）专门推演了这件事，包括 **§0.11 记录了一个"造了、测了、不工作"的背景修复**。

`ARCHITECTURE.md:181-185`：

> "What a fix would take — and **what it could never fix** — is worked out in `docs/managed-memory-coherence.md`, which also records a background repair that was built and measured and **does not work** (§0.11). The backend does now *detect* a page leaving the CPU and logs it."

**结论：这不是可以顺手修的 bug，是映射模型的固有约束。** 要支持它，需要 guest 侧映射能按需重建（`.fault` handler + 与 host UVM 的迁移协议联动），那是另一个量级的工程。

**当前能做的诚实处理**：
1. 明确列为不支持
2. backend **检测**页离开 CPU 并记日志（把"静默"变成"可观测"）
3. 告诉用户：**用显式 `cudaMemcpy` 读回 managed 结果**

---

## 3. 代码印证

### 3.1 一次性页表的三件套

| 位置 | 内容 |
|---|---|
| `driver/virtio_gpu_nv.c:3043` | `vm_flags_set(vma, VM_IO \| VM_PFNMAP \| VM_DONTEXPAND \| VM_DONTDUMP)` |
| `:3061-3063` / `:3099-3101` | `remap_pfn_range(...)`（aperture / window 两条路） |
| `:3008-3010` | **`nvgpu_vm_ops` 只有 `.close`** |
| `:3655-3660` | GEM 路径用 `io_remap_pfn_range`，同样无 `.fault` |

**四处映射入口，无一例外都是 up-front。**

### 3.2 与 osdesc 的区别（不要混淆）

S8 的 osdesc 注册**也是共享物理页**，为什么它没有这个问题？

| | osdesc（S8） | managed memory |
|---|---|---|
| 语义 | **显式注册**一段用户内存给 GPU | **按需迁移**，页在两边移动 |
| 页会移动吗 | **不会** —— `FOLL_LONGTERM` pin 住，禁止迁移 | **会** —— 迁移是它的核心功能 |
| 映射需要重建吗 | 不需要 | **需要** |

**`FOLL_LONGTERM` 恰恰是禁止迁移的。** 所以 osdesc 与 managed memory 在需求上是**互斥**的：一个要求页不动，一个要求页能动。

**这是本讲最关键的区分**：不是"共享内存都有问题"，而是"**要求页移动的共享**才有问题"。

### 3.3 aperture 里的 managed range

`ARCHITECTURE.md:111-113`：

> "**Every mapping of the UVM file lands in the aperture, not only semaphore pools**: a managed range is placed there too. Placing it brings the pages to the CPU once, while the range is still empty, which is why filling a managed buffer on the CPU works. **Doing it *again* is what's missing.**"

**"一次可以，再一次不行"** —— 精确对应 §2.2 的"up-front 不可再生"。

### 3.4 项目怎么把它变成可观测

backend 现在**检测页离开 CPU 并记日志**。这是把"四方都成功的静默错误"变成"至少有一方知道"。

**课程方法论**：不能修的问题，至少要让它**不静默**。这与 S10 的"症状是性能更好"、S2 的"缺 libdrm 不报错"是同一主题。

---

## 4. 实验

### 4.1 Tier 1（裸机）：确认裸机上 managed memory 是正常的

**这是对照组，必须先做。** 否则无法区分"本项目的问题"与"CUDA/驱动的问题"。

```sh
cd labs/baremetal/s14-managed-memory
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

程序做三件事：
1. `cudaMallocManaged` 一块 buffer
2. **CPU 填** → GPU 读 → 显式 `cudaMemcpy` 读回 → 校验（**预期正确**）
3. **GPU 写** → **CPU 直接读**（不显式拷贝）→ 校验（**裸机预期正确**）

**裸机上第 3 步应该正确** —— 因为裸机 UVM 有完整的缺页处理与映射重建。

### 4.2 Tier 2（VM）：复现 stale read

同一程序在 guest 里跑，**第 3 步预期失败**（读到陈旧值或零），且**无任何错误返回**。

| 观察点 | 裸机 | VM |
|---|---|---|
| 第 2 步（CPU 填 + 显式拷贝读回） | 正确 | **正确** |
| 第 3 步（GPU 写 + CPU 直接读） | 正确 | **陈旧/零** |
| CUDA 错误码 | 无 | **无** |
| backend 日志 | — | 可能有"页离开 CPU"的检测日志 |

**判读**：若 VM 里第 3 步也正确，说明该配置下页没被迁移（buffer 太小 / 访问模式没触发），**加大 buffer 或改访问模式再试**。

### 4.3 用项目自带的样本对照

`ARCHITECTURE.md:178-180` 点名两个 CUDA sample：
- **`systemWideAtomics`** —— 直接读 GPU 写过的 managed 内存 → **算错**
- **`UnifiedMemoryPerf`** —— 同样 → **算错**

而"只 CPU 填 + 显式拷贝"的 sample → **过**。

**这就是 §2.4 的实证：测试通过 ≠ 功能正确。**

> 本机**无 CUDA samples**（S2 实测），需自行获取或用最小程序复现。

---

## 5. 残留问题

managed memory 的失败是**映射模型的固有约束**，不是可顺手修的 bug。项目诚实地列出它、检测它、给出 workaround。

但这引出一个更大的问题：

> **本项目的隔离边界到底在哪？**
>
> `ARCHITECTURE.md:167-171` 说："**It isn't hardware isolation.** There's no IOMMU between guest GPU work and the host. The GPU's own MMU separates them, so **the host NVIDIA driver is part of the trusted base**."
>
> 而 backend 以**服务账号**跑在 host 上 —— RM 会答应它很多请求，那些请求若来自 guest 自己的 uid 会被拒。
>
> **那 guest 能不能通过 backend 做到它在裸机上做不到的事？**

→ **S15｜这不是硬件隔离 —— 信任边界与权限重放**

---

## 附：本讲的第一性原理链条

```
managed memory 承诺"页按需迁移"
  → 要求 CPU 侧映射可撤销 + 可重建
  → 需要 .fault handler 与 host UVM 迁移协议联动

本项目用 remap_pfn_range + VM_PFNMAP + vm_ops 无 .fault
  → 页表 up-front、不可再生
  → GPU 取页时 UVM 撤销 backend 映射，**没人撤销 guest 的，也没法重建**
      → CPU 写→GPU 读：正确（页还在）
      → GPU 写→CPU 读：**陈旧/零**
      → 四方都返回成功 → **无 errno / 无 Xid / 无日志**

osdesc 用 FOLL_LONGTERM **禁止迁移**
  → 与 managed memory 的需求**互斥**
  → 不是"共享内存都有问题"，是"要求页移动的共享"才有问题

只 CPU 填 + 显式拷贝的 sample 能过
  → **测试通过 ≠ 功能正确**

修不好（§0.11 造了测了不工作）
  → 诚实处理：列为不支持 + backend 检测并记日志 + 告知用显式 cudaMemcpy
      → **不能修的问题，至少要让它不静默**
```