# S4 实验：预期输出与判读

**Tier 1（裸机，只读）** · 脚本：[`labs/baremetal/s04-ogkm-anatomy/run.sh`](../../../labs/baremetal/s04-ogkm-anatomy/run.sh)

## 前置

需要 ogkm 源码。**本机驱动 595.99.02 的 tag 已确认存在**（`git ls-remote --tags` 探测）：

```sh
git clone --depth 1 --branch 595.99.02 \
    https://github.com/NVIDIA/open-gpu-kernel-modules \
    /root/gpu-virt-lab/open-gpu-kernel-modules
# 155 MiB，浅克隆
```

```sh
cd labs/baremetal/s04-ogkm-anatomy
./run.sh /root/gpu-virt-lab/open-gpu-kernel-modules
```

## 预期输出（2026-11-26 实测，ogkm @ tag 595.99.02，commit e394a40）

```
=== ogkm ===
e394a40 595.99.02
NVIDIA_VERSION = 595.99.02

=== ① 体量 ===
155M  open-gpu-kernel-modules
9.3M  kernel-open
121M  src                      ← 13× 于 kernel-open

=== ② class 表 ===
resource_list.h 字节数: 118992
RS_ENTRY 数: 212
--- 前 3 条 ---
RS_ENTRY(
    /* External Class         */ NV01_ROOT,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_NON_PRIV,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_CLIENT,
    /* Internal Class         */ RmClientResource,

=== ③ NVOC 生成表 ===
g_*_nvoc.c 个数: 188
--- exported method 实例 ---
        /*flags=*/      0x30118u,
        /*accessRight=*/0x0u,
        /*methodId=*/   0x20800102u,
        /*paramSize=*/  sizeof(NV2080_CTRL_GPU_GET_INFO_V2_PARAMS),
        /*pClassInfo=*/ &(__nvoc_class_def_Subdevice.classInfo),
        /*func=*/       "subdeviceCtrlCmdGpuGetInfoV2"

=== ④ UVM 完全开源 ===
文件数: 208
uvm_ada_fault_buffer.h
uvm_ampere_fault_buffer.c / .h
uvm_ampere_mmu.c
uvm_ats_faults.c / .h
uvm_blackwell_fault_buffer.c / .h
...

=== ⑤ kernel_gsp.c 行数 ===
6726  src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c
对照: primer §8.2 引 580.126.20 时为 5691 行     → **+1035 行漂移**
rpc.c（在 vgpu/ 下）: 11824
对照: primer 引 580 时为 11650 行                → **+174 行漂移**
message_queue.h:31: #define RPC_TASK_RM_QUEUE_IDX      0
message_queue.h:32: #define RPC_QUEUE_COUNT            1

=== ⑥ gsp_*.bin 在仓库里吗 ===
(空 = 不在仓库)
--- 本机 host 上的固件 ---
/lib/firmware/nvidia/595.99.02/gsp_ga10x.bin    70M
/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin    29M   ← **TU10x = Turing，T4 用这个**

=== ⑦ 两套 flags + flags==0 陷阱 ===
存在: src/nvidia/inc/kernel/rmapi/control.h
存在: src/nvidia/src/kernel/rmapi/resource_desc_flags.h
control.h:175: #define RMCTRL_FLAGS_KERNEL_PRIVILEGED                0x000000000   ← **0**
control.h:199: #define RMCTRL_FLAGS_PRIVILEGED                       0x000000004
control.h:205: #define RMCTRL_FLAGS_NON_PRIVILEGED                   0x000000008
control.h:224: #define RMCTRL_FLAGS_PRIVILEGED_IF_RS_ACCESS_DISABLED 0x000000020
control.h:236: #define RMCTRL_FLAGS_INTERNAL                        0x000000080
resource_desc_flags.h:27: #define RS_FLAGS_NONE                      0             ← **0**
resource_desc_flags.h:43: #define RS_FLAGS_INTERNAL_ONLY             NVBIT(7)
resource_desc_flags.h:50: #define RS_FLAGS_ALLOC_NON_PRIVILEGED      NVBIT(8)
resource_desc_flags.h:52: #define RS_FLAGS_ALLOC_PRIVILEGED          NVBIT(9)
```

## 判读：什么算通过

| # | 判据 | 不变性质 |
|---|---|---|
| ① | `src/` **远大于** `kernel-open/` | 体量 ≠ 核心；两者都仍是外壳 |
| ② | `resource_list.h` 存在，`RS_ENTRY` 数百条；前三条 Internal Class 均为 **`RmClientResource`** | class 表源码可读；**印证 primer §3.3 的 RsClient/RmClientResource 区分** |
| ③ | `g_*_nvoc.c` 上百个；条目含 `flags` / `methodId` / **`paramSize=sizeof(...)`** | control flags 可读；**paramSize 是表达式不是数字 → 必须编译 C probe** |
| ④ | `nvidia-uvm/` 含 **架构相关** 文件（`uvm_ampere_mmu.c`、`uvm_*_fault_buffer.c`） | **UVM 完全开源**，与 RM 不对称 |
| ⑤ | `kernel_gsp.c` 行数 **≠** primer 标注的 5691 | **版本漂移的直接证据** |
| ⑥ | 仓库内**无** `gsp_*.bin`；host `/lib/firmware/nvidia/<ver>/` **有** | 固件不在开源仓库，HOST ONLY |
| ⑦ | `RMCTRL_FLAGS_KERNEL_PRIVILEGED == 0` **且** `RS_FLAGS_NONE == 0` | **flags==0 是最特权，不是最宽松** |

### 三个最有说服力的数字

1. **`gsp_tu10x.bin` = 29 MiB** —— Turing 的闭源核心就这么大，**不在 ogkm 仓库里**。T4 是 TU104，用的正是它。这是"开源的是外壳"最具体的物证。
2. **`kernel_gsp.c` 6726 vs 5691 行** —— 连**外壳**都在两个 release 间漂了 1035 行。固件里的漂移看不到，只能实测。
3. **`RMCTRL_FLAGS_KERNEL_PRIVILEGED = 0x0`** —— 一个 `#define` 就能推翻直觉。写成 `flags==0 → 允许` 会放行全部最特权命令。

### 绝对值不是判据

155M / 9.3M / 121M / 212 / 188 / 208 / 6726 / 29M 都随 release 与克隆方式变化。
**不变的是七条性质**（上表右列）。

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| clone 失败 / tag 不存在 | 该驱动版本无对应 tag | `git ls-remote --tags ... \| grep <ver>` 探测；改用邻近 tag 并**标注版本差异** |
| ① 只打印一行 | GNU du 对嵌套参数去重 | 脚本已改为分开 `du`（本条曾实际踩到） |
| ② `RS_ENTRY` 数为 0 | 路径随 release 变化 | `find $OGKM -name resource_list.h` |
| ③ 找不到 `g_subdevice_nvoc.c` | 生成表命名变化 | `ls $OGKM/src/nvidia/generated/g_*_nvoc.c` |
| ④ `nvidia-uvm/` 不存在 | 该 release 未含 UVM | 记录；UVM 开源是 515+ 的事实 |
| ⑥ host 上找不到固件 | 路径不同 / 用闭源驱动 | `find /lib/firmware -name "gsp_*.bin"`；闭源驱动固件可能在别处 |
| ⑦ grep 不到 flags | 头文件路径变化 | `find $OGKM -name control.h -path "*rmapi*"` |

## 与其他讲次的衔接

- `RmClientResource` / `ROOT_CLASSES` → **S5**（client 是不是对象）
- `paramSize=sizeof(...)` 是表达式 → **S6**（为什么要编译 C probe、ABI 漂移）
- `methodId=0x20800102` 前缀 = class ID → **S6**
- `flags==0` 最特权 → **S15**（权限重放的致命陷阱）
- `kernel_gsp.c` / `rpc.c` 在 `vgpu/` 下 / `RPC_QUEUE_COUNT=1` → **S12**
- `gsp_tu10x.bin` HOST ONLY → **S12**（固件绝不进 guest）
- 行数漂移 6726 vs 5691 → **S16**（活表与 drift refusal）