# S2 实验：预期输出与判读

**Tier 1（裸机）** · 全部只读，不改动系统
脚本：[`labs/baremetal/s02-userland-stack/run.sh`](../../../labs/baremetal/s02-userland-stack/run.sh)

## 前置

只需 `export PATH=/usr/local/cuda/bin:$PATH` + `strace`/`lspci`（本机均有）。**无需安装。**

```sh
cd labs/baremetal/s02-userland-stack
export PATH=/usr/local/cuda/bin:$PATH
./run.sh              # 默认 BDF=41:00.0
./run.sh C1:00.0      # 换另一张 T4
```

## 预期输出（2026-11-26 实测，Tesla T4 / 595.99.02 / CUDA 13.2）

```
=== 编译一个最小 CUDA 程序 ===
h[31]=31.0

=== ① ldd：动态依赖里有 GPU 库吗？ ===
	linux-vdso.so.1
	librt.so.1 => /lib64/librt.so.1
	libpthread.so.0 => /lib64/libpthread.so.0
	libdl.so.2 => /lib64/libdl.so.2
	libstdc++.so.6 => /lib64/libstdc++.so.6
	libm.so.6 => /lib64/libm.so.6
	libgcc_s.so.1 => /lib64/libgcc_s.so.1
	libc.so.6 => /lib64/libc.so.6
	/lib64/ld-linux-x86-64.so.2
---  grep cuda|nvidia ---
(无匹配 —— 这是预期：cudart 静态链接)

=== ② LD_DEBUG=libs：运行时真实加载 ===
calling init: /lib64/libcuda.so.1
find library=libcuda.so.1

=== ③ libvulkan_nvidia.so 存在吗？ ===
ldconfig 匹配数: 0
find 结果（空=不存在）:

=== ④ 真实 Vulkan ICD ===
--- /etc/vulkan/icd.d ---
nvidia_icd.json
{
    "file_format_version" : "1.0.1",
    "ICD": {
        "library_path": "libGLX_nvidia.so.0",
        "api_version" : "1.4.329"
    }
}

=== ⑤ BAR vs 显存（BDF=41:00.0）===
41:00.0 3D controller: NVIDIA Corporation TU104GL [Tesla T4] (rev a1)
	Memory at b5000000 (32-bit, non-prefetchable) [size=16M]
	Memory at 38be80000000 (64-bit, prefetchable) [size=256M]
	Memory at 38beb0000000 (64-bit, prefetchable) [size=32M]
--- 物理显存 ---
15360 MiB
15360 MiB

=== ⑥ 设备节点 ===
/dev/dri/renderD129  /dev/dri/renderD130
/dev/nvidia0  /dev/nvidia1  /dev/nvidia2  /dev/nvidia3
/dev/nvidiactl  /dev/nvidia-modeset
/dev/nvidia-uvm  /dev/nvidia-uvm-tools
/dev/nvidia-caps: nvidia-cap1 nvidia-cap2
--- GPU 张数 vs nvidiaN 节点数 ---
2
4
```

## 判读：什么算通过

| # | 判据 | 说明 |
|---|---|---|
| ① | `ldd` 输出**无** cuda/nvidia 库 | cudart 静态链接。**这是预期，不是编译错误** |
| ② | `LD_DEBUG` 出现 `find library=libcuda.so.1` | libcuda 由 dlopen 加载 → **它就是 537 个 ioctl 的发出者** |
| ③ | `libvulkan_nvidia` 匹配数 **0**，find 为空 | **确认 `ARCHITECTURE.md:10` 表述错误** |
| ④ | ICD `library_path` = **`libGLX_nvidia.so.0`** | 与本项目代码 `device/src/userspace.rs:840, 918-929` 一致 |
| ⑤ | BAR1(Region 1) **≪** 显存；**无 Region 2** | 本机 256 MiB vs 15360 MiB = **1/60** |
| ⑥ | 节点齐全；GPU 数与 nvidiaN 数**可能不等** | 本机 2 卡 vs 4 节点 |

**绝对值不是判据**：BAR 尺寸、显存、节点数、ICD api_version 都随硬件/驱动变化。**不变的是四条性质**：ldd 看不见、libcuda 靠 dlopen、BAR1 是孔径、Region 2 被 64 位 BAR 占掉。

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| ① `ldd` **有** libcudart | 用了 `-cudart shared` 编译 | 正常，改判据为"libcudart 在但 libcuda 不在" |
| ② 无 `find library=libcuda` | 程序未真正调 CUDA API；或 LD_DEBUG 输出被吞 | 确认 `cudaMalloc` 真执行；检查 `LD_DEBUG_OUTPUT` 路径可写 |
| ③ **找到了** libvulkan_nvidia.so | 该驱动版本/发行版确实提供了此名 | 记录版本，与讲义 §3.2 的断言对照 —— **这本身是有价值的发现** |
| ④ ICD 在 `/usr/share/vulkan/icd.d` | 发行版差异 | 两处都查（脚本已覆盖） |
| ⑤ 看到 Region 2 | 该卡 BAR1 是 32 位 | 记录卡型号；命名陷阱只适用于 64 位 BAR1 |
| ⑤ BAR1 ≈ 显存 | 开了 Resizable BAR / large BAR | 正常，见讲义 §2.4（ogkm `nv-pci.c:189-235`） |
| ⑥ 节点数 == GPU 数 | 该主机 minor 号恰好连续 | 正常，不具普遍性 |

## 方法论示范：文档也是待验证的断言

子实验 ③④ 是课程的方法论样板：

- `ARCHITECTURE.md:10` 写 "the real `libvulkan_nvidia.so`"
- 本项目代码（`device/src/userspace.rs:840, 918-929`）表明这是**行文简称，照它找文件会找不到**
- **真机验证：确实不存在，真实 ICD 是 `libGLX_nvidia.so.0`**

三步：读断言 → 读质疑 → **自己验**。课程后续所有"文档说 X"的地方，都鼓励这样验一遍。

## 与其他讲次的衔接

- `libcuda.so` 是唯一对内核说话的库 → **S3** 讲它与内核的契约
- `RM_MAP_MEMORY`(0x4E) 返回 BAR1 内偏移、write-combine 必需 → **S9**
- minor 号不是 GPU 序号、guest 要按 backend 给的 `gpu_slots[i].minor` 建节点 → **S9**（假 PCI）
- `/sys/module/nvidia_modeset/initstate` 是**门而非装饰**，缺失则 Vulkan 静默失败 → **S9**
- 用户态/内核态必须同版本（`NV_ESC_CHECK_VERSION_STR`）→ **S16**