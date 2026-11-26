# S11 实验：预期输出与判读

**Tier 1（复用 S1/S5 已验证的实验）**

本讲不新增独立脚本，而是**给已有实验补上机制解释**。这是有意的：S1 测到现象，S11 解释机制。

## 实验 A：确认 channel 相关 class 全部出现

```sh
cd labs/baremetal/s05-object-tree
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

### 预期（S5 已实测确认）

② 的 class 列表里应出现：

| class | 符号名 | 角色 |
|---|---|---|
| `0xc46f` | `TURING_CHANNEL_GPFIFO_A` | **GPFIFO channel** |
| `0xa06c` | `KEPLER_CHANNEL_GROUP_A` | **TSG** |
| `0x9067` | `FERMI_CONTEXT_SHARE_A` | **ctxshare** |
| `0x90f1` | `FERMI_VASPACE_A` | **VA space** |
| `0xc461` | `TURING_USERMODE_A` | **doorbell 页** |
| `0xc5b5` | `TURING_DMA_COPY_A` | CE |
| `0xc5c0` | `TURING_COMPUTE_A` | 计算引擎 |

③ 的树里应看到 `hParent` 关系符合 **VA space ← ctxshare ← channel ← TSG** 链。

**判读**：`TURING_*` 前缀确认本机是 Turing；若换 Ampere 卡应看到 `AMPERE_*`（`0xc56f` 等）。

## 实验 B：用机制解释 S1 的恒定 ioctl

```sh
cd labs/baremetal/s01-ioctl-count
NS="1 10 100 1000" ./run.sh
```

### 预期（S1 已实测）

```
N=1    ioctl 537
N=10   ioctl 537
N=100  ioctl 537
N=1000 ioctl 537
```

### 判读升级

| 阶段 | 能说什么 |
|---|---|
| S1 时 | "ioctl 次数与 N 无关" —— **只有现象** |
| **S11 后** | "因为提交 = **三次内存写（pushbuffer/GPFIFO/USERD）+ 一次 MMIO 写（doorbell）**，全程不经内核。RM 只在建 channel 时出场，那部分开销已含在 537 里" —— **有机制** |

**通过判据**：能指出那四次写分别写什么、用什么地址寻址，并说明为什么它们不产生 ioctl。

## 实验 C：延伸（学生自己做）

### C1. 看嵌入的 GPU 代码

```sh
export PATH=/usr/local/cuda/bin:$PATH
cuobjdump -all ./your_cuda_program     # 列出嵌入的 SASS/PTX 段
nvdisasm ...                            # 反汇编 SASS
```

**判读**：确认"普通 ELF 里嵌着 GPU 代码数据块"。SASS 绑定架构、PTX 不绑定，PTX 存在的唯一理由是前向兼容。

### C2. 手工推演一次提交

对照**讲义 §7 的七步字节级走查**，自己推演：
1. 写 pushbuffer 的哪些字节（方法头 + 数据）
2. 写 GPFIFO entry 的那 64 位（指向 pushbuffer 片段）
3. 写 USERD 的 `GP_PUT`
4. 写 doorbell 寄存器

**判读**：能说出四处各自的地址类型（GPU VA / GPU VA / GPU VA+CPU 映射 / **CPU VA MMIO**）。

### C3. 一个值得深挖的边界

> **若把 doorbell 页也放进 window，guest 写它会发生什么？**

window 背后是 VMM 贴的映射（`MAP_SHARED` 到 guest RAM 的 memfd）。**MMIO 写能否穿透到真实 GPU 寄存器？**

提示：`device/src/nvidia/tests.rs:998-1008` 那条 T4 链的终点正是 `TURING_USERMODE_A` mapped at 64 KiB，说明**本项目确实映射了它**。它怎么工作的？读 `window.rs` 的 `map_unrecorded` 与 `WindowPlacer::place`，看 `fd` 是什么。

**这是本课程留给学生的开放研究题**，答案不在讲义里。

## 与其他讲次

- 537 恒定的现象 → **S1**
- class 名与树 → **S5**
- GPFIFO params sizeof 368→376 → **S6**
- window 映射机制 → **S9**
- RM 逻辑在哪跑 → **S12**