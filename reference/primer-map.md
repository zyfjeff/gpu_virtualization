# primer-map — 知识来源与核实状态对照

> **本文件不是阅读入口，是溯源附录。**
>
> **课程讲义已自包含** —— 所需的 NVIDIA 驱动栈知识全部写进了各讲，关键代码内嵌，
> 读者不需要打开任何外部文档。
>
> 本文件只回答一个问题：**讲义里那些事实，最初是从哪核实来的？**
> 供想深挖源码、或想核对某条断言的读者使用。
>
> 主要来源：`virtio-nvgpu/docs/nvidia-driver-primer.md`（4074 行，按子系统组织）
> 与 `NVIDIA/open-gpu-kernel-modules`（**ogkm**，多引 580.126.20）。
> 路径相对 `/root/code/virtio-nvgpu`。行号为 2026-11-26 快照。
>
> **核实状态标注**：讲义区分【已核实】（逐条核对源码）、【通用背景】、【文档自述】。
> 本机 595.99.02 与 580 的差异见文末与 `machine-facts.md`。

## 一、素材清单与定位

| 文件 | 行数 | 性质 | 课程怎么用 |
|---|---|---|---|
| `docs/nvidia-driver-primer.md` | **4074** | **教学素材**（按子系统组织） | **主知识库**，重构为问题链 |
| `docs/gpu-sharing-design-comparison.md` | 2766 | 设计比对 + 生态调研 | S1 谱系、S15 隔离强度对照 |
| `docs/managed-memory-coherence.md` | 2025 | 专题推演 + 失败记录 | **S14 主素材**（含 §0.11 造了测了不工作） |
| `docs/cross-vm-worklog.md` | 842 | **工程工作日志** | 不作教学主线；查"某决定为什么这样"时溯源 |
| `docs/driver-analysis.html` | 139 KB | 代码分析（中文） | 走读辅助 |
| `docs/architecture-diagram.html` | 16 KB | 架构图 | assets 参考 |
| `ARCHITECTURE.md` | 202 | 项目总览 | **S1/S9/S10/S14/S15 反复引用** |
| `BENCHMARKS.md` | 283 | 实测数据与方法 | S1（813691 帧）、S9（12 VM）、S10 |
| `README.md` | 59 | 项目门面 | S1 动机、S15 信任边界 |
| `SECURITY.md` | 69 | 安全声明 | **S15 主素材** |
| `scripts/rig/README.md` | 76 | **实验编排文档** | **全部 T2 实验的依据** |

**语言**：primer / comparison / managed-memory / worklog 为**中文**；ARCHITECTURE / BENCHMARKS / README / SECURITY / rig README 为**英文**。课程为中文，引用英文原文时保留原句以便核对。

## 二、讲次 → primer 节号（正向）

| 讲 | primer 节 | 行号 | 其他素材 |
|---|---|---|---|
| **S1** 为什么不能照搬网卡 | §15.1-15.6（选项谱系） | 3790-3896 | `ARCHITECTURE.md:8-53`、`README.md:7-13`、`BENCHMARKS.md` |
| **S2** cudaMalloc 路径 | §1.1（三心智模型）、§1.2（库表）、§2.1-2.2（BAR/节点） | 187-264, 387-473 | `ARCHITECTURE.md:10`（**libvulkan_nvidia.so 表述错误**） |
| **S3** ABI 契约 | §4.1-4.4（命名空间）、§3.1-3.2（handle/escape） | 944-1016, 478-506 | `gen/src/ioctl.rs:5-66` |
| **S4** 开源了什么 | §8.1（GSP 因果）、§7.1（UVM 全开源）、§9.3（两套 flags） | 2412-2421, 2025, 2727-2749 | `gen/README.md`、ogkm 实地 |
| **S5** 对象管理器 | §3.1、§3.3（ROOT_CLASSES）、§3.5（class 表）、§3.7（分配链） | 478-491, 507-592, 794-830, 839-943 | `device/src/nvidia/tests.rs:998-1022`（**T4 抓包**） |
| **S6** class ID 刚性 | §3.4（命令号编码）、§3.5 末（漂移例）、§3.6（paramsSize==0） | 593-793, 822-838 | `driver/gen/nvgpu_rmalloc_classes.h`、`:2078-2097` |
| **S7** 三件翻译 | §10.1-10.4 | 2798-2928 | `ARCHITECTURE.md:76-84`、`:2272-2371` |
| **S8** 谁 pin 页 | §12.2-12.5（stitch/恰好/类型/生命周期） | 3313-3439 | `device/src/guestmem.rs:133`、`osdesc.rs`、`protocol/src/pageruns.rs` |
| **S9** 帧不拷贝 | §12.1（三 BAR 对应）、§12.7-12.9（缓存/aperture/多GPU）、§13.1-13.4 | 3286-3312, 3452-3569, 3570-3662 | `ARCHITECTURE.md:86-118`、`device/src/shm.rs:141-177`（**T4 trace**） |
| **S10** 中断归属 | §13.5（guest 怎么等） | 3663-3680 | `ARCHITECTURE.md:132-142`、`:460-486`（**自旋实测**） |
| **S11** 命令提交 | **§6.1-6.9 全部** | 1093-1714 | ogkm `alloc_channel.h:227-235`、`kernel_channel.c:306-312,421-427,692` |
| **S12** GSP-RM | **§8.1-8.7 全部** | 2410-2673 | ogkm `kernel_gsp.c`、`vgpu/rpc.c`、`nv.c:27,4040`、`gsp_fw_wpr_meta.h` |
| **S13** UVM 世界 | §7.1-7.2、§14.1-14.3 | 1715-2409, 3695-3733 | `gen/src/uvm/mod.rs:43-134`、`driver:2893-2986` |
| **S14** managed 失败 | §14.4 | 3734-3783 | **`docs/managed-memory-coherence.md` 全文（尤其 §0.11）**、`ARCHITECTURE.md:111-118,173-185` |
| **S15** 信任边界 | **§9.1-9.5、§11.1-11.11** | 2674-2776, 2929-3279 | `SECURITY.md`、`device/src/{posture,sandbox}.rs`、`gen/rmallow_extract.py` |
| **S16** 活表 | §11.6（drift refusal）、§14.2（ABI 不稳定活教材） | 3102-3140, 3711-3721 | `gen/README.md`、`driver:4959-5365`、`device/src/nvidia/mod.rs:534-571` |

## 三、primer 节 → 讲次（反向，便于深读）

| primer 节 | 用于 | 备注 |
|---|---|---|
| §1.1 三心智模型 | S2 | 同版本约束 → S16 回收 |
| §1.2 用户态库 | S2 | **含 ARCHITECTURE.md 表述错误的标注** |
| §1.3 SASS/PTX/JIT | S11 延伸 | primer 自承"大部分属生态通识，仓库无代码佐证" |
| §2.1 三 BAR | S2, S9, S11 | **BAR1/BAR2 是孔径不是内存**；命名陷阱 BAR2=Region3 |
| §2.2 设备节点 | S2 | guest 要伪造的表 |
| §3.1-3.7 RM 对象模型 | S3, S5, S6 | 课程 Part II 主干 |
| §4.1-4.4 ioctl 命名空间 | S3 | **escape 号只在 type 'F' 内属于 NVIDIA** |
| §5 内存/地址空间 | S8, S9 | osdesc 在 §5.2 |
| §6.1-6.9 channel/提交 | **S11** | 含字节级走查（§6.8） |
| §7.1-7.2 UVM | **S13** | 引 ogkm 580.126.20；缺页两条来路 |
| §8.1-8.7 GSP | **S4, S12** | §8.1 给 S4 因果；§8.2-8.7 给 S12 |
| §9.1-9.5 权限模型 | **S15** | **§9.4 flags==0 陷阱**、§9.5 无多租户 |
| §10 三件翻译 | S7 | |
| §11 四层防护 | **S15, S16** | §11.6 drift refusal → S16 |
| §12 内存路径 | S8, S9 | §12.9 多 GPU bug（本机 2 卡可复现） |
| §13 数据面不跨界 | S9, S10 | §13.3 为什么 Venus/virgl 不行 → S1 |
| §14 UVM 取舍 | S13, S14 | §14.4 → S14 |
| §15 选项谱系 | S1 | 七选项按隔离强度 |
| §16 术语表 | `reference/glossary.md` | 直接复用 |
| §17 建议代码阅读顺序 | 各讲 code-reading.md | 参照 |
| 附录 事实核查说明 | 全课程 | **方法论依据：区分【已核实】与【通用背景】** |

## 四、版本差异警告

**primer 大量章节引 ogkm `580.126.20`**（§2.1、§3.3、§7、§8.2-8.7），而**实验机跑 `595.99.02`**。

已实测的差异：

| 项 | primer (580.126.20) | 本机 (595.99.02) | 讲次 |
|---|---|---|---|
| `kernel_gsp.c` 行数 | 5691 | **6726** | S4, S12 |
| `rpc.c` 行数 | 11650 | **11824** | S12 |
| `resource_list.h` RS_ENTRY | — | **212** | S4 |
| `g_*_nvoc.c` 个数 | — | **188** | S4 |
| `nvidia-uvm/` 文件数 | — | **208** | S4 |
| GPFIFO 家族 params sizeof | — | 595=368, 615=**376** | S6 |

**纪律**：每讲引用 primer 时**标注其引的 release**，并给出本机实测对照。见 `reference/machine-facts.md`。

## 五、原创部分（不在 primer 里，课程新增）

- **问题链结构**与每讲的"残留问题"衔接
- **第一性原理推导段**（每讲第 2 段）
- **全部实验脚本与判读**：`labs/`
- **活体实测数据**：537 恒定 ioctl、443/537 type 过滤、`status=0x56` 实例、对象树、20 个 class 名、ABI 漂移量化（12/23 处、-1568）、带宽 6 GB/s、GSP 观测
- **机器特有靶子**：595.99.02 无精确表、Turing GSP 活跃、2 卡
- **两处自我纠错记录**：S3 sniffer 偏移错（24→32）、**S9 带宽论证被实测推翻**
- **一处代码与注释矛盾的标注**：S16 §3.3（section 4 注释说"3 缺失也读"，代码却 `goto out`）