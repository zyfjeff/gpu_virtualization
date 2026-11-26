# 实验机实测事实

> 本文件记录**实测**结果，不是假设。所有值于 2026-11-26 在一台实验机（下文记作 `<LAB_HOST>`，
> 请填入你自己的机器地址）上只读侦察 + 探针验证得到。
> 课程中任何与本机相关的断言都应以此为准；与 `docs/nvidia-driver-primer.md` 引用的版本（部分章节引 580.126.20）不一致处，以本文件为对照。

## 硬件与系统

| 项 | 实测值 | 验证方式 |
|---|---|---|
| GPU | **3× Tesla T4**（Turing TU104），15360 MiB each | `nvidia-smi --query-gpu=...`。**初测只见 2 张**：`/dev/nvidia0` 是陈旧失效节点（open 返回 ENODEV），把 `3d:00.0` 那张掩盖了。**重载 nvidia 模块后 3 张全现**，minor 归 0/1/2 |
| PCI BDF | `0000:3d:00.0`、`0000:41:00.0`、`0000:c1:00.0` | 同上 |
| CPU | 96 核，Intel `vmx` | `nproc`、`/proc/cpuinfo` |
| 内存 | 376 GiB（可用 361 GiB） | `free -g` |
| 磁盘 | `/` 394G，已用 245G，**空闲 133G** | `df -h` |
| OS | Alibaba Cloud Linux 3 (OpenAnolis) | `/etc/os-release` |
| 内核 | **6.6.102-5.200.al8.x86_64** | `uname -r` |
| 编译器 | GCC 10.2.1（Alibaba），GNU Make 4.2.1 | `cc --version` |
| git | 2.43.7 | `git --version` |

## NVIDIA 驱动栈

| 项 | 实测值 | 教学意义 |
|---|---|---|
| 驱动版本 | **595.99.02** | **不在 abi 表集合内** → 见下方"天然教学靶子" |
| 模块类型 | **Open Kernel Module**（`NVRM version: NVIDIA UNIX Open Kernel Module for x86_64 595.99.02 Release Build`，构建于 2026-08-26） | S4「开源驱动里开源了什么」的直接证据 |
| **GSP** | **活跃**，两张卡都报 `GSP Firmware Version: 595.99.02` | **Turing 上 GSP 是活跃的** —— 打破"Turing 没有 GSP"的常见误解；S12 可真机观测 |
| 已加载模块 | `nvidia`、`nvidia_uvm`、`nvidia_modeset`、`nvidia_drm` | 四个设备节点齐全 |
| CUDA toolkit | **已装** `/usr/local/cuda-13.2`（nvcc V13.2.86），**但不在 PATH** | `which nvcc` 会失败，需 `export PATH=/usr/local/cuda/bin:$PATH` |
| libcuda | `/lib64/libcuda.so.1` 在 | T1 实验可直接跑 |
| CUDA samples | **无**（`/usr/local/cuda/samples`、`extras/demo_suite` 都不存在） | 课程需自带最小 CUDA 程序，不能依赖 samples |
| 冒烟验证 | nvcc 编译 + 运行 kernel 成功：`h[0]=0.0 h[31]=62.0 err=no error` | **T1 通路已验证可用** |

## 虚拟化栈

| 项 | 实测值 | 结论 |
|---|---|---|
| `/dev/kvm` | 存在，`crw------- root root 10,123` | |
| 运行中 KVM 模块 | `kvm_0cfecee` + `avirt` + `vfio_v1..v4`（阿里自研栈） | 名字非标准 |
| 磁盘上的标准模块 | `modinfo kvm` → `/lib/modules/6.6.102-.../kernel/arch/x86/kvm/kvm.ko`，license GPL，author Qumranet | 标准 kvm.ko **在磁盘上但未加载** |
| **标准 API 探针** | **全部通过**：`KVM_GET_API_VERSION=12`、`USER_MEMORY/IRQCHIP/IOEVENTFD/IRQFD` 均 =1、`MAX_VCPUS=1024`、`CREATE_VM` 成功、`CREATE_VCPU` 成功、`VCPU_MMAP_SIZE=12288` | **现有 /dev/kvm 提供完整标准 KVM API** |
| **是否需要替换 KVM** | **不需要** | 探针脚本 `labs/setup/00-probe-kvm.c` 全绿 → 标准 VMM 可直接用，**跳过 KVM 替换**，宿主动都不动 |
| 现有工作负载 | 3 个容器均为 `Created` 状态（**无运行中**），`crictl ps` 空 | 即便要动宿主，爆炸半径也很低 |
| qemu-kvm | **已装** `15:6.2.0-53.1.0.1.al8.6`，二进制在 **`/usr/libexec/qemu-kvm`**（RHEL 系不放 PATH，故 `command -v qemu-kvm` 失败） | 备选 VMM 现成 |
| libkrun | 仓库无此包（`kf5-krunner` 是 KDE 组件，无关） | 需源码构建 |
| **项目实际用的 VMM** | **`nesbox`** —— `scripts/rig/hosts.env.example:20` `GPU_VMM=/root/nesbox/target/release/nesbox --config`；公开仓库 `github.com/nestrilabs/nesbox`（见 `BENCHMARKS.md:13`） | **T2 的正解是 nesbox，不是 libkrun/QEMU** |
| Rust | **无 cargo/rustc** | backend（`device/`）与 nesbox 都是 Rust → T2 需先装 Rust |
| kernel-devel | **已装** `kernel-devel-6.6.102-5.200.al8.x86_64`，`/lib/modules/$(uname -r)/build` 存在 | 可编 out-of-tree 模块 |
| 网络 | github `HTTP/2 200`、`developer.download.nvidia.com` `301` | 可 clone / 下载 |
| 包仓库 | alinux3-{os,updates,plus,powertools,module} + epel（RHEL8 系） | |
| `/var/lib/nvgpu` | **不存在** | T2 的 `GPU_SHARE`（host NVIDIA 用户态共享目录）需创建 |

## 三个天然教学靶子（机器自带，不是设计出来的）

### 1. 595.99.02 无精确 abi 表 → 真实 drift refusal 案例

`gen/src/{rmctrl,rmallow,uvm,osdesc,vidmem}/` 各有 5 个版本文件：

```
v535_129_03  v580_178_04  v595_71_05  v595_104_02  v615_71_09
```

本机 **595.99.02** 落在 `595.71.05` 与 `595.104.02` 之间，**没有精确匹配**。按 `gen/README.md`：

> "A release with no profile of its own gets the nearest older one, and where an older table would be wrong rather than incomplete, the backend refuses instead."

→ `select(v)` 退化选 `595.71.05`，`exact=false`（`device/src/nvidia/mod.rs:571`），进入收紧模式。

**用于 S16**：学生可亲眼观测 drift refusal，并（若 ogkm 有对应 tag）跑提取器为 595.99.02 生成新表。

### 2. Turing T4 上 GSP 活跃

两张卡都报 `GSP Firmware Version: 595.99.02`，且跑的是 Open Kernel Module。

**用于 S12**：很多人以为 GSP 是 Ampere+ 才有。本机是反例，可直接观测。

### 3. 两张 T4 → 多 GPU 场景

`41:00.0` 与 `C1:00.0`，不同 PCI domain 段。

**用于 S9/S13**：`docs/nvidia-driver-primer.md` §12.9「每 UVM file 一个 slot：一个多 GPU bug」可复现；假 PCI 层级实验有两个真实对照。

## 项目 rig 与可复用探针

`scripts/rig/` 是项目自带的测试编排器，**课程 T2 实验应复用它而非另造**。

- 编排器：`scripts/rig/rig.sh`（子命令 `sync` / `build` / `module` / `stage` / `probe` / `nesbox` / `caps` / `hostbench`）
- 配置模板：`scripts/rig/hosts.env.example` → 复制为 `hosts-<target>.env`
- 单 guest 启动：`scripts/rig/box-run.sh`（生成 nesbox JSON 配置：`boot-source` / `drives` / `machine-config` / **`gpu-forward: {socket}`** / `shared-directories`）
- guest 内探针：`scripts/rig/guest/`
- 镜像制作：`scripts/rig/image/{stage-guest.sh,build-offscreen.sh}`
- 文档：`scripts/rig/README.md`

**原设计是三主机**（workstation 编辑中继 / build host 编译 / GPU host 起 guest）。本机 96 核 376G，**可塌缩为单机**。

### 探针 ↔ 课程讲次映射

| 现有探针 | 通过判据（摘自 rig README） | 对应讲 |
|---|---|---|
| `rig-probe-rmbench.sh` / `-mt.sh` | 出数字非 pass/fail，与 `rig.sh hostbench` 对比 | **S1**（消息计数）、S6 |
| `rig-probe-cuda.sh` | 10/10，末尾 1 MiB 往返 0 字节差异 | S2、S13 |
| `rig-probe-osdesc.sh` | 按 CPU 地址注册内存并读回 | **S8** |
| `rig-probe-uvm.sh` | 7/7 UVM 调用 | **S13** |
| `rig-probe-vramlimit.sh` | 配 `--vram-limit-mib N` + `VRAM_LIMIT_MIB=N`：三方都报 N，分配到 N 即 OOM | **S15**（配额） |
| `rig-probe-caps.sh` | 每个 capability 集合恰好显示应有的节点 | **S15**（能力门） |
| `guest-probe-draw.sh` | 全 PASS 且 `red=11858 blue=53678 other=0`（**回归基准，数字不能动**） | **S9** |
| `guest-probe-vulkan.sh` | `nvidia-smi` 与 `vulkaninfo` 认出卡 | S2 |
| `guest-probe-encode.sh` | compositor + Vulkan client + Vulkan Video H.264 + `nesrecv.c` 计数，约 600 帧，两条 `HOST:` PASS | S9、S10 |

C 探针：`cudaprobe.dyn.c`、`osdescprobe.c`、`uvmprobe.c`、`rmbench.c`、`rmbench-mt.c`、`vkalloc.dyn.c`、`vkrt.dyn.c`、`vramprobe.dyn.c`、`nesrecv.c`。
`*.dyn.c` 动态编译，其余静态；由 `box-stage.sh` 在 GPU host 上编译并放进 guest 的 `/opt/nvgpu`。

### T2 关键约束（来自 rig README 与 box-run.sh）

- **backend 拒绝以 root 运行** → 需建非特权用户（如 `nvgpu-test`），能打开 `/dev/nvidia*` 与 render node；`box-run.sh` 用 `setpriv --reuid` 降权
- **`--caps` 必须含 `compute`**，否则 backend 拒绝 `/dev/nvidia-uvm`，CUDA 报 `CUDA_ERROR_UNKNOWN`（**这个错误名不指任何具体原因**，先查 caps 再当 bug）
- **CUDA 需要 VMM 提供 UVM aperture（shm id 2）**
- `/dev/nvidia-modeset` 缺失时 Vulkan 静默失败（`nvidia-modprobe -m` 可补）
- 镜像缺 `libdrm.so.2` **不会报错**：Vulkan 静默报无 surface 支持，presentation 失败且无任何调用报错
- guest 被中途 kill 会留下脏 journal，`box-stage.sh` 写前会检查
- `rig.sh nesbox` 只发送 git 跟踪的文件
- **不要在 run 执行期间编辑 `rig.sh`**：bash 边读边执行

## 待办 / 未决

- [ ] T2：装 Rust → clone nesbox → 编 backend（需兄弟目录 `vhost-vvu`，本地 `/root/code/vhost-vvu` 已存在；仓库内亦 vendored 于 `third_party/vhost-vvu/`）
- [ ] T2：guest kernel 树 + `scripts/build-guest-kernel.sh`（vermagic 必须与 guest 内核完全一致）
- [ ] T2：**base guest rootfs 来源未明** —— rig README 假定 `GPU_ROOTFS_BASE` 已存在，只描述 `stage-guest.sh` 往里加什么，未说如何造 base。需确定（发行版 cloud image + Vulkan loader，NVIDIA 用户态经 `GPU_SHARE` 共享而非烤进镜像）
- [ ] T2：创建 `/var/lib/nvgpu`（host NVIDIA 用户态共享目录）
- [ ] S16：探测 ogkm 是否有 `595.99.02` tag；无则该实验降级为"观测 drift refusal"