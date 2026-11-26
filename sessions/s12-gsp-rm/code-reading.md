# S12 代码走读清单

> **本讲主要读 primer §8（行 2410-2673）**，全部逐条核对自 ogkm **580.126.20**（`git log -1` = `beeb40f4`）。
> 本机 ogkm 是 **595.99.02**，行数已实测漂移，对照读。

## 1. GSP 是什么（10 min，必读）

| 位置 | 读什么 |
|---|---|
| **primer `:2414-2418`** | §8.1 **GSP = GPU System Processor，Turing 及之后都有**；515 起 RM 逻辑搬进固件；**"开源的 ogkm 之所以能开源，很大程度上就是因为核心逻辑已经在固件里了"** |
| primer `:2420` | **自我标注**：哪段是【通用背景】、哪段【已核实】 |
| primer `:262` | `gsp_*.bin`、`ucodes_*.bin` **HOST ONLY，绝不进 guest** |

## 2. CPU↔GSP 怎么说话（20 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2422-2490`** | §8.2 三处代码 + **只有一条队列** + 队列元素/RPC 头形状 |
| ogkm `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | **本机 6726 行**（580 为 5691） |
| ogkm `src/nvidia/src/kernel/**vgpu**/rpc.c` | **本机 11824 行**（580 为 11650）。**在 vgpu/ 下 = 复用 vGPU RPC** |
| ogkm `src/common/shared/msgq/msgq.c` | 共享环形队列库 |
| ogkm `src/nvidia/inc/kernel/gpu/gsp/message_queue.h:31-32` | **`RPC_QUEUE_COUNT 1`**（本机实测确认） |
| primer `:2442-2454` | `GSP_MSG_QUEUE_ELEMENT` 含 **`authTagBuffer[16]`** → RPC 带认证 |

## 3. 哪些调用被转发（20 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2491-2512`** | §8.3 **三条路，判据完全不同** |
| ogkm `control.h:233, 253, 290` | `ROUTE_TO_PHYSICAL`(0x40) / `ROUTE_TO_VGPU_HOST`(0x200) / `GSP_PLUGIN_FOR_VGPU_GSP`(0x10000) |
| ogkm `entry_points.c:493` | `_nv04ControlWithSecInfo` 先问 `RmDeprecatedGetControlHandler` |
| primer `:2507-2510` | **FINN 序列化**：`rmapi_finn.c:40 serverSerializeCtrlDown`；生成代码 `g_finn_rm_api.c`；**版本号必须匹配** |
| **primer `:2511`** | ⚠️ **撞值陷阱**：`NVOS54_FLAGS_FINN_SERIALIZED`=0x4 与 `RMCTRL_FLAGS_PRIVILEGED`=0x4 **不同命名空间** |
| primer `:2601-2673` | §8.6-8.7 **GSS-legacy：看命令号位模式** |

## 4. 固件与 WPR（20 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2513-2552`** | §8.4 `request_firmware`；**路径拼进版本号**；WPR |
| ogkm `kernel-open/nvidia/nv.c:27` | **`NV_FIRMWARE_FOR_NAME(name) "nvidia/" NV_VERSION_STRING "/" name ".bin"`** |
| ogkm `kernel-open/nvidia/nv.c:4040-4053` | `nv_get_firmware()` |
| ogkm `nv-firmware.h:99, 104, 143-144` | `gsp_ga10x` / `gsp_tu10x`；`MODULE_FIRMWARE` 声明 |
| ogkm `gsp_fw_wpr_meta.h:32-33, 60-208, 210, 212` | WPR 注释、`GspFwWprMeta`、VERIFIED、MAGIC |
| ogkm `kernel_gsp.c:3680` / `kernel_gsp_booter.c:132` | 启动链：填元数据 → Booter 校验锁定 |
| **本机实测** | `/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin` **29 MiB** |

## 5. 能不能关 GSP（10 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2554-2600`** | §8.5 **没有 `NV_REG_STR_RM_DISABLE_GSP_FW` 这个键**；真开关 `EnableGpuFirmware` |
| ogkm `nv-firmware-registry.h:55-63` | 三个模式 + 策略位 |
| **本机实测** | `/proc/driver/nvidia/params` → **`EnableGpuFirmware: 18`**、`EnableGpuFirmwareLogs: 2` |

## 6. 本讲不要读

- `kernel_gsp.c` 全部 6726 行 → 按需查
- UVM 缺页链 → **S13**
- 权限模型 → **S15**

---

## 走读产出

1. GSP 从哪个架构开始有？T4 有吗？本机实测证据是什么？
2. 为什么 `rpc.c` 在 `vgpu/` 目录下？
3. 为什么只有一条 RPC 队列？队列元素里为什么有 authTag？
4. 三条转发路径的判据各是什么？
5. FINN 解决什么问题？为什么必须带版本号？
6. `0x4` 在本讲涉及哪两套命名空间？
7. 固件路径怎么拼？为什么嵌驱动版本？
8. WPR 是什么？启动链三步？为什么客户端拿不到 WPR 里的显存？
9. 关 GSP 的真键名是什么？网上流传的哪个是错的？