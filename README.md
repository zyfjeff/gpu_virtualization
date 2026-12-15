# GPU 虚拟化：从第一性原理到 virtio-nvgpu

一门给**内核 / 虚拟化工程师**的 GPU 虚拟化课程。16 讲，每讲约 2h + 动手实验。

## 这门课不一样在哪

**不是按技术栈分章，是按问题链下降。**

常见的 GPU 课程目录长这样："第 1 章 CUDA 基础 / 第 2 章 用户态驱动 / 第 3 章 内核驱动 / 第 4 章 GSP"。这种组织的问题是：读者不知道**为什么要读这一章**，只能被动接受"该学了"。

本课程的组织是：**每一讲的问题，由上一讲留下的残留问题逼出来。**

```
S1  你会虚拟化网卡，那你会虚拟化 GPU 吗？
     └─ 残留：那"内核 ABI"到底是什么？
S2      应用调 cudaMalloc 时到底发生了什么？
         └─ 残留：这些 ioctl 的参数是什么结构？
S3          闭源 UMD 和开源 KMD 之间唯一的契约是什么？
             └─ 残留：参数里的指针/handle/fd 是什么？
S4              开源驱动里到底开源了什么？
                 └─ 残留：这些对象怎么命名管理？（长线：RM 逻辑在哪跑？→ S12）
S5                  RM 为什么是"对象管理器"而不是"设备驱动"？
                     └─ 残留：为什么 handle 是文件作用域的？
S6                      class ID 为什么改不动？
                         └─ 残留：显存怎么被 CPU 看到？（长线：版本变了怎么办？→ S16）
S7                          指针/handle/fd 为什么过不了 VM 边界？
                             └─ 残留：那内存本身怎么共享？
S8                              谁来 pin 页？为什么只能是 guest 内核？
                                 └─ 残留：帧数据也这么搬吗？
S9                                  为什么帧不能拷贝？
                                     └─ 残留：GPU 写完了 guest 怎么知道？
S10                                     中断在 host，guest 怎么等？
                                         └─ 残留：命令到底怎么提交给 GPU？
S11                                         命令怎么到 GPU？写内存 + 敲门铃
                                             └─ 残留：RM 的逻辑在哪跑？（回收 S4）
S12                                             RM 的逻辑在哪跑？GSP-RM
                                                 └─ 残留：UVM 也在 GSP 上吗？
S13                                                 UVM 为什么是独立世界？
                                                     └─ 残留：为什么本项目不支持 managed memory？
S14                                                     一个第一性原理的失败
                                                         └─ 残留：那安全边界在哪？
S15                                                         这不是硬件隔离
                                                             └─ 残留：ABI 会演化，表怎么跟？（回收 S6）
S16                                                             ABI 会变，怎么办？
                                                                 └─ 收束：回到 S1，完整回答
```

学生任何时候都能回答"我为什么在读这个"。

## 每讲的五段式

```
1. 问题        一个你能感受到张力的具体问题（不是"介绍 X"）
2. 第一性原理  从约束推导必然性 —— 不先给答案
3. 代码印证    file:line，真实代码，含项目注释里的 war story
4. 实验        可跑脚本 + 预期输出 + 判读
5. 残留问题    明确指向下一讲
```

**关键纪律：第 2 段必须先于第 3 段。** 先从"带宽 / 地址空间归属 / 中断归属 / ABI 刚性"这些约束**推出**设计必然性，再看代码验证。**代码是印证，不是来源。**

## 自包含

**本课程不要求你打开 virtio-nvgpu 的文档。** 所需的 NVIDIA 驱动栈知识 —— 三个 BAR、RM 对象模型、
GPFIFO entry 位域、USERD 两套定义、doorbell token、GSP RPC 与 WPR、UVM 缺页链、
RM 权限模型与四层防护 —— **全部写在讲义里**，关键代码内嵌。

`文件:行` 形式的标注是**出处**（便于核对与深挖），不是"请去别处看"。
代码本体在 [`virtio-nvgpu`](https://github.com/nestrilabs/virtio-nvgpu) 与其数据源
`NVIDIA/open-gpu-kernel-modules`（讲义中简称 **ogkm**）。

**知识来源与核实状态**：讲义区分【已核实】（逐条核对过 ogkm 源码，多引 580.126.20）
与【通用背景】/【文档自述】。本机 595.99.02 与 580 的差异另行标出。
来源对照见 [`reference/primer-map.md`](reference/primer-map.md)。

**独立事实核查**：已对照 **ogkm 620.73.04**（第三个版本）做过一轮逐条核查 ——
**28 项语义断言确认**（11 项行号也精确命中），**查出并修正 2 处真实错误**
（`GP_ENTRY1_PRIV` 消失代际应为 Turing 而非 Ampere；firmware MODE 常量名多了 `STR_`）。
完整报告见 [`reference/fact-check-620.md`](reference/fact-check-620.md)。

**第二轮核查（2026-12-15）**：补查 **virtio-nvgpu driver 代码锚点**（32 条，27 条完全确认，**零事实错误**）
+ **真机实时核查**（BAR1/GSP/ICD 等头部事实全部仍成立）+ **C probe 取 sizeof**
（`NV_CHANNELGPFIFO_ALLOCATION_PARAMETERS` 580:368→595:368→620:376，钉死漂移）。
报告见 [`reference/fact-check-round2.md`](reference/fact-check-round2.md)。

**原创部分**：问题链结构、第一性原理推导、全部实验脚本与判读、活体实测数据、
以及**四处自我纠错**（见下）。

## 实验：双层，都真跑

| Tier | 环境 | 状态 |
|---|---|---|
| **T1 裸机** | GPU 主机直接跑（strace / CUDA / sysfs / GSP 观测） | ✅ **已验证可跑**，无需安装 |
| **T2 VM** | nesbox VMM + virtio-nvgpu backend + guest 内核模块 | 🔧 环境准备中，见 [`SETUP.md`](SETUP.md) |

实验机：下文记作 **`<LAB_HOST>`**（填入你自己的机器地址），**3× Tesla T4**（Turing），驱动 **595.99.02**（Open Kernel Module，**GSP 活跃**），CUDA 13.2，96 核 / 376 GiB。
全部实测事实见 [`reference/machine-facts.md`](reference/machine-facts.md)。

**T2 复用项目自带的 rig**（`scripts/rig/`）与探针，不另造：`rig-probe-osdesc.sh`（S8）、`rig-probe-uvm.sh`（S13）、`rig-probe-vramlimit.sh` / `rig-probe-caps.sh`（S15）、`guest-probe-draw.sh`（S9）、`rig-probe-rmbench.sh`（S1/S6）。

### 机器自带的三个教学靶子

不是设计出来的，是这台机器恰好提供的：

1. **595.99.02 不在 abi 表集合内** → 落在 595.71.05 与 595.104.02 之间 → `select(v)` 退化 + `exact=false` → **S16 的 drift refusal 有真实靶子**
2. **Turing T4 上 GSP 活跃** → 打破"GSP 是 Ampere+ 才有"的误解 → **S12 可真机观测**
3. **三张卡** → 「每 UVM file 一个 slot」的多 GPU bug 可复现（讲义 S9 已写入该机制）

## 怎么学

1. 读 [`SYLLABUS.md`](SYLLABUS.md) 看完整问题链与每讲的代码锚点（图见 [`assets/problem-chain.md`](assets/problem-chain.md)）
2. **没有 GPU 驱动背景**：先读 [`reference/gpu-driver-primer.md`](reference/gpu-driver-primer.md)（10 分钟心智模型：RM=资源文件系统、escape=私有子命令号），S3 起术语密集
3. 按 [`SETUP.md`](SETUP.md) 准备环境（T1 几乎零成本）
4. 从 [`sessions/s01-why-not-trap/`](sessions/s01-why-not-trap/) 开始，**按顺序**——问题链是有依赖的
5. 每讲：先读 `README.md` 的问题与第一性原理段，**自己试着推一遍**，再看代码印证，然后跑实验
6. 配套 `code-reading.md` 给精确的阅读顺序与"本讲不要读什么"

## 目录

```
README.md              本文件
SYLLABUS.md            16 讲问题链索引
SETUP.md               环境准备（T1 / T2）
sessions/sNN-slug/     每讲：README.md（五段式）+ code-reading.md + lab/expected.md
labs/setup/            实验 0：环境准备脚本（含 KVM 探针）
labs/baremetal/        Tier 1 实验
labs/vm/               Tier 2 实验
labs/common/           共享工具
reference/             machine-facts / primer-map / glossary / gpu-driver-primer（零 GPU 基础补课）/ virt-routes（七路线全景对比）
assets/                图
```

## 当前进度

**16 讲讲义全部完成**，9 讲的 Tier 1 实验已在 T4 真机跑通。

- [x] 实验机侦察与事实固化（`reference/machine-facts.md`）
- [x] KVM 标准 API 探针（**全绿 → 无需替换宿主 KVM**，宿主动都不动）
- [x] T1 通路验证（nvcc 13.2 已装，仅需加 PATH）
- [x] **16 讲讲义**（五段式 + code-reading + 实验判读）
- [x] **T1 实验真跑通过**：S1 / S2 / S3 / S4 / S5 / S6 / S9 / S12 / S14
- [x] **T2 环境全部跑通**（原始未修改的 virtio-nvgpu 代码）：guest Linux 7.2.0 启动、模块加载、全部设备节点、window/aperture 各 1 GiB、假 PCI、假 `/sys/module/*/initstate`、活表送达（123 alloc classes / 68 UVM cmds / osdesc 3 routes）
- [x] **guest 里 `nvidia-smi` exit=0，列出 3 张 Tesla T4**；backend `served 656 message(s)`
- [x] **T2 课程探针真跑**：**CUDA 探针 10/10 PASS（1 MiB 往返 0 字节差异）**、**S8 osdescprobe 4/4 PASS**、**S13 uvmprobe 6/7 PASS**、**S15 allowlist 拒绝活体证据**（`NV2080_CTRL_CMD_GPU_GET_PIDS answers about the host, not this guest` ×12）、**dlopen 4/4 OK（含 libGLX_nvidia.so.0）**
- [x] **解决 14 个真实环境阻塞**，全部记进 [`SETUP.md`](SETUP.md)（含 nesbox TSC CPUID 补丁、share 的 ELF32→64 修正、host 陈旧 minor 节点）
- [x] **图形路径已通**：补装 `libX11`/`libXext` + **`libglvnd`** 后，`offscreen-draw` **全 PASS 且 `red=11858 blue=53678 other=0` 精确命中 rig 回归基准**，含 **`fence signalled PASS`**（S10 异步通知链路实证）
- [x] **`uvmprobe` 第 7 项真因已定位**：backend 正确拒绝（`client 0x0 was not made on descriptor`），属探针期望过宽，**反而实证了 S13 的 `FdSlot.handle` 设计**
- [x] **S14 T2 已跑，但实测与文档不符**：guest 里 `cudaMallocManaged` **直接返回 `invalid argument`**，而非文档描述的"分配成功但静默读回陈旧值"。**静默 stale read 未复现**，两者已如实并列记录（第三处自我纠错）
- [x] **[实验 0 排错案例集](labs/setup/TROUBLESHOOTING.md)**：**16 个**真实阻塞整理成教材，分 5 组

### 四处自我纠错（课程方法论的实证）

1. **S3 sniffer 偏移错**：初版把 `paramsSize` 读在 offset 24（实为 `pRightsRequested`），正确是 **32**。对照结构体定义修正后重跑，结论仍成立但这次是验证过的。
2. **S9 带宽论证被实测推翻**：S1 曾断言"单流 2 GB/s 拷贝不可行"，实测 T4 裸机 `cudaMemcpy` **~6 GB/s > 1.99 GB/s**。**该论断过强，已修正**为四条真正成立的理由（VM 跨界放大 / 多 VM 聚合 / **guest 必须持真实 GPU 指针** / 零 CPU 拷贝）。
3. **S14 stale read 未复现**：guest 里 `cudaMallocManaged` 直接返回 `invalid argument`，与文档描述的"静默读回陈旧值"不符，两者如实并列（见"当前进度"）。
4. **S1/S3 把 type=0 ioctl 误判为非 NVIDIA**：实为 `/dev/nvidia-uvm` 上的 **UVM ioctl**（type=0 是 UVM 的刻意编码，S13 本就写对了）。2026-11-27 复测追 fd 生命周期 + 对照 ogkm `uvm_ioctl.h` 逐号命名证实，S1/S3 已统一修正。

> **推导必须接受实测检验，包括本课程自己的推导。** 这些都保留在讲义里作为示范，而非抹掉。

### 一处代码与注释矛盾（已标注，未替它圆场）

S16 §3.3：`fetch_sys_files` section 4 的注释说"section 3 缺失也会读 4"，但代码在 section 3 magic 不匹配时直接 `goto out`。**以代码为准并标注**。