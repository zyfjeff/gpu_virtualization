# S10｜中断在 host，guest 怎么等？

> **Part IV — 数据面** · 约 2h · Tier 2 实验（需实验 0 环境）
> 承接 S9 残留问题：*GPU 画完一帧，guest 怎么知道？*
> 复用来源：primer §13.5、`ARCHITECTURE.md:132-142`
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S9 解决了数据面：帧不跨界。但一帧画完，应用要**等 GPU 完成**才能提交下一帧或读回结果。

约束：**GPU 的中断是 host 的。** MSI/MSI-X 打到 host 内核，guest 收不到。

三个问题：

1. **guest 怎么知道 GPU 完成了？**
2. **如果什么都不做，会发生什么？** 是报错、卡住，还是别的？
3. **"先自旋再睡"这个常见优化，在这里有用吗？**

第 2 问的答案是本讲最反直觉的部分。

---

## 2. 第一性原理

### 2.1 什么都不做：不是卡住，是 100% CPU 空转

NVIDIA UMD 等 GPU 的方式是 **`poll()` 那个描述符**，等它变可读。

Linux VFS 的规则：**`file_operations.poll == NULL` 时，VFS 认为该文件永远就绪。**

推论链：

```
guest driver 没实现 .poll
  → VFS 每次 poll 都立即返回"就绪"
  → UMD 的等待循环立即返回
  → UMD 检查 fence，发现 GPU 还没完成
  → 再 poll → 又立即"就绪" → 再检查 → …
  → **忙等，一个 CPU 核 100%**
```

`driver/virtio_gpu_nv.c:695-708` 的 war story：

> "Before this existed there was **no `.poll` at all**, and a file_operations with a NULL `.poll` is reported ready by the VFS **every single time**. The driver's wait returned instantly, forever, so it spun — **a whole core per guest at 100 frames a second**."

**而且它看起来"更快"**（`ARCHITECTURE.md:139-142`）：

> "If `poll` were missing, the kernel would report the device as always ready and the driver would spin a whole CPU core and **still look slightly *faster* than bare metal**."

**这是最危险的一类 bug：症状是"性能更好"。** 若不测 CPU 占用，永远发现不了。

### 2.2 于是必须有异步通知通道

中断在 host，guest 要知道 → **host 必须主动告诉 guest**。

同步 RPC（ctrl_vq）做不到这件事：它是"guest 问、host 答"，而这里需要"host 主动说"。

推论：**需要第二条 virtqueue，方向相反。** 这就是 event queue。

而且 guest 必须**预先投递空 buffer** —— 否则 host 有消息也没地方写。`:5557-5561`：

> "Give the host somewhere to put an event. Until this existed the queue was negotiated and **empty**, so the host had no way to say a descriptor had become readable and the guest's poll() had nothing to report."

### 2.3 事件要路由到正确的等待者

一个 VM 里多个进程、多个 fd 都在等 GPU。host 说"某个描述符就绪了"，guest 必须知道**是哪个 fd**。

推论：事件里带 **handle**，guest 用 handle 在 `dev->fds` 链表里找到对应 `nvgpu_fd`，唤醒它的等待队列。

这就是 `nvgpu_fd` 里 `wq` + `pending` + `node` 三个字段的用途（`:709-711`）。

### 2.4 "先自旋再睡"为什么在两条队列上命运不同

常见优化：等待前先自旋一小段，若答案很快到就省掉睡眠+唤醒的开销。

**但两条队列的等待时长分布完全不同：**

| | ctrl_vq（同步 RPC 应答） | event_vq（GPU 完成通知） |
|---|---|---|
| 典型延迟 | **~5 µs**（host 处理一个 ioctl） | **毫秒级**（GPU 画一帧） |
| 自旋能否抓到 | 能（10 µs 覆盖 5 µs） | **几乎不能** |
| 自旋代价 | 最多 10 µs CPU | 白烧 CPU，且**抢占了本该让给别人的核** |

推论：**自旋只在"答案通常比自旋窗口更快到"时有收益。** 这不是可以拍脑袋决定的，必须测。

---

## 3. 代码印证

### 3.1 两个自旋旋钮，两种命运

`driver/virtio_gpu_nv.c:472-486`

```c
static int nvgpu_rpc_spin_us = 10;    // 控制队列：开
static int nvgpu_poll_spin_us;        // event 队列：0，关
```

**`rpc_spin_us = 10` 的依据**（`:472-478`）：

> "An answer that comes back inside the spin skips the interrupt's wake-up and the scheduler, which is most of a forwarded call's cost when the host answers in a few microseconds. **Measured on an RTX 3060, answers land within 5 us, so 10 catches them** and costs a slow call at most that much CPU before it sleeps as before."

**`poll_spin_us = 0` 的依据**（`:460-471`）—— 一段完整的实测记录：

> "Spinning first is the usual answer to that, and **it was measured here rather than assumed: it does not help, and it is off.** At 80, 300 and 600 us the late-frame count in a paced encode run went **33, 49 and 62** out of ~550, against **53 with no spin at all** — **noise, not a trend** — while CPU went from **0.39 s to 0.99 s** over a 12 s run. **The waits that hurt are not the short ones.**
>
> Kept as a knob because it is the obvious thing to try, and **a number beats trying it again**."

**最后那句是课程方法论的样板**：一个一定会被人再试的方向，与其让人重测，不如把测过的数字钉在代码里。

### 3.2 event buffer 预投

probe 期（`:5562-5573`）：

```c
dev->event_bufs = kcalloc(NVGPU_EVENT_BUFS, sizeof(*dev->event_bufs), GFP_KERNEL);
for (i = 0; i < NVGPU_EVENT_BUFS; i++)
  nvgpu_event_post(dev, &dev->event_bufs[i]);
virtqueue_kick(dev->event_vq);
```

`NVGPU_EVENT_BUFS = 16`（`:1473`）。注释（`:1465-1471`）：

> "The queue carries one message type and it is fixed-size, so the buffers are allocated once at probe and **handed straight back after each event**. A guest that posts none simply never hears about a readable descriptor."

### 3.3 投递 → 送达 → 唤醒

```
nvgpu_event_post  (:1479)   把空 buffer 放上 event_vq
nvgpu_event_vq_cb (:1517)   中断：host 填好了
nvgpu_event_deliver(:1502)  按 handle 在 dev->fds 里找 nvgpu_fd
                            → atomic_set(&nfd->pending, 1)
                            → wake_up(&nfd->wq)
nvgpu_poll        (:1544)   检查 pending，返回就绪；否则挂等待队列
```

`nvgpu_fd_register @ :3117` 在 open 时 `init_waitqueue_head(&nfd->wq)` + `atomic_set(&nfd->pending, 0)` + 挂入 `dev->fds`。

### 3.4 控制队列的自旋实现

`nvgpu_ctrl_spin @ :1339`

```c
deadline = now + us;
while (!completion_done(done)) {
  spin_lock_irqsave(&dev->vq_lock, flags);
  nvgpu_ctrl_drain(dev);
  spin_unlock_irqrestore(&dev->vq_lock, flags);
  if (done || 超时 || need_resched() || signal_pending()) break;
  cpu_relax();
}
```

三个讲究（`:1332-1337`）：
- **中断不关**：自旋者放弃去睡、或别的调用者已睡着，仍被中断正常唤醒。自旋只是"抢在中断前收应答"，不替代中断
- **每轮持 `vq_lock` 调 drain**：与中断路径同一把锁 → 不会重复收同一个应答
- **`need_resched()` / `signal_pending()` 提前退出**：不霸占 CPU、不挡信号

### 3.5 唤醒成本

`ARCHITECTURE.md:141-142`：

> "Waiting properly costs about **0.02 ms per wake** which is nothing against a **16 ms frame**, but it shows on a smaller **0.05 ms** one."

**这解释了为什么 `poll_spin_us` 的收益取决于 workload**：16 ms 帧里 0.02 ms 是噪声；0.05 ms 的小等待里它是 40%。而实测的 paced encode run 属于前者。

---

## 4. 实验（Tier 2，需实验 0 环境）

### 4.1 复现"没有 .poll"的症状

**这是本讲最有价值的实验**，因为它展示"症状是性能更好"的 bug。

```sh
# 对照组：正常
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe guest-probe-encode.sh
# 记录：帧数、late-frame 数、guest CPU 占用

# 实验组：把 guest 模块的 .poll 去掉（或 poll_events=0）
# driver 有模块参数 poll_events（:451-452）
GUEST_ARGS="virtio_gpu_nv.poll_events=0" ...
# 记录同样三项
```

**预期**：实验组帧率**可能略高**，但 **CPU 占用暴涨**（一个核 100%）。

**判读**：只看帧率会得出"关掉 poll 更快"的错误结论。**必须同时看 CPU。**

### 4.2 自旋旋钮对比

```sh
# rpc_spin_us: 0 vs 10（默认）
GUEST_ARGS="virtio_gpu_nv.rpc_spin_us=0" ...
# poll_spin_us: 0（默认）vs 80 vs 300 vs 600
GUEST_ARGS="virtio_gpu_nv.poll_spin_us=300" ...
```

**预期**（对照 `:460-471` 的实测）：
- `rpc_spin_us` 0→10：转发调用延迟下降（省掉中断唤醒+调度）
- `poll_spin_us` 0→80/300/600：late-frame 数**无趋势**（33/49/62 vs 53），CPU **明显上升**（0.39s→0.99s）

### 4.3 测唤醒延迟

在 guest 里测 `poll()` 返回到实际就绪的延迟，预期 **~0.02 ms** 量级。

> **T2 已真跑**：`offscreen-draw` 的 **`fence signalled PASS`** 即本讲异步通知链路的端到端实证。见 [`SETUP.md`](../../SETUP.md)。

---

## 5. 残留问题

至此三种跨边界机制都清楚了：

| 机制 | 方向 | 用途 |
|---|---|---|
| ctrl_vq | guest → host → guest | 同步 RPC（ioctl 转发） |
| event_vq | host → guest | 异步通知（GPU 完成） |
| window / aperture | 共享物理页 | 数据面（零拷贝） |

但整个课程一直在说"GPU 是写内存 + 敲门铃"，**却还没真正看过命令是怎么提交的**。

> S5 抓到了 `TURING_CHANNEL_GPFIFO_A`(0xc46f)、`KEPLER_CHANNEL_GROUP_A`(0xa06c TSG)、`TURING_USERMODE_A`(0xc461 doorbell 页)。
> **这些对象各自是什么？命令缓冲长什么样？doorbell 怎么写？**
>
> 而且 S1 的论断"运行期零 ioctl"要成立，**提交必须完全走已映射内存**。这具体怎么做到？

→ **S11｜命令怎么到 GPU？—— 写内存 + 敲门铃**

---

## 附：本讲的第一性原理链条

```
GPU 中断打到 host 内核，guest 收不到
  → guest 无法被动得知完成
  → 若 .poll 为 NULL，VFS 永远报就绪
      → UMD 忙等 → 一个核 100%
      → **且看起来比裸机更快** → 最危险的症状

需要 host 主动通知 → 同步 RPC 做不到
  → 第二条 virtqueue，方向相反（event_vq）
  → guest 必须预投空 buffer，否则 host 无处可写

多进程多 fd 都在等 → 事件必须能路由
  → 事件带 handle → dev->fds 查找 → wq + pending

自旋是否有收益，取决于"答案通常是否比自旋窗口更快到"
  ├─ ctrl_vq：~5 µs 应答 → 10 µs 自旋能抓到 → **开**
  └─ event_vq：毫秒级帧 → 抓不到 → **关**（实测 33/49/62 vs 53 = 噪声，CPU 0.39→0.99s）
      → 旋钮留着，因为"a number beats trying it again"

唤醒成本 ~0.02 ms
  → 对 16 ms 帧是噪声，对 0.05 ms 等待是 40%
  → 收益取决于 workload，不能一概而论
```