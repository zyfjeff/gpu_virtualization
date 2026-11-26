# SETUP — 环境准备

> 所有事实均为**实测**，见 [`reference/machine-facts.md`](reference/machine-facts.md)。
> 实验机：下文记作 **`<LAB_HOST>`**（请填入你自己的机器地址；原始实测机的地址已脱敏）。
> 配置：**3× Tesla T4** / 驱动 595.99.02 / CUDA 13.2 / 96 核 / 376 GiB / Alibaba Cloud Linux 3 / 内核 6.6.102。
>
> 复现时把脚本里的 `<LAB_HOST>` 换成你的地址，例如：
> `ssh root@<LAB_HOST>`、`scp ... root@<LAB_HOST>:/root/gpu-virt-lab/`

## 结论先行：两个"以为要装、其实不用"

侦察纠正了两个常见假设，**省掉大量工作**：

| 以为需要 | 实测 | 结论 |
|---|---|---|
| 替换宿主 KVM（因为模块名是 `kvm_0cfecee`） | `labs/setup/00-probe-kvm.c` 探针**全绿**：API version 12、`USER_MEMORY/IRQCHIP/IOEVENTFD/IRQFD` 齐全、`CREATE_VM`/`CREATE_VCPU` 成功、`MAX_VCPUS=1024` | **不需要替换**。现有 `/dev/kvm` 提供完整标准 KVM API，标准 VMM 直接可用。**宿主动都不动** |
| 装 CUDA toolkit（因为 `which nvcc` 失败） | `/usr/local/cuda-13.2` 已装，nvcc V13.2.86，只是**不在 PATH** | **不需要装**。`export PATH=/usr/local/cuda/bin:$PATH` 即可 |

同理 `qemu-kvm` 也已装（`/usr/libexec/qemu-kvm`，RHEL 系不放 PATH）。

**教训本身是教学点**：*先探测，再决定要不要动宿主。* 模块改了名不等于 API 非标准。

---

## Tier 1（裸机）— 零安装，立即可跑

S1–S6、S11–S14、S16 的 T1 实验只需：

```sh
export PATH=/usr/local/cuda/bin:$PATH
nvcc --version          # 应显示 V13.2.86
nvidia-smi              # 应列出 2 张 Tesla T4
command -v strace       # /usr/bin/strace
```

就这些。**无需 root 之外的任何安装。**

已验证：nvcc 编译 + 运行 CUDA kernel 成功（`h[0]=0.0 h[31]=62.0 err=no error`）。

### 注意

- **无 CUDA samples**（`/usr/local/cuda/samples`、`extras/demo_suite` 都不存在）→ 课程自带最小程序，不依赖 samples
- `ltrace` 未装（`strace`、`perf` 在）→ 需要动态库追踪时用 `perf` 或 `LD_DEBUG`
- T4 是 **Turing (sm_75)**；CUDA 13 仍支持，必要时 `-arch=sm_75`

---

## Tier 2（VM）— 需要构建

S7–S10、S15 的 T2 实验，以及各讲的 VM 内对照，需要完整 virtio-nvgpu 栈。

### 栈的组成（实测确认）

```
guest 用户态（NVIDIA 闭源 UMD，经 GPU_SHARE 共享）
   ↓ ioctl / mmap
guest 内核模块 virtio_gpu_nv.ko        ← driver/，GPL，需匹配 guest 内核 vermagic
   ↓ virtqueue (ctrl + event) + 两块 shm region (window / aperture)
nesbox VMM                             ← github.com/nestrilabs/nesbox，Rust
   ↓ vhost-user socket
vhost-user-nvgpu backend               ← device/，Rust，Apache-2.0，拒绝以 root 运行
   ↓ ioctl / mmap
host NVIDIA 驱动（Open Kernel Module 595.99.02，GSP 活跃）
   ↓
2× Tesla T4
```

**VMM 是 `nesbox`，不是 libkrun 也不是 QEMU。** 依据：`scripts/rig/hosts.env.example:20`
`GPU_VMM=/root/nesbox/target/release/nesbox --config`，以及 `BENCHMARKS.md:13`。

> QEMU 虽已装且 driver 支持（`virtio_id=41`，见 `driver/virtio_gpu_nv.c:5893-5906`），但 QEMU 需要 virtio-nvgpu 的**设备模型**集成，本仓库未提供。nesbox 是项目实际验证过的路径。

### 步骤

| 脚本 | 做什么 | 状态 |
|---|---|---|
| `labs/setup/00-probe-kvm.c` | 探测 `/dev/kvm` 是否标准 API | ✅ 已跑，全绿 |
| `labs/setup/01-toolchain.sh` | 校验 T1 + 装 Rust + 同步 virtio-nvgpu & vhost-vvu + clone nesbox & ogkm | 🔧 进行中 |
| `02-build-backend.sh` | 编 `vhost-user-nvgpu`（需兄弟目录 `vhost-vvu`） | ⬜ |
| `03-guest-kernel.sh` | `scripts/build-guest-kernel.sh` + vermagic 校验 | ⬜ |
| `04-guest-rootfs.sh` | base rootfs + `image/stage-guest.sh` | ⬜ **来源待定，见下** |
| `05-verify.sh` | 端到端冒烟：guest 里 `nvidia-smi` 出卡 | ⬜ |

```sh
# 在 GPU 主机上
cd /root/gpu-virt-lab
./01-toolchain.sh /root/gpu-virt-lab
```

### 关键约束（来自 `scripts/rig/README.md` 与 `box-run.sh`，踩过的坑）

1. **backend 拒绝以 root 运行** → 建非特权用户（如 `nvgpu-test`），需能打开 `/dev/nvidia*` 与 render node。`box-run.sh` 用 `setpriv --reuid` 降权。
2. **`--caps` 必须含 `compute`**，否则 backend 拒绝 `/dev/nvidia-uvm`，CUDA 报 **`CUDA_ERROR_UNKNOWN`** —— 这个错误名不指任何具体原因。**先查 caps，再当 bug。**
3. **CUDA 需要 VMM 提供 UVM aperture（shm id 2）**。
4. **`/dev/nvidia-modeset` 缺失时 Vulkan 静默失败**（`nvidia-modprobe -m` 可补）。
5. **镜像缺 `libdrm.so.2` 不会报错**：Vulkan 静默报无 surface 支持，presentation 失败且无任何调用报错。
6. **兄弟目录依赖**：`Cargo.toml` 用 `[patch.crates-io] vhost = { path = "../vhost-vvu" }` → `virtio-nvgpu` 与 `vhost-vvu` 必须同级。仓库内亦 vendored 于 `third_party/vhost-vvu/`。
7. guest 被中途 kill 会留下脏 journal，`box-stage.sh` 写前检查。
8. **不要在 run 执行期间编辑 `rig.sh`**：bash 边读边执行。
9. `rig.sh nesbox` 只发送 git 跟踪的文件。

### 复用项目 rig，不另造

`scripts/rig/rig.sh` 是项目自带编排器：

```sh
export RIG_TARGET=<target> TAG=<me>
./scripts/rig/rig.sh sync && ./scripts/rig/rig.sh build &&
./scripts/rig/rig.sh module && ./scripts/rig/rig.sh stage &&
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-cuda.sh guest-probe-draw.sh
```

原设计三主机（workstation / build / GPU），本机 96 核 376G **可塌缩为单机**：把 `hosts-<target>.env` 里 `BUILD_HOST` 与 `GPU_HOST` 都指向本机。

探针 ↔ 讲次映射见 [`SYLLABUS.md`](SYLLABUS.md) 末尾总表。

---

## T2 环境实测状态（2026-11-26）

### ✅ 已跑通的部分

| 组件 | 状态 | 证据 |
|---|---|---|
| **KVM** | **无需替换** | `00-probe-kvm.c` 全绿：API 12、CREATE_VM/VCPU 成功、MAX_VCPUS=1024 |
| **Rust** | 1.100.0 | rustup stable |
| **backend** | **构建并运行成功** | `/usr/local/bin/vhost-user-nvgpu`（3.9M）；日志：`host driver 595.99.02, 2 GPU(s)`、`37 RM controls carry a pointer`、**`RM exports 741 controls and 147 classes … less 8 refused under every cap`**（S15 的 8 条 DENY）、`139 seccomp instructions` |
| **nesbox VMM** | **构建并运行成功** | `/usr/local/bin/nesbox-nvgpu`（wrapper）；日志：`virtio-gpu-nv at 00:03.0, shared window at 0x3ff000000000`、`GPU window: slot 1 … 0x40000000 bytes reserved`（1 GiB） |
| **Rust virtiofsd** | **构建成功** | `/usr/local/bin/virtiofsd`（3.0M）；`virtiofsd serving /var/lib/nvgpu as "nvidia" (read-only)` |
| **guest 内核** | **构建成功** | Linux **7.2.0**，vmlinux 53M，`CONFIG_PVH=y`，入口符号 **`phys_startup_64`** |
| **guest 模块** | **构建成功** | `virtio_gpu_nv.ko` 150K，对着 7.2.0 的 Module.symvers |
| **guest rootfs** | **构建成功** | 8 GiB ext4；`/opt/nvgpu/` 含模块 + env + 12 个探针 + `libdrm.so.2` |
| **host 用户态 share** | **就绪** | `/var/lib/nvgpu`：46 库 + 6 个补建的 soname 软链 + ICD/EGL/layers JSON |

### 🔧 已解决的五个真实阻塞（每个都是课程素材）

| # | 症状 | 根因 | 解法 |
|---|---|---|---|
| 1 | nesbox 构建失败 `virglrenderer not found` | **rutabaga_gfx 要求 ≥1.3.0**（`build.rs:18`），epel 只有 **0.8.2**（2020 快照）。**装了也报 not found —— 是版本不够** | 源码构建 virglrenderer 1.3.0 → `03-vmm-nesbox.sh` |
| 2 | 构建成功但运行报 `undefined symbol: virgl_renderer_resource_export_blob` | **构建期 pkg-config 与运行期 ld.so 是两条独立解析路径**；新库在 `/usr/local/lib64`，运行时仍加载 `/lib64` 的 0.8.2 | `PKG_CONFIG_PATH` 前置 + **wrapper 设 `LD_LIBRARY_PATH`**（不改系统全局 ld.so） |
| 3 | backend **拒绝启动**：`this kernel has no Landlock` | host 内核 **`# CONFIG_SECURITY_LANDLOCK is not set`**（LSM 只有 `capability,yama,bpf`）。**这是 fail closed 设计生效**（S15 第 2 层） | 用项目自带 **TEST-ONLY** 开关 `NVGPU_ALLOW_NO_LANDLOCK=1`（`sandbox.rs:214-220`：仍降权 + seccomp，只跳过 Landlock；**Do NOT set in production**）。**经用户确认** |
| 4 | backend 起来了但 socket 不创建 | **`/root` 是 `dr-xr-x---`，非特权用户无法遍历**，即使子目录 chown 给它也不行 | run 目录放 **`/tmp`**（与 `box-run.sh` 的 `mktemp -d` 一致） |
| 5 | `fuse: invalid argument … virtiofsd exited early` | 本机 `/usr/libexec/virtiofsd` 是 **QEMU 的 C 版**（270KB，`-o cache=` 风格）；nesbox 用 **Rust 版参数**（`--socket-path/--shared-dir/--sandbox none`，`vmm/src/virtiofsd.rs:137-157`） | 源码构建 Rust virtiofsd + `NESBOX_VIRTIOFSD` 指定 → `03b-virtiofsd.sh` |
| 6 | share 缺 `libcuda.so.1` / `libGLX_nvidia.so.0` / `nvidia_icd.json` | `nvgpu-userspace` 报 **"11 listed but not installed on this host"**：host 把 ICD 装在 **`/etc/vulkan/icd.d/`**，工具找 `/usr/share/vulkan/icd.d/`；soname 软链也未建 | `05b-fix-share.sh`：按 manifest 补软链 + 从任一合法路径搬 JSON |
| 7 | `stage-guest.sh` 失败 | **脚本路径 bug**：它在 `scripts/rig/image/` 找 `guest-nvidia-env.sh`，但该文件在 `scripts/rig/guest/` | 手工 stage（脚本内已有回退分支） |
| 8 | 按 README 用 `--no-default-features` 构建 nesbox **编译失败** | **文档相对 v0.3.1 已过时**：`error[E0432] unresolved imports virtio_devices::GpuDevice / GpuSnapshot / CommandKindCounts / GPU_COMMAND_NAMES / PhaseSnapshot`。该版本 GPU 设备模型在**默认 features** 里 | **用默认 features 构建**（因此 virglrenderer ≥1.3.0 是必需的）。已记进 `03-vmm-nesbox.sh` 注释 |

### ✅ T2 已跑通（2026-11-26，原始未修改的 virtio-nvgpu 代码）

**端到端冒烟成功**：guest 里 `nvidia-smi` **exit=0**，列出 **3 张 Tesla T4**（`3D:00.0` / `41:00.0` / `C1:00.0`），
backend **`served 656 message(s): ioctl=582 open=36 close=36 get_proc_files=1 get_sys_files=1`**。

**课程探针实测**：

| 探针 | 结果 | 对应讲 |
|---|---|---|
| **`offscreen-draw`** | **全 PASS，`red=11858 blue=53678 other=0`** —— **精确命中 rig 回归基准**；含 **`fence signalled PASS`** | **S9 / S10** |
| **`cudaprobe`** | **10/10 PASS，`0 failed`** —— 末尾 1 MiB 往返 **0 of 1048576 bytes differ** | **S2 / S13** |
| **`osdescprobe`** | **4/4 PASS，`0 failed`** | **S8** |
| **`uvmprobe`** | **6/7 PASS**（1 项 fd 携带用例 EBADF） | **S13** |
| allowlist 拒绝 | **`RM_CONTROL cmd 0x2080018d refused: NV2080_CTRL_CMD_GPU_GET_PIDS answers about the host, not this guest` ×12** | **S15 活体证据** |
| `dlopen-probe` | **4/4 OK**（nvml / nvml.so.1 / libcuda.so.1 / **libGLX_nvidia.so.0**） | S2 |

`cudaprobe` 逐条输出（**精确匹配 rig README 的 "10 of 10 … 1 MiB round trip with 0 bytes different"**）：
```
PASS  libcuda.so.1 loads
PASS  cuInit                          CUDA_SUCCESS
PASS  a device is there               CUDA_SUCCESS count=3
PASS  the device has a name           CUDA_SUCCESS Tesla T4
PASS  the device has memory           CUDA_SUCCESS 14912 MiB
PASS  cuCtxCreate                     CUDA_SUCCESS
PASS  device memory is allocated      CUDA_SUCCESS 1024 KiB
PASS  a copy to the device            CUDA_SUCCESS
PASS  a copy back from the device     CUDA_SUCCESS
PASS  what came back is what went out 0 of 1048576 byte(s) differ
cudaprobe: 0 failed
```

> **这是整个项目的旗舰验证**：闭源 `libcuda.so` 原封不动跑在 guest 里，
> 经 virtio-nvgpu 转发到 host，**真实 GPU 上完成 1 MiB 数据往返且逐字节一致**。
> S1 的第一性原理推导（"UMD 留 guest、只虚拟化 ABI"）在此得到端到端实证。

`osdescprobe` 逐条输出（**精确印证 S8 讲义**）：
```
PASS  RM_ALLOC by address is answered, not served        rc=0 status=0x56
PASS  RM_ALLOC_MEMORY registers the guest's own memory   rc=0 status=0x0 handle=0xc1d0012f
PASS  VID_HEAP_CONTROL registers the guest's own memory  rc=0 status=0x0 handle=0xcaf00002
PASS  a descriptor that is not a user address is refused rc=-1 errno=25 status=0x0
```
`status=0x56` = `NV_ERR_NOT_SUPPORTED`、`errno=25` = `ENOTTY`，与讲义逐字对应。

`uvmprobe` 逐条输出：
```
PASS  UVM_INITIALIZE                              rc=0 rmStatus=0x0
PASS  pageable memory access is off               rc=0 pageable=0
FAIL  a control descriptor is carried through     rc=-1 errno=9      ← 唯一失败
PASS  a descriptor of the wrong kind is refused   rc=-1 errno=9
PASS  a descriptor this VM never opened is refused rc=-1 errno=9
PASS  a command no release defines is refused     rc=-1 errno=25
PASS  UVM_DEINITIALIZE                            rc=0
```

**guest dmesg 完整 probe 链**（印证 S2/S9/S16）：
```
virtio-gpu-nv: caps 0xf
virtio-gpu-nv: GPU0 pci=0000:41:00.0 minor=0 / GPU1 pci=0000:c1:00.0 minor=1
virtio-gpu-nv: 5 fd-translation ioctl(s) registered
virtio-gpu-nv: window at 0x00003ff000000000, 1073741824 bytes
virtio-gpu-nv: UVM aperture at 0x00003ff040000000, 1073741824 bytes
virtio-gpu-nv: DRI renderD129 (226:129) gpu_id=0x4100, page kind 6/2, sector layout 1
virtio-gpu-nv: the host's RM sizes 123 allocation class(es)
virtio-gpu-nv: the host release takes 68 UVM call(s)
virtio-gpu-nv: memory may be registered by address, class 0x0071
virtio-gpu-nv: registered fake PCI device 0000:41:00.0 / 0000:c1:00.0
virtio-gpu-nv: created /sys/module/nvidia{,_uvm,_modeset}/initstate
```

### 🔧 T2 路上解决的阻塞（累计 13 个，每个都是课程素材）

前 8 个见上表。新增 5 个：

| # | 症状 | 根因 | 解法 |
|---|---|---|---|
| 9 | guest 内核**零 console 输出**，所有时间戳停在 `[0.000000]` | `earlyprintk=hvc0` **不是有效目标**；nesbox 的早期输出走 **serial** | 用 nesbox 自己 example 的 cmdline：`console=ttyS0,115200 earlyprintk=serial,ttyS0,115200 loglevel=8` |
| 10 | 内核启动到 `tsc: Marking TSC unstable due to could not calculate TSC khz` 后**挂住** | nesbox **不模拟 PIT/HPET/PMTIMER**，而 KVM 的 `get_supported_cpuid` **不含 CPUID 0x15/0x16** → guest 无 TSC 频率 → 无法校准 LAPIC timer → 无定时器中断 | **给 nesbox 打补丁注入 host 的 0x15/0x16**（`patches/nesbox-tsc-cpuid.patch` + `apply-nesbox-tsc-patch.py`）。host 实测 0x16 base=2500 MHz、0x15 ratio=200/2、invariant TSC=yes |
| 11 | `Kernel panic: Attempted to kill init! exitcode=0x0` | 探针作为 **PID 1** 结尾 `exit 0` | 结尾改**无限 sleep**，由 VMM 超时收割 |
| 12 | `insmod: command not found`（但 `/sbin/insmod` 存在） | **PID 1 的环境只有 `HOME=/` 与 `TERM=linux`，PATH 未设置** | 探针里显式 `export PATH=/sbin:/usr/sbin:/bin:/usr/bin` |
| 13 | `nvidia-smi` 报 "couldn't find libnvidia-ml.so"；`dlopen` 真因是 **`wrong ELF class: ELFCLASS32`** | host 同时装 32/64 位库（`/lib` 与 `/lib64`），**share 里 27 个库全是 ELF32**。host 上跑成功是因为 ldconfig 默认走 `/lib64`，**掩盖了问题** | 按 basename 在 `/lib64`、`/usr/lib64` 找 64 位版逐个替换（`05c-fix-elf-class.sh`）。**诊断工具：`labs/common/dlopen-probe.c` 打印真实 `dlerror()`** |
| 14 | `open("/dev/nvidia0") failed: No such device`；guest 里 `osdescprobe` 打不开节点 | host 有**陈旧失效节点**：`/dev/nvidia0`、`nvidia3` open 返回 ENODEV，真实 minor 是 **1、2**。而 `device/src/host.rs:85-89` **用枚举索引当 minor**，注释自己预言了这个失败 | **重载 nvidia 模块**（引用计数全 0、无运行负载，安全）→ minor 归 **0,1,2**，原代码假设重新成立，**无需任何代码补丁**。重载后还**多出一张之前被掩盖的卡**（`3d:00.0`），host 实为 **3 张 T4** |

> **关于 #14 的方法论**：曾尝试改 `host.rs` 读真实 minor + 改 `device_path_with` 映射，
> 结果**反而回归**（guest 节点名按索引、guest proc 报 host minor，NVML 按 proc 开节点就错位）。
> **正确修法是消除 host 的不一致，而非给代码加映射层。** 两个补丁已撤销，最终用**原始代码**跑通。
> 这本身是 S6/S16 "ABI 与假设" 的延伸案例：**当环境违反了代码的隐含假设，先修环境还是先修代码？**

### ⚠️ 仍存的小问题

- `uvmprobe` 第 7 项失败（errno 9 EBADF），6/7。**真因已定位：backend 正确拒绝，探针期望过宽。**
  backend 日志 `UVM 0x25 refused: client 0x0 at byte 28 was not made on descriptor 1`；
  探针 memset 清零后 client=0 从未被 RM 签发，`uvm.rs:324-331` 的 `vram.issued(guest, client)` 校验拦下。
  **这恰好实证了 `FdSlot.handle` 不上线给 guest、专供 backend 校验的设计**（S13 §3.1）。
  属探针与 backend 的版本 skew，非环境缺陷。
- **图形路径已通**：补装 `libX11`/`libXext`（libGLX dlopen）+ **`libglvnd-egl/glx/opengl`**（Vulkan ICD 入口点）后，
  `offscreen-draw` **全 PASS 且像素数字精确命中 `red=11858 blue=53678 other=0`**。
  曾报 `VkResult -9`，`VK_LOADER_DEBUG=all` 才暴露真因：
  `Could not get 'vkCreateInstance' via 'vk_icdGetInstanceProcAddr'` —— guest 缺 libglvnd。
- 本机 **Landlock 缺失**，用 TEST-ONLY 开关跳过（**经用户确认**）。**讲义必须标注本环境缺第 2 层的一半**，不得声称演示了完整四层。

### 附：guest 零输出的诊断历程（已解决，保留作为排错教学案例）

最初症状：VMM 侧全部正常（内核加载、virtio-blk、console、nvgpu 设备、GPU window 映射、virtiofsd 服务），
但 guest 无任何 console 输出，backend `served 0 message(s)`。

**逐一排除的假设**（这张表本身是排错方法的示范）：

| 假设 | 检验 | 结论 |
|---|---|---|
| console 配置缺失 | `HVC_DRIVER=y`、`VIRTIO_CONSOLE=y`、`EARLY_PRINTK=y`、`SERIAL_8250_CONSOLE=y` | 排除 |
| nesbox 要求的配置缺失 | `PCI_MMCONFIG/VIRTIO_FS/VIRTIO_PCI/VIRTIO_BLK/DRM_VIRTIO_GPU` 全 y | 排除 |
| PVH 入口缺失 | `readelf -n` 有 Xen note 0x12；`CONFIG_PVH=y` | 排除 |
| 入口符号不对 | `nm` 确认 entry = **`phys_startup_64`** | 排除 |
| 启动协议不匹配 | nesbox `regs.rs:156` 设 `EFER_LME\|LMA`、`rsi=ZERO_PAGE(0x7000)` → Linux 64 位启动协议，与入口一致 | 排除 |
| LOAD 段不覆盖入口 | 段2 `0x2c00000`+`0xd64000` 覆盖入口 `0x34f5e80` | 排除 |
| 配置与原 config 漂移 | 逐项对比 `PHYSICAL_START/ALIGN/RELOCATABLE/EFI_STUB/PVH/...` 全一致 | 排除 |
| GCC 太老 | GCC 12.3.0 → 13.3.1 重建，均零输出 | 排除（**不是编译器**） |
| console 未转发 stdout | `virtio-devices/src/console.rs:59,80` 确实写 stdout | 排除 |

**真因是两个叠加的问题**（都不在上面任何一行里）：
1. `earlyprintk=hvc0` **不是有效目标** → 早期输出根本没产生。改用 nesbox example 的
   `earlyprintk=serial,ttyS0,115200` 后**立刻看到内核日志**。
2. 看到日志后才发现真正的挂点：**TSC 无法校准**（阻塞 #10）。

> **教训**：「看不到输出」与「没有输出」是两件事。**先确认观测通道本身有效**，
> 再怀疑被观测对象。上面 9 行排除全部正确，但都建立在一个失效的观测通道上。

**诊断材料**：`/root/gpu-virt-lab/logs/*.{console,backend}.log`、`nohup-*.log`、`rebuild13.log`。

### 对课程的影响

- **T1 实验全部不受影响**（9 讲已真跑验证）
- **T2 已实质跑通**：冒烟 + S8 osdesc（4/4）+ S13 UVM（6/7）+ S15 allowlist 拒绝活体证据
- **14 个阻塞本身就是极好的教学素材**：全是"症状不指名根因"的静默/误导性失败，
  与课程主线（S2 缺 libdrm、S10 症状是"更快"、S14 四方都成功）完全同构。
  建议整理成 **实验 0 的排错案例集**（待做）
- **图形类探针（draw/vulkan/encode）尚未验证**：`libGLX_nvidia.so.0` dlopen 仍失败