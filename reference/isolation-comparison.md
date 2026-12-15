# 三方隔离对比 —— virtio-nvgpu / gVisor nvproxy / HAMi

> **本文件是 S15 的横向参照，不是阅读入口。**
> S15 讲 virtio-nvgpu 自己的四层防护；本文件回答"**这套防护在同类方案里处于什么位置**"。
>
> **来源与署名**：本文是上游 `virtio-nvgpu/docs/gpu-sharing-design-comparison.md`（2766 行）
> **§7 安全性与多租性 / §8 资源限制与切分** 两节的**精简重写**，非逐字复制。
> 原文作者对三方做了逐行核查，本文保留其结论与**诚实边界**，并按本课程纪律重新组织。
> 上游快照：分支 `fix/guest-multi-gpu-and-rm-export`，HEAD `c9d35fb`（2026-10-16 复核）。
>
> **核实分级**：
> - **【本机复核】** = 本课程在 `/root/code/virtio-nvgpu` 上独立核对过
> - **【上游已核实】** = 上游作者读过代码并确认，本文转述，未独立复核
> - **【文档自述】** = 项目自己的文档这么说
> - **【推断】/【未核实】** = 明确标出，不当事实用
>
> 外部项目（gVisor / HAMi / NVIDIA）基于各自公开文档，链接见 §14。

---

## 1. 先分清：三方防的不是同一种敌人

**对比安全性之前必须先明确威胁模型。** 否则"谁更强"这个问题没有意义。

| | virtio-nvgpu | gVisor nvproxy | HAMi |
|---|---|---|---|
| **假定的攻击者** | 恶意 **guest**（含其内核） | 恶意**沙箱内应用** | **没有对抗性攻击者** |
| **防御者** | host 上的 backend 进程 | sentry | 无（`libvgpu.so` 在应用自己进程里） |
| **边界** | virtio + VM | sentry 进程 | 容器 |
| **host 内核** | 在 TCB 内 | 在 TCB 内 | 在 TCB 内 |
| **host NVIDIA 驱动** | 在 TCB 内 | 在 TCB 内 | 在 TCB 内 |
| **host/backend 自身是攻击者？** | **明确不防御** | 不防御 | 概念上不存在 |

**HAMi 对自己的定位异常坦率**【文档自述，官方 FAQ】：

- 内存隔离：**"Soft (CUDA API level)"**（对比 MIG 的 "Hard"）
- 算力隔离：**"Soft (throttle inside libvgpu.so)"**
- 多租户噪声隔离：**"Best-effort"**（对比 MIG 的 "Strong"）
- 隔离**可被绕过**：应用 "bypass the CUDA library (Docker-in-Docker, direct driver API)"

**这不是缺陷陈述，是定位陈述。** HAMi 解决的是"多个**互相信任**的工作负载如何公平高效共享一张卡"，不是"如何防止恶意租户"。**用对抗性安全标准衡量它是范畴错误。**

> **本节是全文的钥匙**：后面所有"谁强谁弱"的表格，都必须先回到这一行。

---

## 2. 攻击面：谁在解析不可信输入

| | virtio-nvgpu | gVisor nvproxy | HAMi |
|---|---|---|---|
| **解析不可信输入的组件** | ① host backend（解析 guest 字节）② guest 内核模块（解析 host 字节） | sentry（解析应用字节） | `libvgpu.so`（**与被限制者同址**） |
| **实现语言** | ① Rust ② **C，单文件约 6000 行** | Go（纯 Go，无 CGo） | C |
| **输入通道** | 2 条 virtqueue + 2 个 shm region + config space | VFS 文件操作 | 环境变量 + 被 hook 的函数参数 |

**HAMi 的攻击面在结构上无法收敛**：`libvgpu.so` 经 `LD_PRELOAD` 注入应用进程，与被限制的代码**共享地址空间、共享 uid、共享全部权限**。应用可以 `dlopen` 真 `libcuda.so.1`、可以 `unsetenv`、可以静态链接、可以直接对 `/dev/nvidiactl` 发 ioctl。官方 FAQ 自己承认。

**virtio-nvgpu 的 guest→host 校验**【上游已核实，逐条读过】，最关键的一条：

> **guest 物理地址**：页对齐、非零、`checked_add` 防回绕、总和 ≤ 256 MiB，且
> `GuestMemoryMmap::find_region` **只在本 VM 已注册的区间内查找**，跨区间尾即拒。
> → **guest 无法通过 page-run 路径指名 host 内存或别的 VM 的内存。**（`device/src/guestmem.rs`）

其余检查点：`MsgType::from_u32` 穷举 + `_ => None`；设备路径只来自固定集合（无注入）；ioctl 三段长度 `want <= body.len()`；segments `count <= 8`；page runs `count ∈ 1..=1024`。

**一处脆弱但未证实可利用**【推断】：ioctl 三段长度是 `u32` 相加，release 下会回绕，无 `checked_add`。上游顺着回绕路径追了几处，**看起来落到 EINVAL/拒绝而非越界**，但该路径无测试覆盖。

---

## 3. 沙箱：一次独立的重合

两个项目在互不知情的情况下**收敛到几乎相同的 syscall 限制集**。

| 限制 | virtio-nvgpu | gVisor |
|---|---|---|
| 禁止打开新文件 | **Landlock** 限定路径集合 | sentry seccomp 不含 `open`；文件由 **gofer** 代持 fd |
| 禁止创建新 socket | seccomp **参数检查**限定 `AF_UNIX` | sentry seccomp 不含 socket 创建 |
| 禁止执行新程序 | seccomp 无 `execve`/`execveat` | 同 |
| 文件访问如何达成 | backend **自己持有** GPU 节点 fd（Landlock 授权） | **架构上分离**：gofer 独立进程，经 socket 递 fd |

**virtio-nvgpu 三层**【上游已核实，S15 §4 已展开】：
- **posture**：拒绝 euid 0 / CAP_SYS_ADMIN，清空 ambient 与全部 capability，设 `no_new_privs`。**bounding set 保留未动**（代码自己承认）
- **seccomp**：带参数检查 —— `mmap`/`mprotect` 拒 `PROT_EXEC`、`clone` 要求 `CLONE_THREAD`、`clone3` 直接 ENOSYS、socket family 限 `AF_UNIX`；约 100 条白名单，默认 `EPERM`。**测试断言了缺失项**（ptrace / process_vm_readv / bpf / userfaultfd / io_uring / execve / fork…）
- **Landlock**：GPU 节点给读/写/ioctl；`/proc/driver/nvidia` 与 sysfs 只读；ABI≥4 拒 TCP bind/connect

**结构差异值得停一下**：gVisor 把"能打开文件"这件事**从 sentry 里拿走了**（能力分离）；virtio-nvgpu 的 backend **自己持有** host 的 `/dev/nvidia*` fd，靠 Landlock 限制它还能打开什么（同进程内的强制访问控制）。

### 一个被攻陷的 backend 手里有什么

【上游已核实】host 的 `/dev/nvidia*` fd（等于以 backend 身份拥有整个 NVIDIA 非特权 ioctl 面）、vhost-user socket 及 **backend request channel**（可要求 VMM 把任意 fd 映射到 window 任意偏移）、每个 guest fd 的 epoll dup、guest RAM region 的 fd、window 的 memfd，以及**整个 guest RAM 的读写映射**。

> **【推断】一个被攻陷的 backend 完全拥有它所服务的那个 guest。**
> seccomp 与 Landlock 限制的是它向**其他**方向移动（不能 exec、不能联网、不能碰文件系统别处），
> **不是限制它对自己的 guest 作恶。**

**HAMi 没有对应层** —— 隔离由容器运行时（runc + NVIDIA Container Toolkit）提供，HAMi 不增不减。注意这条链上的历史漏洞：**CVE-2025-23266**（NVIDIA Container Toolkit）允许绕过隔离取得 host root。

---

## 4. 多租性：租户单位与共享面

| | virtio-nvgpu | gVisor nvproxy | HAMi |
|---|---|---|---|
| **租户单位** | VM | 沙箱 | Pod |
| **每租户 host 侧实体** | 一个 backend 进程 + 一个 socket + 一组自己的 `/dev/nvidia*` fd | 一个 sentry 进程 | **无** |
| **租户内进程间隔离** | **无** | **无** | **无**（配额是 Pod 级） |
| **计划中的改进** | `isolate/`：每 guest **进程**一个沙箱 helper。**只有 README，无代码** | 未公布 | 未公布 |

**一个容易搞错的点**【上游已核实】：**不是一个 backend 一个 `hClient`**。每次 guest `Open` 都让 backend 重新 `open()` 一个 `/dev/nvidia*` 存进 `HandleTable`；RM client 由 guest 的 `RM_ALLOC` 在这些 fd 上创建。**一个跑多进程的 VM 会有多个 client，全在同一个 backend 进程里。**

代码把隔离单位说得很明确（`device/src/nvidia/uvm.rs`）：

> "clients resolve per process, this process serves one guest, and every client in it is that guest's"

→ **host 上的每 VM 分离，精确地等于每 backend 的 fd 集合分离**：两个 VM 不共享 fd、不共享进程、不共享 client 命名空间。

---

## 5. 显存隔离：强制点决定一切

| | virtio-nvgpu | HAMi |
|---|---|---|
| **强制点** | **RM 层（内核 ABI）** | **`libcuda` 层（用户态）** |
| **覆盖路径** | 两条都拦：`RM_ALLOC` of `NV01_MEMORY_LOCAL_USER` + `VID_HEAP_CONTROL` | 只覆盖走 hook 的 |
| **可绕过性** | **低**（guest 无法绕过内核 ABI） | **高**（静态链接 / 直接 ioctl / 非 CUDA 负载 / DinD） |
| **超额行为** | 参数块写 `NV_ERR_NO_MEMORY`，**ioctl 本身返回成功** | `CUDA_ERROR_OUT_OF_MEMORY` |
| **精度** | 近似：漏算 channel/context buffer 约 **34 MiB/guest**；NVOS32 FREE 不扣减；准入按请求尺寸、计费按 RM 向上取整答复 | 近似：驱动内部分配不计 |
| **失败模式** | **fail-closed**：设了 limit 但无精确 vidmem 表 → **拒绝启动** | **fail-open**：hook 失效则限制静默不生效 |

### 同一招，两个层次

virtio-nvgpu 的 `clamp_fb_info`（改写 FB index 让 guest 看到 limit 而非物理显存）与 HAMi 的 "returns the `nvidia.com/gpumem` limit instead of physical VRAM" 是**完全相同的思路** —— 骗应用看到的总量，让应用自己的分配逻辑自然收敛到配额内。

**差别只在层次**：一个改 RM 的 `FB_GET_INFO_V2` 返回列表，一个改 `cuDeviceTotalMem` 返回值。

> **上表"精度"与"可绕过性"两行的全部差异，都由这一个层次差决定。**

而且 **层次越低，要维护的一致性面越宽**：virtio-nvgpu 必须改写**三处**才能让三个报告路径一致（FB index、NVOS32 INFO、CUDA 走的分配路径），HAMi 只需改**一处**。这正是 rig probe 要同时断言 **nvidia-smi / Vulkan heap / CUDA** 三者都报 N 的原因（S15 §8.3）。

**fail-closed vs fail-open 不是优劣判断，是层级的必然**：内核 ABI 层的限制"要么能做要么不能做"可在**启动时**判定；用户态 hook 的失效是**运行时、逐进程**发生的，无法集中判定。

> 与 S16 的同一条纪律：**降级模式必须安全**。拒绝启动是安全的，静默不生效是危险的。

---

## 6. 全局约束的缺失 —— 最弱的一环

**【本机复核】** `device/src/vram.rs:1-8` 自己写明了后果：

> "Every RM call a guest makes is the backend's on the host, so RM sees one process per guest with **the whole card to allocate from**. Nothing between the guest and the card bounds what it may take, and video memory cannot be reclaimed from a guest that holds it: **one guest can leave every other on the card, and the host's own desktop, with nothing.**"

即：

> **`--vram-limit-mib` 是每 VM 的自律，不是全局配额。**
> **N 个 VM 的 limit 之和可以超过卡的容量，而没有任何东西检测这一点。**

**超卖能力的缺失是编排场景下的实质短板**【上游已核实】：HAMi 的 `deviceMemoryScaling` 让集群层面可记账超卖（如 1.5 倍），配合调度器实现统计复用 —— 这是 GPU 共享方案在生产里的核心价值之一。virtio-nvgpu 不仅**没有**超卖，连"不超卖"都保证不了。

要在 virtio-nvgpu 上做等价资源治理，必须由**外部编排层**自己维护全局账本。config space offset **4016** 的 `vram_limit_mib` 字段正是为此留的接口（S16 §3.1：guest 驱动从不读它，**只给 VMM 读**），但**实际比对的 VMM 代码不在本仓库**【未核实】。

**反过来**：virtio-nvgpu 的限制**不可绕过**，HAMi 的可以。所以适用前提不同 —— 前者适合"租户可能不守规矩但边界是硬的"，后者适合"租户守规矩、需要调度弹性与统计复用"。

---

## 7. 算力仲裁：没有任何一方有真正的调度器

| | 仲裁者 | 配额/权重/优先级/抢占 |
|---|---|---|
| virtio-nvgpu | **host RM 的 channel/TSG 时间片**（项目不实现也不控制） | **无任何 knob**【本机复核：`device/src`+`protocol/src` grep `timeslice\|priority\|preempt\|weight\|quota` 零命中】 |
| gVisor nvproxy | 同上 | 无 |
| HAMi | `libvgpu.so` 内 **token bucket + sleep + 利用率监视线程** | 有 `CUDA_DEVICE_SM_LIMIT` 百分比，但 **soft**，且可 `disablecorelimit` 关掉 |
| MIG（参照） | 硬件 | 硬件级 SM 切分 |

**一处必须说明的数据局限**【上游已核实的局限】：`BENCHMARKS.md` 实测 1/2/4 个相同负载的 guest，总吞吐不变、均分到小数点后四位。**但这个数据无法区分"按时间公平"还是"按 channel 数公平"** —— 基准里所有 guest 跑同一个 probe、同样的 channel 结构。

> **一个创建更多 channel/TSG 的 VM 能否拿到成比例的 GPU 时间，代码和文档都没有回答**【未核实】。

**噪声邻居**：没有任何机制阻止一个 VM 用 channel 打满 GPU。唯一遏制是 VRAM 准入（per-VM 自律）与 NVENC 会话上限（那是驱动的限制，不是本项目的）。

**HAMi 是三者中唯一提供算力配额的**，但强制点在用户态：token bucket 耗尽就让提交线程 sleep → 精度受采样窗口影响、引入延迟抖动、**对不走 `libcuda` 的负载完全无效**。

---

## 8. 信息泄露面

### 已关闭的

**8 条手写 DENY**（`gen/src/rmallow/mod.rs`），在查表**之前**执行。

**【本机复核】** 其注释说明了为什么必须手写：

> "RM marks all of these non-privileged, and for RM's own purposes that is right: on a normal machine they tell a local user about **the machine they are already on**. Here the machine is the host, and the caller is a guest, so **the same answers are a different thing entirely**."
>
> "Verified present and non-privileged in all five release tables, which is why this list is checked **before** the table and not after it."

上游验证了这层覆盖是**必要的**：`NV2080_CTRL_CMD_GPU_GET_PIDS`（`0x2080018d`）**确实在生成的白名单里** —— RM 认为它非特权，生成器忠实收录，**只有手写 DENY 拦得住**。（S15 §8.1 有本机活体证据。）

### 确定未关闭的【上游已核实】

| 泄露内容 | 机制 |
|---|---|
| **整棵 `/proc/driver/nvidia`** | 递归走 depth ≤ 4，每个 ≤64 KiB 常规文件**内容原样送出**，无过滤，guest 重新发布。含 NVRM 版本与构建串、registry/params、每卡 `information` |
| **每卡完整 4096 字节 PCI config space** | `GET_SYS_FILES` 送原文。含 device/subsystem ID、**BAR 的 host 物理地址**、MSI/MSI-X 配置、全部 PCIe 扩展能力（如 Device Serial Number） |
| **host 的 PCI 地址原文** | config space 的 `pci_addr[16]`，同时是 proc 树目录名 —— **包括该租户没在用的那些 GPU 的地址** |
| **host 驱动版本** | config space `driver_version[32]` + `/proc/driver/nvidia/version` |
| **GPU UUID / Video BIOS version** | 经 `/proc/.../information` 原文【字段清单属通识，未在仓库核实】 |

**PCI config space 那条是功能必需而非疏忽**（`driver/virtio_gpu_nv.c`）：

> "PCIe puts the extended capabilities above 256, and NVIDIA's userspace reads them: **with a 256-byte window `nvidia-smi` reports the PCIe link width as an error** while every neighbouring field is right… The host sends all 4096 bytes."

### 一个跨租户可观测信号【推断，基于已核实的"只向下夹"逻辑】

`clamp_fb_info` **只在 `data > cap` 时才写**（只向下夹），Free 的 cap 是 `limit − 本 VM in_use`。后果：

> 当其他租户（或 host 进程）把整卡**真实**空闲显存压到本 VM 的 cap 以下时，RM 报出的真实（更低）数字会**原样透传**。
> → **guest 报告的 free memory 在 cap 以下会反映其他租户的用量。**

### 一处必须保留的诚实边界

上游明确说明：**遥测面的具体范围无法从仓库内部确定**。判定规则是纯机械的（在生成表里 + 尺寸精确匹配 + 不在 DENY 里 → 转发），所以**每条遥测命令的命运由 NVIDIA 的 NVOC flags 决定，不由本项目策略决定**。生成表只有 hex 和尺寸、**没有名字**，要映射回命令名需要 ogkm 的 `ctrl2080*.h`。

- **不能断言**"温度/功耗/利用率被拒绝"，**也不能断言**"全部透传"
- **已确定**：功耗读数在 guest 里**确实能出来**（`device/src/virtio.rs` 的注释记录，漏掉 `RM_MAP_MEMORY` 的 fd 翻译曾"cost the power readings"）
- **时间侧信道**：代码与文档**零处理**。租户活动原理上可见（共享一张卡），无量化也无缓解

**gVisor**：白名单是"只实现已显式支持的命令"，所以**暴露面 = 实现面**，比"RM 说非特权就放行"更保守但功能面更窄；且**不透传 `/proc/driver/nvidia` 整树**，这一项泄露面明显更小。

**HAMi**：容器内 `nvidia-smi` 看到**整卡真实状态**（温度/功耗/利用率/UUID/显存总量）。唯一屏蔽来自容器运行时的 PID namespace。**信息隔离完全依赖容器既有机制，HAMi 不增加任何东西。**

---

## 9. 故障隔离与拒绝服务

**跨 VM 的故障隔离是结构性的**【上游已核实】：独立进程、独立 socket、独立 fd 集合，仓库里没有任何 backend 间共享状态。一个 backend 崩溃不影响其他 VM。

**清理依赖 fd close**：正常路径 `teardown()` + `Drop` 兜底。**backend 被 SIGKILL 时没有代码执行** —— 依赖内核关 fd 后 RM 的 release 路径。此时若发生 VRAM/channel 泄漏，那是 RM 的行为，不在本仓库控制内【设计假设，未验证 RM 实际行为】。

**超时是不对称的**【上游已核实】：
- guest 侧 `wait_for_completion_killable_timeout(..., 10 * HZ)`，超时置 `abandoned` 并返回 `-ETIMEDOUT`
- **协议里没有取消消息** —— backend 永远不知道请求被放弃，会把 ioctl 做完并写进那个仍归它所有的缓冲区
- **backend 侧没有任何超时**

**GPU reset / XID 错误处理：完全不存在**【上游已核实：grep 零命中】。所以"一个 VM 能否触发 GPU reset 打死其他 VM"这个问题，本仓库**既不回答也不防护** —— `SECURITY.md` 把这个风险整体放在信任边界内。

**已核实的 guest→host DoS 向量**：

| 向量 | 细节 |
|---|---|
| **请求缓冲区无上限** | `req.resize(at + desc.len(), 0)`，`desc.len()` 是 **guest 选择的 u32**，无最大值检查 → 单描述符可要求约 **4 GiB** 分配。**响应侧反而有上限**（64 KiB） |
| **以 guest 值为键的 map 无界增长** | `rm_controls`/`rm_classes`/`ioctls_by_ns`/`allow_refused` 键是任意 guest u32 或格式化字符串 → 循环变换 cmd/class 号即可撑大 |
| **每 fd 每 1 ms 的 epoll sweep** | guest 多开 fd 就能抬高 host CPU，O(fds) |
| **注册映射数量无界** | 每条可预留至 256 MiB，数量无界直到 RM 拒绝 |
| **无任何速率限制** | 全仓库 grep 零命中 |

**window/aperture 耗尽是自伤的**（per-VM）。**跨 VM 的影响途径是物理 GPU 本身**。

**一条被核查否定的怀疑**：上游曾怀疑 guest 可投递过小的可写描述符触发 `write_struct` 的 assert 而 panic。**逐点核查全部 11 个调用点后此路不通** —— 每处都有前置长度守卫。**怀疑要核到底，不能停在"看起来可能"。**

---

## 10. host→guest：一个被明确排除的威胁

只适用于 virtio-nvgpu —— 三者中唯一有"host 侧组件向 guest 内核输送数据"这条路径的。

**【本机复核】** `driver/virtio_gpu_nv.c:5260-5264`，一处边界检查旁边：

```c
/* A descriptor the record places outside the block it belongs to
 * would have this module patch past the end of its own buffer. The
 * backend is not the thing being defended against here; a wrong
 * answer from anywhere is. */
```

即：guest 侧确实有边界检查，但目的是**防止错误答案导致的越界**，**不是防止恶意 host**。

上游据此核实了几条恶意 backend 可对 guest 内核做的事（`nested_len` 未夹取即用作偏移、`window_off + size` 的 u64 回绕、proc 路径无 `..` 消毒、响应缓冲区未清零）【上游已核实】。**这些在本项目自己的威胁模型里不算漏洞。**

**同时 guest 侧确实做了大量正确校验**【上游已核实】：config 字符串强制 NUL、`num_gpus` 校验 `1..=248`、只读 `min(num_gpus, 8)` 个 slot、`num_fd_translations` 夹到 16、文件流逐记录边界检查、三段 magic 守护 + `fd_at + 4 <= params_size`。

### 三方对照这个方向

| | host→guest/沙箱 方向 |
|---|---|
| virtio-nvgpu | **存在**，且明确声明不防御 |
| gVisor nvproxy | sentry 就是"host 侧"，应用与 sentry 之间没有第二个内核 |
| HAMi | **不存在这个方向** —— 容器与 host 共享内核，host 就是权威 |

> **这是 VM 方案与容器方案的一个真实结构差异**：
> 只有 virtio-nvgpu 在架构上**存在**"host 不可信"这个可以追求的目标（guest 有自己的内核，理论上可以校验 host 给的一切）。
> **它选择不去追求，是一个明确的取舍 —— 而 HAMi 连这个选项都没有。**

---

## 11. 隔离强度总表

### 先立一把尺子：NVIDIA 自家的切分方案【文档自述】

| 方案 | 显存隔离 | 算力隔离 | 带宽/L2 | 故障隔离 | 硬件要求 | 许可 |
|---|---|---|---|---|---|---|
| **CUDA time-slicing** | ❌ | ❌（时间片） | ❌ | ❌ | 任意 | 免费 |
| **MPS** | ❌ | 部分（可设 SM%） | ❌ | ❌ | 任意 | 免费 |
| **MIG** | ✅ **硬件** | ✅ **硬件** | ✅ **硬件** | ✅ **硬件** | Ampere+ | 需 NVAIE |
| **vGPU（time-sliced）** | ✅ framebuffer 强制 | ❌（时间片） | ❌ | 部分 | 数据中心卡 | **需许可** |
| **vGPU（MIG-backed）** | ✅ 硬件 | ✅ 硬件 | ✅ 硬件 | ✅ 硬件 | Ampere+ 数据中心卡 | **需许可** |

NVIDIA 官方定性：time-slicing **"no memory or fault-isolation between replicas"**；MIG **"Genuine hardware isolation"**；**"Only MIG provides hardware isolation in all three dimensions"**。

**用这把尺子量三方**：

| | 显存 | 算力 | 带宽/L2 | 故障 | 相当于 |
|---|---|---|---|---|---|
| virtio-nvgpu | 软限制（内核 ABI 强制，per-VM，近似） | **无** | **无** | **无** | ≈ time-slicing + 显存上限 |
| gVisor nvproxy | **无** | **无** | **无** | **无** | ≈ time-slicing |
| HAMi | 软限制（用户态，per-container，可绕过）+ **超卖** | 软限制（token bucket，可关） | **无** | **无** | ≈ time-slicing + 显存/算力配额 |

**没有任何一个达到 MIG 或 vGPU 的隔离等级。**

### 按"一个恶意租户能造成什么"组织

| 攻击目标 | virtio-nvgpu | gVisor nvproxy | HAMi |
|---|---|---|---|
| **打到 host 内核** | 先破 backend（Rust + seccomp + Landlock + 非 root），再破 host `nvidia.ko` | 先破 sentry（纯 Go + seccomp + gofer 分离），再破 `nvidia.ko` | **直接打 `nvidia.ko`**（无额外层） |
| **打到其他租户** | 无共享进程/fd/内存；途径是**物理 GPU 资源** | 同左 | 同左，且**更容易**（共享驱动实例） |
| **读其他租户进程信息** | **已阻断**（DENY） | 取决于实现面 | 靠容器 PID namespace（非 HAMi 提供） |
| **读 host 身份/拓扑** | **未阻断**（proc 整树 / 4096 config / PCI 地址 / UUID / VBIOS） | 无 proc 整树透传 | **未阻断** |
| **推断其他租户负载** | 可以（整卡利用率、free 在 cap 以下透传、帧时间） | 同左 | 同左 |
| **耗尽资源影响他人** | 可以（不设 limit 吃光整卡含 host 桌面；请求缓冲区无上限；多开 fd 抬高轮询开销） | 未公布 | 可以（算力配额 soft 可绕过） |
| **绕过自己的配额** | 低（内核 ABI 层）；但 limit 是 per-VM 自律、无全局约束 | 不适用（无配额） | **高**（官方承认） |

---

## 12. 三点结论

**（1）隔离强度的排序不等于优劣排序，因为威胁模型不同。**

敌人是恶意租户时，virtio-nvgpu 与 nvproxy 的防御层次远多于 HAMi。需求是"互相信任的团队高效共享一张卡"时，HAMi 提供了另两者都没有的东西：**算力配额、集群级调度、多厂商、生产规模验证**。

**（2）没有任何一方提供硬件级租户隔离，三者都指向同一组替代方案。**

- virtio-nvgpu `SECURITY.md`：**"If your tenants don't trust each other, use VFIO passthrough or NVIDIA vGPU."**
- gVisor 提案非目标：不提供 "additional isolation… beyond that provided by the driver and hardware"
- HAMi FAQ：多租户噪声隔离 **"Best-effort"**，MIG 是 **"Strong"**

**三份文档在这一点上完全一致。** → 这正是 **S15 的标题"这不是硬件隔离"**。

**（3）各自最强的一环**

| 项目 | 最强的安全特性 |
|---|---|
| virtio-nvgpu | **从 NVOC flags 生成的显式白名单** + **fail-closed 尺寸校验** + **drift refusal** + guard page 防驱动写超量。可审计性来自"**生成而非手写**" |
| gVisor nvproxy | **成熟沙箱基础设施**（纯 Go sentry、gofer 能力分离、多年生产验证）+ **官方 `.runfile` 的 SHA256 校验**（virtio-nvgpu 没有这一道） |
| HAMi | **唯一的算力配额实现** + **多厂商覆盖** + 被 NVIDIA KAI Scheduler 采纳 |

**virtio-nvgpu 最弱的一环**：**全局资源约束的缺失** —— 显存 limit 是每 VM 自律而非全局配额，算力完全没有 knob，GPU reset/XID 无处理，`isolate/` 承诺的每进程隔离尚无代码。

---

## 13. 与课程各讲的锚点

| 本文章节 | 讲次 | 关系 |
|---|---|---|
| §1 威胁模型 | **S15 §1** | S15 的"这不是硬件隔离"在横向对照里的位置 |
| §3 沙箱三层 | **S15 §4** | S15 已展开 posture/sandbox/allowlist/配额，本文给横向对照 |
| §5 强制点决定一切 | **S15 §4 第 4 层** | 配额机制；与 **S16** 的"降级必须安全"同一条纪律 |
| §6 全局约束缺失 | **S15 §9** | 残留问题的横向印证；config offset 4016 → **S16 §3.1** |
| §7 无调度器 | **S11** | channel/TSG 时间片是 RM 的，项目不控制 |
| §8 DENY 与泄露面 | **S15 §3.5 / §8.1** | 8 条手写 DENY 的活体证据在 S15 |
| §9 DoS 与故障隔离 | **S10** | 不对称超时与"协议无取消消息" |
| §10 host→guest | **S15 §2.3** | RM 无多租户；信任边界的方向性 |
| §11 参照系 | **S1** | 路线谱系里的 MIG / vGPU / 直通 |

---

## 14. 来源与核实状态

**主来源**：`virtio-nvgpu/docs/gpu-sharing-design-comparison.md` §7（7.1–7.12）、§8（8.0–8.11）。
上游快照 `c9d35fb`（分支 `fix/guest-multi-gpu-and-rm-export`，2026-10-16 复核）。
**本文是精简重写，不是复制**；原文另有 §3–§5 三方架构详解、§6 对比矩阵、§9–§11 场景与局限，这些部分本课程各讲已自包含覆盖，未纳入。

**本课程独立复核的项**（在 `/root/code/virtio-nvgpu` 上）：
- `device/src/vram.rs:1-8` 整卡自述 —— §6
- `driver/virtio_gpu_nv.c:5260-5264` "不防御 backend"注释 —— §10
- `device/src` + `protocol/src` 调度 knob grep 零命中 —— §7
- `gen/src/rmallow/mod.rs` DENY 注释（"checked before the table"）—— §8

**其余全部为【上游已核实】或【文档自述】，本文未独立复核。** 引用时请保留分级。

**外部公开文档**：
- gVisor [Security Model](https://gvisor.dev/docs/architecture_guide/security/)、nvproxy 提案与 [issue #10856](https://github.com/google/gvisor/issues/10856)
- HAMi [FAQ](https://project-hami.io/docs/faq)、[Global Config](https://project-hami.io/docs/userguide/configure)
- NVIDIA [GPU Operator / GPU Sharing](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/gpu-sharing.html)

> 本文保留了三处上游的诚实边界（遥测面范围无法确定、均分数据无法区分公平口径、DoS 怀疑被核查否定），
> 以及一处本课程的复核标注。**转述他人的核查结果时连它的验证边界一起转述**，避免把【推断】当成【已核实】。