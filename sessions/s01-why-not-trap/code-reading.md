# S1 代码走读清单

> 顺序即阅读顺序。每项标注**读什么**与**为什么读它**，避免陷入无关细节。
> 仓库根：`/root/code/virtio-nvgpu`

## 1. 先读论断本身（10 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `ARCHITECTURE.md:8-30` | "The idea" 全节 + 那张 ASCII 图 | 建立"UMD 不改、只换脚下设备节点"的总图景 |
| `ARCHITECTURE.md:32-39` | "Two things cross the boundary" + **813691 帧 / 59 帧一条消息** | 这是本讲论断的实测依据，不是修辞 |
| `ARCHITECTURE.md:41-53` | "Why not Venus?" | 转发 API 的两个致命伤：调用数、guest 无真实 GPU 指针 |

**读后应能回答**：为什么"帧不跨界"是这个设计的全部意义？

## 2. 再看 guest driver 的自我约束（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/README.md:13-22` | "copies parameter blocks and **does not interpret RM calls**" + 三件只有 guest 内核能做的事 | 这是设计纪律。理解它，才理解为什么后面所有版本知识都走"活表" |
| `driver/virtio_gpu_nv.c:5945-5947` | `MODULE_LICENSE("GPL")` / AUTHOR / DESCRIPTION | GPL 是内核符号访问的要求（`driver/README.md:3-4`） |

**读后应能回答**：guest driver 刻意**不**做什么？为什么不做？

## 3. 验证实验里解码出的 ABI（20 min，与实验对照读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `gen/src/ioctl.rs:5-16` | 两套 escape 命名空间的注释 | 解释实验里 `0x2a`/`0x2b`（RM，≤0x5F）与 `0xc8`/`0xc9`（前端，≥200）为何不撞 |
| `gen/src/ioctl.rs:24-38` | 前端 escape 常量（`NV_IOCTL_BASE=200`） | 对上实验里的 `0xc8`=200 CARD_INFO、`0xc9`=201 REGISTER_FD、`0xce`=206 ALLOC_OS_EVENT、`0xd6`=214 SYS_PARAMS、`0xd7`=215 NUMA_INFO |
| `gen/src/ioctl.rs:44-66` | RM escape 常量 | 对上 `0x27` ALLOC_MEMORY、`0x29` FREE、`0x2a` **CONTROL**、`0x2b` **ALLOC**、`0x4e` MAP_MEMORY |
| `driver/virtio_gpu_nv.c:366-374` | `NVOS54_PARAMETERS` | **数字节**：4×u32 + u64 + 2×u32 = 32 = 实验里 `0x2a` 的 size `0x20` |
| `driver/virtio_gpu_nv.c:376-401` | `NVOS64_PARAMETERS` | 同上，48 = 实验里 `0x2b` 的 size `0x30` |

**读后应能回答**：为什么实测 size 能验证结构体定义？如果 size 对不上意味着什么？（→ S6/S16 的 ABI 漂移）

## 4. 谱系与 prior art（15 min，选读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `docs/gpu-sharing-design-comparison.md` §15.1 | 七个选项按隔离强度排 | 把本项目放进谱系，知道它**不是**最强隔离（→ S15） |
| `ARCHITECTURE.md:193-203` | "Prior art"：gVisor nvproxy、nvkvm-pv、kayfabe、DRM native context | nvproxy 证明了转发内核 ABI 可行；kayfabe 是"模拟硬件"那条路的对照 |
| `README.md:7-13` | "Why"：passthrough 锁整卡、vGPU 要钱且只支持数据中心卡、API 转发慢 | 商业/工程动机，补齐"为什么不用现成方案" |

## 5. 本讲**不要**读的东西

避免过早陷入细节，以下留给后续讲次：

- `nvgpu_probe`（5520+）→ S2 之后再看设备节点注册
- `nvgpu_ioctl_rm_control`（1720+）→ S3/S6
- `nvgpu_mmap`（3012+）→ S9
- `gen/` 提取器脚本 → S4/S16
- GSP 相关（primer §8）→ S12

---

## 走读产出

读完应能用自己的话回答：

1. GPU 与网卡在"谁编程硬件"上的本质区别是什么？
2. 为什么模拟硬件对 NVIDIA 不可行（不是工程量问题）？
3. 转发 API 的两个致命伤分别是什么？
4. "ioctl 次数与 N 无关"这个预言，是从哪几个约束推出来的？
5. 实验里 `0x2a` 的 size=32 对应哪个结构体？你怎么验证的？