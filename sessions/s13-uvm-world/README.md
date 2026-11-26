# S13｜UVM 为什么是独立世界？

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 + Tier 2 实验
> 承接 S12 残留问题：*UVM 也在 GSP 上吗？为什么它是独立的 ioctl 世界？*
> 复用来源：primer §7.1-7.2（引 ogkm **580.126.20**，UVM 完全开源）
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

前面十二讲都在讲 RM（`/dev/nvidiactl`、`/dev/nvidiaN`）。但 CUDA 还需要 **`/dev/nvidia-uvm`**，而它的 ioctl **完全是另一套编号**。

三个问题：

1. **为什么 UVM 不复用 RM 的 ioctl 命名空间？**
2. **UVM 的核心逻辑也在 GSP 固件里吗？**（S4 说 UVM 完全开源，与 RM 不对称）
3. **guest driver 怎么知道一个 UVM ioctl 的参数有多大？** S3 学过 `_IOC_SIZE`，但 UVM 把它废掉了。

---

## 2. 第一性原理

### 2.1 UVM 解决的是另一个问题

RM 管的是**资源对象**：显存、channel、VA 空间。客户端**显式**分配、显式映射。

UVM 管的是**按需分页**：`cudaMallocManaged` 给一个指针，CPU 和 GPU 都能访问，**页在两边之间自动迁移**。

推论：两者的语义完全不同 ——
- RM：客户端知道每块内存在哪，显式管理
- UVM：**客户端不知道页在哪**，由缺页中断驱动迁移

**不同的问题 → 不同的接口 → 独立的 ioctl 世界。** 这不是历史包袱，是语义分野。

### 2.2 为什么 UVM 能完全开源而 RM 不能

S4/S12 的论断：RM 核心搬进 GSP 固件（闭源），所以外壳能开源。

**UVM 没有搬。** primer §7.1：

> **这一点和 RM 不同**：RM 的核心逻辑已经搬到 GSP 固件里（闭源），开源的只是外壳；而 **UVM 整个是开源的**，包括所有架构相关的 MMU / fault buffer / CE 代码。所以它的命令表可以从源码里精确提取出来，而不必像 RM 那样靠实测。

**S4 实验的物证**：`kernel-open/nvidia-uvm/` **208 个文件**，含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ats_faults.c`。

推论：**知识可得性不对称**（S4 §2.2）→ `gen/uvm_extract.py` 可精确提取，而 RM 某些东西要靠 `fixtures/*.tsv` 实测。

### 2.3 UVM 的 ioctl 编码把两个字段都废掉了

这是本讲最硬的技术点。`driver/virtio_gpu_nv.c:653-662` 与 `device/src/nvidia/files.rs:275-281`：

**陷阱① `_IOC_SIZE` 是假的。**
UVM 把**每个** ioctl 的 size 字段都填 **`0x3000`**（12288）。这是"UVM 愿意读的 buffer 上界"，**不是参数结构体的 sizeof**。

早期 guest 直接信 `_IOC_SIZE(cmd)` → 给一个参数只有 20 字节的命令转发 **12288 字节**。

**陷阱② `_IOC_NR` 会撞。**
`UVM_INITIALIZE = 0x30000001`，`UVM_RESERVE_VA = 0x00000001`。`_IOC_NR` 取低 8 位，**两个都是 1**。

早期 guest 用 `switch(_IOC_NR(cmd))` 分发 → 把 `UVM_RESERVE_VA` 当成 `UVM_INITIALIZE` 的 size 处理。

**推论：guest 除了查表别无选择。** 而且表里必须存**完整 32 位 ioctl 号**，匹配也必须全号匹配。

`nvgpu_find_uvm_cmd @ :2897`：`dev->uvm_cmds[i].num == cmd`（全号，不是 nr）。

### 2.4 缺页中断从哪来：两条路

primer §7.2 的触发链有**两个来源**：

```
① PCIe MSI/MSI-X 中断            ② GSP-RM 的 RPC event
nvidia_isr()                       _kgspRpcMMUFaultQueued()
  nv.c:2825                          kernel_gsp.c:1046
```

`kernel_gsp.c:1037-1054` 的注释：

> "Receive MMU fault queue notification from GSP-RM. **Non-replayable fault handling is split between GSP-RM and the UVM driver.**"

**所以回答 S12 的残留问题：UVM 的逻辑在 CPU 侧（开源），但 fault 通知有一部分来自 GSP。** 两者协作，不是"UVM 也在 GSP 上"。

---

## 3. 代码印证

### 3.1 uvm_cmds 表的结构

guest `struct nvgpu_uvm_cmd`（`:321-326`）：

```c
u32 num;         /* the whole ioctl number, not _IOC_NR */
u32 params_size; /* sizeof the parameter struct */
u32 fd_kind;     /* NVGPU_UVM_FD_*: which file the descriptor names */
u32 fd_at;       /* byte offset of that descriptor */
```

backend `abi::uvm::UvmCmd`（`gen/src/uvm/mod.rs:72`）**更宽**：

```rust
pub struct UvmCmd { num, params_size, fds: &'static [FdSlot] }
pub struct FdSlot { kind: Fd, at: usize, handle: Option<usize> }
```

**`FdSlot.handle` 不上线** —— 那是 backend 自己的校验需求（确认 guest 发回的 handle 与 fd 对得上）。guest 只需把 fd 换成 handle，不需要知道 handle 在参数块哪个偏移。

**两边结构体是投影关系，不是镜像。**

### 3.2 三种 fd kind

`gen/src/uvm/mod.rs:43-51`：

| kind | 线上值 | 含义 | guest 行为 |
|---|---|---|---|
| `Ctl` | 1 | 参数里的 fd 指向本 VM 的 `/dev/nvidiactl` | 解析 → 换成 backend handle |
| `Uvm` | 2 | 指向本 VM 的 `/dev/nvidia-uvm` | 同上 |
| `Foreign` | 3 | backend 没打开过的东西（典型：`UVM_IMPORT_DMA_BUF` 的 dma-buf fd） | **原样转发，backend 拒绝** |

`mod.rs:38-41` 强调：kind 不只是"是不是我们的 fd"，还是"**必须是哪一种**" —— 想要 `nvidiactl` 的命令被塞了 UVM 文件，是另一个命令。

### 3.3 guest 消费流程

`nvgpu_uvm_ioctl @ :2902`

```
nvgpu_find_uvm_cmd(dev, cmd)   ← 全 32 位号查表
  查不到 → -ENOTTY（"is not one the host release takes"）
  查到   → sz = uc->params_size

├─ arg == 0（UVM_DEINITIALIZE 这种无参调用）
│    → kzalloc 一个 sz 大小的**零 buffer** 转发
│      （copy_from_user 不能给 NULL，但 host 仍要写 rmStatus）
├─ fd_kind ∈ {CTL, UVM}
│    → nvgpu_ioctl_translate_fd(nfd, cmd, uarg, sz, uc->fd_at)
└─ 否则 → nvgpu_ioctl_simple
      （UVM_INITIALIZE 也走这里，flags 由 backend 改写）
```

### 3.4 UVM_INITIALIZE：flags 由 backend 决定

`:2978-2984` + `gen/src/uvm/mod.rs:109-125`：

guest **不再自己拼 flags**，直接透传，backend **无视 guest 要什么**，强制发：

```rust
pub const fn ours(&self) -> u64 {
    let mut f = self.multi_process_sharing_mode;  // 必开：backend 替所有 guest 进程持一个 UVM 文件
    if let Some(b) = self.disable_hmm            { f |= b; }  // 必关 HMM：映射的是 guest 无权主张的 host 内存
    if let Some(b) = self.disable_pageable_access{ f |= b; }  // 能关就关
    f
}
```

war story：guest 曾自己 OR 进 bit 2 当 sharing mode，但在 615.71.09 上 bit 2 是 `DISABLE_PAGEABLE_ACCESS`，且该 release 不认识 guest 拼的值 → 直接拒。

### 3.5 版本漂移在 flags 上最淋漓尽致

`gen/src/uvm/mod.rs:89-99`：

| release | mask | `DISABLE_PAGEABLE_ACCESS` | `disable_hmm` / `disable_pageable_migrations` |
|---|---|---|---|
| 535.129.03 | **`0x3`** | **不存在这个 bit** | 只有 `disable_hmm` |
| 615.71.09 | **`0x7`** | 存在 | **两个名字同一个 bit `0x1`**（重命名了含义但保留旧拼写）|

所以 `InitFlags` 里三个字段全是 `Option<u64>` —— **`None` 表示"这个 release 根本没这个 flag"，与"有但没置位"是两回事**。

535 上没法用 bit 关 pageable，backend 得走 `Selected::pageable_must_be_off` 那条别的路。

### 3.6 "一条命令最多一个 fd"

backend 序列化（`files.rs:296-318`）：线上每条只有一个 (kind, at) 位置。若某 release 出现带两个 fd 的命令，**整条被略过** → guest 查不到 → `-ENOTTY`。

`mod.rs:286` 有测试 `a_uvm_command_carries_at_most_one` 断言现有所有 release 满足 `c.fds.len() <= 1`。

**"未来 release 破坏了就显式拒绝，而不是静默错"。**

### 3.7 双侧校验

| 侧 | 校验 | 失败 |
|---|---|---|
| backend 生成期 | `mod.rs:300-315`：`FdSlot.at + 4 <= params_size`，`handle + 4 <= params_size` | cargo test 失败 |
| guest 解析期 | `:5266-5274`：`fd_kind != NONE && fd_at + 4 > params_size` | warn + **丢弃这一条**，继续下一条 |
| guest 运行期 | 查不到 cmd | `-ENOTTY` |
| backend 运行期 | cmd 不在表 / size 不对 / handle 不是本 VM 的 / kind 不匹配 | 拒绝 |

guest 那个校验防的不是 backend 作恶，是"**任何来源的错误答案**"（`:5263-5265`）—— fd_at 指向参数块外会让 guest 越界写自己的 buffer。

### 3.8 与 alloc_sizes 的对比

| | alloc_sizes (S6) | uvm_cmds |
|---|---|---|
| 核心问题 | `paramsSize==0` 时拷多少 | ioctl 号本身不携带 size/nr 信息 |
| guest fallback | **有**（595.58.03 单版本表） | **无** —— 查不到就 `-ENOTTY` |
| 额外语义 | 纯 size | size + fd 位置 + fd 种类 + init flags |
| 缺失后果 | 退回 512 保守上界 | **CUDA 完全起不来** |

**UVM 没有 fallback 是合理的**：信息维度更多，任何一维错都是静默故障，与其猜不如拒。

---

## 4. 实验

### 4.1 Tier 1：观察 UVM 的独立编号空间

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
# sniffer 只解码 type='F'；UVM 的 ioctl type 不是 'F'
# → 用 strace 看 /dev/nvidia-uvm 上的 ioctl，对照 gen/src/uvm/v595_71_09.rs 的 CMD 表
```

**延伸**：写个小程序 `open("/dev/nvidia-uvm")` 后发 `UVM_INITIALIZE`，用 strace 抓完整 32 位号，验证 `_IOC_SIZE` 确实是 `0x3000`。

### 4.2 Tier 2：复用项目探针

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-uvm.sh
```

**通过判据**（`scripts/rig/README.md`）：**7 of 7 UVM calls**

探针：`scripts/rig/guest/rig-probe-uvm.sh` + `uvmprobe.c`

| 观察点 | 预期 |
|---|---|
| 7 个 UVM 调用全过 | 表驱动 size/fd 翻译正确 |
| `--caps` 不含 compute 时 | backend 拒绝 `/dev/nvidia-uvm`，CUDA 报 **`CUDA_ERROR_UNKNOWN`**（**错误名不指任何具体原因**，先查 caps） |
| `UVM_INITIALIZE` 的 flags | backend 改写成 sharing on / HMM off |

> **注意 `--caps` 陷阱**：`vhost-user-nvgpu --help` 实测默认是 `graphics,video,utility`，**compute 默认关闭**。这是 rig README 专门警告的坑。

---

## 5. 残留问题

UVM 的接口与版本机制清楚了。但它的**核心承诺**还没检验：

> `cudaMallocManaged` 说"CPU 和 GPU 都能访问同一块内存，页自动迁移"。
>
> **本项目支持它吗？**
>
> `ARCHITECTURE.md:173-185` 明确列为"不能做"。而且描述的症状很怪：
> **"CPU 写 managed buffer 能正确到 GPU，但 CPU 读 GPU 写过的 managed 内存，回来是陈旧值或零 —— 没有错误、没有 Xid、backend 日志里什么都没有。"**
>
> **为什么会这样？这是实现 bug 还是第一性原理的必然？**

→ **S14｜一个第一性原理的失败：为什么 `cudaMallocManaged` 不能用？**

---

## 附：本讲的第一性原理链条

```
RM 管显式资源对象；UVM 管按需分页
  → 语义完全不同（客户端知不知道页在哪）
  → 独立 ioctl 世界，不是历史包袱

UVM 逻辑没搬进 GSP（与 RM 相反）
  → 完全开源，含架构相关 MMU/fault buffer/CE
  → 命令表可精确提取（uvm_extract.py），不必靠实测
  → 但 fault 通知有一部分来自 GSP RPC（两条来路）

UVM 把 _IOC_SIZE 全填 0x3000（上界非真值）
     把 _IOC_NR 撞号（INITIALIZE 0x30000001 vs RESERVE_VA 1）
  → guest 无法从 ioctl 号推出任何有用信息
  → **除了查表别无选择**，且必须存/匹配完整 32 位号

参数里可能带 fd，且 fd 有三种归属（Ctl/Uvm/Foreign）
  → 表必须携带 fd_kind + fd_at
  → Foreign 原样转发由 backend 拒
  → 一条命令最多一个 fd（超了显式拒绝，不静默错）

init flags 的 bit 含义随 release 变（535 mask 0x3 / 615 mask 0x7，两名同 bit）
  → Option<u64>：None = 该 release 没这个 flag
  → backend 强制改写 flags（sharing on / HMM off / pageable off）
      → 因为 backend 替所有 guest 进程持一个 UVM 文件

信息维度多 → 任何一维错都是静默故障
  → **无 fallback，查不到就拒**（与 alloc_sizes 的 512 保守上界不同）
```