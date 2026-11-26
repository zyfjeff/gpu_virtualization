# S10 源码走读

> **本文件自包含**：关键代码与实测数据已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. war story：没有 .poll 会怎样

**`driver/virtio_gpu_nv.c:695-708`**（`nvgpu_fd.wq/pending` 的注释）：

> "NVIDIA's user-mode driver blocks on an RM event by polling the descriptor the event is delivered on. The interrupt is the host's and so is the descriptor that becomes readable, so the host tells us on the event queue and this is where that lands: `pending` is set, `wq` is woken, and a waiter in `nvgpu_poll()` returns.
>
> **Before this existed there was no `.poll` at all**, and a file_operations with a NULL `.poll` is reported ready by the VFS **every single time**. The driver's wait returned instantly, forever, so it spun — **a whole core per guest at 100 frames a second**."

**`ARCHITECTURE.md:139-142`**：

> "If `poll` were missing, the kernel would report the device as always ready and the driver would spin a whole CPU core and **still look slightly *faster* than bare metal**. Waiting properly costs about **0.02 ms per wake** which is nothing against a **16 ms frame**, but it shows on a smaller **0.05 ms** one."

**读什么**：**症状是"性能更好"** —— 若不测 CPU 占用永远发现不了。

---

## 2. 两个自旋旋钮，两种命运

**`driver/virtio_gpu_nv.c:472-486`**：

```c
static int nvgpu_rpc_spin_us = 10;    // 控制队列：开
module_param_named(rpc_spin_us, nvgpu_rpc_spin_us, int, 0644);

static int nvgpu_poll_spin_us;        // event 队列：0，关
module_param_named(poll_spin_us, nvgpu_poll_spin_us, int, 0644);
```

**`rpc_spin_us = 10` 的依据**（`:472-478`）：

> "An answer that comes back inside the spin skips the interrupt's wake-up and the scheduler, which is most of a forwarded call's cost when the host answers in a few microseconds. **Measured on an RTX 3060, answers land within 5 us, so 10 catches them** and costs a slow call at most that much CPU before it sleeps as before. 0 never spins."

**`poll_spin_us = 0` 的依据**（`:460-471`）—— 一段完整实测记录：

> "Spinning first is the usual answer to that, and **it was measured here rather than assumed: it does not help, and it is off.** At 80, 300 and 600 us the late-frame count in a paced encode run went **33, 49 and 62** out of ~550, against **53 with no spin at all** — **noise, not a trend** — while CPU went from **0.39 s to 0.99 s** over a 12 s run. **The waits that hurt are not the short ones.**
>
> Kept as a knob because it is the obvious thing to try, and **a number beats trying it again**."

**读什么**：两条队列的等待时长分布不同 —— ctrl_vq 是 **µs 级**（自旋抓得到），event_vq 是 **ms 级**（抓不到）。
**最后那句是方法论样板**：一定会被人再试的方向，把测过的数字钉在代码里。

**另有 `poll_events` 模块参数**（`:451-452`，描述 "a wait on a device descriptor really waits"）—— 实验用它复现"无 .poll"症状。

---

## 3. event buffer 预投

**`driver/virtio_gpu_nv.c:1465-1477`**：

```c
#define NVGPU_EVENT_BUFS 16

struct nvgpu_event_buf {
  struct nvgpu_msg_hdr hdr;
};
```

注释：

> "The queue carries one message type and it is fixed-size, so the buffers are **allocated once at probe and handed straight back after each event**. A guest that posts none simply never hears about a readable descriptor, which is what every build before this one did."

**probe 期预投**（`:5562-5573`）：

```c
dev->event_bufs = kcalloc(NVGPU_EVENT_BUFS, sizeof(*dev->event_bufs), GFP_KERNEL);
if (dev->event_bufs) {
  for (i = 0; i < NVGPU_EVENT_BUFS; i++)
    nvgpu_event_post(dev, &dev->event_bufs[i]);
  virtqueue_kick(dev->event_vq);
} else {
  dev_warn(... "no event buffers; waits will not be woken");
}
```

**`:5557-5561`** 注释：

> "Give the host somewhere to put an event. **Until this existed the queue was negotiated and empty**, so the host had no way to say a descriptor had become readable and the guest's poll() had nothing to report."

---

## 4. 投递 → 送达 → 唤醒

| 函数 | 位置 | 做什么 |
|---|---|---|
| `nvgpu_event_post` | `:1479-1501` | 把空 buffer 放上 event_vq |
| `nvgpu_event_vq_cb` | `:1517-1543` | 中断回调：host 填好了 |
| `nvgpu_event_deliver` | `:1502-1516` | **按 handle 在 `dev->fds` 找 `nvgpu_fd`** → `atomic_set(&nfd->pending,1)` → `wake_up(&nfd->wq)` |
| `nvgpu_poll` | `:1544-1588` | 检查 pending，返回就绪；否则挂等待队列 |
| `nvgpu_fd_register` | `:3117-3126` | open 时 `init_waitqueue_head(&nfd->wq)` + `pending=0` + 挂链表 |

**`nvgpu_fd` 的三个字段**（`:709-711`）：
```c
wait_queue_head_t wq;
atomic_t pending;
struct list_head node;   /* dev->fds, for finding this by handle */
```

**`dev` 侧**（`:630-633`）：`struct list_head fds; spinlock_t fds_lock; struct nvgpu_event_buf *event_bufs;`

**读什么**：**事件必须能路由** —— 一个 VM 里多进程多 fd 都在等，host 说"某描述符就绪"，guest 靠 handle 找到是哪个 fd。

---

## 5. 控制队列的自旋实现

**`driver/virtio_gpu_nv.c:1339-1353`** `nvgpu_ctrl_spin`：

```c
static void nvgpu_ctrl_spin(struct nvgpu_device *dev, struct completion *done, int us) {
  ktime_t deadline = ktime_add_us(ktime_get(), us);
  unsigned long flags;
  while (!completion_done(done)) {
    spin_lock_irqsave(&dev->vq_lock, flags);
    nvgpu_ctrl_drain(dev);
    spin_unlock_irqrestore(&dev->vq_lock, flags);
    if (completion_done(done) || ktime_after(ktime_get(), deadline) ||
        need_resched() || signal_pending(current))
      break;
    cpu_relax();
  }
}
```

**`:1332-1337`** 注释：

> "Wait for `done` by reading the used ring ourselves, for at most `us`.
> **The interrupt is left on**, so a caller that gives up and sleeps, or any other caller already asleep, is still woken the ordinary way. **Every pass takes vq_lock, as the interrupt does, so the two cannot take one answer twice.**"

**读什么**：三个讲究 —— 中断不关（自旋不替代中断）、每轮持锁（不重复收）、`need_resched`/`signal_pending` 提前退出（不霸占 CPU、不挡信号）。

---

## 6. 传输层：每调用者一个 token

**`driver/virtio_gpu_nv.c:1369-1375`**：

```c
struct nvgpu_req {
  struct completion done;
  bool abandoned;        /* under vq_lock */
  unsigned int written;
  int req_len, resp_len;
  u8 data[];             /* request, then response */
};
```

**`:1355-1367`** war story：

> "Each caller has its own, so two threads with calls outstanding are each woken by their own answer. **This used to be one completion and one response pointer for the whole device**: a second caller re-armed the completion the first was waiting on, and whichever waiter woke first returned with a buffer the device might not have written yet.
>
> The request and response bytes live here, **not in the caller's buffers**, so that a caller who stops waiting — killed, or timed out — can leave. The device still holds the buffers until it answers; the callback then frees the token rather than writing into memory its caller has since freed."

**`nvgpu_ctrl_drain`**（`:1439-1451`）：

```c
while ((r = virtqueue_get_buf(dev->ctrl_vq, &len)) != NULL) {
  if (r->abandoned) { kfree(r); continue; }   // 调用者已走，直接释放
  r->written = len;
  complete(&r->done);
}
```

**读什么**：**token 所有权在提交时转移给设备**，只有设备（通过 drain）能最终释放。
调用者要么正常拿应答后 free，要么标记 abandoned 让设备 free。**两条路都只 free 一次。**

**`vq_lock` 纪律**（`:613-619`）：序列化控制队列上一切操作 —— 进程上下文加请求、中断里取应答。
virtqueue 不能同时从两处用，所以 spinlock 且 **irqsave**。这就是 `add_sgs` 用 `GFP_ATOMIC` 的原因。

---

## 7. 实测印证

**`offscreen-draw` 的 `fence signalled PASS`** 就是本讲的端到端实证：

```
GPU 在 host 完成渲染 → 中断打到 host → backend 经 event_vq 通知 guest
  → nvgpu_event_deliver 按 handle 找 nvgpu_fd → wake_up(&nfd->wq)
  → nvgpu_poll 返回就绪 → 应用的 fence 等待返回
```

**整条异步通知链路通了。** 且渲染像素与裸机基准逐像素一致（S9），说明数据面与异步面协同正确。

> 尚未单独量化 `poll_spin_us` / `rpc_spin_us` 的对比数字，但**功能正确性已由 fence PASS 确立**。

---

## 走读产出

1. `.poll` 为 NULL 时 VFS 怎么报？后果是什么？为什么症状是"更快"？
2. 为什么需要第二条 virtqueue？同步 RPC 为什么做不到？
3. 不预投 event buffer 会怎样？
4. 事件怎么路由到正确的等待者？
5. `rpc_spin_us=10` 与 `poll_spin_us=0` 的依据各是什么实测？
6. 自旋为什么"中断不关"？为什么每轮持 `vq_lock`？
7. 0.02 ms 唤醒成本对 16 ms 帧和 0.05 ms 等待分别意味着什么？
8. `nvgpu_req` 为什么每调用者一个？abandoned 协议解决什么？