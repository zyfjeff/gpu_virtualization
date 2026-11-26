# S12｜RM 的逻辑在哪跑？—— GSP-RM

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 实验（真机 GSP 活跃）
> **回收 S4 长线残留**：*RM 核心逻辑不在开源部分，那在哪？*
> 复用来源：primer §8.1-8.7（全部逐条核对自 ogkm 580.126.20）
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S4 建立了"开源的是外壳"这个论断，并留下具体问题：

- `kernel_gsp.c` **6726 行**（580 版是 5691）在做什么？
- `rpc.c` **11824 行**，为什么在 **`vgpu/`** 目录下？
- `RPC_QUEUE_COUNT = 1` —— 只有一条队列？
- 本机 host 上有 **`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin`（29 MiB）**，它是什么？

还有一个常见误解要纠正：

> **"GSP 是 Ampere 及以后才有的" —— 对吗？**

本机是 **Turing T4**，而 `nvidia-smi -q` 报 **`GSP Firmware Version: 595.99.02`**。

---

## 2. 第一性原理

### 2.1 为什么把 RM 搬到 GPU 上

S4 推过：厂商要开源内核模块（GPL），又不想公开核心 IP → 把核心搬出内核模块。

搬到哪？三个候选：
- 用户态守护进程 → 仍需开源或至少可逆向，且性能/延迟差
- 另一个 CPU 核 → 不解决 IP 问题
- **GPU 上的嵌入式处理器** → 固件是二进制 blob，不受 GPL 约束，且**离硬件最近**

primer §8.1：

> **GSP = GPU System Processor**，**Turing 及之后**的 NVIDIA GPU 上都有这么一个（或几个）嵌入式处理器。从 **515 系列**驱动开始，NVIDIA 把 RM 的很大一部分逻辑从 CPU 上的内核模块搬到了 GPU 上的 GSP 固件里，这套架构俗称 **GSP-RM**。
>
> 好处：内核模块代码大幅减少，**同一份固件可在 Linux/Windows/不同内核版本上复用**，NVIDIA 也能把更多逻辑闭源在固件里。

**所以"Turing 没有 GSP"是错的。** primer 明写"Turing 及之后"，本机 T4 实测 GSP 活跃，且固件文件就叫 `gsp_tu10x.bin`（TU10x = Turing）。

### 2.2 为什么复用 vGPU 的 RPC

`rpc.c` 在 `vgpu/` 目录下不是历史遗留，是**有意的复用**。

primer §8.2：

> **GSP-RM 复用的正是 vGPU 那套 host/guest RPC 机制**，只是两端从"两个内核"变成了"CPU 和 GPU"。

第一性原理：**两者要解决的问题同构** —— 两个地址空间不同的执行体之间传递"调用 + 参数 + 结果"。vGPU 已经解决了它，没必要重造。

推论：**内嵌指针在 RPC 里无意义**（两边地址空间不同）→ 参数必须**序列化拉平**。这与 S7/S8 讲的 virtio-nvgpu 翻译问题**是同一类问题**，只是边界不同。

### 2.3 为什么固件路径里嵌驱动版本

primer §8.4：装载走 Linux 标准 `request_firmware`（`kernel-open/nvidia/nv.c:4040`），文件名**不是模块参数，是拼出来的**（`nv.c:27`）：

```c
#define NV_FIRMWARE_FOR_NAME(name)  "nvidia/" NV_VERSION_STRING "/" name ".bin"
```

推论：**一个 595.99.02 的 `nvidia.ko` 只会去找 `595.99.02/` 目录下的 blob**，装别的版本在那儿它不看。

**这是 S2 "用户态/内核态必须同版本"在固件侧的对应物。** 三方（UMD / KMD / 固件）必须同版本。

**本机实测完全对应**：`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin`。

### 2.4 为什么 guest 绝不需要固件

primer §8.4 末尾：

> **host 上必须有 `gsp_*.bin`，而 guest 里不需要** —— guest 从不直接碰 GSP，**它连 BAR0 都摸不到**。

第一性原理：GSP 由 **host 的 RM** 装载与通信。guest 的 RM 调用被本项目转发到 host，**host RM 才是 GSP 的客户端**。guest 与 GSP 之间隔了两层（virtio-nvgpu + host RM）。

推论：`gsp_*.bin` 属 **HOST ONLY**（`device/src/userspace.rs:869-872`），搬进 guest 毫无意义。同理 `nvidia-modprobe`（setuid helper）也 HOST ONLY —— guest 里节点是本项目自建的。

---

## 3. 代码印证

### 3.1 CPU 侧的三处代码

primer §8.2【已核实，ogkm 580.126.20，`git log -1` = `beeb40f4`】：

| 位置 | 580 行数 | **本机 595.99.02 实测** | 是什么 |
|---|---|---|---|
| `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | 5691 | **6726** | CPU 侧 GSP 对象：装载固件、建队列、发 RPC、收事件 |
| `src/nvidia/src/kernel/**vgpu**/rpc.c` | 11650 | **11824** | RPC 层本体 |
| `src/common/shared/msgq/msgq.c` | 787 | — | 底下的共享环形队列库 |

**只有一条队列**（`message_queue.h:31-32`，本机实测确认）：

```c
#define RPC_TASK_RM_QUEUE_IDX      0
#define RPC_QUEUE_COUNT            1
```

队列元素与 RPC 头（`message_queue_priv.h:43-51`、`g_rpc-message-header.h:41-52`）：

```c
typedef struct GSP_MSG_QUEUE_ELEMENT {
    NvU8 authTagBuffer[16];                     // 认证标签
    NV_DECLARE_ALIGNED(rpc_message_header_v rpc, 8);
} GSP_MSG_QUEUE_ELEMENT;

typedef struct rpc_message_header_v03_00 {
    NvU32 header_version;
    NvU32 signature;
    NvU32 length;
    NvU32 function;      // ← 调什么
    NvU32 rpc_result;    // ← 答什么
    ...
```

**注意 `authTagBuffer[16]`** —— RPC 是**带认证**的。GSP 不是随便什么代码都能指挥的。

### 3.2 哪些调用被转发：三条路，判据完全不同

primer §8.3：

**（1）GSS-legacy** —— 看**命令号的位模式**（§8.6，最特殊的一条）

**（2）NVOC flags 里标了路由的**（`control.h`）：

| flag | 值 | 出处 | 含义 |
|---|---|---|---|
| `RMCTRL_FLAGS_ROUTE_TO_PHYSICAL` | `0x40` | `control.h:233` | "forwarded to the physical object if called on the CPU-RM kernel" |
| `RMCTRL_FLAGS_ROUTE_TO_VGPU_HOST` | `0x200` | `control.h:253` | 转给 vGPU host |
| `RMCTRL_FLAGS_GSP_PLUGIN_FOR_VGPU_GSP` | `0x10000` | `control.h:290` | 交给 vGPU-GSP 插件 |

**（3）其余正常路径**：`_nv04ControlWithSecInfo`（`entry_points.c:493`）先问 `RmDeprecatedGetControlHandler`，拿到 NULL 才走 resource server 常规分发 —— **而在 GSP-client 构建里，resource server 里相当一部分方法本身就是 RPC stub**。

### 3.3 参数怎么过去：FINN 序列化

`rmapi_finn.c:40` 的 `serverSerializeCtrlDown` 把参数块拉平，实际序列化代码是**生成的**（`src/nvidia/interface/rmapi/src/g_finn_rm_api.c`）。

调用者在 `NVOS54.flags` 里置 `NVOS54_FLAGS_FINN_SERIALIZED = 0x4`（`nvos.h:2226`）表示"我这块已是 FINN 格式"。

生成的头文件解释为什么必须带版本号（`g_finn_rm_api.h:29-37`）：

> "FINN serialization version. **A version mismatch indicates incompatibility between the serializer and the deserializer.**"

**→ 与 S6/S16 的 ABI 漂移是同一类问题，在 CPU↔GSP 边界上的体现。**

### 3.4 又一个撞值陷阱

primer §8.3 的 ⚠️：

> `NVOS54_FLAGS_FINN_SERIALIZED` 是 **`0x4`**，`RMCTRL_FLAGS_PRIVILEGED`（`control.h:202`）**也是 `0x4`**。它们是**两个不同的 flags 命名空间** —— 前者在 ioctl 参数块里、由调用者填；后者在 NVOC 生成的方法表里、由 RM 自己读。**看到 `0x4` 先问是哪一套。**

**这与 S4 的 `flags==0` 陷阱、S3 的"同号不同 type"是同一类认知错误：脱离命名空间谈数值。**

### 3.5 WPR：固件怎么被保护

**WPR = Write-Protected Region**，显存里一块被硬件锁成不可写的区域。

`gsp_fw_wpr_meta.h:32-33`：

> "Initialized by CPU-RM and DMA'd to FB, at the end of what will be WPR2. **Verified, and locked in WPR2 by Booter.**"

结构 `GspFwWprMeta`（`:60-208`），魔数 `GSP_FW_WPR_META_MAGIC = 0xdc3aae21371a60b3ULL`（`:212`），验证标记 `GSP_FW_WPR_META_VERIFIED = 0xa0a0a0a0a0a0a0a0ULL`（`:210`）。

启动链：

```
CPU-RM 填 WPR 元数据      kernel_gsp.c:3680   kgspPopulateWprMeta_HAL
       ↓ DMA 进显存
Booter 校验并锁定         kernel_gsp_booter.c:132   s_patchBooterUcodeSignature
       ↓ 把 GSP 固件锁进 WPR2
GSP 从 WPR 里取指运行
```

**Booter 自己也是签名过的微码**，签名在运行时被打补丁。**WPR 之外的显存才是 RM 和客户端能用的。**

→ 这解释了 S2 的"15 GiB 显存"里有一块是**客户端永远拿不到的**。

### 3.6 能不能关掉 GSP

primer §8.5 先给一个**否定结果**：

> **没有 `NV_REG_STR_RM_DISABLE_GSP_FW` 这个键。** 真正的开关叫 **`EnableGpuFirmware`**（`nv-firmware-registry.h:55`），三个模式加一个策略位（`:57-63`）。

**这是"查文档不如查源码"的又一例** —— 网上流传的键名是错的。

---

## 4. 实验（Tier 1，真机 GSP 活跃）

脚本：[`labs/baremetal/s12-gsp-observe/run.sh`](../../labs/baremetal/s12-gsp-observe/run.sh)

```sh
cd labs/baremetal/s12-gsp-observe
./run.sh
```

### 4.1 实测结果（2026-11-26，2× Tesla T4 / 595.99.02）

| 观察项 | 实测 |
|---|---|
| `nvidia-smi -q` GSP Firmware Version | **595.99.02**（两张卡都是） |
| 模块类型 | **Open Kernel Module** |
| 固件文件 | `/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin` **29 MiB** |
| 同目录另一变体 | `gsp_ga10x.bin` **70 MiB**（Ampere，本机不用） |
| ogkm 里有固件吗 | **没有** |
| `kernel_gsp.c` | **6726 行** |
| `rpc.c`（在 `vgpu/`） | **11824 行** |
| `RPC_QUEUE_COUNT` | **1** |

### 4.2 判读要点

- **Turing 上 GSP 活跃** → 纠正"Ampere+ 才有"的误解
- **固件名 `tu10x` 与卡架构对应**（TU104 → tu10x）；`ga10x` 是 Ampere，本机装了但不用
- **固件路径含驱动版本** → 三方同版本约束的物证
- **29 MiB 闭源核心 vs 121 MiB 开源外壳**（S4）→ 体量不等于核心

### 4.3 延伸（学生自己做）

1. 查 `EnableGpuFirmware` 的当前值（`/proc/driver/nvidia/params` 或 registry），确认本机是 ENABLED
2. 对照 primer §8.6 的 **GSS-legacy 位模式**，在 S3 抓到的 `cmd=0x2080182a` 上判断它走哪条转发路
3. 思考：**本项目转发 RM 调用到 host，host RM 再转发到 GSP —— 这是两层 RPC。FINN 序列化发生在哪一层？guest 需要关心吗？**（答案：不需要，guest 只面对 ioctl ABI；FINN 是 host RM ↔ GSP 的事）

---

## 5. 残留问题

GSP 清楚了：RM 核心在固件，CPU 侧是外壳 + RPC，三方必须同版本，guest 绝不碰 GSP。

但 S4 还指出一个**不对称**：

> **RM 的核心闭源在固件里，而 UVM 整个是开源的**（`kernel-open/nvidia-uvm/` 208 个文件，连 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c` 都在）。
>
> **UVM 也在 GSP 上跑吗？**
> 如果不在，那它的缺页处理是谁做的？中断从哪来？
> 而且 S13 要问：**为什么 UVM 是一个"独立的 ioctl 世界"？**

→ **S13｜UVM 为什么是独立世界？**

---

## 附：本讲的第一性原理链条

```
要开源内核模块（GPL）但不公开核心 IP
  → 核心必须搬出内核模块，搬到不受 GPL 约束处
  → GPU 上的嵌入式处理器（GSP）最合适：二进制 blob + 离硬件最近
      → Turing 及之后都有 GSP；515 起 RM 逻辑搬进去
      → **本机 Turing T4 实测 GSP 活跃，固件 gsp_tu10x.bin 29 MiB**

CPU 与 GSP 是两个地址空间不同的执行体
  → 与 vGPU host/guest 问题同构 → **复用 vgpu/rpc.c**
  → 内嵌指针无意义 → FINN 序列化拉平 + 版本号
      → 与 virtio-nvgpu 的翻译问题同类，只是边界不同

固件必须与 KMD 同版本
  → 路径拼进版本号：nvidia/<VERSION>/gsp_*.bin
  → 595.99.02 的 nvidia.ko 只找 595.99.02/ 目录
      → UMD / KMD / 固件三方同版本（S2 约束的固件侧）

GSP 由 host RM 装载与通信
  → guest 的调用经 virtio-nvgpu 转发到 host RM，host RM 才是 GSP 客户端
  → guest 连 BAR0 都摸不到
      → gsp_*.bin **HOST ONLY**，搬进 guest 无意义

固件需保护 → WPR（硬件锁成不可写的显存区）
  → CPU-RM 填元数据 → DMA → Booter 校验锁定 → GSP 从 WPR 取指
  → WPR 之外的显存才是客户端能用的
```