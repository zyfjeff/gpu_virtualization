# S04 源码走读

> **本文件自包含**：关键代码与实测数据已内嵌。`文件:行` 是出处标注。
> **ogkm** = `NVIDIA/open-gpu-kernel-modules`。机制讲解见 [README.md](README.md)。

---

## 1. 因果：为什么"能"开源

**GSP = GPU System Processor**，**Turing 及之后**的 NVIDIA GPU 上都有。
从 **515 系列**驱动起，RM 的很大一部分逻辑从 CPU 内核模块搬到 GPU 上的 GSP 固件里（**GSP-RM**）。

好处：内核模块代码大幅减少；**同一份固件可在 Linux/Windows/不同内核版本复用**；更多逻辑闭源在固件里。

**因果顺序**：先有 GSP-RM（515+），后有 ogkm（2022）。
**开源之所以可能，正因为核心已经不在内核模块里了。**

**本机物证**：
```
/lib/firmware/nvidia/595.99.02/gsp_tu10x.bin    29 MiB   ← 闭源核心，不在 ogkm 仓库
ogkm/src/                                      121 MiB   ← 开源外壳
ogkm/kernel-open/                              9.3 MiB   ← Linux 胶水 + 完整 UVM
```

**29 MiB 闭源固件 vs 121 MiB 开源外壳 —— 体量不等于核心。**

---

## 2. ogkm 结构与提取器的数据源

**本机实测（ogkm @ tag 595.99.02，commit `e394a40`，浅克隆 155 MiB）**：

| 路径 | 实测 |
|---|---|
| `src/nvidia/src/kernel/rmapi/resource_list.h` | 118992 字节，**212 个 `RS_ENTRY`** |
| `src/nvidia/generated/g_*_nvoc.c` | **188 个**生成表 |
| `kernel-open/nvidia-uvm/` | **208 个文件**（含 `uvm_ampere_mmu.c`、`uvm_blackwell_fault_buffer.c`、`uvm_ats_faults.c`） |
| `src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c` | **6726 行**（580.126.20 为 5691 → **+1035**） |
| `src/nvidia/src/kernel/vgpu/rpc.c` | **11824 行**（580 为 11650 → **+174**） |

**`resource_list.h` 前 3 条**（本机实测）：
```c
RS_ENTRY(
    /* External Class         */ NV01_ROOT,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_NON_PRIV,
    /* Internal Class         */ RmClientResource,
RS_ENTRY(
    /* External Class         */ NV01_ROOT_CLIENT,
    /* Internal Class         */ RmClientResource,
```

**`g_subdevice_nvoc.c` 的一条导出方法**（ogkm `:1120-1133`，第 [65] 项）：
```c
/*pFunc=*/      (void (*)(void)) &subdeviceCtrlCmdGpuGetPids_IMPL,
/*flags=*/      0x8u,                       // ← RMCTRL_FLAGS_NON_PRIVILEGED
/*accessRight=*/0x0u,
/*methodId=*/   0x2080018du,
/*paramSize=*/  sizeof(NV2080_CTRL_GPU_GET_PIDS_PARAMS),
```

**读什么**：
- `methodId=0x2080018d` 前缀 `0x2080` = subdevice class（S3/S6）
- **`paramSize` 是 `sizeof(表达式)`，不是数字** → 必须让编译器算
- **这条正是 S15 实测被拒 12 次的 `GPU_GET_PIDS`**：RM 标它 `0x8`（非特权），但它答的是 host 进程列表

---

## 3. 生成器管线全表

**`gen/README.md`** 的生成器表（7 个脚本）：

| 脚本 | 读 | 写 | backend 用它做什么 |
|---|---|---|---|
| `nvabi_gen.py` | **gVisor 的 nvproxy** | `src/versions/` | escape 尺寸，每条转发 ioctl 的 ABI 检查 |
| `rmctrl_extract.py` | ogkm | `src/rmctrl/` **和 `../driver/rmctrl/`** | 参数里带指针的 RM control |
| `rmallow_extract.py` | ogkm | `src/rmallow/` | guest 可用的 control 与 class |
| `uvm_extract.py` | ogkm | `src/uvm/` | UVM 命令、尺寸、descriptor 字段 |
| `osdesc_extract.py` | ogkm | `src/osdesc/` | 按 CPU 地址命名内存的调用 |
| `vidmem_extract.py` | ogkm | `src/vidmem/` | 显存分配与报内存的数字，供 `--vram-limit-mib` |
| `nvgpu_gen.py` | ogkm | `../driver/gen/` | RM allocation sizes 与 V1→V2 rewrites，**给 guest 模块** |

**注意 `rmctrl_extract.py` 一次写两边** —— 这是刻意重复（guest 需在发请求前就知道要不要带 deep pointer 段）。
其余脚本只写 backend 侧。

**`gen/README.md` 原文**：

> "The tables are checked in, so they can be read without running anything, and every one can be regenerated from public sources."
>
> "The `*_extract.py` scripts compile a small C probe against the release's own headers and print what it reports. **Nothing is transcribed by hand.** Where a script has to classify something, a release that adds an unclassified entry **stops the script**, so a person reads it first."

---

## 4. 两套 NVOC 标志的确切位置

| | 标志 | 定义处（ogkm） | 数据所在 |
|---|---|---|---|
| **control 命令** | `RMCTRL_FLAGS_*` | `src/nvidia/inc/kernel/rmapi/control.h:170-208` | `src/nvidia/generated/g_*_nvoc.c`，每条一个 `/*flags=*/` |
| **class 分配** | `RS_FLAGS_ALLOC_*` | `src/nvidia/src/kernel/rmapi/resource_desc_flags.h:27-54` | `src/nvidia/src/kernel/rmapi/resource_list.h` 的 `RS_ENTRY(...)` |

**`gen/rmallow_extract.py:5-7`** 头注释：

> "Every exported control method carries a `flags` word in the NVOC-generated tables under `src/nvidia/generated/g_*_nvoc.c`, and every allocatable class carries one in `src/nvidia/src/kernel/rmapi/resource_list.h`."

提取器三个入口：`:52` `GEN = "src/nvidia/generated"`、`:117` glob `g_*_nvoc.c`、`:458` 读 `resource_list.h`。

**实测值**（本机 ogkm）：
```
control.h:175   RMCTRL_FLAGS_KERNEL_PRIVILEGED   0x000000000   ← 0
control.h:199   RMCTRL_FLAGS_PRIVILEGED          0x000000004
control.h:205   RMCTRL_FLAGS_NON_PRIVILEGED      0x000000008
control.h:224   RMCTRL_FLAGS_PRIVILEGED_IF_RS_ACCESS_DISABLED 0x000000020
control.h:236   RMCTRL_FLAGS_INTERNAL            0x000000080
resource_desc_flags.h:27  RS_FLAGS_NONE                 0      ← 0
resource_desc_flags.h:43  RS_FLAGS_INTERNAL_ONLY        NVBIT(7)
resource_desc_flags.h:50  RS_FLAGS_ALLOC_NON_PRIVILEGED NVBIT(8)
resource_desc_flags.h:52  RS_FLAGS_ALLOC_PRIVILEGED     NVBIT(9)
```

**`gen/rmallow_extract.py:29-31`**：

> "`RMCTRL_FLAGS_KERNEL_PRIVILEGED` and `RS_FLAGS_NONE` are **both 0**, so an entry with no bits set is **the most privileged thing in RM's table, not the least**."

**读什么**：判据必须测 **NON_PRIVILEGED 被置位**，而非 PRIVILEGED 没被置位。
写成 `flags == 0 → 允许` 会放行所有最特权命令。防护在 `rmallow_extract.py:104-110` 与 `gen/src/rmallow/mod.rs:26-29`。→ S15

---

## 5. 为什么 sizeof 必须编译 C probe

表里的 `paramSize` 写的是 `sizeof(NV2080_CTRL_GPU_GET_PIDS_PARAMS)` —— **一个表达式，不是数字**。

两条路：
- 手工追结构体定义、算对齐填充 → 易错，跨 release 会漂
- **让编译器算** → `gen/rmallow_extract.py` 头注释末段：

> "Sizes are not transcribed. The script writes a C probe that includes the release's own headers and prints `sizeof` for each parameter and allocation struct, and **compiles it with the host's cc**. Needs: python3, cc."

**guest fallback 表也用同法**：`gen/nvgpu_gen.py:215` 的 `resolve_param_sizes_via_compile`。

**推论：凡是"编译器才知道答案"的量，就该让编译器回答。** 这条纪律在 S6/S16 反复出现。

---

## 6. Fixtures：实测证据的边界

**`gen/README.md`** "Fixtures" 段：

> "`fixtures/*.tsv` holds ioctl parameter sizes captured on real hardware with `nvidia_sniffer`. `src/fixtures.rs` checks the tables against them. **A fixture is evidence only for the release and GPU architecture that produced it.** `580.178.04.tsv` came from a **Tesla T4**."

**读什么**：本机也是 T4 → **fixture 可比性最高**。但 fixture 不能跨 release/架构外推。

**为什么 RM 需要 fixture 而 UVM 不需要**：RM 核心行为在闭源固件里，源码读不到；UVM 完全开源，可精确提取。
**知识可得性不对称，不是提取器设计不一致。**

---

## 7. 加一个 release 要改什么

**`gen/README.md`** "Adding a release" 四步：

```sh
1. checkout ogkm at the release tag
2. 跑每个生成器，把新文件加进该表的 mod.rs
3. cargo test -p abi     # 表内部一致性 + 与相邻 release 对比 + fixtures
4. 在跑该 release 的 host 上跑 rig 的 probe set
```

**必须更新**：`gen/src/{versions,rmctrl,rmallow,uvm,osdesc}/vNEW.rs`（前 5 张缺了 backend **拒启动**）
+ `vidmem`（可降级）+ 顺带产出的 `driver/rmctrl/vNEW.h`（guest `.ko` 需重编）

**不用动**：`driver/gen/nvgpu_rmalloc_classes.h`（fallback，新 backend 必发 section 3，永远查不到它）、
`driver/virtio_gpu_nv.c`、`device/` 业务代码

**本机实测 `cargo test -p abi`**：**61 passed, 0 failed**。

---

## 8. 版本漂移的实证

| 项 | ogkm 580.126.20 | **本机 595.99.02** | 差 |
|---|---|---|---|
| `kernel_gsp.c` | 5691 行 | **6726 行** | +1035 |
| `rpc.c` | 11650 行 | **11824 行** | +174 |

**连外壳都在两个 release 间漂了 1035 行。** 固件里的漂移看不到，只能靠实测。→ S6/S16

---

## 走读产出

1. NVIDIA 为什么"能"开源内核模块？因果顺序是什么？
2. `src/` 比 `kernel-open/` 大 13 倍，为什么两者都仍是外壳？
3. 29 MiB 与 121 MiB 分别是什么？哪个是核心？
4. 为什么 RM 和 UVM 的提取策略不同？
5. `paramSize` 字段写的是什么？为什么必须编译 C probe？
6. `flags == 0` 在两套标志里各是什么？正确判据怎么写？
7. fixture 的证据边界是什么？为什么本机 T4 可比性最高？
8. 加一个新 release 要改哪些文件？哪些不用动？