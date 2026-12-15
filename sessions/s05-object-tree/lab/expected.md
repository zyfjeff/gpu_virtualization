# S5 实验：预期输出与判读

**Tier 1（裸机）** · 脚本：[`labs/baremetal/s05-object-tree/run.sh`](../../../labs/baremetal/s05-object-tree/run.sh)
复用 S3 的 [`nv-ioctl-sniff.c`](../../../labs/common/nv-ioctl-sniff.c)

## 前置

`export PATH=/usr/local/cuda/bin:$PATH`；`REPO` 指向 virtio-nvgpu（默认 `/root/gpu-virt-lab/virtio-nvgpu`，用于查 class 名与 `tests.rs` 对照）。

```sh
cd labs/baremetal/s05-object-tree
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
REPO=/path/to/virtio-nvgpu ./run.sh    # 自定义仓库路径
```

## 预期输出（2026-11-26 实测，2× Tesla T4 / 595.99.02）

```
=== ② hClass → 符号名 ===
lookup 条数: 156
  0x003e  NV01_MEMORY_SYSTEM
  0x0040  NV01_MEMORY_LOCAL_USER
  0x0041  NV01_ROOT_CLIENT
  0x0079  NV01_EVENT_OS_EVENT
  0x0080  NV01_DEVICE_0
  0x00de  RM_USER_SHARED_DATA
  0x2080  NV20_SUBDEVICE_0
  0x2081  NV2081_BINAPI
  0x503c  NV50_THIRD_PARTY_P2P
  0x50a0  NV50_MEMORY_VIRTUAL
  0x83de  GT200_DEBUGGER
  0x9067  FERMI_CONTEXT_SHARE_A
  0x90e6  GF100_SUBDEVICE_MASTER
  0x90f1  FERMI_VASPACE_A
  0xa06c  KEPLER_CHANNEL_GROUP_A
  0xc461  TURING_USERMODE_A
  0xc46f  TURING_CHANNEL_GPFIFO_A
  0xc5b5  TURING_DMA_COPY_A
  0xc5c0  TURING_COMPUTE_A
  0xcb33  NV_CONFIDENTIAL_COMPUTE

=== ③ 按 hParent 重建树 ===
  parent=0x00000000  ->  new=0xc1d45955  class=0x0041
  parent=0x00000000  ->  new=0xc1d45956  class=0x0041
  parent=0xc1d45956  ->  new=0x5c000001  class=0xcb33
  parent=0xc1d45956  ->  new=0x5c000002  class=0x0080
  parent=0x5c000002  ->  new=0x5c000003  class=0x2080
  parent=0x5c000003  ->  new=0x5c000004  class=0x2081
  parent=0x5c000003  ->  new=0x5c000005  class=0xc461
  parent=0x5c000003  ->  new=0x5c000006  class=0x90e6
  parent=0x5c000003  ->  new=0x5c000007  class=0x00de
  parent=0x5c000002  ->  new=0x5c000008  class=0x90f1

=== ④ 与仓库记录的 T4 抓包对照 ===
（tests.rs:998-1008 原文）
--- 本机是否出现记录中的各级 class ---
  0x0041: 2
  0x0080: 2
  0x2080: 2
  0xc461: 2

=== ⑤ paramsSize 分布 ===
    131 paramsSize=0
     42 paramsSize=16
     33 paramsSize=12
     32 paramsSize=4
     32 paramsSize=24
     10 paramsSize=1028
      9 paramsSize=40
paramsSize==0 且 pAllocParms!=NULL 次数: 120
```

## 判读：什么算通过

| # | 判据 | 不变性质 |
|---|---|---|
| ② | 绝大多数 hClass 能解析出符号名 | class 表可查；**名字与架构绑定**（Turing 拿到 `TURING_*`） |
| ③ | `hParent` 形成层级；出现 `0x41 → 0x80 → 0x2080` 链 | **对象树存在，client→device→subdevice** |
| ④ | 记录中四个 class（`0x41/0x80/0x2080/0xc461`）**全部出现** | **文档记录 vs 活体复现一致** |
| ⑤ | `paramsSize==0` 占多数；其中 `pAllocParms!=NULL` 上百次 | **UMD 大量不填 size** → S6 |

### 为什么各 class 出现 2 次

**本机 2 张 T4，CUDA 两张都初始化。** 单卡机器上应为 1 次。这是"次数随硬件变、性质不变"的又一例。

### 绝对值不是判据

handle 具体值（`0xc1d45955` 等）**每次运行都不同**（调用者随机选）。lookup 条数 156、各 class 次数、paramsSize 分布都随 release/卡数/程序行为变化。

**不变的是**：树形层级、client→device→subdevice 序列、handle 由调用者选定、paramsSize 大量为 0。

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| **脚本静默早退，exit=141** | `grep \| head` 在 `set -o pipefail` 下触发 SIGPIPE | **本脚本曾实际踩到**；所有 head 结尾管线已加 `\|\| true`。自己写脚本时注意 |
| ② lookup 条数 0 | `REPO` 路径错 / rmallow 表格式变化 | 确认 `$REPO/gen/src/rmallow/` 存在；检查 `AllowClass::new(...)` 注释格式 |
| ② 大量 `<表中无此 class>` | 该 class 非"允许类"（不在 allowlist） | 正常 —— allowlist 只含非特权类。查 ogkm `src/common/sdk/nvidia/inc/class/` |
| ③ 无层级（parent 全 0） | 只抓到 client 创建阶段 | 确认程序真跑了 CUDA API |
| ④ `0xc461` 为 0 | 非 Turing 卡（Ampere 用 `0xc561`，Hopper 用别的） | 记录卡架构；对照讲义 §3.3 class 表里的 `VOLTA_USERMODE_A 0xc361` 等 |
| ④ `tests.rs` 找不到 | REPO 路径错 | 设 `REPO=` |
| ⑤ paramsSize 全非 0 | sniffer 偏移错（**24 是 `pRightsRequested`，paramsSize 在 32**） | 核对 `driver/virtio_gpu_nv.c:376-395`；见 S3 的偏移陷阱 |

## 与其他讲次的衔接

- `TURING_USERMODE_A`(0xc461) / `TURING_CHANNEL_GPFIFO_A`(0xc46f) → **S11**（doorbell 与 GPFIFO）
- `FERMI_VASPACE_A`(0x90f1) / `NV50_MEMORY_VIRTUAL`(0x50a0) → **S9/S13**（GPU VA 空间）
- `KEPLER_CHANNEL_GROUP_A`(0xa06c) = TSG → **S11**
- `TURING_DMA_COPY_A`(0xc5b5) = CE → **S13**（UVM 迁移用 CE）
- `NV01_MEMORY_SYSTEM_OS_DESCRIPTOR`(0x0071) → **S8**（osdesc）
- `paramsSize==0` 120 次 → **S6**
- handle 只在 open file 内有意义 → **S7**
- `TURING_*` vs `GF100_*` 前缀 → **S6**（class ID 与架构绑定、改不动）