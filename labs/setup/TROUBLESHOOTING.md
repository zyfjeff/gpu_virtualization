# 实验 0 排错案例集 —— 14 个真实阻塞

> 这不是虚构的练习题。**每一个都在 2026-11-26 于一台实验机（记作 `<LAB_HOST>`）上真实发生、
> 真实诊断、真实解决**，最终让 guest 里的 CUDA 探针 10/10 通过。
>
> **为什么值得单独成篇**：这 14 个案例几乎全是**"症状不指名根因"**的失败 ——
> 与课程主线完全同构：
> - S2：缺 `libdrm.so.2` → Vulkan 静默报无 surface 支持
> - S10：`.poll` 为 NULL → 症状是"性能更好"
> - S14：managed memory → 四方都返回成功但语义错了
>
> **学会读这类失败，比学会任何一个 API 都重要。**

---

## 怎么用这份材料

每个案例五段：**症状 → 误导性表象 → 真因 → 修法 → 对应讲次**。

建议先只看"症状"，自己推一遍可能原因，再看答案。
多数案例的第一直觉是错的 —— 这正是它们的价值。

---

## A 组：构建期 vs 运行期（3 个）

### A1. `virglrenderer not found`，但它明明装了

**症状**：`cargo build` nesbox 失败：
```
The system library `virglrenderer` required by crate `rutabaga_gfx` was not found.
```

**误导性表象**：`rpm -q virglrenderer-devel` 显示**已安装**，`pkg-config --modversion virglrenderer` 返回 **0.8.2**。看起来像 pkg-config 路径问题。

**真因**：`rutabaga_gfx/build.rs:18` 要求 **`.atleast_version("1.3.0")`**。epel 提供的是 **0.8.2（2020 年快照）**。**"not found" 实际是"版本不够"** —— 错误信息把版本不满足说成了找不到。

**修法**：源码构建 virglrenderer 1.3.0（`03-vmm-nesbox.sh`）。

**对应讲次**：S6（ABI/版本约束）、S16（版本漂移）。
**教训**：**"not found" 不一定是不存在，可能是不满足约束。读 build.rs 而非猜。**

---

### A2. 构建成功，运行却 `undefined symbol`

**症状**：nesbox 编译通过，运行报
```
undefined symbol: virgl_renderer_resource_export_blob
```

**误导性表象**：刚构建成功，符号应该存在。像是链接错了库版本。

**真因**：**构建期与运行期是两条独立的解析路径**。
- 构建期 `pkg-config` 找到了 `/usr/local/lib64` 的新库（1.3.0）
- 运行期 `ld.so` 仍加载 `/lib64` 的旧库（0.8.2）

`ldd` 证实：`libvirglrenderer.so.1 => /lib64/...`（旧）。

**修法**：wrapper 脚本设 `LD_LIBRARY_PATH=/usr/local/lib64`（`/usr/local/bin/nesbox-nvgpu`）。
**不改系统全局 ld.so 配置** —— 可逆、无副作用。

**对应讲次**：S2（UMD 靠 dlopen 加载，`ldd` 看不见）。
**教训**：**构建期解析 ≠ 运行期解析。两者都要验。**

---

### A3. 按 README 构建反而编译失败

**症状**：nesbox README quick start 写
```
cargo build --release --no-default-features   # NVIDIA host
```
照做却报
```
error[E0432]: unresolved imports `virtio_devices::GpuDevice`, `GpuSnapshot`,
              `CommandKindCounts`, `GPU_COMMAND_NAMES`, `PhaseSnapshot`
```

**误导性表象**：README 是权威，照做应该对。像是自己环境有问题。

**真因**：**README 相对 v0.3.1 已过时**。该版本的 GPU 设备模型在**默认 features** 里，
`--no-default-features` 把它关掉了。

**修法**：用默认 features 构建（因此 virglrenderer 依赖是必需的，见 A1）。

**对应讲次**：S2（`ARCHITECTURE.md` 写 `libvulkan_nvidia.so` 但该库不存在）、S16（注释与代码矛盾）。
**教训**：**文档也是待验证的断言。以代码为准。**

---

## B 组：权限与命名空间（3 个）

### B1. backend 拒绝启动：`no Landlock`

**症状**：
```
refusing to start: this kernel has no Landlock (Function not implemented (os error 38)),
so the backend cannot confine what it opens.
```

**误导性表象**：内核 6.6.102 远新于 5.13，Landlock 应该有。像是 `lsm=` 启动参数没带。

**真因**：`/boot/config-$(uname -r)` 里 **`# CONFIG_SECURITY_LANDLOCK is not set`** ——
**根本没编进内核**，不是启动参数问题。`/sys/kernel/security/lsm` = `capability,yama,bpf`。

**修法**：项目自带 **TEST-ONLY** 开关 `NVGPU_ALLOW_NO_LANDLOCK=1`
（`sandbox.rs:214-220`：仍降权 + seccomp，只跳过 Landlock；**Do NOT set in production**）。
**经用户确认**后使用。

**对应讲次**：**S15**（四层防护的第 2 层）。
**教训**：**这是 fail-closed 设计生效，不是 bug。** 且**本环境只演示了 seccomp 那一半**，
讲义不得声称演示了完整四层。

---

### B2. backend 起来了，socket 却不创建

**症状**：backend 日志正常打印到 `ABI profile selected, 24 escapes`，但 socket 文件不出现。

**误导性表象**：日志无错误，像是 backend 卡在初始化。

**真因**：socket 目录在 `/root/gpu-virt-lab/run.XXX`，虽已 `chown` 给 `nvgpu-test`，
但 **`/root` 本身是 `dr-xr-x---`** —— **非特权用户无法遍历父目录**，子目录属它也没用。

**修法**：run 目录放 **`/tmp`**（与 `box-run.sh` 的 `mktemp -d` 一致）。

**对应讲次**：S15（降权后的可达性）。
**教训**：**权限是路径上每一级的合取，不是终点那一级。**

---

### B3. `insmod: command not found`，但 `/sbin/insmod` 存在

**症状**：guest 探针报 `insmod: command not found`，`ls /sbin/insmod` 明明在。

**误导性表象**：像是 rootfs 缺 kmod 包。

**真因**：探针作为 **PID 1** 启动，内核只给 `HOME=/` 与 `TERM=linux`，**PATH 未设置**。
shell 的默认搜索路径不含 `/sbin`。

**修法**：探针里显式 `export PATH=/sbin:/usr/sbin:/bin:/usr/bin`。

**对应讲次**：S2（环境假设）。
**教训**：**PID 1 的环境与登录 shell 完全不同。不要假设有 PATH。**

---

## C 组：观测通道本身失效（2 个）

### C1. guest 零 console 输出 —— 9 项排除全对，但方向错了

**症状**：VMM 侧一切正常（内核加载、virtio-blk、nvgpu 设备、GPU window 映射、virtiofsd），
但 guest **无任何输出**，backend `served 0 message(s)`。

**误导性表象**：像是内核根本没执行。于是逐一排除：

| 假设 | 检验 | 结论 |
|---|---|---|
| console 配置缺失 | HVC/VIRTIO_CONSOLE/EARLY_PRINTK 全 y | 排除 |
| PVH 入口缺失 | Xen note 0x12 存在 | 排除 |
| 入口符号不对 | `nm` 确认 `phys_startup_64` | 排除 |
| 启动协议不匹配 | nesbox 设长模式 + rsi=boot_params | 排除 |
| LOAD 段不覆盖入口 | 段2 覆盖入口地址 | 排除 |
| 配置漂移 | 与原 config 逐项一致 | 排除 |
| GCC 太老 | 12.3 → 13.3 重建，均零输出 | 排除 |
| console 未转发 stdout | console.rs 确实写 stdout | 排除 |

**这 8 项排除全部正确 —— 但都建立在一个失效的观测通道上。**

**真因**：`earlyprintk=hvc0` **不是有效的 earlyprintk 目标**。早期输出根本没产生。
改用 nesbox 自己 example 的 `earlyprintk=serial,ttyS0,115200` 后**立刻看到内核日志**。

**修法**：用 `console=ttyS0,115200 earlyprintk=serial,ttyS0,115200 loglevel=8`。

**对应讲次**：S10（观测与等待）。
**教训**：**「看不到输出」与「没有输出」是两件事。先确认观测通道有效，再怀疑被观测对象。**
这是本案例集最重要的一条。

---

### C2. 日志里有内容，但 grep 说没有

**症状**：`grep "GUEST:" console.log` 无输出，但文件有 511 行。

**误导性表象**：像是探针没跑。

**真因**：日志含二进制字节，grep 判定为 binary file 并**抑制输出**（`Binary file ... matches`）。

**修法**：`grep -a` 强制按文本处理。

**对应讲次**：S3（实测验证）。
**教训**：**工具的默认行为可能 silently 丢弃证据。**

---

## D 组：环境违反了代码的隐含假设（3 个）

### D1. guest 内核挂在 TSC 校准

**症状**（C1 修好后才看得到）：
```
tsc: Fast TSC calibration failed
tsc: Unable to calibrate against PIT
tsc: No reference (HPET/PMTIMER) available
tsc: Marking TSC unstable due to could not calculate TSC khz
```
所有时间戳停在 `[0.000000]`，此后挂住。

**误导性表象**：像是内核配置缺时钟驱动。加 `tsc=reliable clocksource=tsc` **无效**。

**真因**：nesbox **不模拟 PIT/HPET/PMTIMER**（microVM 常见做法），
guest 必须从 **CPUID 0x15/0x16** 或 kvm-clock 得到 TSC 频率。但：
- KVM 的 `get_supported_cpuid()` **不含 0x15/0x16**
- guest 日志无 "Hypervisor detected: KVM" → kvm-clock 不可用

无 TSC 频率 → 无法校准 LAPIC timer → **无定时器中断** → 挂住。
（jiffies 虽注册，但它靠定时器中断推进。）

**host 侧实测有这些信息**（`labs/common/cpuid-tsc.c`）：
0x16 base=**2500 MHz**、0x15 ratio=200/2、invariant TSC=yes。

**修法**：给 nesbox 打补丁注入 host 的 0x15/0x16
（`patches/nesbox-tsc-cpuid.patch` + `apply-nesbox-tsc-patch.py`）。
0x15.ecx=0 时用 0x16 的 base/bus 反推 crystal 频率。

**对应讲次**：S10（中断归属）、S11（VM 与硬件的边界）。
**教训**：**microVM 删掉了传统时钟设备，就必须补上频率信息的另一条来源。**

---

### D2. `wrong ELF class: ELFCLASS32`

**症状**：guest 里 `nvidia-smi` 报
```
NVIDIA-SMI couldn't find libnvidia-ml.so library in your system.
```

**误导性表象**：像是 `LD_LIBRARY_PATH` 没设或软链缺失。检查后**两者都正确**。
把库拷到 guest 本地 ext4（排除 virtiofs）**仍失败**。

**真因**：用 `labs/common/dlopen-probe.c` 打印真实 `dlerror()` 才看到：
```
wrong ELF class: ELFCLASS32
```
**share 里 27 个库全是 ELF32**。host 同时装 32/64 位（`/lib` 与 `/lib64`），
`nvgpu-userspace` 取到了 32 位版。

**而在 host 上跑同一个 share 却成功** —— 因为 ldconfig 默认走 `/lib64` 的 64 位版，
**掩盖了 share 本身是 32 位的事实**。

**修法**：按 basename 在 `/lib64`、`/usr/lib64` 找 64 位同名文件替换（`05c-fix-elf-class.sh`）。
注意 `ldconfig -p` 只列 soname（`.so.1`），**不列版本化全名**（`.so.595.99.02`），必须直接搜文件系统。

**对应讲次**：S2（库分层与加载）、S6（ABI）。
**教训**：**通用错误信息（"couldn't find"）掩盖具体原因。用 `dlerror()` 拿真因。**
**且"在 host 上能跑"不能证明 share 正确 —— 观测环境可能掩盖缺陷。**

---

### D3. `open("/dev/nvidia0") failed: No such device`

**症状**：backend 日志报 ENODEV；guest 里 `osdescprobe` 打不开 `/dev/nvidia0`。

**误导性表象**：像是权限问题（backend 以非特权用户跑）。但 `setfacl` 已设，
且直接以 `nvgpu-test` 测试：**`/dev/nvidiactl` OK、`/dev/nvidia1` OK、`/dev/nvidia0` FAIL**。

**真因**：host 有**陈旧失效节点**。`/proc/driver/nvidia/gpus/*/information` 报
**Device Minor: 1 和 2**，而 `/dev/nvidia0`、`nvidia3` 是死节点。

而 `device/src/host.rs:85-89` **用枚举索引当 minor**，注释自己预言了：
```rust
// The index is the minor only because the kernel numbers
// /dev/nvidiaN in the same PCI order it lists these directories in.
// A host where that stops being true needs the minor read from the
// device node instead, and this is the line that would change.
```

**曾尝试的错误修法**：改 `host.rs` 读真实 minor + 改 `device_path_with` 做映射。
结果**反而回归**（nvidia-smi exit 6）—— guest 节点名按索引（0,1），
但 guest proc 从 host 取来报真实 minor（1,2），**NVML 按 proc 的 minor 开节点就错位**。

**正确修法**：**重载 nvidia 模块**（引用计数全 0、无运行负载，安全）→ minor 归 **0,1,2**，
原代码假设重新成立，**无需任何代码补丁**。
重载后还**多出一张之前被掩盖的卡**（`3d:00.0`）—— host 实为 **3 张 T4**。

**对应讲次**：**S2**（minor 号不是 GPU 序号）、S6/S16（隐含假设）。
**教训**：**当环境违反代码的隐含假设，先问"该修环境还是修代码"。**
这里修环境是对的 —— 加映射层会引入新的不一致。
**两个补丁已撤销，最终用原始代码跑通。**

---

### D4. `VkResult -9`：看起来像版本问题，其实不是

**症状**：`offscreen-draw` 报
```
GUEST: FAIL vkCreateInstance(&ici, NULL, &inst) -> VkResult -9
```
`-9 = VK_ERROR_INCOMPATIBLE_DRIVER`。

**误导性表象**：字面意思是"驱动不兼容"，第一直觉是驱动版本与 Vulkan loader 不匹配。
且 `libGLX_nvidia.so.0` **dlopen 已成功**、`nvgpu_env_check` 报 **OK**、
`VK_DRIVER_FILES` 与 `__EGL_VENDOR_LIBRARY_DIRS` 都已设 —— 看起来一切就绪。

**真因**：开 `VK_LOADER_DEBUG=all` 才拿到真话：
```
ERROR: loader_scanned_icd_add: Could not get 'vkCreateInstance'
       via 'vk_icdGetInstanceProcAddr' for ICD libGLX_nvidia.so.0
ERROR: vkCreateInstance: Found no drivers!
```
**dlopen 成功但全局入口点返回 NULL。** guest rootfs 缺 **libglvnd**
（`libEGL.so.1` / `libGLdispatch.so.0`）—— ICD 的 EGL 侧要经 GLVND 找到 NVIDIA vendor，
缺了它入口点就是 NULL。

**这正是 `scripts/rig/guest/guest-nvidia-env.sh` 注释预言的**：
> "dlopen succeeds, vk_icdGetInstanceProcAddr resolves, and then every global
> entrypoint comes back NULL … the loader reports ERROR_INCOMPATIBLE_DRIVER —
> **which reads like a version problem and is not one**. No ioctl is ever issued,
> so the backend log is empty and a trace diff shows nothing."

**修法**：`dnf --installroot ... install libglvnd-egl libglvnd-glx libglvnd-opengl libglvnd`。
修好后 **全 PASS，`red=11858 blue=53678 other=0` 精确命中回归基准**。

**对应讲次**：**S9**（数据面）、S2（库分层）。
**教训**：**通用错误码不指名根因。`VK_LOADER_DEBUG=all` 才给真话。**
且"backend 日志全空"本身就是线索 —— **一个 ioctl 都没发出去**。

---

### D5. `uvmprobe` 第 7 项 EBADF：不是 bug，是 backend 在做正确的事

**症状**：`UVM_REGISTER_GPU` 返回 -1，errno 9 (EBADF)。

**误导性表象**：像是 fd 翻译坏了。但其余 fd 相关用例（错 kind、未开的 fd）**都正确拒绝**。

**真因**：backend 日志
```
UVM 0x25 refused: client 0x0 at byte 28 was not made on descriptor 1
```
探针 `memset(&reg, 0, ...)` 后只填 `rmCtrlFd`，**client handle 留 0**。
`device/src/nvidia/uvm.rs:324-331` 校验 `vram.issued(guest, client)` ——
**client 必须是 RM 在该文件上真实签发过的**。0 从未签发 → 拒绝。

探针期望"UUID 全零 → UVM 回 RM 错误 → 有应答即说明调用被携带"，
但**当前 backend 在携带之前就拦下了**。属**探针与 backend 的版本 skew**。

**对应讲次**：**S13 §3.1**（`FdSlot.handle` 不上线给 guest、专供 backend 校验）、S15。
**教训**：**测试失败不一定是被测系统错了 —— 也可能是测试的期望过时。**
此处失败反而**实证了讲义论断**：两边结构体是投影关系而非镜像。

---

## E 组：脚本与流程（3 个）

### E1. `stage-guest.sh` 找不到文件

**症状**：`install: cannot stat '.../scripts/rig/image/guest-nvidia-env.sh'`

**真因**：**脚本路径 bug** —— 它在 `scripts/rig/image/` 找，但该文件在 `scripts/rig/guest/`。

**修法**：手工 stage（`05-guest-rootfs.sh` 内已有回退分支）。

**教训**：项目脚本也会有 bug。**失败时读脚本，不要假设自己用错了。**

---

### E2. `pkill -f` 把自己的 SSH 会话杀了

**症状**：远程命令 exit 255，无输出。

**真因**：`pkill -f "vhost-user-nvgpu --socket"` 的模式**匹配到 SSH 自身的命令行**
（因为命令行里含该字符串），把自己杀了。

**修法**：用 `pkill -x vhost-user-nvgpu`（精确进程名）。

**教训**：**`pkill -f` 的模式会匹配自己的命令行。**

---

### E3. `cd X && cmd &` 的 cd 不影响后续命令

**症状**：`cd /root/lab && nohup ./x.sh > log 2>&1 & sleep 2; head log` 报 log 不存在。

**真因**：`cd X && A &` 把**整个 `cd X && A` 放进子 shell**，
`cd` 只在子 shell 生效，后续 `head` 仍在原 cwd。

**修法**：用绝对路径。

**教训**：**`&` 的优先级低于 `&&`，会把它左边整个列表背景化。**

---

### E4. `grep | head` 在 `set -o pipefail` 下静默早退

**症状**：脚本 exit **141**，只输出前几节就停。

**真因**：`head` 提前关闭管道 → 上游 `grep` 收 **SIGPIPE(13)** → 128+13=141 →
`pipefail` 判整条管线失败 → `set -e` 退出。

**修法**：所有以 `head` 结尾的管线加 `|| true`，或用 `grep -m N`。

**对应讲次**：S5 实验脚本曾实际踩到。
**教训**：**141 = SIGPIPE。`pipefail` + `head` 是经典陷阱。**

---

## 附：PID 1 的两个坑（合并自 B3 与冒烟调试）

| 坑 | 症状 | 修法 |
|---|---|---|
| PID 1 退出 | `Kernel panic - not syncing: Attempted to kill init! exitcode=0x0` | 结尾**无限 sleep**，由 VMM 超时收割 |
| PID 1 无 PATH | `insmod: command not found` | 显式 export PATH |
| 探针 `exec >/dev/console` | 输出看不到（console 可能是 hvc0） | **落盘到 rootfs 文件**，跑完挂载读取 |

**落盘是最可靠的观测方式** —— 它不依赖任何 console 路由是否正确。

---

## 总结：这类失败的共同结构

```
症状（通用、误导）
   ↓ 第一直觉归因 ← 通常是错的
   ↓ 逐一排除（可能全对，但方向错）
   ↓ **换一个能拿到真因的观测手段**
       dlerror() / grep -a / 落盘 / 读 build.rs / readelf / nm
   ↓ 真因（具体、往往意外）
   ↓ 修法（可能修环境而非修代码）
```

**课程主线反复强调的"静默失败"，在这 14 个案例里出现了 14 次。
这不是巧合 —— 它是系统软件的常态。**