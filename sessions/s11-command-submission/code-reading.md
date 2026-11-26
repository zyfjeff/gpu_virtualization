# S11 代码走读清单

> 本讲**主要读 primer §6**（行 1093-1714），它是全课程最厚的一节，含字节级走查。
> 仓库根：`/root/code/virtio-nvgpu`；ogkm = `/root/gpu-virt-lab/open-gpu-kernel-modules`

## 1. 四样东西（15 min，必读，本讲核心）

| 位置 | 读什么 |
|---|---|
| **primer `:1126-1151`** | **§6.2 四样东西：三块内存 + 一个寄存器**。表格分清 pushbuffer/GPFIFO/USERD/doorbell |
| primer `:1147-1151` | **两个常见混淆的澄清**：pushbuffer 不在 BAR2；**提交不经过 RM**；RM 只在建 channel 时出场 |
| primer `:1134` | USERD：**CPU 写 GP_PUT，GPU 回写 GP_GET**；Volta+ 客户端自己分配 |

## 2. 三个句柄谁套谁（15 min）

| 位置 | 读什么 |
|---|---|
| **primer `:1153-1185`** | §6.3 **ctxshare 与 vaspace 不能同时有效**；TSG 只能用 ctxshare；**链而非并列** |
| ogkm `kernel_channel.c:306-312` | "Context share and vaspace handles can't be active at the same time." |
| ogkm `kernel_channel.c:421-427` | "TSG channels can't use an explicit vaspace" |
| ogkm `kernel_channel.c:692, 1036-1037` | RM 内部怎么取 pVAS、缓存 hVASpace |

## 3. USERD 归属与 doorbell（20 min）

| 位置 | 读什么 |
|---|---|
| ogkm `src/common/sdk/nvidia/inc/alloc/alloc_channel.h:227-235` | `NVOS04_FLAGS_CHANNEL_CLIENT_MAP_FIFO`："client is expected to map USERD themselves" |
| ogkm `src/common/unix/nvidia-push/src/nvidia-push.c:1120, 1134` | HAL 能力位 `clientAllocatesUserD`：Volta+ TRUE，Kepler B/Maxwell/Pascal FALSE |
| **primer `:1336-1396`** | §6.6 **USERD：同一个偏移的两套定义** |
| **primer `:1397-1489`** | §6.7 **doorbell：Volta 前后分家，token 从哪来** |
| `device/src/nvidia/tests.rs:1006-1007` | **"TURING_USERMODE_A is the usermode doorbell aperture, so this maps real GPU registers, not system memory"** |

## 4. 字节级走查（25 min，本讲最有价值）

| 位置 | 读什么 |
|---|---|
| primer `:1243-1264` | §6.4 建一个 channel 要交什么 |
| primer `:1265-1335` | §6.5 **GPFIFO entry 那 64 位** |
| **primer `:1490-1621`** | **§6.8 一次提交的字节级走查** —— 逐步推演三次内存写 + 一次 MMIO 写 |
| primer `:1622-1714` | §6.9 架构与内存布局：一个完整例子 |
| primer `:1097-1125` | §6.1 GPFIFO channel 类族 |

## 5. 本项目侧（10 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:2106-2262` | `nvgpu_ioctl_rm_alloc` —— channel/TSG/ctxshare/VA space **纯转发** | guest 不理解（S1 纪律） |
| `gen/src/rmallow/v595_71_05.rs` | `0xc46f`/`0xa06c`/`0x9067`/`0x90f1`/`0xc461` 的 params size | S5/S6 已抓到这些 class |
| `ARCHITECTURE.md:38-39` | 813691 帧 / 59 帧一条消息 | **本讲给出它的机制解释** |

## 6. 本讲不要读

- GSP / RPC → **S12**
- UVM 缺页 → **S13**
- SASS/PTX/JIT（primer §1.3）→ 延伸选读，primer 自承"仓库无代码佐证"

---

## 走读产出

1. 四样东西里哪个是寄存器？其余三个用什么地址寻址？
2. 为什么提交必然没有 syscall？
3. pushbuffer 在 BAR2 里吗？提交经过 RM 吗？
4. USERD 为什么是双向的？VM 下它落进 window 有什么收益？
5. ctxshare 与 vaspace 为什么不能同时有效？TSG 呢？
6. 画出 VA space ← ctxshare ← channel ← TSG 的链
7. T4 属 Volta 前还是后？USERD 谁分配？
8. **用本讲知识解释 S1 的"537 恒定"**