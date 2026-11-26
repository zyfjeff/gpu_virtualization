# S10 实验：预期输出与判读

**Tier 2（需实验 0 环境）** · 本讲实验的核心价值是**复现"症状是性能更好"的 bug**

## 实验 A：复现"没有 .poll"的症状（最有价值）

```sh
# 对照组：正常
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe guest-probe-encode.sh
# 记录三项：帧数、late-frame 数、guest CPU 占用

# 实验组：关掉 poll 事件
GUEST_ARGS="virtio_gpu_nv.poll_events=0" \
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe guest-probe-encode.sh
```

模块参数见 `driver/virtio_gpu_nv.c:451-452`（`poll_events`，描述："a wait on a device descriptor really waits"）。

### 预期

| 指标 | 对照组 | 实验组 |
|---|---|---|
| 帧率 | 正常 | **可能略高** |
| late-frame | 正常 | 可能更少 |
| **guest CPU 占用** | 低 | **暴涨（一个核 100%）** |

### 判读

**只看帧率会得出"关掉 poll 更快"的错误结论。必须同时看 CPU。**

这正是 `ARCHITECTURE.md:139-142` 说的：

> "the driver would spin a whole CPU core and **still look slightly *faster* than bare metal**."

**通过判据**：能观察到"帧率不降甚至略升，但 CPU 暴涨"，并解释为什么这是 bug 而非优化。

## 实验 B：自旋旋钮对比

```sh
# rpc_spin_us: 0 vs 10（默认）
GUEST_ARGS="virtio_gpu_nv.rpc_spin_us=0" ... rig-probe-rmbench.sh
GUEST_ARGS="virtio_gpu_nv.rpc_spin_us=10" ... rig-probe-rmbench.sh

# poll_spin_us: 0（默认）vs 80 / 300 / 600
GUEST_ARGS="virtio_gpu_nv.poll_spin_us=300" ... guest-probe-encode.sh
```

### 预期（对照 `:460-471` 的项目实测）

| 旋钮 | 预期 |
|---|---|
| `rpc_spin_us` 0→10 | 转发调用延迟**下降**（省中断唤醒+调度）。项目实测 RTX 3060 应答 ~5 µs |
| `poll_spin_us` 0→80/300/600 | late-frame **无趋势**（项目实测 33/49/62 vs 无自旋 53，~550 帧中）；**CPU 明显上升**（0.39s→0.99s / 12s run） |

### 判读

**`poll_spin_us` 的收益是噪声，代价是确定的 CPU。** 所以默认 0。

**通过判据**：能复现"late-frame 无趋势但 CPU 上升"，并说出为什么两条队列命运不同（等待时长分布：µs 级 vs ms 级）。

> 本机是 T4 而非项目实测的 RTX 3060，**绝对数字会不同**；要看的是**趋势是否存在**。

## 实验 C：唤醒延迟

在 guest 里测 `poll()` 返回到实际就绪的延迟。

**预期**：**~0.02 ms** 量级（`ARCHITECTURE.md:141`）。

**判读**：对 16 ms 帧是 0.125%（噪声）；对 0.05 ms 等待是 40%（显著）。**收益取决于 workload。**

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| 实验组 CPU 没涨 | `poll_events=0` 未生效 / UMD 走了别的等待路径 | 确认模块参数已应用（`/sys/module/virtio_gpu_nv/parameters/`） |
| 帧率反而降很多 | 该 workload 的等待本就很短 | 换 encode probe（paced，帧间隔稳定） |
| `rpc_spin_us` 无差别 | host 应答本就 >10 µs（T4 与 3060 不同） | 加大到 50/100 再测；记录本机实测值 |
| encode probe 失败 | 缺 compositor / capture layer / `libdrm.so.2` | 见 rig README "The base image"；**缺 libdrm 不报错，Vulkan 静默失败** |

## ✅ T2 实测：fence 唤醒已验证（2026-11-26）

`offscreen-draw` 探针（S9 的渲染回归）中包含一项 **fence 等待**，实测：

```
GUEST: fence signalled              PASS
GUEST: triangle covers ~18%         PASS  red=11858 blue=53678 other=0
GUEST: offscreen-draw OK (0 failed)
```

**`fence signalled PASS` 就是本讲的端到端实证**：
GPU 在 host 侧完成渲染 → 中断打到 host → backend 经 **event_vq** 通知 guest →
guest driver `nvgpu_event_deliver` 按 handle 找到 `nvgpu_fd` → `wake_up(&nfd->wq)` →
`nvgpu_poll` 返回就绪 → 应用的 fence 等待返回。

**整条异步通知链路通了。** 且渲染像素与裸机基准逐像素一致（S9），
说明数据面与异步面协同正确。

> 尚未单独量化 `poll_spin_us` / `rpc_spin_us` 的对比数字（实验 B/C），
> 但**功能正确性已由 fence PASS 确立**。

## 环境状态

**T2 已就绪**，见 [`SETUP.md`](../../../SETUP.md)。

## 与其他讲次

- 传输层 token / abandoned 协议 → S1/S3/S7 都依赖它
- 0.02 ms 唤醒成本 → S9 的"零 CPU 拷贝成本"论证
- 提交为什么零 ioctl → **S11**