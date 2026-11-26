#!/bin/sh
# 实验 0 冒烟探针：在 guest 里作为 init(PID 1) 运行，确认能看到 GPU。
#
# 由 nesbox boot_args `init=/opt/nvgpu/smoke.sh` 指定。
#
# **两个实测坑（2026-11-26）**：
#  1. PID 1 退出 → `Kernel panic - not syncing: Attempted to kill init!`
#     所以结尾**不能 exit**，改为无限 sleep，由 VMM 超时收割。
#  2. 内核 console 是 ttyS0（见 boot_args），但 /dev/console 可能指向 hvc0。
#     所以输出**显式重定向到 /dev/ttyS0**，否则看不到探针输出。
#
# 另：guest 无 PIT/HPET，需 nesbox 暴露 CPUID 0x15/0x16 才能启动
#     （见 labs/setup/patches/nesbox-tsc-cpuid.patch）。

# **实测坑（2026-11-26）**：作为 PID 1 启动时内核只给 HOME=/ 与 TERM=linux，
# **PATH 未设置** → insmod/lsmod 在 /sbin 里却报 command not found。必须显式设。
export PATH=/sbin:/usr/sbin:/bin:/usr/bin:/usr/local/sbin:/usr/local/bin

# 输出同时写：ttyS0、console、以及 rootfs 上的文件（决定性证据，跑完可挂载读取）
# 不用 exec 重定向（若设备节点此刻不存在会导致 shell 直接退出）
LOG=/smoke.log
: > "$LOG" 2>/dev/null
say() {
    echo "$@" >> "$LOG" 2>/dev/null
    echo "$@" > /dev/ttyS0 2>/dev/null
    echo "$@" > /dev/console 2>/dev/null
}

say "=== GUEST SMOKE: start ==="
say "--- uname ---"
uname -a >> "$LOG" 2>&1

mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null

say "--- insmod virtio_gpu_nv ---"
if [ -f /opt/nvgpu/virtio_gpu_nv.ko ]; then
    insmod /opt/nvgpu/virtio_gpu_nv.ko >> "$LOG" 2>&1
    say "insmod exit=$?"
else
    say "MODULE MISSING: /opt/nvgpu/virtio_gpu_nv.ko"
    ls -l /opt/nvgpu/ >> "$LOG" 2>&1
fi

say "--- lsmod ---"
lsmod >> "$LOG" 2>&1

say "--- device nodes ---"
ls -l /dev/nvidia* /dev/dri/render* >> "$LOG" 2>&1 || say "NO NODES"

say "--- dmesg: virtio-gpu-nv ---"
dmesg 2>/dev/null | grep -i "virtio-gpu-nv" >> "$LOG" 2>&1

say "--- mount virtiofs share ---"
mkdir -p /mnt/nvidia
mount -t virtiofs nvidia /mnt/nvidia >> "$LOG" 2>&1
say "mount exit=$?"
ls /mnt/nvidia >> "$LOG" 2>&1

if [ -f /opt/nvgpu/guest-nvidia-env.sh ]; then
    . /opt/nvgpu/guest-nvidia-env.sh
    nvgpu_env_check >> "$LOG" 2>&1
fi

say "--- nvidia-smi ---"
say "LD_LIBRARY_PATH=$LD_LIBRARY_PATH"
say "VK_DRIVER_FILES=$VK_DRIVER_FILES"
ls -l /mnt/nvidia/lib/libnvidia-ml* >> "$LOG" 2>&1
if [ -x /mnt/nvidia/bin/nvidia-smi ]; then
    # 显式再设一次，排除 source 未生效的可能
    LD_LIBRARY_PATH=/mnt/nvidia/lib /mnt/nvidia/bin/nvidia-smi >> "$LOG" 2>&1
    say "nvidia-smi exit=$?"
else
    say "nvidia-smi not at /mnt/nvidia/bin/"
    find /mnt/nvidia -maxdepth 3 -name "nvidia-smi" >> "$LOG" 2>&1
fi

say "--- 隔离测试：把 nvml 库拷到 guest 本地 ext4 再跑 ---"
mkdir -p /locallib
cp -a /mnt/nvidia/lib/libnvidia-ml.so* /locallib/ 2>>"$LOG"
ls -l /locallib >> "$LOG" 2>&1
LD_LIBRARY_PATH=/locallib /mnt/nvidia/bin/nvidia-smi --query-gpu=name,driver_version --format=csv,noheader >> "$LOG" 2>&1
say "local-lib nvidia-smi exit=$?"

say "--- 全量拷到本地再跑（排除 virtiofs 可执行映射问题）---"
mkdir -p /localnv
cp -a /mnt/nvidia/lib /localnv/ 2>>"$LOG"
cp -a /mnt/nvidia/bin /localnv/ 2>>"$LOG"
LD_LIBRARY_PATH=/localnv/lib /localnv/bin/nvidia-smi >> "$LOG" 2>&1
say "full-local nvidia-smi exit=$?"

say "--- dlopen 真因诊断 ---"
if [ -x /opt/nvgpu/dlopen-probe ]; then
    LD_LIBRARY_PATH=/mnt/nvidia/lib /opt/nvgpu/dlopen-probe \
        libnvidia-ml.so libnvidia-ml.so.1 libcuda.so.1 libGLX_nvidia.so.0 >> "$LOG" 2>&1
    say "dlopen-probe exit=$?"
else
    say "dlopen-probe 未 staged"
fi

say "=== GUEST SMOKE: done ==="
sync

# PID 1 不能退出（否则 kernel panic）。挂住等 VMM 超时收割。
while true; do sleep 3600; done