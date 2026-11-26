#!/usr/bin/env python3
"""
⚠️⚠️ **已撤销 —— 不要应用。保留作为反面教材。** ⚠️⚠️

与 apply-host-minor-patch.py 配套，两者都已撤销。
**正确修法是重载 nvidia 模块让 minor 归 0,1,2，无需任何代码补丁。**
详见 TROUBLESHOOTING.md 的 **D3** 案例。

--- 以下为原始说明（仅作历史记录）---

补丁 2：backend 打开 host GPU 节点时用**真实 minor**，而非 guest 索引。

配套 apply-host-minor-patch.py（那个改 config 里报给 guest 的 minor）。

**为什么两个都要**：
  device/src/nvidia/mod.rs:61-66 的 device_path_with 直接
      DeviceKind::Gpu(n) => format!("/dev/nvidia{n}")
  用的是 **guest 侧索引 n**，完全不看 GpuSlot.minor。
  所以只改 host.rs 不够 —— open 仍去开 /dev/nvidia0。

本机实测：host 真实 minor 是 1、2（/dev/nvidia0 与 nvidia3 是陈旧失效节点，
open 返回 ENODEV）。guest 索引 0/1 → 必须映射到 host minor 1/2。

本补丁让 device_path_with 按 PCI 地址排序读 /proc/driver/nvidia/gpus/*/information
的 "Device Minor:"（与 host.rs::gpu_slots 同一排序规则），用第 n 个的真实 minor。
读不到则回退 n（保持原行为）。

用法：./apply-device-path-patch.py <virtio-nvgpu 目录>
幂等。
"""
import sys
from pathlib import Path

OLD = """        DeviceKind::Gpu(n) => {
            if n >= MAX_GPU as u32 {
                return Err(DeviceError::GpuIndexOutOfRange(n));
            }
            format!("/dev/nvidia{n}")
        }"""

NEW = """        DeviceKind::Gpu(n) => {
            if n >= MAX_GPU as u32 {
                return Err(DeviceError::GpuIndexOutOfRange(n));
            }
            // The guest indexes GPUs from zero; the host's /dev/nvidiaN uses
            // the minor the kernel assigned, which is not the index on a host
            // with stale nodes. Read the real minor in the same PCI order
            // host::gpu_slots uses, and fall back to the index if unreadable.
            let minor = host_gpu_minors()
                .get(n as usize)
                .copied()
                .unwrap_or(n);
            format!("/dev/nvidia{minor}")
        }"""

HELPER = """
/// The host's real GPU minors, in PCI-address order (same order as
/// `host::gpu_slots`). Empty if /proc is unreadable, in which case callers
/// fall back to the guest index -- the previous behaviour.
fn host_gpu_minors() -> Vec<u32> {
    let root = std::path::Path::new("/proc/driver/nvidia/gpus");
    let Ok(entries) = std::fs::read_dir(root) else {
        return Vec::new();
    };
    let mut addrs: Vec<String> = entries
        .filter_map(|e| e.ok())
        .filter(|e| e.path().is_dir())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    addrs.sort();
    addrs
        .iter()
        .map(|addr| {
            std::fs::read_to_string(root.join(addr).join("information"))
                .ok()
                .and_then(|info| {
                    info.lines().find_map(|l| {
                        l.trim()
                            .strip_prefix("Device Minor:")
                            .and_then(|r| r.trim().parse::<u32>().ok())
                    })
                })
                .unwrap_or(u32::MAX)
        })
        .filter(|m| *m != u32::MAX)
        .collect()
}

"""

ANCHOR = "fn device_path_with(device_type: u32, dri: &[DriDevice]) -> Result<CString> {"


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    f = Path(sys.argv[1]) / "device/src/nvidia/mod.rs"
    if not f.exists():
        print(f"FAIL: 缺 {f}")
        return 1
    t = f.read_text()
    if "host_gpu_minors" in t:
        print("已含补丁，跳过")
        return 0
    if OLD not in t:
        print("FAIL: 找不到 Gpu(n) 分支（上游可能已改）")
        return 1
    if ANCHOR not in t:
        print("FAIL: 找不到 device_path_with 定义")
        return 1
    t = t.replace(OLD, NEW, 1)
    t = t.replace(ANCHOR, HELPER.lstrip("\n") + ANCHOR, 1)
    f.write_text(t)
    print(f"已打补丁: {f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())