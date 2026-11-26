# S5 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；ogkm = `/root/gpu-virt-lab/open-gpu-kernel-modules`
> primer = `docs/nvidia-driver-primer.md`

## 1. 四个 handle 与树（15 min，必读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:478-491` | §3.1 四个 handle 字段表 + **"handle 是调用者自己挑的数字，且只在某一个 open file 的上下文里有意义"** | 本讲核心 |
| `ARCHITECTURE.md:80-84` | "Handles belong to one open file… translated to the file that owns it" | S7 伏笔 |
| primer `:493-505` | §3.2 三个核心 escape + **status 独立于 ioctl 返回值** | 与 S3 对照 |

## 2. client 的双重身份（20 min，本讲难点）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:507-535` | §3.3 **`RsClient`（容器，无 class）vs `RmClientResource`（对象，有 class）** 对照表；`RM_ALLOC{hClass=0x41}` **一次造两样** | 回答"client 是不是对象" |
| ogkm `src/nvidia/src/libraries/resserv/src/rs_server.c:728-731` | `bClientAlloc` 判据（三个 root class） | **源码级证据** |
| ogkm `src/nvidia/src/kernel/rmapi/resource_list.h` 前 3 条 | Internal Class 全是 **`RmClientResource`** | **S4 实验已验证** |
| `device/src/nvidia/mod.rs:31-32` | **`ROOT_CLASSES = [0x0, 0x1, 0x41]`** | 本项目对应实现 |
| `gen/src/rmallow/mod.rs:490-512` | 三个 root class 的名字 | 号 ↔ 名 |
| primer `:562, 586-589` | `NV01_ROOT`(0x0) 唯一带 `ALLOC_GSP_PLUGIN_FOR_VGPU_GSP`；**两套 flags 撞名**（`RS_FLAGS_...`=NVBIT(13) vs `RMCTRL_FLAGS_...`=0x10000） | S15 伏笔；0x0 与 0x1 的区别只在内核内部调用有意义 |

## 3. 完整分配链与 T4 抓包（20 min，与实验对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:839-868` | §3.7 **四级 RM_ALLOC 链**（0x41→0x80→0x2080→0x40），escape 全程 0x2b，只有 hClass/hParent 变；四次外壳同为 NVOS64(48B) | 本讲主线 |
| **`device/src/nvidia/tests.rs:998-1008`** | **"the shortest one a Tesla T4 was observed using before its first successful NV_ESC_RM_MAP_MEMORY, taken from a captured trace"**；第四级是 `TURING_USERMODE_A(0xc461)`，mapped at 64 KiB；**"maps real GPU registers, not system memory"** | **本机同款卡，实验直接对照** |
| `device/src/nvidia/tests.rs:1010-1022` | class 常量 + **NVOS64 偏移常量**（`A_PARAMS_SIZE=32`、`A_STATUS=40`、`ALLOC_OUTER=48`） | **S3 sniffer 修正偏移的依据** |
| primer `:794-820` | §3.5 代表性 class 一览（19 行，含 params size 与必需/可选） | 把实验抓到的号翻成名字 |
| `gen/src/rmallow/v595_71_05.rs:779+` | `AllowClass::new(id, size, required)` 表 | 实验 ② 的 lookup 源（156 条） |
| `device/src/caps.rs:104-122` | 3D class `0x9097…0xce97`；视频规律 `*b7`=NVENC / `*b0`=NVDEC / `*d1`=NVJPG / `*fa`=OFA | cap 门控依据 → S15 |

## 4. 生命周期：本项目怎么跟随这棵树（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:727-741` | `struct nvgpu_pin` + **"Keyed by what RM called the object, because that is all a later free names it by"** | 为什么用 handle 而非地址作键 |
| `:2569 nvgpu_pin_release` | 按 `(hclient, hmemory)` 匹配释放 | 级联清理的 guest 侧 |
| `:2861-2873` | `NV_ESC_RM_FREE` 处理：**"Whatever RM makes of it, the object is not ours to hold pages for any longer"**；NVOS00 hRoot@0 / hObjectOld@8 | **即使 RM 拒绝 free 也照样 unpin** |
| `:2588 nvgpu_pins_drain` | close 时兜底 | 三个释放时机之一 |
| `device/src/nvidia/osdesc.rs:309-318` | `release_registrations`；`client == object` 时释放整个 client | backend 侧对称 |
| `device/src/nvidia/osdesc.rs:303-308` | **双方一致的已知缺口**：RM free 父对象连带子对象，但两边都不跟踪级联，靠 close 兜底 | 诚实标注的简化 |

## 5. 本讲不要读

- primer §3.4（命令号编码 class ID）→ **S6**
- primer §3.6（paramsSize==0）→ **S6**
- `nvgpu_ioctl_rm_alloc` 完整实现 → **S6/S7**
- channel / ctxshare / VA space 三者谁套谁（primer §6.3）→ **S11**
- osdesc 的 pin/stitch 机制 → **S8**

---

## 走读产出

1. 裸指针缺哪五种能力，导致必须引入"对象"抽象？
2. 为什么是树而不是平表？级联清理具体怎么发生？
3. handle 为什么由调用者选定？为什么只在 open file 内有意义？
4. `RsClient` 与 `RmClientResource` 各是什么？哪个有 class ID？
5. `RM_ALLOC{hClass=0x41}` 为什么必须走与普通对象不同的路径？源码判据在哪？
6. 拿到 2 MiB 显存的最短链是哪四级？escape 号变吗？
7. 仓库记录的 T4 抓包第四级为什么是 `0xc461` 而不是显存 class？
8. 本项目为什么用 `(hclient, hmemory)` 而不是地址作 pin 的键？