# S4｜开源驱动里到底开源了什么？

> **Part II — 开源驱动与 RM 对象模型** · 约 2h · Tier 1 实验（裸机，已验证可跑）
> 承接 S3 残留问题：*`hClass` 是个 ABI 常量，但谁在解释它？这套对象模型的实现在开源部分里吗？*
> **本讲自包含**：所需事实与代码全部写在这里。出处以 `文件:行` 标注（ogkm = `NVIDIA/open-gpu-kernel-modules`）。
> **没有 GPU 驱动背景？** 先读 [`reference/gpu-driver-primer.md`](../../reference/gpu-driver-primer.md)（RM=资源文件系统、escape=私有子命令号、NVOC=生成的方法表）。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

NVIDIA 在 2022 年开源了内核模块：[`NVIDIA/open-gpu-kernel-modules`](https://github.com/NVIDIA/open-gpu-kernel-modules)（下称 **ogkm**）。本项目的 `gen/*_extract.py` 全部以它为数据源。

但 S3 留下了一个疑问：`hClass=0x0080` 建出一个 device 对象，`hClass=0x2080` 建出 subdevice —— **谁在解释这些 class？那套对象管理的逻辑，在开源部分里吗？**

三个更尖锐的问题：

1. **NVIDIA 为什么愿意开源？** 内核模块是 GPL 的（要访问内核符号），但 GPU 驱动是核心 IP。开源不就把 IP 交出去了？
2. **ogkm 里 `kernel-open/` 只有 9.3 MiB，`src/` 有 121 MiB。** 差 13 倍。哪个才是"驱动"？
3. **本项目的提取器为什么对 RM 和 UVM 用不同策略？** `gen/README.md` 说 UVM 命令表"可从源码精确提取"，而 RM 的某些东西要靠实测（`gen/fixtures/*.tsv` 是 `nvidia_sniffer` 在真硬件上抓的）。为什么区别对待？

---

## 2. 第一性原理

### 2.1 厂商的矛盾，与唯一的解法

约束：
- **Linux 内核模块要访问 GPL 符号，必须 GPL** → 源码必须公开
- **GPU 驱动逻辑是核心 IP** → 不想公开

这两个约束直接冲突。唯一的解法是：**让"必须公开的部分"不含核心 IP。**

怎么做？把核心逻辑**搬出内核模块**，搬到一个不受 GPL 约束的地方。

那个地方就是 **GPU 上的固件**。

这条因果可以讲得很直白：

> 从 515 系列驱动开始，NVIDIA 把 RM 的很大一部分逻辑**从 CPU 上的内核模块搬到了 GPU 上的 GSP 固件里**，这套架构俗称 **GSP-RM**。
>
> 这样做的好处是：内核模块里的代码大幅减少，同一份固件可以在 Linux/Windows/不同内核版本上复用，NVIDIA 也能把更多逻辑闭源在固件里。**开源的 `open-gpu-kernel-modules` 之所以能开源，很大程度上就是因为核心逻辑已经在固件里了。**

**所以 S4 的答案是：开源的是外壳。能开源，正因为核心已经不在这里。**

这不是 NVIDIA 的"慷慨"，是**架构调整使开源成为可能**。因果顺序很重要：先有 GSP-RM，后有 ogkm。

### 2.2 推论：知识可得性分层

既然核心在闭源固件里，那么"哪些知识能从源码拿到"就有了明确分层：

| 知识 | 在哪 | 可得性 | 本项目怎么拿 |
|---|---|---|---|
| **RM 的 class 表、权限 flags、参数 sizeof** | ogkm 的**表**（`resource_list.h`、`g_*_nvoc.c`）| ✅ 源码可读 | `rmallow_extract.py` 解析 + **编译 C probe 取 sizeof** |
| **RM 的核心行为**（对象怎么管、命令怎么执行） | **GSP 固件**（闭源） | ❌ 不可读 | 只能**实测**（`gen/fixtures/*.tsv`，`nvidia_sniffer` 真硬件抓） |
| **UVM 的全部逻辑**（MMU / fault buffer / CE / 迁移） | `kernel-open/nvidia-uvm/`，**完全开源** | ✅ 源码可读 | `uvm_extract.py` **精确提取** |
| **GSP 的 RPC 协议、哪些调用被转发** | ogkm 的 CPU 侧（`kernel_gsp.c`、`rpc.c`） | ✅ 外壳可读 | 逐条核对源码（S12） |

与 RM 的对照句：

> **这一点和 RM 不同**：RM 的核心逻辑已经搬到 GSP 固件里（闭源），开源的只是外壳；而 **UVM 整个是开源的**，包括所有架构相关的 MMU / fault buffer / CE 代码。所以它的命令表可以从源码里精确提取出来，而不必像 RM 那样靠实测。

**这解释了问题 3**：不是提取器设计不一致，是**知识可得性本来就不对称**。

### 2.3 为什么 sizeof 要"编译 C probe"而不是解析文本

表里的 `paramSize` 字段写的是 `sizeof(NV2080_CTRL_GPU_GET_PIDS_PARAMS)` —— 一个**表达式**，不是数字。

要得到数字，只有两条路：
- 手工追结构体定义、算对齐填充 → 易错，且跨 release 会漂
- **让编译器算** → `gen/rmallow_extract.py` 头注释："Sizes are not transcribed. The script writes a C probe that includes the release's own headers and prints `sizeof` for each parameter and allocation struct, and compiles it with the host's cc."

**推论：凡是"编译器才知道答案"的量，就该让编译器回答。** 这条纪律在 S6（ABI 漂移）和 S16（活表）会反复出现。

---

## 3. 代码印证

### 3.1 ogkm 的真实结构（本机 595.99.02 实测）

```
open-gpu-kernel-modules/          155 MiB（浅克隆 @ tag 595.99.02）
├── kernel-open/                    9.3 MiB   ← Linux 胶水层 + **完整 UVM**
│   ├── nvidia/                               nv.c / nv-pci.c / nv_uvm_interface.c
│   ├── nvidia-uvm/                 208 个文件  ← **完全开源**
│   └── common/inc/                           nv.h（BAR 定义）/ nv-pci.h
├── src/                            121 MiB   ← RM 主体（**外壳**，核心在固件）
│   ├── nvidia/src/kernel/rmapi/resource_list.h   118992 B，**212 个 RS_ENTRY**
│   ├── nvidia/generated/g_*_nvoc.c               **188 个生成表**
│   ├── nvidia/src/kernel/gpu/gsp/kernel_gsp.c    **6726 行**
│   ├── nvidia/src/kernel/vgpu/rpc.c              RPC 层（**复用 vGPU 机制**）
│   └── common/shared/msgq/msgq.c                 共享环形队列
└── version.mk / utils.mk / Makefile
```

**`src/` 比 `kernel-open/` 大 13 倍，但它仍是外壳。** 体量不等于核心 —— 核心在 `gsp_*.bin` 里，那个文件**不在 ogkm 仓库中**，随驱动二进制发布，且 **HOST ONLY 绝不进 guest**（`device/src/userspace.rs:869-872`）。

### 3.2 两套 NVOC 标志的确切位置

两套标志的确切位置（`gen/rmallow_extract.py:5-7` 头注释）：

| | 标志 | 定义处 | 数据所在 |
|---|---|---|---|
| **control 命令** | `RMCTRL_FLAGS_*` | `src/nvidia/inc/kernel/rmapi/control.h:170-208` | `src/nvidia/generated/g_*_nvoc.c`，每条一个 `/*flags=*/` |
| **class 分配** | `RS_FLAGS_ALLOC_*` | `src/nvidia/src/kernel/rmapi/resource_desc_flags.h:27-54` | `src/nvidia/src/kernel/rmapi/resource_list.h` 的 `RS_ENTRY(...)` |

一个具体例子（`g_subdevice_nvoc.c:1120-1133`，第 [65] 项）：

```c
/*pFunc=*/      (void (*)(void)) &subdeviceCtrlCmdGpuGetPids_IMPL,
/*flags=*/      0x8u,                       // ← RMCTRL_FLAGS_NON_PRIVILEGED
/*accessRight=*/0x0u,
/*methodId=*/   0x2080018du,
/*paramSize=*/  sizeof(NV2080_CTRL_GPU_GET_PIDS_PARAMS),
```

注意 `methodId=0x2080018d` —— 前缀 `0x2080` 是 subdevice class。**S3 实验里那个 `cmd=0x2080182a` 就是同一套编码。**

### 3.3 一个致命陷阱：`flags == 0` 是**最**特权

`gen/rmallow_extract.py:29-31`：

> "`RMCTRL_FLAGS_KERNEL_PRIVILEGED` and `RS_FLAGS_NONE` are **both 0**, so an entry with no bits set is **the most privileged thing in RM's table, not the least**."

直觉上"没有任何标志位"= "无限制"。**RM 的编码恰恰相反。**

所以规则必须写成"**测试 non-privileged 位被置位**"，而非"测试 privileged 位没被置位"：

```
允许 ⟺ (flags & NON_PRIVILEGED) != 0  &&  (flags & 各种 PRIVILEGED/INTERNAL) == 0
```

写成 `flags == 0 → 允许` 会放行 RM 表里**所有最特权的命令**。`gen/rmallow_extract.py:104-110` 与 `gen/src/rmallow/mod.rs:26-29` 都在防这个。→ **S15 主线**

### 3.4 GSP-RM 复用 vGPU 的 RPC

CPU 侧的三处代码【已核实，ogkm 580.126.20】：

| 位置 | 行数（580） | 是什么 |
|---|---|---|
| `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | 5691 | CPU 侧 GSP 对象：装载固件、建队列、发 RPC、收事件 |
| `src/nvidia/src/kernel/**vgpu**/rpc.c` | 11650 | RPC 层本体 —— **在 `vgpu/` 目录下** |
| `src/common/shared/msgq/msgq.c` | 787 | 底下的共享环形队列库 |

> **GSP-RM 复用的正是 vGPU 那套 host/guest RPC 机制**，只是两端从"两个内核"变成了"CPU 和 GPU"。

**只有一条队列**（`message_queue.h:32`）：`RPC_TASK_RM_QUEUE_IDX 0` / `RPC_QUEUE_COUNT 1`。

→ S12 展开。**本讲只需记住：CPU 侧看得到 RPC 外壳，固件里的处理看不到。**

### 3.5 版本漂移的实证

| | ogkm 580.126.20 | 本机 595.99.02 实测 |
|---|---|---|
| `kernel_gsp.c` 行数 | **5691** | **6726** |

**同一个文件，两个 release，差 1035 行。** 这是 S6/S16 "ABI 会漂移"论断的**第一个硬证据**，而且是在**外壳**上就能看到的漂移 —— 固件里的漂移看不到，只能靠实测。

---

## 4. 实验（Tier 1，裸机，已验证）

脚本：[`labs/baremetal/s04-ogkm-anatomy/run.sh`](../../labs/baremetal/s04-ogkm-anatomy/run.sh)
判读：[`lab/expected.md`](lab/expected.md)

```sh
cd labs/baremetal/s04-ogkm-anatomy
./run.sh /root/gpu-virt-lab/open-gpu-kernel-modules
# 若未克隆：脚本会提示 git clone --depth 1 --branch 595.99.02 ...
```

### 4.1 实测结果（2026-11-26，ogkm @ tag 595.99.02）

| 探测项 | 实测值 | 印证 |
|---|---|---|
| 仓库总体积 | **155 MiB**（浅克隆 @ tag 595.99.02，commit `e394a40`） | — |
| `kernel-open/` | **9.3 MiB** | 胶水层 + UVM |
| `src/` | **121 MiB** | RM 外壳，**13× 于 kernel-open** |
| `resource_list.h` | 118992 B，**212 个 `RS_ENTRY`** | class 表可读 |
| 前 3 条 RS_ENTRY 的 Internal Class | 全是 **`RmClientResource`** | **印证 S5 的 RsClient/RmClientResource 区分** |
| `g_*_nvoc.c` 生成表 | **188 个** | control flags 可读 |
| `kernel-open/nvidia-uvm/` | **208 个文件**，含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c` | **UVM 完全开源，连架构相关代码都在** |
| `kernel_gsp.c` | **6726 行** | vs ogkm 580 版 **5691 行** → **漂移 +1035** |
| `rpc.c`（在 `vgpu/` 下） | **11824 行** | vs ogkm 580 版 **11650 行** → **漂移 +174** |
| `RPC_QUEUE_COUNT` | **1**（`message_queue.h:32`） | 只有一条队列 |
| `gsp_*.bin` 在仓库里吗 | **不在** | 固件随驱动二进制发布，HOST ONLY |
| **host 上的 Turing 固件** | **`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin` = 29 MiB** | **TU10x = Turing，T4(TU104) 用的正是它** |
| host 上的 Ampere 固件 | `gsp_ga10x.bin` = 70 MiB | 对照 |

**最有说服力的一个数字：`gsp_tu10x.bin` = 29 MiB。**

T4 的闭源核心就是这 29 MiB 固件，**它不在 ogkm 仓库里**。而 ogkm 里那 121 MiB 的 `src/` 是外壳。这是"开源的是外壳"最具体的物证 —— 不是抽象论断，是一个可以 `ls -lh` 看到的文件。

另外两条 flags 的精确源码位置（`flags==0` 陷阱的物证）：

```
control.h:175              RMCTRL_FLAGS_KERNEL_PRIVILEGED   0x000000000   ← 0
control.h:205              RMCTRL_FLAGS_NON_PRIVILEGED      0x000000008
resource_desc_flags.h:27   RS_FLAGS_NONE                    0             ← 0
resource_desc_flags.h:50   RS_FLAGS_ALLOC_NON_PRIVILEGED    NVBIT(8)
```

### 4.2 判读要点

- **体量 ≠ 核心**：`src/` 大 13 倍但仍是外壳。判断"核心在哪"要看**逻辑是否可被固件替代**，不是看行数
- 212 / 188 / 208 这些数字**随 release 变**，不是常数；**不变的是"RM 表可读、UVM 全开源、固件不在仓库"这三条性质**
- `kernel_gsp.c` 的行数差是**漂移的直接证据**，务必与 ogkm 580.126.20 对照读

---

## 5. 残留问题

现在知道了：开源的是外壳，class 表和权限 flags 可读，UVM 全开源，RM 核心行为在闭源固件里。

但 S3 看到的那棵树还没解释：

```
0xc1d45903  hClass=0x0041  NV01_ROOT_CLIENT
├── 0x5c000002  hClass=0x0080  NV01_DEVICE_0
│   └── 0x5c000003  hClass=0x2080  NV20_SUBDEVICE_0
```

> **RM 为什么要用"对象 + class + handle 树"这套模型？**
> 分配一块显存，为什么不是"给我一个指针"，而是"在 client 下挂一个 device，device 下挂 subdevice，再建 memory 对象"？
>
> 而且 `hClass=0x0041` 那次调用，`ROOT_CLASSES` 说它"建 client 而不是对象"——
> **client 到底是不是对象？**

→ **S5｜RM 为什么是"对象管理器"而不是"设备驱动"？**

**长线残留（S12 回收）**：既然 RM 核心逻辑在 GSP 固件里，那**固件里到底跑什么、CPU 侧怎么跟它说话**？本讲只看到了外壳（`kernel_gsp.c` 6726 行、`rpc.c` 在 `vgpu/` 下）。→ **S12**

---

## 附：本讲的第一性原理链条

```
内核模块要访问 GPL 符号 → 必须 GPL → 源码必须公开
GPU 驱动逻辑是核心 IP → 不想公开
  → 直接冲突
  → 唯一解法：让"必须公开的部分"不含核心 IP
      → 把核心搬出内核模块，搬到不受 GPL 约束的地方
      → 那个地方是 GPU 固件（GSP）
          → 先有 GSP-RM（515+），后有 ogkm（2022）
          → **能开源，正因为核心已不在这里**

核心在闭源固件 → 知识可得性分层
  ├─ RM 的表/flags/sizeof → 源码可读 → 解析 + 编译 C probe
  ├─ RM 核心行为 → 不可读 → 只能实测（fixtures/*.tsv）
  ├─ UVM 全部 → 完全开源 → 精确提取
  └─ GSP RPC 外壳 → 可读；固件处理 → 不可读

paramSize 写的是 sizeof(表达式) 而非数字
  → 编译器才知道答案 → 让编译器回答（C probe）
      → 这条纪律在 S6/S16 反复出现
```