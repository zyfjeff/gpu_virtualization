# S9 实验：预期输出与判读

## Tier 1（已真跑验证）：带宽实测

```sh
cd labs/baremetal/s09-bandwidth
export PATH=/usr/local/cuda/bin:$PATH
./run.sh          # 默认 256 MiB buffer，20 次迭代
MIB=512 ./run.sh
```

### 实测输出（2026-11-26，Tesla T4）

```
buffer = 256 MiB, iters = 20

H2D pageable :  47.389 ms  →   5.66 GB/s
H2D pinned   :  43.257 ms  →   6.21 GB/s
D2H pageable :  44.649 ms  →   6.01 GB/s
D2H pinned   :  40.665 ms  →   6.60 GB/s
CPU memcpy   :  44.998 ms  →   5.97 GB/s

=== 对照帧需求 ===
4K RGBA 一帧 = 33.2 MB；60 fps → 1.99 GB/s
```

### ⚠️ 判读：本实验**推翻**了一个简化论证

**6 GB/s > 1.99 GB/s** → **单条 4K 流的拷贝带宽在这台机器上不是瓶颈。**

S1 §2.1 原写"要在 VM exit 路径上扛 ~2 GB/s，这不是优化问题而是量级问题" —— **过强，已修正**。

**真正成立的四条理由**（详见 README §4.1）：

| # | 理由 | 性质 |
|---|---|---|
| 1 | VM 跨界把一次拷贝放大成多次 memcpy + VM exit + 序列化 | 成本放大 |
| 2 | 多 VM 聚合（项目实测 **12 VM 共享一卡**） | 聚合需求 |
| 3 | **guest 必须持真实 GPU 指针才能本地编码/合成** | **能力问题，最硬** |
| 4 | 零 CPU 拷贝成本（`README.md`: "Same CPU cost as running on the host"） | CPU 成本 |

**通过判据不是"带宽低于需求"**，而是：
- [ ] 测出四个方向的带宽数字
- [ ] 算出帧需求并**发现它低于实测带宽**
- [ ] **能说出为什么仍然必须共享**（上面四条，尤其第 3 条）

> **这是课程方法论的实证**：推导必须接受实测检验，包括本课程自己的推导。修正过程保留在讲义里。

### 注意

- 本实验测的是**裸机上界**。VM 跨界只会更慢，不会更快
- T4 是 PCIe Gen3 x16；换 Gen4/Gen5 卡数字会变
- pinned 比 pageable 快约 10%，符合预期（省一次 staging 拷贝）

## Tier 2（已真跑通过）：四条 mmap 路径 + 渲染回归

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe guest-probe-draw.sh guest-probe-vulkan.sh rig-probe-cuda.sh
```

### 通过判据（`scripts/rig/README.md` 原文）

| 探针 | 判据 |
|---|---|
| **`guest-probe-draw.sh`** | 每行 PASS，且 **`red=11858 blue=53678 other=0`**。**"those numbers do not move"** —— 像素级回归基准 |
| `guest-probe-vulkan.sh` | `nvidia-smi` 与 `vulkaninfo` 认出卡 |
| `rig-probe-cuda.sh` | 10/10，末尾 1 MiB 往返 0 字节差异 |

**`red=11858 blue=53678` 是极严格的判据**：共享映射若错一页，颜色计数就会变。

### 要观察的点

| 观察点 | 在哪看 | 预期 |
|---|---|---|
| window 基址与大小 | guest dmesg `window at %pa, %llu bytes` | 1 GiB 量级 |
| aperture | guest dmesg `UVM aperture at %pa, %llu bytes` | 1 GiB |
| 四条路径缓存属性 | GPU/DRM → WC；control/UVM → WB | 见 `map_unrecorded:114-123` |
| `guest_phys_addr` 是偏移 | 加 `window.addr` 才是 GPA | |
| 渲染回归 | `red=11858 blue=53678 other=0` | **数字不能动** |

### 延伸

1. 故意让 window 变小（VMM 配置），观察 `-ERANGE`（`:3090-3097`）
2. 多 GPU（本机 2 卡）跑 UVM，对照 primer §12.9 的多 GPU slot bug
3. 缺 `libdrm.so.2` 时观察 **Vulkan 静默报无 surface 支持**（rig README 的坑）

## ✅ T2 实测：draw 探针通过，像素数字精确命中（2026-11-26）

```
GUEST: device = Tesla T4 (type 2, driver 595.396.128)
GUEST: discrete gpu                 PASS  Tesla T4
GUEST: fence signalled              PASS
GUEST: centre is triangle (red)     PASS  rgba=255,0,0,255
GUEST: corner is clear (blue)       PASS  rgba=0,0,255,255
GUEST: triangle covers ~18%         PASS  red=11858 blue=53678 other=0 (18.1% covered)
GUEST: offscreen-draw OK (0 failed)
offscreen-draw rc=0
```

**`red=11858 blue=53678 other=0` 精确等于 rig README 的回归基准**：

> "every line PASS, and `red=11858 blue=53678 other=0`.
> The regression check for rendering: **those numbers do not move**."

**这是 S9 数据面的端到端实证**：guest 里的 Vulkan 应用渲染到 VkImage，
像素经 **window 共享映射**读回，**逐像素与裸机基准一致** —— 零拷贝通路正确。

**`fence signalled PASS` 同时验证了 S10**：GPU 完成通知经 event_vq 送达 guest，
`poll()` 正确唤醒。这是 S10 的 T2 实证。

### 曾失败与真因（排错案例）

初次运行报 `vkCreateInstance -> VkResult -9 (VK_ERROR_INCOMPATIBLE_DRIVER)`。
开 `VK_LOADER_DEBUG=all` 才拿到真因：
```
ERROR: loader_scanned_icd_add: Could not get 'vkCreateInstance'
       via 'vk_icdGetInstanceProcAddr' for ICD libGLX_nvidia.so.0
ERROR: vkCreateInstance: Found no drivers!
```
**正是 `guest-nvidia-env.sh` 注释预言的症状**（"dlopen 成功、入口点全 NULL、
读起来像版本问题其实不是"）。

真因：guest rootfs 缺 **libglvnd**（`libEGL.so.1` / `libGLdispatch.so.0`）。
ICD 的 EGL 侧要经 GLVND 找到 NVIDIA vendor，缺了它全局入口点就返回 NULL。

修法：`dnf --installroot ... install libglvnd-egl libglvnd-glx libglvnd-opengl libglvnd`。

> 详见 [`labs/setup/TROUBLESHOOTING.md`](../../../labs/setup/TROUBLESHOOTING.md)。
> **教训**：`-9` 这个通用码不指名根因，**`VK_LOADER_DEBUG=all` 才给真因**。

## 环境状态

**T2 已就绪，draw 探针通过**，见 [`SETUP.md`](../../../SETUP.md)。