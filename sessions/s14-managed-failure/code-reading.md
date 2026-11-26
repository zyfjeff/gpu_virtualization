# S14 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`
> **主素材：`docs/managed-memory-coherence.md`（2025 行）**，尤其 §0.11

## 1. 先读症状描述（5 min，必读）

| 位置 | 读什么 |
|---|---|
| **`ARCHITECTURE.md:173-185`** | "What it can't do" 里的 unified memory 段。**"Unified memory is the quiet one, which is what makes it dangerous"**；写能到、读回陈旧/零；**无 error / 无 Xid / 无日志** |
| `ARCHITECTURE.md:177-180` | **哪些 sample 过、哪些算错**：只 CPU 填 + 显式拷贝 → 过；`systemWideAtomics` / `UnifiedMemoryPerf` → 算错 |
| `ARCHITECTURE.md:181-185` | **"What a fix would take — and what it could never fix"**；**§0.11 记录了造了测了不工作的背景修复**；backend 现在**检测**页离开 CPU 并记日志 |

## 2. 机制根源：一次性页表（20 min，本讲核心）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`ARCHITECTURE.md:111-118`** | **"Every mapping of the UVM file lands in the aperture"**；放置时把页带到 CPU 一次（range 还空），所以 CPU 填能工作；**"Doing it *again* is what's missing"**；UVM 撤销 backend 映射但**没人撤销 guest 的**；guest **无法要回**因为映射全是 up-front | 完整因果 |
| **`driver/virtio_gpu_nv.c:3008-3010`** | **`nvgpu_vm_ops` 只有 `.close`，无 `.fault`** | 不可再生 |
| `:3043` | `VM_IO\|VM_PFNMAP\|VM_DONTEXPAND\|VM_DONTDUMP` | |
| `:3061-3063` / `:3099-3101` | `remap_pfn_range`（aperture / window） | up-front |
| `:3655-3660` | GEM 路径 `io_remap_pfn_range`，同样无 `.fault` | **四处映射入口无一例外** |

## 3. 与 osdesc 的关键区分（15 min，不要混淆）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:2440-2441` | **`FOLL_LONGTERM`** | **禁止迁移** |
| `:2382-2386` | "an unpinned page can be migrated or swapped … FOLL_LONGTERM because RM holds them for the life of the object" | osdesc 要求页**不动** |
| `ARCHITECTURE.md:111-113` | managed range 也落 aperture | 同一块区域，**不同需求** |

**结论：osdesc 要求页不动，managed 要求页能动 → 需求互斥。** 不是"共享内存都有问题"。

## 4. 专题文档（30 min，深读）

| 位置 | 读什么 |
|---|---|
| **`docs/managed-memory-coherence.md` 全文** | 2025 行的完整推演 |
| **尤其 §0.11** | **那个"造了、测了、不工作"的背景修复** —— 为什么它不工作 |
| 文档里"what it could never fix"部分 | **固有约束 vs 可修 bug 的分界** |

## 5. 项目怎么把它变成可观测（10 min）

| 位置 | 读什么 |
|---|---|
| `ARCHITECTURE.md:185` | **"The backend does now *detect* a page leaving the CPU and logs it."** |
| `device/src/nvidia/aperture.rs` | 池/范围管理与检测 |
| primer `:3734-3783` | §14.4 **为什么 `cudaMallocManaged` 不能用** |

**方法论**：不能修的问题，至少要让它**不静默**。与 S10（症状是"更快"）、S2（缺 libdrm 不报错）同一主题。

## 6. 本讲不要读

- aperture 的映射机制细节 → **S9**
- UVM ioctl 表 → **S13**
- 权限/隔离 → **S15**

---

## 走读产出

1. managed memory 的承诺要求映射具备哪两个能力？
2. 本项目的映射为什么不具备？三件套是什么？
3. 为什么"CPU 写→GPU 读"正确而"GPU 写→CPU 读"错？
4. 为什么四方都返回成功？各方的视角是什么？
5. 为什么"只 CPU 填 + 显式拷贝"的 sample 能过？这说明什么？
6. osdesc 与 managed memory 的需求为什么互斥？
7. §0.11 那个修复为什么不工作？
8. 项目现在做了什么让这个问题不静默？
9. **这是可修 bug 还是固有约束？判据是什么？**