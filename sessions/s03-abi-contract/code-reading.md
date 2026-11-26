# S3 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. 两套命名空间（15 min，与实验 ① 对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `gen/src/ioctl.rs:5-16` | 注释：前端 escape ≥200（`nv-ioctl-numbers.h`）、RM escape ≤0x5F（`nv_escape.h`），**都编码在 `_IOC_NR`，靠范围不撞** | 解释实验里 `0xc8`/`0xc9` 与 `0x2a`/`0x2b` 为何共存 |
| `gen/src/ioctl.rs:24-38` | 前端常量表（`NV_IOCTL_BASE=200`） | 对上实验的 `0xc8`=200、`0xc9`=201、`0xce`=206、`0xd6`=214、`0xd7`=215 |
| `gen/src/ioctl.rs:44-66` | RM 常量表 | 对上 `0x27`/`0x29`/`0x2a`/`0x2b`/`0x4e` |
| primer `:1007-1015` | **§4.4 escape 号只在 type `'F'` 内属于 NVIDIA**：nvidia-drm 复用 `0x4f`；modeset 用 type `'m'` 把**所有**子命令塞进**一个** ioctl 号；DRM 用 type `'d'` | **实验 ① 的 84 条 type=0 就是反例** |
| `device/src/nvidia/ioctl.rs:437-447` / `:487-491` / `:525-531` | modeset / DRM / dmabuf 的 type 复用实现 | 印证"分发必须同时看 type" |

## 2. 参数块布局与 status（20 min，与实验 ② 对照，**本讲重点**）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:366-374` | `NVOS54_PARAMETERS` —— **数字节到 status 在 offset 28** | 实验 ② 的 `56 00 00 00` 就在 offset 28 |
| `driver/virtio_gpu_nv.c:376-401` | `NVOS64_PARAMETERS` —— status 在 **offset 40** | 同上 |
| `device/src/nvidia/mod.rs:20-25` | **"`status` … is written by RM on the way out and is independent of the ioctl return value"** | 本讲核心论断的出处 |
| primer `:501-505` | §3.2 对 status 的展开：ioctl 返回 0 **不代表** RM 成功 | 同上 |
| `device/src/nvidia/osdesc.rs:24-29, 34` | 拒绝时写 **`NV_ERR_NOT_SUPPORTED = 0x56`** 进 status，**不返回 errno**；理由："an errno makes NVIDIA's userspace retry or hang" | **实验抓到的正是 0x56** —— 常量与实测对上 |

**读后应能回答**：为什么代理必须读 status 而不是 ioctl 返回值？为什么 backend 拒绝时用 status 而非 errno？

## 3. handle 与对象树（15 min，与实验 ③ 对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:478-491` | §3.1 四个 handle 字段；**handle 由调用者选定，只在某个 open file 上下文有意义** | 实验里 `0xc1d45903` 不是内核递增分配 |
| `ARCHITECTURE.md:80-84` | "Handles belong to one open file… translated to the file that owns it" | S7 的伏笔 |
| `device/src/nvidia/mod.rs:31-32` | **`ROOT_CLASSES = [0x0, 0x1, 0x41]`** | 实验里 `hClass=0x0041` 命中 |
| primer `:517-535` | §3.3 **`RsClient`（容器）vs `RmClientResource`（对象）**；`RM_ALLOC{hClass=0x41}` **一次造两样**；判据 `rs_server.c:728-731` | S5 展开，本讲只需知道"建 client 走不同路径" |
| `gen/src/rmallow/v595_71_05.rs:779+` | CLASS 表：`0x0041` NV01_ROOT_CLIENT、`0x0080` NV01_DEVICE_0、`0x2080` NV20_SUBDEVICE_0、`0x003e` NV01_MEMORY_SYSTEM、`0x0040` NV01_MEMORY_LOCAL_USER、`0x0079` NV01_EVENT_OS_EVENT | **把实验 ③⑤ 的号翻成名字** |

## 4. 命令号里编码 class ID（10 min，S6 伏笔）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:593-793` | §3.4 **命令号里编码着 class ID：为什么到处都是 `NV2080`** | 实验 ② 的 `cmd=0x2080182a` 前缀 `0x2080` = subdevice class |
| primer `:831-838` | §3.6 **`paramsSize == 0` 的特殊情况** | 实验 ④ 的 120 次 |
| `driver/virtio_gpu_nv.c:2078-2097` | `nvgpu_host_alloc_param_size` 两级 fallback + **NV_CHANNEL_GROUP 在 595→615 涨 2 word** 的 war story | S6 主线 |

## 5. 本讲不要读

- `nvgpu_ioctl_rm_control` 的完整实现（`:1720-2105`）→ S6/S7
- `nvgpu_fetch_sys_files`（`:4959`）→ S16
- primer §3.5 代表性 class 全表 → S5
- primer §5-§8（内存/channel/UVM/GSP）→ 后续讲次

---

## 走读产出

1. Linux ioctl 号的四个字段各占几位？为什么 nr 不足以标识操作？
2. NVIDIA 在 type `'F'` 内怎么塞两套命名空间？靠什么保证不撞？这是机制还是约定？
3. `NVOS54.status` 在哪个偏移？`NVOS64.status` 呢？
4. 为什么 ioctl 返回 0 不等于 RM 成功？举出实验里的具体实例。
5. backend 拒绝一个调用时为什么写 status 而不返回 errno？
6. 实验里的 `hClass=0x0041 → 0x0080 → 0x2080` 对应哪三层对象？