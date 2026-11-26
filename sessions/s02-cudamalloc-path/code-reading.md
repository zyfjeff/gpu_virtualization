# S2 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. 三个心智模型（10 min，必读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:189-196` | **用户态/内核态必须同版本** + gVisor 提案引文 + `NV_ESC_CHECK_VERSION_STR` | 这是虚拟化的致命约束，S16 回收 |
| primer `:198-200` | **真正干活的接口是 ioctl 不是 read/write**；"一个 CUDA context 的建立过程是几十次 ioctl；之后每帧渲染一次 ioctl 都不需要" | **与 S1 实测 537 恒定完全对应** |
| primer `:202-204` | **RM 是跑在内核里的对象数据库** | S5 的钥匙 |

## 2. 用户态库分层（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:208` | "**`libcuda.so` 是唯一直接对内核说话的库**，其余几乎都是它的消费者或旁路" | 本讲核心论断 |
| primer `:216-217` | `libcuda.so`（Driver API，随驱动）vs `libcudart.so`（Runtime API，**随 Toolkit**，不在驱动 manifest） | 解释分层为什么是版本约束的必然 |
| primer `:246` | ⚠️ **`libvulkan_nvidia.so` 不存在**，真实 ICD 是 `nvidia_icd.json` + `libGLX_nvidia.so.0` | **实验 ③④ 真机验证这一点** |
| primer `:236` | ICD 落地路径**必须保留 `vulkan/icd.d/` 目录尾巴**，有专门测试守着（`device/src/userspace.rs:916-933`） | 静默失败的又一例 |
| primer `:262-263` | `gsp_*.bin` **HOST ONLY 绝不进 guest**；`nvidia-modprobe` 也 HOST ONLY | S12 伏笔；guest 里节点是本项目自建的 |
| `device/src/userspace.rs:222` | `Compute` 能力说明 "CUDA, OpenCL and the PTX JIT" | primer §1.3 说搬运方对 PTX JIT **毫无理解**，只按 manifest 搬 → 与 guest driver "不理解 RM" 同一纪律 |

## 3. BAR 与设备节点（20 min，与实验 ⑤⑥ 对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:395-415` | **BAR1 和 BAR2 都不是内存，是带页表的孔径**；三者分工表 | 解释 256 MiB vs 15360 MiB |
| primer `:401-407` | ogkm `kernel-open/common/inc/nv.h:284-287` 的 `NV_GPU_BAR_INDEX_*` | 权威定义，非推测 |
| primer `:425-429` | BAR1 默认远小于显存；Resizable BAR；**`RM_MAP_MEMORY` 返回的是 BAR1 孔径内偏移** → write-combine 必需 | S9 伏笔 |
| primer `:447-459` | **命名陷阱：NVIDIA "BAR2" = PCI Region 3**（BAR1 是 64 位占 Region 1+2） | **实验 ⑤ 真机验证：Region 0/1/3，无 2** |
| primer `:463-472` | 设备节点表（8 行） | 本项目 probe 要伪造的就是这张表 |

## 4. guest 侧怎么伪造这张表（15 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:5649-5751` | probe 里注册 `/dev/nvidia0..N`、`nvidiactl`、`nvidia-uvm`、`nvidia-modeset`、`nvidia-caps` | 对照实验 ⑥ 的节点清单 |
| `:5602-5614` | 读 `gpu_slots[i]`（pci_addr / **minor** / info_len） | **minor 号来自 backend，不是自己数卡** → 解释"2 卡 4 节点" |
| `:5371-5378` | `/sys/module/nvidia_modeset/initstate` 注释："**This is a gate, not decoration**" | 缺失则 Vulkan ICD 静默报"找不到驱动" |
| `:4660 nvgpu_dri_init` / `:4301 nvgpu_proc_init` / `:4863 nvgpu_pci_init` / `:5409 nvgpu_module_sysfs_init` | 四个伪造入口 | 知道有哪些"假面"，细节留 S9 |

## 5. 本讲不要读

- `nvgpu_ioctl_rm_alloc` / `rm_control` 的实现 → S3/S5/S6
- `gen/` 提取器 → S4/S16
- primer §1.3（SASS/PTX/JIT）→ 选读，与本讲主线无关，且 primer 自承"大部分属生态通识，仓库无代码佐证"
- BAR2 的 bootstrap 层次（primer `:440-445`）→ 选读，S11/S12 更相关

---

## 走读产出

1. 为什么 `libcudart` 不能直接对内核说话？
2. `ldd` 为什么看不见 GPU 栈？两个独立原因分别是什么？
3. BAR1 为什么远小于显存？这对 `RM_MAP_MEMORY` 的返回值意味着什么？
4. `lspci` 里没有 Region 2，是 bug 吗？
5. 为什么连 `/sys/module/nvidia_modeset/initstate` 都要伪造？不伪造会怎样（报错还是静默）？