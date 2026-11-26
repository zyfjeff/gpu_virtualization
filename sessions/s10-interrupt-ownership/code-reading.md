# S10 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. 先读 war story（5 min，必读）

| 位置 | 读什么 |
|---|---|
| **`driver/virtio_gpu_nv.c:695-708`** | `nvgpu_fd.wq/pending` 的注释：**"Before this existed there was no `.poll` at all … reported ready by the VFS every single time … it spun — a whole core per guest at 100 frames a second"** |
| `ARCHITECTURE.md:132-142` | "How a guest waits"；**"still look slightly *faster* than bare metal"**；0.02 ms/wake vs 16 ms 帧 |
| primer `:3663-3680` | §13.5 guest 怎么等 GPU |

## 2. 两个自旋旋钮（15 min，本讲重点）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`:460-471`** | **`poll_spin_us` 的完整实测记录**：80/300/600 µs → late-frame 33/49/62 vs 无自旋 53 = **噪声非趋势**；CPU 0.39s→0.99s；**"The waits that hurt are not the short ones"**；**"a number beats trying it again"** | 方法论样板 |
| **`:472-482`** | `rpc_spin_us = 10` 的依据：**RTX 3060 实测应答 ~5 µs 内到** | 为什么这个开 |
| `:484-486` | `poll_spin_us` 默认 **0** | 为什么这个关 |
| `:451-452` | `poll_events` 模块参数 | **实验用它复现"无 .poll"症状** |

## 3. event 队列（20 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `:1465-1477` | `NVGPU_EVENT_BUFS=16`；**"buffers allocated once at probe and handed straight back after each event"** | |
| **`:5557-5573`** | probe 期预投 + kick；**"Until this existed the queue was negotiated and empty"** | 不预投则 host 无处可写 |
| `:1479-1501 nvgpu_event_post` | 投空 buffer | |
| `:1502-1516 nvgpu_event_deliver` | **按 handle 在 dev->fds 找 nvgpu_fd** → set pending → wake_up | 路由 |
| `:1517-1543 nvgpu_event_vq_cb` | 中断回调 | |
| **`:1544-1588 nvgpu_poll`** | 检查 pending、挂等待队列 | |
| `:3117-3126 nvgpu_fd_register` | open 时 init wq / pending=0 / 挂链表 | |
| `:630-633` | `dev->fds` + `fds_lock` + `event_bufs` | |

## 4. 控制队列的自旋与传输（15 min，与 S1/S3 对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| **`:1339-1353 nvgpu_ctrl_spin`** | **中断不关**；每轮持 `vq_lock` 调 drain；`need_resched`/`signal_pending` 提前退出 | 三个讲究 |
| `:1332-1337` | 注释：自旋不替代中断 | |
| `:1369-1375 struct nvgpu_req` | **每调用者一个 token**；war story：曾整设备一个 completion → 第二个调用者 re-arm 第一个的 | |
| `:1381-1433 nvgpu_send_recv` | 提交 → 自旋 → `wait_for_completion_killable_timeout(10s)` → **abandoned 协议** | |
| `:1439-1451 nvgpu_ctrl_drain` | `abandoned` → kfree；否则 `written=len` + complete | |
| `:613-619` | `vq_lock` 纪律：进程上下文与中断共用，irqsave | |

## 5. 本讲不要读

- window/mmap → **S9**
- channel/GPFIFO/doorbell → **S11**
- backend 侧事件产生 → 选读

---

## 走读产出

1. `.poll` 为 NULL 时 VFS 怎么报？后果是什么？**为什么症状是"更快"？**
2. 为什么需要第二条 virtqueue？同步 RPC 为什么做不到？
3. 不预投 event buffer 会怎样？
4. 事件怎么路由到正确的等待者？
5. `rpc_spin_us=10` 与 `poll_spin_us=0` 的依据各是什么实测？
6. 自旋为什么"中断不关"？为什么每轮要持 `vq_lock`？
7. 0.02 ms 唤醒成本对 16 ms 帧和 0.05 ms 等待分别意味着什么？
8. `nvgpu_req` 为什么每调用者一个？abandoned 协议解决什么？