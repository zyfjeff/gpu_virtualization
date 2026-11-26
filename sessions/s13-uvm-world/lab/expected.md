# S13 实验：预期输出与判读

## Tier 1：观察 UVM 的独立编号空间

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh
```

**注意**：sniffer 只解码 `type=='F'`，**UVM 的 ioctl type 不是 'F'**，所以不会被它记录。要用 strace 看：

```sh
strace -f -e trace=ioctl -o /tmp/uvm.txt ./your_cuda_program
grep -v "0x46" /tmp/uvm.txt | head -20      # 非 'F' 的里面找 UVM
```

对照 `gen/src/uvm/v595_71_09.rs` 的 `CMD` 表认命令。

### 延伸：验证两个编码陷阱

写个小程序直接发 UVM ioctl：

```c
int fd = open("/dev/nvidia-uvm", O_RDWR);
/* UVM_INITIALIZE = 0x30000001 的完整 ioctl 号 */
/* 用 strace 抓，验证 _IOC_SIZE 字段确实是 0x3000 */
```

**预期**：`_IOC(_IOC_READ|_IOC_WRITE, <type>, 0x01, 0x3000)` —— size 字段是 **0x3000**，而真实参数只有几十字节。

**判读**：能指出 size 字段是上界而非真值，且 `UVM_INITIALIZE`(0x30000001) 与 `UVM_RESERVE_VA`(1) 的 `_IOC_NR` 都是 1。

## Tier 2（已真跑，6/7）：复用项目探针

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-uvm.sh
```

探针：`scripts/rig/guest/rig-probe-uvm.sh` + `uvmprobe.c`

### 通过判据（`scripts/rig/README.md` 原文）

> `rig-probe-uvm.sh` | **7 of 7 UVM calls**

### 要观察的点

| 观察点 | 预期 |
|---|---|
| 7 个 UVM 调用全过 | 表驱动 size/fd 翻译正确 |
| guest dmesg | `the host release takes %d UVM call(s)` |
| backend 日志 | `GET_SYS_FILES: N UVM command(s), M carrying a descriptor` |
| `UVM_INITIALIZE` flags | backend 改写成 **sharing on / HMM off / pageable off** |

### ⚠️ caps 陷阱（rig README 专门警告）

```sh
# 故意去掉 compute
BACKEND_ARGS="--caps graphics,video,utility" ./scripts/rig/rig.sh probe rig-probe-cuda.sh
```

**预期**：backend 拒绝 `/dev/nvidia-uvm`，CUDA 报 **`CUDA_ERROR_UNKNOWN`**。

**判读**：**这个错误名不指任何具体原因**。先查 caps，再当 bug。

`vhost-user-nvgpu --help` 实测默认值就是 `graphics,video,utility` —— **compute 默认关闭**。

### 延伸

| 实验 | 预期 |
|---|---|
| 发一个表里没有的 UVM 号 | guest `-ENOTTY`（"is not one the host release takes"） |
| 发 `arg=0` 的 `UVM_DEINITIALIZE` | 走零 buffer 分支，仍成功 |
| 对照 535 与 615 的 InitFlags | 535 无 pageable bit，backend 走 `pageable_must_be_off` |

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| `CUDA_ERROR_UNKNOWN` | **caps 缺 compute** | 先查 caps |
| 7 个调用有失败 | 表没到位 / VMM 未提供 aperture(shm id 2) | 查 guest dmesg 的 UVM aperture 行；**CUDA 需要 VMM 提供 aperture** |
| strace 看不到 UVM ioctl | 程序没真用 UVM | 确认用了 `cudaMallocManaged` 或 UVM API |
| sniffer 无 UVM 记录 | **预期** —— 它只解码 type 'F' | 用 strace |

## ✅ T2 实测结果（2026-11-26，已真跑）

```
PASS   UVM_INITIALIZE                               rc=0 rmStatus=0x0
PASS   pageable memory access is off                rc=0 rmStatus=0x0 pageable=0
FAIL   a control descriptor is carried through      rc=-1 errno=9
PASS   a descriptor of the wrong kind is refused    rc=-1 errno=9
PASS   a descriptor this VM never opened is refused rc=-1 errno=9
PASS   a command no release defines is refused      rc=-1 errno=25
PASS   UVM_DEINITIALIZE                             rc=0 errno=0
uvmprobe: 1 failed
```

**6/7 PASS**（rig README 的判据是 7/7，**尚差一项**）。

| 实测 | 印证讲义 |
|---|---|
| `UVM_INITIALIZE` rmStatus=0 | 表驱动 size 正确 |
| **`pageable=0`** | **backend 强制改写 flags**（`InitFlags::ours()`，§3.4）——活体证据 |
| 错 kind / 本 VM 未开的 fd → **errno 9 (EBADF)** | 三种 fd kind 的校验（§3.2） |
| 未定义命令 → **errno 25 (ENOTTY)** | `nvgpu_find_uvm_cmd` 查不到即拒（§3.3） |
| `UVM_DEINITIALIZE` rc=0 | **arg==0 走零 buffer 分支**（§3.3） |

**唯一失败**："a control descriptor is carried through"，errno 9 (EBADF)。

### 已定位真因（2026-11-26）：**backend 正确拒绝，探针期望过宽**

backend 日志：
```
WARN device::nvidia::ioctl] UVM 0x25 refused:
     client 0x0 at byte 28 was not made on descriptor 1
```

`UVM_REGISTER_GPU`(0x25) 的参数里除 `rmCtrlFd` 外还有一个 **client handle**（byte 28）。
探针 `memset(&reg, 0, ...)` 后只填了 `rmCtrlFd`，**client 留 0**。

backend 在 `device/src/nvidia/uvm.rs:324-331` 校验：
```rust
// UVM hands the pair to RM, and RM resolves the client through the file.
// A client made on another of this VM's files, or one RM never issued here
// at all, is a different call than the one checked above.
if let Some(at) = slot.handle {
    let client = ...;
    if !self.vram.issued(guest, client) {
        return Err(format!("client {client:#x} at byte {at} was not made on descriptor {guest}"));
    }
}
```

**client 0 从未被 RM 签发 → 拒绝。这是 backend 在做正确的事。**

探针注释期望的是"UUID 全零 → UVM 回一个 RM 错误 → 有应答就说明调用被携带过去了"，
但**当前 backend 在携带之前就拦下了**，因为 client 校验先于转发。

> **这恰好实证了讲义 §3.1 的论断**：`FdSlot.handle`（client handle 的偏移）
> **不上线给 guest**，正是留给 backend 做这个校验的。
> 两边结构体是**投影关系而非镜像** —— 此处得到活体验证。

**结论**：6/7 不是环境缺陷，是**探针与 backend 的版本 skew**。
其余 6 项（含全部拒绝类）PASS，fd kind 判别与未知命令拒绝均正确。
**讲义保留 7/7 为 rig 原判据，并标注本环境实测 6/7 及其真因。**

backend 侧：`GET_SYS_FILES: 68 UVM command(s), 7 carrying a descriptor`。

## ✅ CUDA 端到端实测（2026-11-26，10/10 PASS）

`cudaprobe`（`cudaprobe.dyn.c` 动态编译）在 guest 里 **10/10 全 PASS**：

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

**精确匹配 rig README 判据**："10 of 10, ending in a 1 MiB round trip with 0 bytes different"。

**意义**：闭源 `libcuda.so` 原封不动在 guest 里跑，经 virtio-nvgpu 转发到 host，
**真实 GPU 完成 1 MiB 往返且逐字节一致**。这是 S1 第一性原理推导的端到端实证。

注意 `count=3` —— host 实为 **3 张 T4**（初测只见 2 张，因陈旧 minor 节点掩盖了一张，
重载 nvidia 模块后全现，见 `SETUP.md` 阻塞 #14）。

## 环境状态

**T2 已就绪**，见 [`SETUP.md`](../../../SETUP.md)。CUDA **10/10**、UVM **6/7**。

## 与其他讲次

- managed memory 为什么不行 → **S14**
- aperture 映射 → **S9**
- 表从哪来（GET_SYS_FILES section 4）→ **S16**
- caps 门 → **S15**