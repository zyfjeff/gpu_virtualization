#!/usr/bin/env python3
"""
⚠️⚠️ **已撤销 —— 不要应用。保留作为反面教材。** ⚠️⚠️

本补丁与 apply-device-path-patch.py 曾用于修 host 陈旧 minor 节点问题，
但**反而造成回归**（guest 节点名按索引、guest proc 报 host minor，NVML 错位）。
**正确修法是重载 nvidia 模块让 minor 归 0,1,2，无需任何代码补丁。**
最终 T2 用**原始未修改代码**跑通（CUDA 10/10）。

详见 TROUBLESHOOTING.md 的 **D3** 案例与 SETUP.md 阻塞 #14。
保留此文件是为了展示"修环境 vs 修代码"的判断过程。

--- 以下为原始说明（仅作历史记录）---

补丁：backend 从 information 文件读真实 Device Minor，而非用枚举索引。

**为什么需要（实测 2026-11-26，实验机 2×T4）**：

device/src/host.rs:85-89 原文注释已经预言了这个失败：

    // The index is the minor only because the kernel numbers
    // /dev/nvidiaN in the same PCI order it lists these directories in.
    // A host where that stops being true needs the minor read from the
    // device node instead, and this is the line that would change.
    GpuSlot::new(addr, minor as u32, &info)

本机实际情况：
    /proc/driver/nvidia/gpus/0000:41:00.0/information → Device Minor: 1
    /proc/driver/nvidia/gpus/0000:c1:00.0/information → Device Minor: 2
    /dev/nvidia0 与 /dev/nvidia3 是**陈旧失效节点**（open 返回 ENODEV）
    可用节点是 /dev/nvidia1 与 /dev/nvidia2

于是 backend 用索引 0/1 当 minor → 去开 /dev/nvidia0 → ENODEV →
guest 里 open("/dev/nvidia0") 失败，osdescprobe 等探针跑不了。

本补丁改为解析 information 里的 "Device Minor:" 行；解析不到则回退索引
（保持原行为，不引入新的失败模式）。

用法：./apply-host-minor-patch.py <virtio-nvgpu 目录>
幂等。
"""
import re
import sys
from pathlib import Path

OLD = """            // The index is the minor only because the kernel numbers
            // /dev/nvidiaN in the same PCI order it lists these directories in.
            // A host where that stops being true needs the minor read from the
            // device node instead, and this is the line that would change.
            GpuSlot::new(addr, minor as u32, &info)"""

NEW = """            // Read the real minor from the information file. The index is
            // only correct while the kernel numbers /dev/nvidiaN in the same
            // PCI order it lists these directories in -- a host with stale
            // nodes (e.g. minors 1,2 live while 0,3 are dead) breaks that, and
            // the backend then opens a node that returns ENODEV.
            let real_minor = info
                .lines()
                .find_map(|l| {
                    let rest = l.trim().strip_prefix("Device Minor:")?;
                    rest.trim().parse::<u32>().ok()
                })
                .unwrap_or(minor as u32);
            GpuSlot::new(addr, real_minor, &info)"""


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    f = Path(sys.argv[1]) / "device/src/host.rs"
    if not f.exists():
        print(f"FAIL: 缺 {f}")
        return 1
    t = f.read_text()
    if "real_minor" in t:
        print("已含补丁，跳过")
        return 0
    if OLD not in t:
        print("FAIL: 找不到目标代码块（上游可能已改）")
        return 1
    f.write_text(t.replace(OLD, NEW, 1))
    print(f"已打补丁: {f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())