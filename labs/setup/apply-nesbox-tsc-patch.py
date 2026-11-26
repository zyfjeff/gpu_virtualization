#!/usr/bin/env python3
"""
应用 nesbox TSC CPUID 补丁（按锚点字符串精确插入，不依赖行号）。

为什么需要：见 patches/nesbox-tsc-cpuid.patch 的说明。
guest 无 PIT/HPET/PMTIMER 且 KVM supported CPUID 不含 0x15/0x16 →
无 TSC 频率 → 无定时器中断 → 启动挂住。

用法：./apply-nesbox-tsc-patch.py <nesbox 目录>
幂等：已打过则跳过。
"""
import sys
from pathlib import Path

FUNC = '''
/// Expose the host's TSC frequency leaves (0x15 / 0x16) to the guest.
///
/// nesbox emulates no PIT / HPET / PMTIMER, so a guest that cannot read the
/// TSC frequency from CPUID has no way to calibrate its LAPIC timer, and
/// therefore no timer interrupt: it hangs right after
/// "tsc: Marking TSC unstable due to could not calculate TSC khz".
///
/// KVM's supported CPUID set does not carry 0x15/0x16, so they are read from
/// the host directly and injected. When 0x15.ecx (crystal Hz) is zero -- as
/// it is on many Xeon parts -- it is derived from 0x16's base and bus MHz,
/// which is the same relation the SDM gives: TSC = crystal * ebx / eax.
pub fn patch_tsc_frequency(cpuid: &mut CpuId) {
    let (h15a, h15b, h15c) = unsafe {
        let r = std::arch::x86_64::__cpuid_count(0x15, 0);
        (r.eax, r.ebx, r.ecx)
    };
    let (h16a, h16c) = unsafe {
        let r = std::arch::x86_64::__cpuid_count(0x16, 0);
        (r.eax, r.ecx)
    };
    let base_mhz = h16a & 0xffff;
    let bus_mhz = h16c & 0xffff;

    if h15a == 0 || h15b == 0 {
        log::warn!("cpuid: host has no usable 0x15 ratio; guest TSC calibration may fail");
        return;
    }

    let crystal = if h15c != 0 {
        h15c
    } else if base_mhz != 0 {
        ((base_mhz as u64 * 1_000_000 * h15a as u64) / h15b as u64) as u32
    } else {
        0
    };

    set(cpuid, 0x15, 0, Reg::Eax, h15a);
    set(cpuid, 0x15, 0, Reg::Ebx, h15b);
    set(cpuid, 0x15, 0, Reg::Ecx, crystal);
    set(cpuid, 0x15, 0, Reg::Edx, 0);

    set(cpuid, 0x16, 0, Reg::Eax, h16a);
    set(cpuid, 0x16, 0, Reg::Ebx, 0);
    set(cpuid, 0x16, 0, Reg::Ecx, h16c);
    set(cpuid, 0x16, 0, Reg::Edx, 0);

    // The guest only reads leaves up to what leaf 0 advertises.
    let max_basic = get(cpuid, 0, 0, Reg::Eax);
    if max_basic < 0x16 {
        set(cpuid, 0, 0, Reg::Eax, 0x16);
    }

    log::info!(
        "cpuid: TSC leaves exposed: 0x15 {}/{}/{} Hz, 0x16 base {} MHz bus {} MHz",
        h15b, h15a, crystal, base_mhz, bus_mhz
    );
}

'''

ANCHOR_FN = "/// Level types for leaves 0xb / 0x1f, as the SDM numbers them."
CALL = "            crate::cpuid::patch_tsc_frequency(&mut cpuid);\n"
ANCHOR_CALL = "            if machine.dedicated && !crate::cpuid::advertise_dedicated(&mut cpuid)"


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    root = Path(sys.argv[1])
    cpuid = root / "vmm/src/cpuid.rs"
    vm = root / "vmm/src/vm.rs"
    for f in (cpuid, vm):
        if not f.exists():
            print(f"FAIL: 缺 {f}")
            return 1

    t = cpuid.read_text()
    if "patch_tsc_frequency" in t:
        print(f"cpuid.rs 已含补丁，跳过")
    else:
        if ANCHOR_FN not in t:
            print(f"FAIL: cpuid.rs 找不到锚点: {ANCHOR_FN}")
            return 1
        t = t.replace(ANCHOR_FN, FUNC.lstrip("\n") + ANCHOR_FN, 1)
        cpuid.write_text(t)
        print(f"cpuid.rs: 已插入 patch_tsc_frequency")

    v = vm.read_text()
    if "patch_tsc_frequency" in v:
        print("vm.rs 已含调用，跳过")
    else:
        if ANCHOR_CALL not in v:
            print(f"FAIL: vm.rs 找不到锚点")
            return 1
        v = v.replace(ANCHOR_CALL, CALL + ANCHOR_CALL, 1)
        vm.write_text(v)
        print("vm.rs: 已插入调用")

    print("补丁应用完成。重新 cargo build --release")
    return 0


if __name__ == "__main__":
    sys.exit(main())