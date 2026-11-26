# S12｜RM 的逻辑在哪跑？—— GSP-RM

> **Part V — 命令提交、GSP、UVM** · 约 2h · Tier 1 实验（真机 GSP 活跃）
> **回收 S4 长线残留**：*RM 核心逻辑不在开源部分，那在哪？*
>
> **本讲自包含**：机制全部写在这里。代码出处以 `文件:行` 标注
> （virtio-nvgpu 或其数据源 open-gpu-kernel-modules，下称 **ogkm**），关键代码已内嵌。
> 标注【已核实】的出自 ogkm **580.126.20**；本机 **595.99.02** 的差异另行标出。

---

## 1. 问题

S4 建立了"开源的是外壳"这个论断，并留下具体问题：

- `kernel_gsp.c` **6726 行**（580 版是 5691）在做什么？
- `rpc.c` **11824 行**，为什么在 **`vgpu/`** 目录下？
- `RPC_QUEUE_COUNT = 1` —— 只有一条队列？
- 本机 host 上有 **`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin`（29 MiB）**，它是什么？

还有一个常见误解要纠正：

> **"GSP 是 Ampere 及以后才有的" —— 对吗？**

本机是 **Turing T4**，而 `nvidia-smi -q` 报 **`GSP Firmware Version: 595.99.02`**。**不对。**

---

## 2. GSP 是什么，为什么把 RM 搬上去

**GSP = GPU System Processor**，**Turing 及之后**的 NVIDIA GPU 上都有这么一个（或几个）嵌入式处理器。

从 **515 系列**驱动开始，NVIDIA 把 RM 的很大一部分逻辑**从 CPU 上的内核模块搬到了 GPU 上的 GSP 固件里**，这套架构俗称 **GSP-RM**。

好处三条：
1. 内核模块里的代码大幅减少
2. **同一份固件可在 Linux/Windows/不同内核版本上复用**
3. NVIDIA 能把更多逻辑**闭源在固件里**

**因果顺序很重要**：先有 GSP-RM（515+），后有 ogkm（2022）。
**开源之所以可能，正因为核心已经不在内核模块里了。**（S4 的核心论断）

直接后果：host 上必须有 GSP 固件文件（`gsp_*.bin`），它属 **HOST ONLY** 一类
（`device/src/userspace.rs:869-872`），**绝不进 guest**。

---

## 3. CPU-RM 与 GSP 之间怎么说话【已核实】

代码分三处：

| 位置（ogkm） | 580 行数 | **本机 595.99.02** | 是什么 |
|---|---|---|---|
| `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | 5691 | **6726** | CPU 侧 GSP 对象：装载固件、建队列、发 RPC、收事件 |
| `src/nvidia/src/kernel/**vgpu**/rpc.c` | 11650 | **11824** | RPC 层本体 |
| `src/common/shared/msgq/msgq.c` | 787 | — | 底下的共享环形队列库 |

**`rpc.c` 在 `vgpu/` 目录下不是历史遗留，是有意复用**：

> **GSP-RM 复用的正是 vGPU 那套 host/guest RPC 机制**，只是两端从"两个内核"变成了"CPU 和 GPU"。

第一性原理：**两者要解决的问题同构** —— 两个地址空间不同的执行体之间传递"调用 + 参数 + 结果"。vGPU 已经解决了它，没必要重造。

**只有一条队列**（`src/nvidia/inc/kernel/gpu/gsp/message_queue.h:31-32`，本机实测确认）：

```c
#define RPC_TASK_RM_QUEUE_IDX      0
#define RPC_QUEUE_COUNT            1
```

队列元素与 RPC 头的形状（`message_queue_priv.h:43-51`、`g_rpc-message-header.h:41-52`）：

```c
typedef struct GSP_MSG_QUEUE_ELEMENT {
    NvU8 authTagBuffer[16];                     // 认证标签
    ...
    NV_DECLARE_ALIGNED(rpc_message_header_v rpc, 8);
} GSP_MSG_QUEUE_ELEMENT;

typedef struct rpc_message_header_v03_00 {
    NvU32 header_version;
    NvU32 signature;
    NvU32 length;
    NvU32 function;                             // ← 调什么
    NvU32 rpc_result;                           // ← 答什么
    ...
```

**注意 `authTagBuffer[16]`** —— RPC 是**带认证**的。GSP 不是随便什么代码都能指挥的。

> **与 virtio-nvgpu 的对照**：本项目也是"两个地址空间不同的执行体传调用+参数+结果"，
> 也用环形队列（virtqueue）。**同一类问题的两个实例**，边界不同而已。
> 区别是 GSP RPC 带认证标签，而 virtio-nvgpu 的信任边界靠 backend 的降权与 allowlist（S15）。

---

## 4. 哪些调用会被转发过去【已核实】

**三条路，判据完全不同。**

### (1) GSS-legacy —— 看命令号的位模式

见 §7，这是最特殊的一条。

### (2) NVOC flags 里标了路由的

`control.h` 有三个位：

| flag | 值 | 出处 | 含义 |
|---|---|---|---|
| `RMCTRL_FLAGS_ROUTE_TO_PHYSICAL` | `0x40` | `control.h:233` | "forwarded to the physical object if called on the CPU-RM kernel" |
| `RMCTRL_FLAGS_ROUTE_TO_VGPU_HOST` | `0x200` | `control.h:253` | 转给 vGPU host |
| `RMCTRL_FLAGS_GSP_PLUGIN_FOR_VGPU_GSP` | `0x10000` | `control.h:290` | 交给 vGPU-GSP 插件 |

### (3) 其余的正常路径

`_nv04ControlWithSecInfo`（`entry_points.c:493`）先问 `RmDeprecatedGetControlHandler(pArgs)`，
拿到 NULL 才走 resource server 的常规分发 —— **而在 GSP-client 构建里，resource server 里相当一部分方法本身就是 RPC stub**。

### 参数怎么过去：FINN 序列化

**内嵌指针在 RPC 里是没意义的**（两边地址空间不同），所以参数块要先被**拉平**。

`rmapi_finn.c:40` 的 `serverSerializeCtrlDown` 做这件事，实际序列化代码是**生成的**
（`src/nvidia/interface/rmapi/src/g_finn_rm_api.c`）。

调用者在 `NVOS54.flags` 里置 `NVOS54_FLAGS_FINN_SERIALIZED = 0x4`（`nvos.h:2226`）
表示"我这块已经是 FINN 格式了"。

生成的头文件解释了为什么它必须带版本号（`g_finn_rm_api.h:29-37`）：

> "FINN serialization version. **A version mismatch indicates incompatibility between the serializer and the deserializer.**"

**→ 与 S6/S16 的 ABI 漂移是同一类问题，在 CPU↔GSP 边界上的体现。**

> ⚠️ **一个撞值的陷阱。** `NVOS54_FLAGS_FINN_SERIALIZED` 是 **`0x4`**，
> `RMCTRL_FLAGS_PRIVILEGED`（`control.h:202`）**也是 `0x4`**。
> 它们是**两个不同的 flags 命名空间** —— 前者在 ioctl 参数块里、由调用者填；
> 后者在 NVOC 生成的方法表里、由 RM 自己读。**看到 `0x4` 先问是哪一套。**
>
> 这与 S3 的"同号不同 type"、S15 的"flags==0 是最特权"是同一类认知错误：
> **脱离命名空间谈数值。**

---

## 5. 固件本身：`gsp_*.bin` 与 WPR【已核实】

### 装载走 Linux 标准 `request_firmware`

`kernel-open/nvidia/nv.c:4040` 的 `nv_get_firmware()`：

```c
// path is relative to /lib/firmware          :4051
if (request_firmware(&fw,                    :4053
        nv_firmware_for_chip_family(fw_type, fw_chip_family), nvl->dev) != 0)
```

**文件名不是模块参数，是拼出来的**（`nv.c:27`）：

```c
#define NV_FIRMWARE_FOR_NAME(name)  "nvidia/" NV_VERSION_STRING "/" name ".bin"
```

于是实际路径是 `/lib/firmware/nvidia/<驱动版本>/gsp_<芯片族>.bin`。
两个变体：`gsp_ga10x`（`nv-firmware.h:99`）和 `gsp_tu10x`（`:104`），
用 `NV_FIRMWARE_DECLARE_GSP` 声明成 `MODULE_FIRMWARE`（`:143-144`），
这样 initramfs 打包工具知道要带上它们。

**驱动版本被嵌进了固件路径里。** 一个 595.99.02 的 `nvidia.ko` **只会去找 `595.99.02/` 目录下的 blob**，装别的版本在那儿它不看。

**这是"用户态/内核态必须同版本"在固件侧的对应物 —— 三方（UMD / KMD / 固件）必须同版本。**

**本机实测完全对应**：
```
/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin    29 MiB   ← T4 = TU104，用这个
/lib/firmware/nvidia/595.99.02/gsp_ga10x.bin    70 MiB   ← Ampere，装了但本机不用
```

### WPR：固件怎么被保护

**WPR = Write-Protected Region**，显存里一块被硬件锁成不可写的区域。

元数据结构的注释把启动顺序说得很清楚（`gsp_fw_wpr_meta.h:32-33`）：

> "Initialized by CPU-RM and DMA'd to FB, at the end of what will be WPR2.
> **Verified, and locked in WPR2 by Booter.**"

结构是 `GspFwWprMeta`（`:60-208`），带魔数与验证标记：
```c
#define GSP_FW_WPR_META_MAGIC     0xdc3aae21371a60b3ULL   // :212
#define GSP_FW_WPR_META_VERIFIED  0xa0a0a0a0a0a0a0a0ULL   // :210
```

启动链：

```
CPU-RM 填 WPR 元数据      kernel_gsp.c:3680   kgspPopulateWprMeta_HAL
       ↓ DMA 进显存
Booter 校验并锁定         kernel_gsp_booter.c:132   s_patchBooterUcodeSignature
       ↓ 把 GSP 固件锁进 WPR2
GSP 从 WPR 里取指运行
```

**Booter 自己也是一段签名过的微码**，签名在运行时被打补丁。
**WPR 之外的显存才是 RM 和客户端能用的。**

→ 这解释了 S2 的"15 GiB 显存"里有一块是**客户端永远拿不到的**。

### 为什么 guest 绝不需要固件

**host 上必须有 `gsp_*.bin`，而 guest 里不需要** —— guest 从不直接碰 GSP，**它连 BAR0 都摸不到**。

第一性原理：GSP 由 **host 的 RM** 装载与通信。guest 的 RM 调用被本项目转发到 host，
**host RM 才是 GSP 的客户端**。guest 与 GSP 之间隔了两层（virtio-nvgpu + host RM）。

同理 `nvidia-modprobe`（setuid helper）也 HOST ONLY —— guest 里节点是本项目自建的，
一个试图 modprobe 不存在的驱动的 setuid helper 只会失败得令人困惑。

---

## 6. 这一版还能不能不用 GSP【已核实】

**先说一个否定的结果：没有 `NV_REG_STR_RM_DISABLE_GSP_FW` 这个键。**
（网上流传的这个名字是错的 —— **查文档不如查源码**。）

真正的开关叫 **`EnableGpuFirmware`**（`nv-firmware-registry.h:55`），三个模式加一个策略位（`:57-63`）：

```c
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_DISABLED   0x0
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_ENABLED    0x1
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_DEFAULT    0x2
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_POLICY_ALLOW_FALLBACK  0x10
```

判定逻辑全在 `gpu_mgr.c:1032` 的 `gpumgrGetRmFirmwarePolicy`，`:1058-1061` 这一行就是全部：

```c
*pbRequestFirmware = (bFirmwareCapable &&
    ((regkeyFirmwareMode == ..._ENABLED) ||
     (bEnableByDefault && (regkeyFirmwareMode != ..._DISABLED))));
```

**但编译期还有一道闸，而且是硬编码的**（`src/nvidia/generated/rmconfig.h:296`）：

```c
#define RMCFG_FEATURE_GSP_CLIENT_RM  1  // GSP client RM
```

于是那个到处出现的判断（`g_gpu_nvoc.h:5673, 5684`）：

```c
// IS_GSP_CLIENT    RM is a GSP client with GPU support offloaded to GSP
#define IS_GSP_CLIENT(pGpu)  (RMCFG_FEATURE_GSP_CLIENT_RM && (pGpu)->isGspClient)
```

在这个构建里第一项**恒为真**，实际由 `isGspClient` 决定 —— 它在 HAL 初始化时按芯片定
（`g_gpu_nvoc.c:549-559`）：VF 变体和 T234D/T264D 置 `NV_FALSE`，默认 PF 路径置 `NV_TRUE`。

**结论：发布的这个构建是 GSP-client 的。** 单片式（纯 CPU）RM 只能通过 `ALLOW_FALLBACK` 策略或 disabled 模式那条路走到，**没有一个专门的"把 GSP 关掉"的注册表键**。

**这对代理意味着什么**：GSP 在不在，`/dev/nvidia*` 的 ABI 是一样的 —— **转发方案从 guest 那一侧看不出区别**。但下一节那条位模式判定的分支是不是活的，取决于它：

```c
// rmapi_deprecated_control.c:133-136
if (pGpu != NULL && IsGssLegacyCall(pArgs->cmd) &&
    (IS_GSP_CLIENT(pGpu) || gssLegacyVgpuCall))
    return RmGssLegacyRpcCmd;
```

只有 `IS_GSP_CLIENT` 或 vGPU 下才走 RPC，否则那批命令留在 CPU 上按普通 control 处理。

**本机实测**：`/proc/driver/nvidia/params` → `EnableGpuFirmware: 18`、`EnableGpuFirmwareLogs: 2`。
（`18 = 0x12 = MODE_DEFAULT(0x2) | POLICY_ALLOW_FALLBACK(0x10)`。）

---

## 7. GSS-legacy：权限编码在命令号里，不在 flags 里

RM 里有一批命令，它自己**不实现**，而是把参数块**原样转发给 GSP 固件**。这类命令叫 "GSS legacy"（GSS = GPU System Software）。

**对代理来说这是个安全难题**，因为：

1. **权限不由 NVOC flags 决定。** 普通命令的权限写在 NVOC 导出方法表里，class 的写在 `resource_list.h`。**GSS-legacy 命令两处都没有** —— 它们的权限编码在**命令号的位模式**里。
2. **没有精确尺寸可校验。** RM 根本不读参数块，只是转发，所以没有 `sizeof` 可以要求。

本项目的规则（`gen/src/rmallow/mod.rs:123-154`）：

```rust
GssRule { mask, privileged, max_params }
```

- `holds()` 测试 `cmd & mask`，**`mask = 0x00008000`** —— 这一位置位说明是 GSS-legacy
- `needs_root()` 测试 **`cmd & 0x0000c000 == 0x0000c000`** —— 这两位都置位说明需要特权

这两个位模式直接抄自 RM 源码的 `RmGssLegacyRpcCmd` / `IsGssLegacyCall`。

`max_params` 是唯一能施加的尺寸约束：

| release | `max_params` |
|---|---|
| 535.129.03 / 580.178.04 / 595.* | **1 MiB**（1048576） |
| 615.71.09 | **2 MiB**（2097152） |

`gen/src/rmallow/mod.rs:123-128` 的解释：

> "RM forwards the parameter block **to firmware unread**, so there is no size to require, only the ceiling."

**这是一个"只能尽力而为"的安全边界。** 代理无法知道固件会怎么处理那个参数块，只能确保调用者是无特权的、且块不超过上限。

### 位模式落在命令号的哪一段

**正是 interface ID 那个字节的最高两位**：

```
0x2080a612   [15:8] = 0xa6 = 1010 0110   bit15=1, bit14=0  → GSS-legacy，非特权
0x2080852e   [15:8] = 0x85 = 1000 0101   bit15=1, bit14=0  → GSS-legacy，非特权
0x2080c52e   [15:8] = 0xc5 = 1100 0101   bit15=1, bit14=1  → GSS-legacy，特权
0x2080018d   [15:8] = 0x01              bit15=0           → 普通命令，走 NVOC flags
```

而正经的 38 个 interface ID 最高只到 **`0x42`（SEC2）**，全在 `0x00`–`0x7f`，**bit15 恒为 0**。

**所以 interface 字节的 bit15 被预留成"这条命令 RM 自己不实现，原样转给固件"的标记，bit14 是"而且它要 root"。**

这就解释了为什么 GSS-legacy 没有 NVOC flags 可查（`rmallow/mod.rs:125`："There are no flags for these anywhere; **the rule is in the command number**"）—— **它的特权信息本来就不在 flags 里，在编号里。**

### 一对孪生命令（测试用例）

```
0x85 = 1000 0101   bit15=1 bit14=0  → GSS-legacy，非特权 → 允许
0xc5 = 1100 0101   bit15=1 bit14=1  → GSS-legacy，特权   → 拒绝
        ↑
     只差这一位
```

`gen/src/rmallow/mod.rs:583` 的注释点明关系：

> `0x2080c52e` is `0x2080852e` with the privileged half set.

**注意最后一行 `0x2080018d`** —— 那正是 **S15 实验里被 backend 拒绝 12 次的 `NV2080_CTRL_CMD_GPU_GET_PIDS`**。
它 bit15=0，是**普通命令**，走 NVOC flags；RM 认为它非特权，但**它答的是 host 的进程列表**，
所以被本项目的 **8 条手写 DENY** 之一拦下。**两条不同的拒绝路径，在此交汇。**

---

## 8. 实验（Tier 1，真机 GSP 活跃）

脚本：[`labs/baremetal/s12-gsp-observe/run.sh`](../../labs/baremetal/s12-gsp-observe/run.sh)

```sh
cd labs/baremetal/s12-gsp-observe
./run.sh
```

### 8.1 实测结果（2026-11-26，3× Tesla T4 / 595.99.02）

| 观察项 | 实测 |
|---|---|
| `nvidia-smi -q` GSP Firmware Version | **595.99.02**（每张卡都报） |
| 模块类型 | **Open Kernel Module** |
| 固件文件 | `/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin` **29 MiB** |
| 同目录另一变体 | `gsp_ga10x.bin` **70 MiB**（Ampere，本机不用） |
| ogkm 里有固件吗 | **没有** |
| `kernel_gsp.c` | **6726 行**（580 版 5691 → **+1035**） |
| `rpc.c`（在 `vgpu/`） | **11824 行**（580 版 11650 → **+174**） |
| `RPC_QUEUE_COUNT` | **1** |
| `EnableGpuFirmware` | **18** = `MODE_DEFAULT \| ALLOW_FALLBACK` |

### 8.2 判读要点

- **Turing 上 GSP 活跃** → 纠正"Ampere+ 才有"的误解
- **固件名 `tu10x` 与卡架构对应**（TU104 → tu10x）
- **固件路径含驱动版本** → 三方同版本约束的物证
- **29 MiB 闭源核心 vs 121 MiB 开源外壳**（S4）→ **体量不等于核心**
- **行数漂移**：连外壳都在两个 release 间漂了 1035 行；固件里的漂移看不到，只能实测

### 8.3 延伸（学生自己做）

1. **判断 S3 抓到的 `cmd=0x2080182a` 走哪条转发路**：
   `[15:8] = 0x18 = 0001 1000`，bit15=0 → **普通命令**，走 NVOC flags，不是 GSS-legacy。
2. **构造一对 GSS-legacy 孪生命令**：取 `0x2080852e`，把 bit14 置起来得 `0x2080c52e`，
   用 §7 的规则判断哪个允许哪个拒绝。
3. **两层 RPC 的思考**：本项目转发 RM 调用到 host，host RM 再转发到 GSP。
   **FINN 序列化发生在哪一层？guest 需要关心吗？**
   答案：不需要。guest 只面对 ioctl ABI；FINN 是 host RM ↔ GSP 的事。
   **这正是"虚拟化 ABI 而非设备"的收益 —— 下层复杂度被 host 吸收。**

---

## 9. 残留问题

GSP 清楚了：RM 核心在固件，CPU 侧是外壳 + RPC，三方必须同版本，guest 绝不碰 GSP。

但 S4 还指出一个**不对称**：

> **RM 的核心闭源在固件里，而 UVM 整个是开源的**（`kernel-open/nvidia-uvm/` 208 个文件，
> 连 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c` 都在）。
>
> **UVM 也在 GSP 上跑吗？** 如果不在，那它的缺页处理是谁做的？中断从哪来？
> 而且：**为什么 UVM 是一个"独立的 ioctl 世界"？**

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
      → RPC 带 authTagBuffer[16]：GSP 不是谁都能指挥

固件必须与 KMD 同版本
  → 路径拼进版本号：nvidia/<VERSION>/gsp_*.bin
      → UMD / KMD / 固件三方同版本

GSP 由 host RM 装载与通信
  → guest 的调用经 virtio-nvgpu 转发到 host RM，host RM 才是 GSP 客户端
  → guest 连 BAR0 都摸不到
      → gsp_*.bin **HOST ONLY**

固件需保护 → WPR（硬件锁成不可写的显存区）
  → CPU-RM 填元数据 → DMA → Booter 校验锁定 → GSP 从 WPR 取指
  → WPR 之外的显存才是客户端能用的

GSS-legacy 命令 RM 自己不实现，原样转给固件
  → 没有 NVOC flags，没有 sizeof
  → **特权信息编码在命令号的 bit15/bit14**
  → 代理只能尽力而为：查位模式 + 限尺寸上限
```