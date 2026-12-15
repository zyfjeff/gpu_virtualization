# S7 实验：预期输出与判读

**Tier 1 已验证** · **Tier 2 已真跑（CUDA 10/10、osdesc 4/4）**
T1 复用 S3 的 [`nv-ioctl-sniff.c`](../../../labs/common/nv-ioctl-sniff.c)

## Tier 1：观察 fd 与指针在参数块里的位置

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

### 预期输出（2026-11-26 实测，T4 / 595.99.02）

```
=== ⑥ 参数块内嵌 fd ===
NV_ESC_REGISTER_FD: **ctl_fd=8** (offset 0)
NV_ESC_REGISTER_FD: **ctl_fd=8** (offset 0)

=== ③ 里的指针 ===
NVOS64 RM_ALLOC: ... pAllocParms=0x7ffde2376840 pRightsRequested=0x0 paramsSize=0 ...
```

### 判读

| 观察 | 预期 | 说明 |
|---|---|---|
| `ctl_fd` 是**小整数** | 如 8 | 在 backend 进程里 8 号几乎必然存在且是别的东西 → **"合法地错"** |
| `pAllocParms` 是**栈地址** | `0x7ffd...` / `0x7ffc...` | 每进程栈布局不同，backend 里大概率无映射 → **可能撞空** |
| `pRightsRequested` | 恒 `0x0` | **不是 `paramsSize`** —— paramsSize 在 offset **32**，24 是这个字段（见 S3 的偏移陷阱） |
| handle 值 | 每次运行不同 | 调用者选定 |

**核心判据**：能指出**fd 是小整数（危险）、指针是栈地址（可能撞空）、handle 是文件作用域（通常报错）** 三种不同失效模式。

### 延伸实验（学生自己做，强烈建议）

**实证"fd 最安静"**：

```c
/* 在裸机上：open nvidiactl 后，把 REGISTER_FD 的 ctl_fd 换成一个存在但无关的 fd */
int ctl = open("/dev/nvidiactl", O_RDWR);
int nul = open("/dev/null", O_RDWR);      /* 存在，但完全无关 */
/* 构造 nv_ioctl_register_fd_t，ctl_fd = nul，发 ioctl */
/* 观察：RM 报错吗？还是接受了？ */
```

**若 RM 不报错 → 实证了 §2.1 的"fd 最危险"。** 若报错，记录错误码，同样是有效发现。

> ⚠️ 只在**实验机**上做，且只改自己进程的 fd 参数，不动系统状态。

## Tier 2：翻译已端到端验证（2026-11-26）

T2 环境已就绪，**三件翻译全部得到实证**：

| 翻译 | 实证 | 出处 |
|---|---|---|
| **fd → handle** | `cudaprobe` **10/10 PASS**（含 cuCtxCreate、显存分配、1 MiB 往返）；`osdescprobe` 4/4 里两条注册路成功 | backend `open=36`、`ioctl=582` |
| **指针 → 内容/共享页** | `osdescprobe` 的 `RM_ALLOC_MEMORY` / `VID_HEAP_CONTROL` **注册成功并读回** | S8 |
| **handle 跨文件** | backend 校验 `client … was not made on descriptor` 生效（UVM 0x25 拒绝） | S13 §3.1 |

**guest dmesg 实证 fd 翻译表到位**：
```
virtio-gpu-nv: 5 fd-translation ioctl(s) registered
```

运行方式：
```sh
GUEST_ARGS="console=ttyS0,115200 earlyprintk=serial,ttyS0,115200 loglevel=8" \
  ./labs/setup/06-verify.sh <root> run-probe.sh   # PROBE_BIN=cudaprobe / osdescprobe
```

> 环境搭建中踩到的 fd/权限相关坑见
> [`labs/setup/TROUBLESHOOTING.md`](../../../labs/setup/TROUBLESHOOTING.md) B 组与 D3。

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| 看不到 `ctl_fd` | sniffer 只解码部分 escape | 确认 `REGISTER_FD`(0xc9) 在解码列表里 |
| 看不到内嵌 fd(0x27) | 该程序未走 ALLOC_MEMORY | 换 Vulkan 程序或 `rig-probe-osdesc.sh` |
| Tier 2 CUDA 报 `CUDA_ERROR_UNKNOWN` | **`--caps` 缺 compute** | 先查 caps，**不要当 bug**（rig README 专门警告） |