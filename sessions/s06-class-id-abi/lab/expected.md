# S6 实验：预期输出与判读

**Tier 1** · **不需要 GPU、不需要编译内核模块** —— 纯解析已 checked-in 的生成表
脚本：[`labs/baremetal/s06-abi-drift/diff-tables.py`](../../../labs/baremetal/s06-abi-drift/diff-tables.py)

## 怎么跑

```sh
cd labs/baremetal/s06-abi-drift
./diff-tables.py /root/code/virtio-nvgpu
```

只需 python3。可在 workstation 或 GPU 主机跑（表是 checked-in 的）。

## 预期输出（2026-11-26 实测）

```
=== A. guest fallback 表 ===
  driver/gen/nvgpu_rmalloc_classes.h
  * nvgpu_rmalloc_classes.h — auto-generated from NVIDIA driver 595.58.03
  解析到 209 个 class

=== B. backend 表（按真实版本号排序）===
  v535_129_03   111 个 class
  v580_178_04   148 个 class
  v595_71_05    147 个 class
  v595_104_02   147 个 class
  v615_71_09    154 个 class

=== C. guest fallback 与各 backend 版本的差异 ===
--- vs v535_129_03 ---   共同 109   sizeof 不同 23
--- vs v580_178_04 ---   共同 146   sizeof 不同 1   (NV50_P2P 88 vs 72)
--- vs v595_71_05 ---    共同 147   sizeof 不同 0
--- vs v595_104_02 ---   共同 147   sizeof 不同 0
--- vs v615_71_09 ---    共同 147   sizeof 不同 12

=== D. backend 相邻版本之间的漂移 ===
--- v535_129_03 → v580_178_04 ---   共同 111   变化 23
  0x0000a084  1656 → 88   (-1568)  NVA084_KERNEL_HOST_VGPU_DEVICE
  0x000000fd    40 → 80   (+40)    NV_MEMORY_MULTICAST_FABRIC
  0x000000fe     1 → 24   (+23)    NV_MEMORY_MAPPER
  0x0000003e   120 → 128  (+8)     NV01_MEMORY_SYSTEM
  0x00000040   120 → 128  (+8)     NV01_MEMORY_LOCAL_USER
  0x000090f1    48 → 56   (+8)     FERMI_VASPACE_A
  0x000000de     4 → 8    (+4)     RM_USER_SHARED_DATA
  ... 全部 GPFIFO 360 → 368，全部 VIDEO_OFA 8 → 12
--- v580_178_04 → v595_71_05 ---    共同 146   变化 1
  0x0000503b    72 → 88   (+16)    NV50_P2P
--- v595_71_05 → v595_104_02 ---    共同 147   变化 0
--- v595_71_05 → v615_71_09 ---     共同 147   变化 12
  0x0000906f  368 → 376  (+8)  GF100_CHANNEL_GPFIFO
  0x0000a06c   20 →  28  (+8)  KEPLER_CHANNEL_GROUP_A
  0x0000a06f  368 → 376  (+8)  KEPLER_CHANNEL_GPFIFO_A
  0x0000a16f  368 → 376  (+8)  KEPLER_CHANNEL_GPFIFO_B
  0x0000b06f  368 → 376  (+8)  MAXWELL_CHANNEL_GPFIFO_A
  0x0000c06f  368 → 376  (+8)  PASCAL_CHANNEL_GPFIFO_A
  0x0000c36f  368 → 376  (+8)  VOLTA_CHANNEL_GPFIFO_A
  0x0000c46f  368 → 376  (+8)  TURING_CHANNEL_GPFIFO_A
  0x0000c56f  368 → 376  (+8)  AMPERE_CHANNEL_GPFIFO_A
  0x0000c86f  368 → 376  (+8)  HOPPER_CHANNEL_GPFIFO_A
  0x0000c96f  368 → 376  (+8)  BLACKWELL_CHANNEL_GPFIFO_A
  0x0000ca6f  368 → 376  (+8)  BLACKWELL_CHANNEL_GPFIFO_B

=== E. 核对 primer §3.5 举的例子 ===
  0x906f GF100_CHANNEL_GPFIFO
    guest fallback (595.58.03): 368
    v535_129_03: 360   v580_178_04: 368   v595_71_05: 368
    v595_104_02: 368   v615_71_09: 376
  0xa06c KEPLER_CHANNEL_GROUP_A
    guest fallback (595.58.03): 20
    v595_71_05: 20     v615_71_09: 28
```

## 判读：什么算通过

| # | 判据 | 说明 |
|---|---|---|
| 1 | **至少一个版本对的 sizeof 差异非零** | 证明"同一 class 的 sizeof 随 release 变" |
| 2 | `0x906f` 在 595 为 **368**、615 为 **376** | 印证 primer §3.5 与 `:2078-2088` 的 war story |
| 3 | `0xa06c` 在 595 为 **20**、615 为 **28** | 同上（"gained two words"） |
| 4 | 595→615 的变化**不止 2 个 class** | **本实验的增量发现**：整个 GPFIFO 家族跨 8 架构 + TSG，共 12 个 |
| 5 | guest fallback 与 595 系列差异为 **0** | **细微结论**：fallback 对本机恰好正确，但那是巧合不是保证 |

### 最有教学价值的三点

1. **`-1568` 字节**（`NVA084_KERNEL_HOST_VGPU_DEVICE` 1656→88，535→580）。同一 class ID，结构体缩了 1568 字节。按旧表拷 = 越界读 1568 字节。
2. **一次改动波及 12 个 class**。改一个 `CHANNEL_GPFIFO_ALLOCATION_PARAMETERS` 结构体，8 个架构的 class ID 全部受影响。**ABI 漂移不是零星事件，是成片的。**
3. **fallback 恰好正确 ≠ fallback 可靠**。本机 595.99.02 与 fallback 零差异，但换 615 host 就 12 处错。**编译期无法知道会落到哪种情况。**

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| 解析到 0 个 class | 表格式变化 | 检查 `case 0xNNNN: return N; /* NAME */` 与 `AllowClass::new(0xNNNN, N, bool), // NAME` 格式 |
| **版本顺序错**（104 在 71 前） | 按文件名字母序排序 | **本脚本曾踩到**；已改为按 `v(\d+)_(\d+)_(\d+)` 解析真实版本号排序 |
| 所有差异为 0 | 表被同步成同一版本 | 检查各 `v*.rs` 是否真来自不同 release |
| 找不到文件 | 路径错 | 确认 `<root>/driver/gen/nvgpu_rmalloc_classes.h` 与 `<root>/gen/src/rmallow/` |

## 延伸实验（可选，需 GPU 主机 + ogkm）

本脚本只对比**已生成的表**。要拿**本机 595.99.02 的真值**，需编译 C probe：

```sh
# 思路（与 gen/rmallow_extract.py 同法）：
# 写一个 .c，#include ogkm 的 class 头，printf("%zu", sizeof(NV_CHANNEL_GPFIFO_ALLOCATION_PARAMS))
# 用 host cc 编译运行 → 得到 595.99.02 的真实 sizeof
```

这正是 `gen/rmallow_extract.py` 的做法（"Sizes are not transcribed … compiles it with the host's cc"）。
**S16 会完整做这件事**：为 595.99.02 生成一张新表（该 tag 已确认存在）。

## 与其他讲次的衔接

- 两级 fallback + 512 保守上界 → **S16**（活表机制全貌）
- `NVOS64` 尾部 `reserved` 4 字节是 ABI → **S3**（已讲）、**S16**
- 本机 595.99.02 无精确表 → **S16**（drift refusal 真实案例）
- `TURING_CHANNEL_GPFIFO_A`(0xc46f) 368→376 → **S11**（GPFIFO channel 参数）
- `KEPLER_CHANNEL_GROUP_A`(0xa06c) = TSG 20→28 → **S11**
- `FERMI_VASPACE_A`(0x90f1) 48→56 → **S9/S13**