# S14 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。
> 专题深读：`docs/managed-memory-coherence.md`（2025 行，含 §0.11 那个"造了测了不工作"的背景修复）。

---

## 1. 症状描述

**`ARCHITECTURE.md:173-185`**：

> "**No unified memory** (`cudaMallocManaged`), MIG or SR-IOV (out of scope for now). **Unified memory is the quiet one, which is what makes it dangerous**: a CPU write to a managed buffer reaches the GPU correctly, but a CPU read of what the GPU wrote comes back **stale or zero**, with **no error from the driver, no `Xid` and nothing in the backend's log**. Samples that only fill managed memory on the CPU and copy results back explicitly pass; ones that read GPU-written managed memory directly (`systemWideAtomics`, `UnifiedMemoryPerf`) **compute with wrong values**. Until pages migrate on demand, read managed results back with an explicit `cudaMemcpy`. What a fix would take — and **what it could never fix** — is worked out in `docs/managed-memory-coherence.md`, which also records a background repair that was built and measured and **does not work** (§0.11). **The backend does now *detect* a page leaving the CPU and logs it.**"

---

## 2. 机制根源：一次性页表

**`ARCHITECTURE.md:111-118`**：

> "**Every mapping of the UVM file lands in the aperture, not only semaphore pools**: a managed range is placed there too. Placing it brings the pages to the CPU once, while the range is still empty, which is why filling a managed buffer on the CPU works. **Doing it *again* is what's missing.** When the GPU later takes a page, UVM revokes the backend's mapping of it and **nothing revokes the guest's**, and the guest **cannot ask for the page back** — its mappings are all built up front (`remap_pfn_range`, and its `vm_ops` has no `.fault`). So a managed page the GPU has written is never brought back."

**代码三件套**：

| 位置 | 内容 |
|---|---|
| `driver/virtio_gpu_nv.c:3043` | `vm_flags_set(vma, VM_IO \| VM_PFNMAP \| VM_DONTEXPAND \| VM_DONTDUMP)` |
| `:3061-3063` / `:3099-3101` | `remap_pfn_range(...)`（aperture / window 两条路） |
| **`:3008-3010`** | **`nvgpu_vm_ops` 只有 `.close`** |
| `:3655-3660` | GEM 路径 `io_remap_pfn_range`，同样无 `.fault` |

```c
static const struct vm_operations_struct nvgpu_vm_ops = {
    .close = nvgpu_vma_close,
};
```

**读什么**：**四处映射入口无一例外都是 up-front**。
`remap_pfn_range` + `VM_PFNMAP` + 无 `.fault` → **缺页时内核不会调任何 handler 重建映射**。

---

## 3. 不对称是必然的

| 方向 | 发生什么 | 结果 |
|---|---|---|
| **CPU 写 → GPU 读** | 页还在 CPU 侧（或已映射进 aperture），GPU 通过 backend 的别名映射读到 | **正确** |
| **GPU 写 → CPU 读** | UVM 把页迁到显存，撤销 **backend** 的映射；**guest 的映射没人撤销也没法重建** | guest 仍指向旧物理页 → **陈旧/零** |

**而且没有任何一方认为出了错**：
- guest 内核：页表还在，读操作合法完成
- backend：UVM 正常撤销了它的映射，这是预期行为
- host RM / UVM：迁移成功，返回 NV_OK
- GPU：写成功

**四方都"成功"，但语义错了。** 这就是为什么无 errno、无 Xid、无日志。

---

## 4. 与 osdesc 的关键区分（不要混淆）

| | osdesc（S8） | managed memory |
|---|---|---|
| 语义 | **显式注册**一段用户内存给 GPU | **按需迁移**，页在两边移动 |
| 页会移动吗 | **不会** —— `FOLL_LONGTERM` pin 住，禁止迁移 | **会** —— 迁移是核心功能 |
| 映射需要重建吗 | 不需要 | **需要** |

**`driver/virtio_gpu_nv.c:2440-2441`**：
```c
got = pin_user_pages_fast(uaddr, npages, FOLL_WRITE | FOLL_LONGTERM, pin->pages);
```

**`:2382-2386`** 注释：

> "an unpinned page can be migrated or swapped, and the GPU would then be reading whatever took its place. **`FOLL_LONGTERM` because RM holds them for the life of the object**, not for the length of the call."

**读什么**：**`FOLL_LONGTERM` 恰恰是禁止迁移的。**
osdesc 与 managed memory 在需求上**互斥**：一个要求页不动，一个要求页能动。

**不是"共享内存都有问题"，而是"要求页移动的共享"才有问题。**

---

## 5. UVM 侧为什么必须能重建映射

**ogkm `kernel-open/nvidia-uvm/uvm_va_block.c:12451-12470`** `uvm_va_block_service_locked`
把服务拆成 `service_copy` 与 `service_finish`，而 **copy 那步可以为空**（`:4078-4080`）。

**ogkm `uvm_va_block.h:48-62`** 的 block 注释：

> "the block tracks the current state of the **virtual-to-physical mappings for all VAs within that block across all processors**, along with the **physical residency location for each VA**."

**读什么**：UVM 的整个模型建立在**映射可撤销、可重建**之上。
GPU 可重放缺页（Pascal+）的第四步是"（可能需要迁移）+ **更新 GPU 页表** + 重放"——
**迁移是有条件的，映射才是必然的**（S13）。

本项目的映射不可再生 → **与 UVM 的核心承诺直接冲突**。

---

## 6. 修得好吗

**`docs/managed-memory-coherence.md`**（2025 行）专门推演，包括 **§0.11 记录了一个"造了、测了、不工作"的背景修复**。

**结论：这不是可以顺手修的 bug，是映射模型的固有约束。**
要支持它需要 guest 侧映射能按需重建（`.fault` handler + 与 host UVM 迁移协议联动），那是另一个量级的工程。

**当前能做的诚实处理**：
1. 明确列为不支持
2. backend **检测**页离开 CPU 并记日志（把"静默"变成"可观测"）
3. 告诉用户：**用显式 `cudaMemcpy` 读回 managed 结果**

**方法论**：不能修的问题，至少要让它**不静默**。
与 S10（症状是"更快"）、S2（缺 libdrm 不报错）同一主题。

---

## 7. 实测：裸机对照组全 PASS

**`labs/baremetal/s14-managed-memory/managed.cu`**，本机 T4 / 595.99.02 / CUDA 13.2：

```
managed buffer: 16 MiB (4194304 floats)
步骤2 CPU填→GPU读: GPU 看到 0 个错值  PASS
步骤2 显式 cudaMemcpy 读回: 0 个错值  PASS
步骤3 GPU写→CPU直接读: 0 个错值 (first=7.0 last=7.0, expect 7.0)  PASS
步骤3 CUDA 错误码: no error

managed buffer: 64 MiB —— 同样全 PASS
```

**裸机上三步全 PASS 是预期** —— 裸机 UVM 有完整的缺页处理与映射重建。
**这是对照组，必须先做**，否则无法区分"本项目的问题"与"CUDA/驱动的问题"。

与项目 `scripts/run-chroot.sh` 的思路一致：

> "This is the control for every guest experiment: same userspace, same libraries, same ICD — only the driver underneath differs. **When it works here and fails in the guest, the difference is ours.**"

---

## 8. ⚠️ VM 实测与文档描述**不同**

在 guest 里跑 `managed.cu`，**第一步就失败**：
```
CUDA error invalid argument at line 43
managed rc=1
```
line 43 是 **`cudaMallocManaged`** 本身。

| | 文档描述 | 本环境实测 |
|---|---|---|
| `cudaMallocManaged` | 成功 | **失败：invalid argument** |
| 失败时机 | 读回时（静默） | **分配时（显式报错）** |
| 是否有错误码 | **无** | **有** |

**这是一个更早、更响的失败**，因此**文档描述的静默 stale read 症状未被复现**。

可能原因（未逐一验证）：
- UVM aperture 里 managed range 的放置在本配置下不被接受
- `UVM_INITIALIZE` 的 flags 组合（backend 强制 pageable off）与 managed 分配要求冲突
- 驱动 595.99.02 与文档撰写时的 release 行为不同

**诚实结论**：
- ✅ 裸机对照组全 PASS —— 已验证
- ⚠️ VM 内 managed 不可用，但**失败模式与文档不同**
- ❌ **静默 stale read 未在本环境复现**

**不得声称复现了静默 stale read。**

> **方法论**：**文档也是待验证的断言。** 此处实测与文档不符，如实记录两者，而非替文档圆场。
> 与 S9 带宽论证被推翻、S3 sniffer 偏移错属同一类自我纠错。

---

## 走读产出

1. managed memory 的承诺要求映射具备哪两个能力？
2. 本项目的映射为什么不具备？三件套是什么？
3. 为什么"CPU 写→GPU 读"正确而"GPU 写→CPU 读"错？
4. 为什么四方都返回成功？各方视角是什么？
5. 为什么"只 CPU 填 + 显式拷贝"的 sample 能过？说明什么？
6. osdesc 与 managed memory 的需求为什么互斥？
7. §0.11 那个修复为什么不工作？
8. 项目现在做了什么让这个问题不静默？
9. 这是可修 bug 还是固有约束？判据是什么？
10. 本环境实测与文档描述有何不同？