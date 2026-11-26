# S12 实验：预期输出与判读

**Tier 1（裸机，只读）· 已真跑验证**
脚本：[`labs/baremetal/s12-gsp-observe/run.sh`](../../../labs/baremetal/s12-gsp-observe/run.sh)

```sh
cd labs/baremetal/s12-gsp-observe
./run.sh
OGKM=/path/to/ogkm ./run.sh    # 自定义 ogkm 路径
```

## 预期输出（2026-11-26 实测，2× Tesla T4 / 595.99.02）

```
=== ① GSP Firmware Version ===
    GSP Firmware Version : 595.99.02
    GSP Firmware Version : 595.99.02          ← 两张卡都报

=== ② 模块类型 ===
NVRM version: NVIDIA UNIX **Open Kernel Module** for x86_64  595.99.02  Release Build
              (dvs-builder@U22-I3-AF05-06-2)  Wed Aug 26 05:20:50 UTC 2026

=== ③ host 固件文件 ===
驱动版本: 595.99.02
-r--r--r-- 1 root root 70M  gsp_ga10x.bin      ← Ampere，装了但本机不用
-r--r--r-- 1 root root 29M  gsp_tu10x.bin      ← **TU10x = Turing，T4 用这个**
Tesla T4 / Tesla T4

=== ④ ogkm 里有固件吗 ===
(空 = 不在仓库)

=== ⑤ 行数与版本漂移 ===
6726   kernel_gsp.c        （primer 引 580.126.20 为 5691 → **+1035**）
11824  vgpu/rpc.c          （primer 引 580 为 11650 → **+174**）

=== ⑥ RPC_QUEUE_COUNT ===
message_queue.h:31: #define RPC_TASK_RM_QUEUE_IDX      0
message_queue.h:32: #define RPC_QUEUE_COUNT            1

=== ⑦ EnableGpuFirmware ===
EnableGpuFirmware: 18
EnableGpuFirmwareLogs: 2
nv-firmware-registry.h:55: #define NV_REG_STR_ENABLE_GPU_FIRMWARE "EnableGpuFirmware"
```

## 判读：什么算通过

| # | 判据 | 意义 |
|---|---|---|
| ① | **Turing T4 上报出 GSP Firmware Version** | **纠正"GSP 是 Ampere+ 才有"的误解** |
| ② | 含 `Open Kernel Module` | 开源外壳 + 闭源固件 |
| ③ | 存在 **`gsp_tu10x.bin`**，且路径含 **`595.99.02`** | 固件名与架构对应；**路径嵌驱动版本** |
| ④ | ogkm 仓库内**无** `gsp_*.bin` | 固件随驱动二进制发布，HOST ONLY |
| ⑤ | 行数 **≠** primer 标注的 580 版数字 | **外壳也在漂移** |
| ⑥ | `RPC_QUEUE_COUNT == 1` | 只有一条队列 |
| ⑦ | 键名是 **`EnableGpuFirmware`** | **`NV_REG_STR_RM_DISABLE_GSP_FW` 不存在** |

### 最有说服力的对照

**29 MiB 闭源固件（不在仓库） vs 121 MiB 开源 `src/`（S4 实测）** → **体量不等于核心**。

### 绝对值不是判据

固件大小、行数、`EnableGpuFirmware` 的值都随 release/配置变。**不变的是七条性质**。

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| ① 无 GSP Firmware Version | 用了闭源驱动 / GSP 被关 / 更老的卡 | 查 ② 模块类型；查 ⑦ `EnableGpuFirmware` |
| ③ 找不到固件目录 | 路径不同 | `find /lib/firmware -name "gsp_*.bin"` |
| ③ 只有 `gsp_ga10x.bin` | 该机器是 Ampere+ | 正常，记录架构 |
| ⑤ ogkm 未克隆 | 路径错 | 见 S4 实验的 clone 命令 |
| ⑦ `/proc/driver/nvidia/params` 无此项 | 驱动版本差异 | 直接查 ogkm 头文件 |

## 延伸（学生自己做）

1. **判断 S3 抓到的 `cmd=0x2080182a` 走哪条转发路**：对照 primer §8.6 的 GSS-legacy 位模式、§8.3 的三个 ROUTE flag
2. **两层 RPC 的思考**：本项目转发 RM 调用到 host，host RM 再转发到 GSP。**FINN 序列化发生在哪一层？guest 需要关心吗？**
   答案：不需要。guest 只面对 ioctl ABI；FINN 是 host RM ↔ GSP 的事。**这正是"虚拟化 ABI 而非设备"的收益** —— 下层复杂度被 host 吸收。
3. 查 `EnableGpuFirmware: 18` 的位含义（对照 `nv-firmware-registry.h:57-63` 的三模式 + 策略位）

## 与其他讲次

- "开源的是外壳"的因果 → **S4**
- 行数漂移 → **S6/S16**
- UVM 是否也在 GSP 上 → **S13**
- 撞值陷阱（0x4 两套命名空间）→ S3（type）、S4/S15（flags==0）