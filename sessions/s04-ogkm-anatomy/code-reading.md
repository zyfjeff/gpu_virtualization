# S4 代码走读清单

> 两个仓库：`/root/code/virtio-nvgpu`（本项目）与 ogkm（`/root/gpu-virt-lab/open-gpu-kernel-modules` @ 595.99.02）
> primer = `docs/nvidia-driver-primer.md`

## 1. 先读因果（10 min，必读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:2414-2418` | §8.1 **GSP = GPU System Processor，Turing 及之后都有**；515 起 RM 逻辑搬进固件；**"开源的 ogkm 之所以能开源，很大程度上就是因为核心逻辑已经在固件里了"** | **本讲的答案**。注意因果顺序：先 GSP-RM，后 ogkm |
| primer `:2025` | §7.1 **"RM 核心逻辑已搬到 GSP 固件（闭源），开源的只是外壳；而 UVM 整个是开源的"** | 解释知识可得性不对称 |
| primer `:2420` | §8.1 末尾的自我标注：哪段是【通用背景】、哪段【已核实】自 ogkm 580.126.20 | **课程方法论**：区分通识与已核实 |

## 2. ogkm 实地解剖（25 min，与实验对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `kernel-open/` vs `src/` 体量 | 9.3 MiB vs 121 MiB | **体量 ≠ 核心** |
| `src/nvidia/src/kernel/rmapi/resource_list.h` | 212 个 `RS_ENTRY`；**前 3 条 Internal Class 都是 `RmClientResource`** | class 表可读；S5 的伏笔 |
| `src/nvidia/generated/g_subdevice_nvoc.c` | 一条 exported method：`flags` / `accessRight` / `methodId` / **`paramSize=sizeof(...)`** | **paramSize 是表达式 → 必须编译 C probe** |
| `kernel-open/nvidia-uvm/` | 208 文件，含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ats_faults.c` | **架构相关代码也开源** → 与 RM 不对称 |
| `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | **6726 行**（primer 引 580 为 5691） | 外壳也在漂 |
| `src/nvidia/src/kernel/**vgpu**/rpc.c` | **11824 行**，在 `vgpu/` 目录下 | **GSP-RM 复用 vGPU 的 RPC 机制** |
| `src/nvidia/inc/kernel/gpu/gsp/message_queue.h:31-32` | `RPC_TASK_RM_QUEUE_IDX 0` / **`RPC_QUEUE_COUNT 1`** | 只有一条队列 |
| `/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin` | **29 MiB**，不在 ogkm 仓库 | **闭源核心的物证**；T4=TU104 用 tu10x |

## 3. 本项目怎么从 ogkm 提取（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `gen/README.md` 生成器表 | 7 个脚本各自读什么、写什么 | 全局图：哪些知识从哪来 |
| `gen/rmallow_extract.py:5-7` | 两套 flags 的数据源（`g_*_nvoc.c` + `resource_list.h`） | 与 ogkm 实地对照 |
| `gen/rmallow_extract.py:29-31` | **`RMCTRL_FLAGS_KERNEL_PRIVILEGED` 与 `RS_FLAGS_NONE` 都是 0** | S15 主线 |
| `gen/rmallow_extract.py` 头注释末段 | **"Sizes are not transcribed. The script writes a C probe … compiles it with the host's cc."** | §2.3 的纪律 |
| `gen/rmallow_extract.py:52, 117, 458` | `GEN="src/nvidia/generated"`、glob `g_*_nvoc.c`、读 `resource_list.h` | 提取器的三个入口 |
| `gen/uvm_extract.py` | UVM 命令表提取 | 对照：**UVM 可精确提取，RM 某些要靠实测** |
| `gen/README.md` "Fixtures" 段 | `fixtures/*.tsv` 是 `nvidia_sniffer` 真硬件抓的；**"A fixture is evidence only for the release and GPU architecture that produced it"**（`580.178.04.tsv` 来自 Tesla T4） | **本机也是 T4** → fixture 可比性最高 |
| `gen/src/rmallow/mod.rs:26-29` | 防 `flags==0` 误判的实现 | 与提取器判据对照 |

## 4. 两套 flags 的定义（10 min，S15 伏笔）

| 位置 | 读什么 |
|---|---|
| ogkm `src/nvidia/inc/kernel/rmapi/control.h:175, 199, 205, 224, 236` | `KERNEL_PRIVILEGED=0x0` / `PRIVILEGED=0x4` / `NON_PRIVILEGED=0x8` / `PRIVILEGED_IF_RS_ACCESS_DISABLED=0x20` / `INTERNAL=0x80` |
| ogkm `src/nvidia/src/kernel/rmapi/resource_desc_flags.h:27, 43, 50, 52` | `RS_FLAGS_NONE=0` / `INTERNAL_ONLY=NVBIT(7)` / `ALLOC_NON_PRIVILEGED=NVBIT(8)` / `ALLOC_PRIVILEGED=NVBIT(9)` |
| primer `:2750-2764` | §9.4 致命陷阱的完整论述 + 正确判据公式 |

**读后应能回答**：为什么 `flags == 0 → 允许` 是错的？正确判据怎么写？

## 5. 本讲不要读

- `kernel_gsp.c` 的实现细节（6726 行）→ **S12**
- `rpc.c`（11824 行）→ **S12**
- primer §8.2-8.7 的 RPC 协议细节 → **S12**
- `resource_list.h` 全部 212 条 → **S5/S6** 按需查
- primer §9.5（RM 无多租户概念）→ **S15**

---

## 走读产出

1. NVIDIA 为什么"能"开源内核模块？因果顺序是什么？
2. `src/` 比 `kernel-open/` 大 13 倍，为什么两者都仍是外壳？
3. 为什么 RM 和 UVM 的提取策略不同？这是设计不一致还是知识可得性不对称？
4. `paramSize` 字段写的是什么？为什么必须编译 C probe 而不是解析文本？
5. `gsp_tu10x.bin` 多大？它在 ogkm 仓库里吗？T4 用的是哪个固件？
6. `RMCTRL_FLAGS_KERNEL_PRIVILEGED` 的值是多少？这意味着什么？
7. `kernel_gsp.c` 在 580 与 595 之间差多少行？这证明了什么？