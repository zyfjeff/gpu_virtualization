# S12 源码走读

> **本文件自包含**：关键代码已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`。机制讲解见 [README.md](README.md)。

---

## 1. 只有一条 RPC 队列

**ogkm `src/nvidia/inc/kernel/gpu/gsp/message_queue.h:31-32`**（本机 595.99.02 实测确认）：

```c
#define RPC_TASK_RM_QUEUE_IDX      0
#define RPC_QUEUE_COUNT            1
```

**读什么**：CPU-RM 与 GSP 之间**只有一条队列**。对照 virtio-nvgpu 有两条（ctrl + event）——
因为 GSP RPC 是纯请求/应答，而 virtio-nvgpu 还需要 host→guest 的异步通知（S10）。

---

## 2. 队列元素与 RPC 头

**ogkm `message_queue_priv.h:43-51`**：

```c
typedef struct GSP_MSG_QUEUE_ELEMENT {
    NvU8 authTagBuffer[16];                     // 认证标签
    ...
    NV_DECLARE_ALIGNED(rpc_message_header_v rpc, 8);
} GSP_MSG_QUEUE_ELEMENT;
```

**ogkm `g_rpc-message-header.h:41-52`**：

```c
typedef struct rpc_message_header_v03_00 {
    NvU32 header_version;
    NvU32 signature;
    NvU32 length;
    NvU32 function;                             // ← 调什么
    NvU32 rpc_result;                           // ← 答什么
    ...
```

**读什么**：
- **`authTagBuffer[16]`** —— RPC 带认证。GSP 不是随便什么代码都能指挥的。
- `header_version` —— 与 S6/S16 的版本漂移同类问题。
- `function` / `rpc_result` —— 与 virtio-nvgpu 的 `msg_type` / `hdr.status` 同构。

---

## 3. 三条转发路径的 flags

**ogkm `src/nvidia/inc/kernel/rmapi/control.h`**：

```c
#define RMCTRL_FLAGS_ROUTE_TO_PHYSICAL                0x40      // :233
#define RMCTRL_FLAGS_ROUTE_TO_VGPU_HOST               0x200     // :253
#define RMCTRL_FLAGS_GSP_PLUGIN_FOR_VGPU_GSP          0x10000   // :290
```

`:233` 的注释："forwarded to the physical object if called on the CPU-RM kernel"。

**读什么**：这三个位是**路由标记**，与 S15 讲的**权限标记**（`NON_PRIVILEGED=0x8`、`PRIVILEGED=0x4`）在同一个 flags 字里但语义不同。

**正常路径的入口**（ogkm `entry_points.c:493`）：`_nv04ControlWithSecInfo` 先问 `RmDeprecatedGetControlHandler(pArgs)`，拿到 NULL 才走 resource server 常规分发 —— **而在 GSP-client 构建里，resource server 里相当一部分方法本身就是 RPC stub**。

---

## 4. FINN 序列化与撞值陷阱

**ogkm `rmapi_finn.c:40`** 的 `serverSerializeCtrlDown` 把参数块拉平；实际序列化代码是生成的
（`src/nvidia/interface/rmapi/src/g_finn_rm_api.c`）。

**ogkm `g_finn_rm_api.h:29-37`**：

> "FINN serialization version. **A version mismatch indicates incompatibility between the serializer and the deserializer.**"

**ogkm `nvos.h:2226`**：`NVOS54_FLAGS_FINN_SERIALIZED = 0x4`
**ogkm `control.h:202`**：`RMCTRL_FLAGS_PRIVILEGED = 0x4`

**读什么**：**两个 `0x4`，两个命名空间**。前者在 ioctl 参数块里由调用者填，后者在 NVOC 方法表里由 RM 读。
→ 与 S3 的"同号不同 type"、S15 的"flags==0 是最特权"同类。

---

## 5. 固件路径是拼出来的

**ogkm `kernel-open/nvidia/nv.c:27`**：

```c
#define NV_FIRMWARE_FOR_NAME(name)  "nvidia/" NV_VERSION_STRING "/" name ".bin"
```

**ogkm `nv.c:4040-4053`** `nv_get_firmware()`：

```c
// path is relative to /lib/firmware          :4051
if (request_firmware(&fw,                    :4053
        nv_firmware_for_chip_family(fw_type, fw_chip_family), nvl->dev) != 0)
```

**ogkm `nv-firmware.h:99,104,143-144`**：两个变体 `gsp_ga10x` / `gsp_tu10x`，用 `NV_FIRMWARE_DECLARE_GSP` 声明成 `MODULE_FIRMWARE`（initramfs 打包工具据此带上它们）。

**读什么**：**驱动版本被嵌进路径**。595.99.02 的 `nvidia.ko` 只找 `595.99.02/` 目录。
本机实测：`/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin`（29 MiB）、`gsp_ga10x.bin`（70 MiB）。

---

## 6. WPR 启动链

**ogkm `gsp_fw_wpr_meta.h:32-33`**：

> "Initialized by CPU-RM and DMA'd to FB, at the end of what will be WPR2.
> **Verified, and locked in WPR2 by Booter.**"

**`:210,212`**：
```c
#define GSP_FW_WPR_META_VERIFIED  0xa0a0a0a0a0a0a0a0ULL
#define GSP_FW_WPR_META_MAGIC     0xdc3aae21371a60b3ULL
```

启动链三处代码：
- `kernel_gsp.c:3680` `kgspPopulateWprMeta_HAL` —— CPU-RM 填元数据
- `kernel_gsp_booter.c:132` `s_patchBooterUcodeSignature` —— Booter 校验并锁定
- 之后 GSP 从 WPR 取指运行

**读什么**：**Booter 自己也是签名微码**，签名运行时打补丁。**WPR 之外的显存才是客户端能用的**
→ 解释了 S2 的"15 GiB 显存里有一块客户端永远拿不到"。

---

## 7. GSP 开关：没有那个流传的键名

**ogkm `nv-firmware-registry.h:55-63`**：

```c
#define NV_REG_STR_ENABLE_GPU_FIRMWARE                   "EnableGpuFirmware"
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_DISABLED   0x0
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_ENABLED    0x1
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_DEFAULT    0x2
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_POLICY_ALLOW_FALLBACK  0x10
```

**没有 `NV_REG_STR_RM_DISABLE_GSP_FW`。**

**判定逻辑**（ogkm `gpu_mgr.c:1058-1061`）：

```c
*pbRequestFirmware = (bFirmwareCapable &&
    ((regkeyFirmwareMode == ..._ENABLED) ||
     (bEnableByDefault && (regkeyFirmwareMode != ..._DISABLED))));
```

**编译期硬闸**（ogkm `src/nvidia/generated/rmconfig.h:296`）：

```c
#define RMCFG_FEATURE_GSP_CLIENT_RM  1  // GSP client RM
```

**ogkm `g_gpu_nvoc.h:5673,5684`**：

```c
// IS_GSP_CLIENT    RM is a GSP client with GPU support offloaded to GSP
#define IS_GSP_CLIENT(pGpu)  (RMCFG_FEATURE_GSP_CLIENT_RM && (pGpu)->isGspClient)
```

**读什么**：第一项恒真，实际由 `isGspClient` 决定（`g_gpu_nvoc.c:549-559` 按芯片定：VF 变体与 T234D/T264D 为 FALSE，默认 PF 为 TRUE）。
**发布的构建是 GSP-client 的**，没有专门的"关掉 GSP"键。

本机实测 `/proc/driver/nvidia/params`：`EnableGpuFirmware: 18` = `0x12` = `MODE_DEFAULT | ALLOW_FALLBACK`。

---

## 8. GSS-legacy：规则在命令号里

**ogkm `rmapi_deprecated_control.c:133-136`**：

```c
if (pGpu != NULL && IsGssLegacyCall(pArgs->cmd) &&
    (IS_GSP_CLIENT(pGpu) || gssLegacyVgpuCall))
    return RmGssLegacyRpcCmd;
```

**本项目 `gen/src/rmallow/mod.rs:123-154`**：

```rust
GssRule { mask, privileged, max_params }
// holds():      cmd & mask            mask = 0x00008000
// needs_root(): cmd & 0x0000c000 == 0x0000c000
```

`mod.rs:123-128` 的解释：

> "RM forwards the parameter block **to firmware unread**, so there is no size to require, only the ceiling."

`max_params`：535/580/595.* = **1 MiB**；615.71.09 = **2 MiB**。

**读什么**：位模式落在 **interface ID 字节的最高两位**：

```
0x2080a612   [15:8]=0xa6=1010 0110   bit15=1,bit14=0  → GSS-legacy，非特权
0x2080852e   [15:8]=0x85=1000 0101   bit15=1,bit14=0  → GSS-legacy，非特权
0x2080c52e   [15:8]=0xc5=1100 0101   bit15=1,bit14=1  → GSS-legacy，特权
0x2080018d   [15:8]=0x01            bit15=0          → 普通命令，走 NVOC flags
```

正经的 38 个 interface ID 最高只到 `0x42`（SEC2），全在 `0x00`–`0x7f`，bit15 恒 0。

**孪生命令测试**（`gen/src/rmallow/mod.rs:547-554` 允许 / `:581-586` 拒绝），`:583` 注释：

> `0x2080c52e` is `0x2080852e` with the privileged half set.

**最后一行 `0x2080018d` 正是 S15 实测被拒 12 次的 `GPU_GET_PIDS`** —— bit15=0，普通命令，走 NVOC flags，被 8 条手写 DENY 拦下。**两条拒绝路径在此交汇。**

---

## 9. 本项目侧：guest 绝不碰 GSP

**`device/src/userspace.rs:869-872`** —— `gsp_*.bin` 归 **HOST ONLY** 类，不搬进 guest。

**读什么**：guest 与 GSP 之间隔了两层（virtio-nvgpu + host RM）。**host RM 才是 GSP 的客户端。**
同理 `nvidia-modprobe`（setuid helper）也 HOST ONLY —— guest 里节点是本项目自建的。

---

## 走读产出

1. CPU↔GSP 有几条队列？为什么 virtio-nvgpu 有两条？
2. RPC 头里哪个字段说明它带认证？
3. 三个 ROUTE flag 的值各是多少？它们与权限 flag 是同一语义吗？
4. 两个 `0x4` 分别属于哪个命名空间？
5. 固件路径怎么拼？为什么嵌驱动版本？
6. WPR 启动链三步各在哪？Booter 是什么？
7. 关 GSP 的真键名是什么？为什么没有"专门关掉"的键？
8. `0x2080c52e` 与 `0x2080852e` 差哪一位？各是什么判定结果？