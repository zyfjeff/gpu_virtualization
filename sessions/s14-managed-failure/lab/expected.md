# S14 实验：预期输出与判读

**Tier 1 裸机对照组已真跑验证（全 PASS）** · **Tier 2 已跑：managed 分配即失败，与文档描述的静默 stale read 不同**
材料：[`labs/baremetal/s14-managed-memory/managed.cu`](../../../labs/baremetal/s14-managed-memory/managed.cu) + `run.sh`

## 为什么必须先跑裸机对照组

**否则无法区分"本项目的问题"与"CUDA/驱动的问题"。** 这与项目 `scripts/run-chroot.sh` 的思路一致：

> "This is the control for every guest experiment: same userspace, same libraries, same ICD — only the driver underneath differs. **When it works here and fails in the guest, the difference is ours.**"

## Tier 1：裸机（已实测）

```sh
cd labs/baremetal/s14-managed-memory
export PATH=/usr/local/cuda/bin:$PATH
./run.sh          # 默认 16 MiB，然后再跑 64 MiB
MIB=256 ./run.sh
```

### 实测输出（2026-11-26，Tesla T4 / 595.99.02 / CUDA 13.2）

```
managed buffer: 16 MiB (4194304 floats)
步骤2 CPU填→GPU读: GPU 看到 0 个错值  PASS
步骤2 显式 cudaMemcpy 读回: 0 个错值  PASS
步骤3 GPU写→CPU直接读: 0 个错值 (first=7.0 last=7.0, expect 7.0)  PASS
步骤3 CUDA 错误码: no error

managed buffer: 64 MiB (16777216 floats)
步骤2 CPU填→GPU读: 0 个错值  PASS
步骤2 显式 cudaMemcpy 读回: 0 个错值  PASS
步骤3 GPU写→CPU直接读: 0 个错值 (first=7.0 last=7.0)  PASS
步骤3 CUDA 错误码: no error
```

### 判读

**裸机上三步全 PASS 是预期** —— 裸机 UVM 有完整的缺页处理与映射重建。

- [ ] 步骤 2 两条路径都 PASS
- [ ] **步骤 3（GPU 写 → CPU 直接读）PASS**
- [ ] 16 MiB 与 64 MiB 都 PASS

**若裸机步骤 3 就 FAIL** → 不是本项目的问题，先查 CUDA/驱动/卡。

## Tier 2：VM —— 复现 stale read（环境已就绪，**本项尚未跑**）

把编译好的 `managed` 拷进 guest 跑（或经 rig 的 `box-stage.sh`  staging）。

### 预期

| 步骤 | 裸机 | **VM** |
|---|---|---|
| 2 CPU填→GPU读 | PASS | **PASS** |
| 2 显式 cudaMemcpy 读回 | PASS | **PASS** |
| **3 GPU写→CPU直接读** | PASS | **FAIL — 陈旧值或零** |
| 3 CUDA 错误码 | no error | **no error** ← 关键 |
| backend 日志 | — | 可能有"页离开 CPU"的检测日志 |

### 判读

**核心判据：步骤 3 FAIL 且 CUDA 错误码仍是 `no error`。**

这正是 `ARCHITECTURE.md:173-185` 描述的"quiet one"：
- 无 error from the driver
- 无 Xid
- backend 日志里（原本）什么都没有

**若 VM 里步骤 3 也 PASS**：buffer 可能太小未触发迁移，或访问模式没让 GPU 取页。**加大 MiB（256/512）或改访问模式再试**。

## 用项目点名的 sample 对照

`ARCHITECTURE.md:178-180` 点名：

| sample | 行为 | 预期 |
|---|---|---|
| 只 CPU 填 managed + 显式拷贝读回 | 不依赖按需重建 | **过** |
| **`systemWideAtomics`** | 直接读 GPU 写过的 managed | **算错** |
| **`UnifiedMemoryPerf`** | 同样 | **算错** |

> **本机无 CUDA samples**（S2 实测：`/usr/local/cuda/samples`、`extras/demo_suite` 都不存在）。需自行获取，或用本讲的最小程序复现。

**这就是"测试通过 ≠ 功能正确"的实证。**

## 延伸（学生自己做）

1. **验证 workaround**：步骤 3 改成显式 `cudaMemcpy` 读回 → 应 PASS。这正是 `ARCHITECTURE.md:182-183` 给用户的建议
2. **观察 backend 检测日志**：确认项目已把"静默"变成"可观测"
3. **对照 osdesc**：跑 S8 的 `rig-probe-osdesc.sh`，它**应该 PASS** —— 因为 `FOLL_LONGTERM` 禁止迁移。**两者对比才能看清"不是共享内存都有问题"**

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| 裸机步骤 3 FAIL | CUDA/驱动/卡问题，非本项目 | 先解决裸机；查 `nvidia-smi -q` 的 ECC/Xid |
| VM 步骤 3 PASS | 未触发迁移 | 加大 buffer；确认 GPU 真写了（kernel 有生效） |
| 编译失败 | CUDA 13 对 sm_75 支持 | 加 `-arch=sm_75` |
| VM 里步骤 2 也 FAIL | 不是 managed 的问题，是更基础的映射问题 | 先跑 S9 的 draw probe |

## ⚠️ T2 实测结果与文档描述**不同**（2026-11-26）

在 guest 里跑 `managed.cu`，**第一步就失败**：
```
CUDA error invalid argument at line 43
managed rc=1
```
line 43 是 **`cudaMallocManaged`** 本身。

**即：本环境下 managed 分配直接返回 `cudaErrorInvalidValue`，
而不是 `ARCHITECTURE.md:173-185` 描述的"分配成功、CPU 写能到 GPU、但读回陈旧值且无错误"。**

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
- ✅ **裸机对照组全 PASS**（16/64 MiB，步骤 2 与 3 都正确）—— 已验证
- ⚠️ **VM 内 managed 不可用**，但**失败模式与文档不同**
- ❌ **文档描述的"静默 stale read"未在本环境复现**

**讲义保留文档描述作为"项目声明的行为"，并明确标注本环境实测为分配即失败。
不得声称复现了静默 stale read。** 这本身是一个值得深挖的差异（见下）。

> **方法论**：这正是课程反复强调的 —— **文档也是待验证的断言**。
> 此处实测与文档不符，如实记录两者，而非替文档圆场。
> 与 S9 带宽论证被实测推翻、S3 sniffer 偏移错属同一类自我纠错。

## 环境状态

**T2 环境已就绪**（CUDA 10/10、draw 全 PASS 已证）。
managed 路径**不可用但失败模式与文档不同**，见上。