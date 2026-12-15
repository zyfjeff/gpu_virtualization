# SYLLABUS — 16 讲问题链

> 每讲格式：**问题** → 第一性原理要点 → 代码锚点 → 实验 → **残留问题**（指向下一讲）
> 代码锚点相对 `/root/code/virtio-nvgpu`；**ogkm** = `NVIDIA/open-gpu-kernel-modules`。
> **讲义自包含**：所需知识已写进各讲，`文件:行` 是出处标注而非"去别处看"。
> **零 GPU 驱动背景**：S3 起术语密集，先读 [`reference/gpu-driver-primer.md`](reference/gpu-driver-primer.md)（10 分钟心智模型）。
> 状态：✅ 讲义与代码锚点完成（T1 实验已真跑验证；T2 实验待 guest kernel/rootfs 环境） · 🔧 进行中 · ⬜ 待做
>
> **T1 实验已真跑通过的讲次**：S1（ioctl 恒 537）、S2（ldd/LD_DEBUG/ICD/BAR）、S3（sniffer 解码 + status=0x56 实例）、S4（ogkm 解剖）、S5（对象树 + 20 class 名）、S6（ABI 漂移量化）、S9（带宽 6 GB/s，**单流不是瓶颈**）、S12（GSP 观测）、S14（裸机对照组全 PASS）
> **T2 实验已真跑**：CUDA **10/10**、osdesc **4/4**、draw **全 PASS（red=11858 blue=53678 other=0）**、UVM **6/7**（第 7 项真因为 backend 正确拒绝）、S15 allowlist 拒绝活体证据、S10 fence PASS。见 `SETUP.md`

---

## Part 0 — 问题的提出

### ✅ S1｜你会虚拟化网卡，那你会虚拟化 GPU 吗？
`sessions/s01-why-not-trap/`

- **第一性原理**：三约束推导 —— 帧数据 ~2 GB/s（不能拷贝）、命令缓冲由闭源 UMD 写且格式闭源（host 无法解析 → 纯模拟硬件堵死；kayfabe 不解析，另走控制面模拟一路）、转发 API 则跨界数 ∝ 工作量且 guest 无真实 GPU 指针（图形：Venus/virgl；计算：rCUDA 式 libcuda 拦截——公开 API 边界可行，但逐 API 竖井）。剩下唯一空间：UMD 留 guest，虚拟化 ioctl + mmap。**可检验预言：ioctl 次数与工作量 N 无关。**
- **代码**：`ARCHITECTURE.md:8-53`（813691 帧 / 59 帧一条消息）、`driver/README.md:13-22`（刻意不理解 RM）、`gen/src/ioctl.rs:5-66`、`driver/virtio_gpu_nv.c:366-401`（NVOS54=32B / NVOS64=48B）
- **实验 T1**：`labs/baremetal/s01-ioctl-count/` — **实测 ioctl 恒为 537（N=1,10,100,1000）**，B 组含 per-iteration memcpy 也是 537。解码出 RM_CONTROL 250 次 / RM_ALLOC 126 次占 70%，type=`0x46`=`'F'`，size 与结构体逐字节吻合
- **残留**：那 537 个 ioctl 构成的"内核 ABI"到底是什么？→ **S2**
- **延伸阅读**：[`reference/virt-routes.md`](reference/virt-routes.md) —— 路线全景（含 kayfabe 控制面模拟路线）+ CUDA API remoting 深潜（拦截点本机实测）；[`assets/s1-routes-map.md`](assets/s1-routes-map.md) —— 层次×路线总览图
- **拓展节（§5，第二遍深化）**：**从成本论证到知识论论证**。换轴到"解码 → 解析引用 → 重放"三步；机制根因是**网卡描述符自包含 vs GPU 命令流上下文相关**；反直觉事实 —— GPU 每次抢占都在保存/恢复引擎状态，所以热迁移难**在契约不在能力**（per-arch、随版本变、两端须同构）；与"不能照搬 virtio-net"**同一根因**，并解释 S16 的存在

---

## Part I — 下降到用户态

### ✅ S2｜应用调 `cudaMalloc` 时，到底发生了什么？
- **第一性原理**：应用不 syscall GPU，应用调库。闭源库必须过内核 —— 边界在哪？为什么边界只能是设备节点？
- **代码**：`driver/virtio_gpu_nv.c:588-595`（cdev 注册）、`:5649-5751`（probe 里建节点）；用户态库分层与设备节点表已写入讲义
- **实验 T1**：strace 真实 CUDA 程序，抓 open/ioctl/mmap 时序；对照 `/dev/nvidia*` 与 `/proc/driver/nvidia`
- **复用探针**：`rig-probe-cuda.sh`、`guest-probe-vulkan.sh`（T2）
- **拓展节（§5，第二遍深化）**：**`cudaMalloc` 到底做了什么**。device 指针是 **GPU VA**（同一数值 CPU 段错误、GPU 读写正常）；**UVA 统一数值编排而非翻译机制**，进程里那段不可访问保留区是 **arena 级占位**；属性查询查 **libcuda 自己的用户态区间表**（三条判据证伪"查 VMA"，20 万次查询零 ioctl）；`cudaMalloc` = **①GPU VA 分配 + ②物理显存 + ③建 GPU 页表**，**BAR1 映射不在其中**（100 次分配 `RM_MAP_MEMORY` 恒 33）；`cudaMallocAsync` 稳态下 **①②③ 全免**（2000 次分配释放 ioctl 633 恒定，~26× 快）。实验 `labs/baremetal/s02-userland-stack/deep/`（已真跑），字节级证据见 code-reading §8
- **残留**：这些 ioctl 的参数是什么结构？→ **S3**

### ✅ S3｜闭源 UMD 和开源 KMD 之间唯一的契约是什么？
- **第一性原理**：两边唯一共享的是 ioctl ABI。为什么它必须稳定？为什么"稳定"不等于"不变"？
- **代码**：`gen/src/ioctl.rs:5-16`（两套 escape 命名空间，前端 ≥200 / RM ≤0x5F，靠范围不撞）、`:24-66`、`driver/virtio_gpu_nv.c:366-401`
- **实验 T1**：手工解码一个真实 ioctl 参数块（用 S1 抓到的 trace）；验证 `_IOC_NR` / `_IOC_SIZE` / type 三字段
- **残留**：参数里为什么有指针、handle、fd？它们是什么？→ **S4**

---

## Part II — 开源驱动与 RM 对象模型

### ✅ S4｜开源驱动里到底开源了什么？
- **第一性原理**：`open-gpu-kernel-modules` 是外壳还是全部？NVOC 生成代码意味着什么？开源/闭源分界如何决定"哪些知识可从源码提取、哪些只能实测"？
- **代码**：`gen/rmallow_extract.py`（读 `resource_list.h` + `src/nvidia/generated/g_*_nvoc.c`）、`gen/README.md` 生成器表、`gen/uvm_extract.py`（UVM 完全开源 → 可精确提取）
- **实验 T1**：clone ogkm，定位 `resource_list.h`，数 `RS_ENTRY`；对比 RM 与 UVM 的开源程度
- **本机证据**：`NVRM version: NVIDIA UNIX **Open Kernel Module** ... 595.99.02`
- **残留**：这些对象怎么命名管理？→ **S5**；**长线残留**：RM 核心逻辑不在开源部分 → **S12 回收**

### ✅ S5｜RM 为什么是"对象管理器"而不是"设备驱动"？
- **第一性原理**：GPU 资源需要命名、继承、权限、生命周期 → 必然是对象树。四个 handle 字段（hRoot/hClient/hParent/hObject）各自解决什么？
- **代码**：`gen/src/rmallow/v595_71_05.rs:779+`（CLASS 表）、`driver/virtio_gpu_nv.c:2106`（rm_alloc）、ogkm `rs_server.c:728-731`（client 判据）
- **实验 T1**：观察对象树；写小程序调 `RM_ALLOC` 建 client（解释 S1 里"空程序 126 次 ALLOC"）
- **残留**：为什么 handle 是文件作用域的？→ **S7**

### ✅ S6｜class ID 为什么改不动？
- **第一性原理**：闭源 UMD 硬编码 class ID → 它是 ABI。命令号里编码 class ID（`NV2080_CTRL_CMD_*`）。`paramsSize == 0` 陷阱：UMD 不填 size，RM 按 class 自己知道。
- **代码**：`driver/gen/nvgpu_rmalloc_classes.h`（209 case，钉 595.58.03）、`nvgpu_host_alloc_param_size:2089`（两级 fallback）、`:2078-2088`（**NV_CHANNEL_GROUP 在 595→615 涨了 2 个 word** 的 war story）
- **实验 T1**：对比 595.71.05 与 595.104.02 的 sizeof 差异（**真实 ABI 漂移**）
- **残留**：显存怎么被 CPU 看到？→ **S9**；**长线残留**：驱动版本变了怎么办？→ **S16 回收**

---

## Part III — 三件不能原样过界的事

### ✅ S7｜指针、handle、fd —— 为什么它们过不了 VM 边界？
- **第一性原理**：**归属**。地址空间归属、fd 表归属、handle 归属 —— 三者都是"进程本地命名"，跨进程即失效。为什么 fd 比指针更危险（会静默指向 backend 的无关文件）？
- **代码**：`nvgpu_ioctl_translate_fd:2272`（含 **`guest_fd == -1` 必须原样转发**的 war story `:2306-2316`）、`nvgpu_handle_for_fd:1649`、`nvgpu_fd_translation_entry:328`
- **实验 T1**：观察带 fd 的 ioctl；**T2**：看 guest fd → handle 替换
- **残留**：那内存本身怎么共享？→ **S8**

### ✅ S8｜谁来 pin 页？为什么只能是 guest 内核？
- **第一性原理**：页表归属决定谁能 pin。**若原样转发地址，RM 会 pin 到 backend 自己的内存，且静默成功** —— 无 errno、无 Xid、无日志。
- **代码**：`nvgpu_registration_route:2537`（三条 route，VID_HEAP 是 union 必须先读 function）、`nvgpu_pin_region:2407`（`FOLL_LONGTERM`、short pin 整体失败）、`nvgpu_emit_page_runs:2468`（GPA 段合并、超限拒绝而非截断）、`device/src/guestmem.rs:133 stitch`（预留 + `MAP_FIXED` 别名）、`device/src/nvidia/osdesc.rs:3-7`（灾难描述）、`protocol/src/pageruns.rs:29`（`PAGE_RUNS = u32::MAX-1` sentinel）
- **实验 T2**：`rig-probe-osdesc.sh` + `osdescprobe.c` — 注册一块用户内存，观察 GPA runs 与 stitch 出的 host VA
- **残留**：帧数据也这么搬吗？→ **S9**

---

## Part IV — 数据面

### ✅ S9｜为什么帧不能拷贝？
- **第一性原理**：带宽（S1 约束 A 的兑现）。一次握手换永久共享。为什么 backend 只能返回**偏移**而非地址（总线决定 window 位置，backend 是独立进程从未被告知）？
- **代码**：`nvgpu_mmap:3012`（两条路：UVM aperture / device window）、`device/src/nvidia/window.rs:16`（四条路径）、`map_unrecorded:107`、`shm.rs:612 WindowPlacer`、`ZoneConfig::default_1gib`（**Tesla T4 实测 trace**：WC 峰值 184.6 MiB）、`nvgpu_gem_place_in_window:3543`
- **实验 T1**：测拷贝 vs 共享带宽差；**T2**：四条 mmap 路径 + `guest-probe-draw.sh`（**回归基准 red=11858 blue=53678 other=0**）
- **残留**：GPU 写完了，guest 怎么知道？→ **S10**

### ✅ S10｜中断在 host，guest 怎么等？
- **第一性原理**：中断归属。`.poll` 为 NULL 时 VFS 永远报就绪 → 100% CPU 空转（**war story**）。为什么"先自旋再睡"在控制队列有用、在 event 队列实测无收益？
- **代码**：`nvgpu_poll:1544`、`nvgpu_event_post/deliver:1479/1502`、`nvgpu_event_vq_cb:1517`、`nvgpu_fd.wq/pending:709`（war story `:695-708`）、`nvgpu_ctrl_spin:1339`、`rpc_spin_us=10` vs `poll_spin_us=0`（`:460-486` 实测数据）
- **实验 T2**：测 poll 唤醒延迟（~0.02 ms）；对比 `poll_spin_us` 开/关
- **残留**：命令到底怎么提交给 GPU？→ **S11**

---

## Part V — 命令提交、GSP、UVM

### ✅ S11｜命令怎么到 GPU？—— 写内存 + 敲门铃
- **第一性原理**：GPU 是协处理器，不"接收调用"。三块内存 + 一个寄存器。为什么 doorbell 在 Volta 前后分家？Turing 属哪边？
- **代码**：ogkm `nvidia-push.c:203-218`（FillGpEntry）、`:474-521`（DoorbellKickoff）、`:1101-1141`（HAL 分支）、`clc361.h:27-33`（doorbell 偏移）、`clc36f.h:48-64`（USERD）、`dev_ram.h:39-52`（硬件位域）。**七步字节级走查已完整写入讲义**
- **实验 T1**：观察 channel 创建；读 GPFIFO entry
- **残留**：谁在管这些对象？RM 的逻辑在哪跑？→ **S12（回收 S4 长线残留）**

### ✅ S12｜RM 的逻辑在哪跑？—— GSP-RM
- **第一性原理**：为什么把 RM 搬到 GPU 上的 RISC-V？CPU-RM ↔ GSP 的 RPC 边界。哪些调用被转发？固件 `gsp_*.bin` 与 WPR 为什么 **HOST ONLY 绝不进 guest**？
- **代码**：ogkm `kernel_gsp.c`、`vgpu/rpc.c`、`message_queue.h:31-32`、`nv.c:27`（固件路径）、`gsp_fw_wpr_meta.h`、`nv-firmware-registry.h:55-63`、`rmapi_deprecated_control.c:133-136`；`device/src/userspace.rs:869-872`（HOST ONLY）
- **实验 T1**：`nvidia-smi -q` 读 GSP Firmware Version；观测 RPC；**本机 Turing T4 上 GSP 活跃**（打破误解）
- **残留**：UVM 也在 GSP 上吗？→ **S13**

### ✅ S13｜UVM 为什么是独立世界？
- **第一性原理**：按需分页 vs 一次性映射。UVM **完全开源**（与 RM 相反）→ 命令表可精确提取。缺页两条来路：硬件中断 / GSP RPC。
- **代码**：ogkm `kernel-open/nvidia-uvm/`（208 文件）、`uvm_processors.h:283-285`、`uvm_va_block.h:48-62`、`uvm_global.c:48-68`、`nv_uvm_interface.c:1194`；`gen/src/uvm/`、`nvgpu_uvm_ioctl:2902`、**两个编码陷阱**：`_IOC_SIZE` 全是 `0x3000`（上界非真值）、`_IOC_NR` 撞号（`UVM_INITIALIZE 0x30000001` vs `UVM_RESERVE_VA 1`）、`gen/src/uvm/mod.rs:89-134`（`InitFlags` 版本漂移：535 mask=0x3 无 pageable bit，615 两个名字同一 bit）
- **实验 T1**：`cudaMallocManaged` 缺页观测；**T2**：`rig-probe-uvm.sh`（7/7）+ `uvmprobe.c`
- **残留**：为什么本项目不支持 managed memory？→ **S14**

---

## Part VI — 收束：失败、边界、演化

### ✅ S14｜一个第一性原理的失败：为什么 `cudaMallocManaged` 不能用？
- **第一性原理**：`VM_PFNMAP` + `remap_pfn_range` + `vm_ops` **无 `.fault`** = 页表一次性。GPU 迁移页后 guest 无法按需取回，且**静默返回陈旧数据**（无 errno / 无 Xid / 无日志）。为什么"只在 CPU 填 managed 内存"的 sample 能过、"读 GPU 写过的 managed 内存"的算错？
- **代码**：`nvgpu_vm_ops:3008`（只有 `.close`）、`ARCHITECTURE.md:111-118`、`docs/managed-memory-coherence.md`（含 **§0.11 那个"造了、测了、不工作"的背景修复**）
- **实验 T1/T2**：复现 stale read（`systemWideAtomics` / `UnifiedMemoryPerf`）；对照显式 `cudaMemcpy` 读回则正确
- **残留**：那安全边界到底在哪？→ **S15**

### ✅ S15｜这不是硬件隔离 —— 信任边界与权限重放
- **第一性原理**：没有 IOMMU，GPU MMU 是唯一隔离 → host NVIDIA 驱动在信任基里。backend 以服务账号跑，RM 会答应 guest 自己 uid 会被拒的请求 → **backend 必须自己重放 RM 的权限规则**。
- **代码**：ogkm `escape.c:304`、`nv-linux.h:536`（`capable(CAP_SYS_ADMIN)`）、`control.c:677`、`alloc_free.c:612`；`device/src/posture.rs`、`sandbox.rs`（seccomp + Landlock）、`gen/rmallow_extract.py`（**`flags == 0` 是最特权**：`RMCTRL_FLAGS_KERNEL_PRIVILEGED` 与 `RS_FLAGS_NONE` 都是 0）、`gen/src/rmallow/mod.rs:166-208`（8 条手写 DENY）
- **实验 T2**：`rig-probe-caps.sh`（能力门）+ `rig-probe-vramlimit.sh`（配额）；guest 是 root 也调不动特权命令
- **横向参照**：[`reference/isolation-comparison.md`](reference/isolation-comparison.md) —— virtio-nvgpu / gVisor nvproxy / HAMi 三方对比（威胁模型不同 → 排序≠优劣；沙箱独立重合；强制点决定精度与可绕过性；**per-VM 自律非全局配额**是最弱一环；三方都无真调度器；host→guest 是 VM 方案独有的可追求目标）。上游 §7/§8 的精简重写，保留其诚实边界
- **残留**：ABI 会演化，这套表怎么跟？→ **S16（回收 S6 长线残留）**

### ✅ S16｜ABI 会变，怎么办？—— 活表与 drift refusal
- **第一性原理**：编译时无法知道运行时版本。**为什么 rmctrl 用静态表而 alloc_sizes 用活表** —— 降级模式是"拒绝"（安全）还是"静默拷错字节"（危险）。
- **代码**：`gen/src/*/mod.rs select(v)`、`device/src/nvidia/mod.rs:534-571`（缺表则**拒绝启动**；`exact=false` 收紧）、`nvgpu_fetch_sys_files:4959`（五个 section、magic-guarded vs positional）、`driver/rmctrl/v*.h`（同一脚本写两边）
- **实验 T1**：**本机 595.99.02 无精确表** → 观测 drift refusal；跑提取器生成新表（若 ogkm 有 tag）；**T2**：观测 GET_SYS_FILES 五节
- **收束**：回到 S1 的问题，给出完整回答

---

## 长线残留回收表

| 埋于 | 残留 | 回收于 |
|---|---|---|
| S4 | RM 核心逻辑不在开源部分，那在哪跑？ | **S12** |
| S6 | 驱动版本变了怎么办？ | **S16** |

## 实验 ↔ 讲次总表

| 讲 | T1（裸机） | T2（VM，复用 rig 探针） |
|---|---|---|
| S1 | ✅ `s01-ioctl-count`（ioctl 恒定 537） | `rig-probe-rmbench.sh` 对照 |
| S2 | strace open/ioctl/mmap 时序 | `rig-probe-cuda.sh`、`guest-probe-vulkan.sh` |
| S3 | 手工解码 ioctl 参数块 | — |
| S4 | clone ogkm，数 RS_ENTRY | — |
| S5 | 小程序建 client | — |
| S6 | 对比两版本 sizeof | — |
| S7 | 观察带 fd 的 ioctl | fd→handle 替换观测 |
| S8 | — | `rig-probe-osdesc.sh` + `osdescprobe.c` |
| S9 | 拷贝 vs 共享带宽 | `guest-probe-draw.sh`（red=11858 blue=53678） |
| S10 | — | poll 唤醒延迟、`poll_spin_us` 对比 |
| S11 | 观察 channel / GPFIFO | — |
| S12 | `nvidia-smi -q` GSP 版本 | — |
| S13 | `cudaMallocManaged` 缺页 | `rig-probe-uvm.sh`（7/7） |
| S14 | 复现 stale read | 同 T1，VM 内对照 |
| S15 | — | `rig-probe-caps.sh`、`rig-probe-vramlimit.sh` |
| S16 | 观测 drift refusal、生成新表 | GET_SYS_FILES 五节 |