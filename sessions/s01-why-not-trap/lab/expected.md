# S1 实验：预期输出与判读

**Tier 1（裸机）** · 无需 VM · 无需安装（nvcc 已装，仅需加 PATH）
脚本：[`labs/baremetal/s01-ioctl-count/run.sh`](../../../labs/baremetal/s01-ioctl-count/run.sh)

## 前置

| 项 | 要求 | 本机实测 |
|---|---|---|
| GPU + 驱动 | 任意 NVIDIA 卡 + 驱动 | 2× Tesla T4，595.99.02（Open Kernel Module） |
| nvcc | 在 PATH | 已装 `/usr/local/cuda-13.2`，**不在 PATH** → `export PATH=/usr/local/cuda/bin:$PATH` |
| strace | 必需 | `/usr/bin/strace` ✓ |
| 权限 | 能跑 CUDA + strace | root ✓ |

## 怎么跑

```sh
cd labs/baremetal/s01-ioctl-count
export PATH=/usr/local/cuda/bin:$PATH
./run.sh                      # 默认 NS="1 10 100 1000 10000"
NS="1 10 100 1000" ./run.sh   # 快一点
```

远程跑：`scp` 整个目录到 GPU 主机后执行；或 `WORK=/root/s01lab ./run.sh` 指定工作目录。

## 预期输出（2026-11-26 实测，Tesla T4 / 595.99.02 / CUDA 13.2）

```
=== 编译 ===
ok: /tmp/tmp.XXXX/cudaloop

=== A: 每次迭代只启动 kernel（最后拷一次）===
N        each   ioctl数   程序输出
1        0      537        N=1 memcpy_each=0 result=1.0 (expect 1.0) PASS
10       0      537        N=10 memcpy_each=0 result=10.0 (expect 10.0) PASS
100      0      537        N=100 memcpy_each=0 result=100.0 (expect 100.0) PASS
1000     0      537        N=1000 memcpy_each=0 result=1000.0 (expect 1000.0) PASS

=== B: 每次迭代都做一次 4 字节 D2H 拷贝 ===
N        each   ioctl数   程序输出
1        1      537        N=1 memcpy_each=1 result=1.0 (expect 1.0) PASS
10       1      537        N=10 memcpy_each=1 result=10.0 (expect 10.0) PASS
100      1      537        N=100 memcpy_each=1 result=100.0 (expect 100.0) PASS
1000     1      537        N=1000 memcpy_each=1 result=1000.0 (expect 1000.0) PASS

=== ioctl 号分布（N=1000, A 组）===
    536 _IOC
      1 TCGETS

=== 原始 strace 计数汇总（N=1000, A 组）===
% time     seconds  usecs/call     calls    errors syscall
100.00    0.255823         477       536           ioctl
100.00    0.255823         477       536           total
```

命令号分布（N=100，`grep -o "_IOC([^)]*)" | sort | uniq -c | sort -rn`）：

```
    250 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x2a, 0x20)   → NV_ESC_RM_CONTROL   (NVOS54, 32B)
    126 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x2b, 0x30)   → NV_ESC_RM_ALLOC     (NVOS64, 48B)
     31 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x4e, 0x38)   → NV_ESC_RM_MAP_MEMORY
     12 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0xc9, 0x4)    → NV_ESC_REGISTER_FD  (201)
      8 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0xce, 0x10)   → NV_ESC_ALLOC_OS_EVENT (206)
      5 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x27, 0x38)   → NV_ESC_RM_ALLOC_MEMORY
      4 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0x29, 0x10)   → NV_ESC_RM_FREE      (NVOS00, 16B)
      2 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0xd7, 0x230)  → NV_ESC_NUMA_INFO    (215)
      2 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0xd6, 0x8)    → NV_ESC_SYS_PARAMS   (214)
      2 _IOC(_IOC_READ|_IOC_WRITE, 0x46, 0xc8, 0x900)  → NV_ESC_CARD_INFO    (200)
```

## 判读：什么算通过

**核心判据（必须成立）**：

- [ ] **A 组 ioctl 数在 N=1..1000 上完全相同**（本机 537）
- [ ] **B 组 ioctl 数与 A 组相同** —— 即 per-iteration `cudaMemcpy` 也不产生 ioctl
- [ ] 所有程序输出 `PASS`（`result == N`）
- [ ] ioctl 的 type 字段是 `0x46`（`'F'`）
- [ ] `0x2a` 的 size 是 `0x20`(32)，`0x2b` 的 size 是 `0x30`(48)

**绝对值 537 不是判据。** 它随驱动版本、CUDA 版本、GPU 架构变化。**不变的是"与 N 无关"这个性质。**

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| ioctl 数随 N 增长 | 该 CUDA 版本/路径每次提交过内核；或用了会触发 ioctl 的 API（如 event 同步、stream 创建在循环内） | 检查循环内是否只有 `bump<<<>>>`；换 CUDA 版本对比。**这本身是有价值的研究题** |
| B 组比 A 组多 | 小拷贝未走 staging buffer（拷贝尺寸/对齐不同） | 确认拷贝是 4 字节 D2H |
| `nvcc: command not found` | PATH 未加 | `export PATH=/usr/local/cuda/bin:$PATH` |
| 编译失败 | CUDA 13 对老架构支持变化 | T4 是 Turing(sm_75)，CUDA 13 仍支持；必要时 `-arch=sm_75` |
| `result != N` / FAIL | kernel 未生效或同步问题 | 检查 `cudaDeviceSynchronize` 与错误检查宏 |
| ioctl 数远小于 537 | 复用了已有 context（同进程多次跑） | 每次都是新进程，strace 独立计数 |
| type 不是 `0x46` | 多为 `/dev/nvidia-uvm` 上的 **UVM ioctl**（type=0 是 UVM 的编码，见 S13），少数来自其他 fd | 解码 RM 时按 type 过滤；但别把 type=0 当非 NVIDIA（S1 §4.5 有自我纠错与逐号解码） |

## 与其他讲次的衔接

- 本实验解码出的 escape 号与结构体 size → **S3** 正式讲 ABI 契约
- `RM_CONTROL` 250 次 + `RM_ALLOC` 126 次占 70% → **S5/S6** 讲对象模型与"为什么空程序要建 126 个对象"
- "运行期零跨界"的内存机制 → **S9**
- 与项目 rig 的 `rig-probe-rmbench.sh` 对照：那个测的是 **VM 内**经 virtio-nvgpu 转发后的消息数，本实验测的是**裸机** ioctl 数。两者比值就是转发开销。**T2 环境已就绪**（backend 实测 `served 656 message(s)`），该对照可跑。