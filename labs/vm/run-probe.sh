#!/bin/sh
# 课程通用探针 wrapper：在 guest 里作为 init 运行任意 rig 探针，并把输出落盘。
#
# 为什么需要：项目原生探针用 `exec >/dev/console`，而 nesbox 下 /dev/console
# 可能指向 hvc0 而非我们捕获的 ttyS0，导致输出看不到。落盘是决定性证据。
#
# 用法（由 06-verify.sh 的 PROBE 参数指定）：
#   init=/opt/nvgpu/run-probe.sh
# 环境变量 PROBE_TARGET 指定要跑的探针（默认 rig-probe-osdesc.sh）
#
# 实测坑：PID 1 退出 → kernel panic，所以结尾无限 sleep。

export PATH=/sbin:/usr/sbin:/bin:/usr/bin:/usr/local/sbin:/usr/local/bin
LOG=/probe.log
: > "$LOG"

mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null

TARGET=${PROBE_TARGET:-rig-probe-osdesc.sh}
{
    echo "=== PROBE WRAPPER: target=$TARGET ==="
    uname -a
    echo "--- insmod ---"
    insmod /opt/nvgpu/virtio_gpu_nv.ko 2>&1
    echo "insmod rc=$?"
    echo "--- share ---"
    mkdir -p /mnt/nvidia
    mount -t virtiofs nvidia /mnt/nvidia 2>&1
    echo "mount rc=$?"
    if [ -f /opt/nvgpu/guest-nvidia-env.sh ]; then
        . /opt/nvgpu/guest-nvidia-env.sh
        nvgpu_env_check 2>&1
    fi
    echo "--- run probe binary ---"
    # Vulkan loader 调试：-9 (INCOMPATIBLE_DRIVER) 的真因只有 loader 日志能给
    export VK_LOADER_DEBUG=${VK_LOADER_DEBUG:-all}
    # 直接跑二进制而非 .sh：原生 .sh 会 `exec >/dev/console` 吞掉输出，
    # 且结尾 poweroff -f 会提前终止 VM。
    BIN=${PROBE_BIN:-osdescprobe}
    if [ -x "/opt/nvgpu/$BIN" ]; then
        "/opt/nvgpu/$BIN" 2>&1
        echo "$BIN rc=$?"
    else
        echo "BIN MISSING: /opt/nvgpu/$BIN"
        ls /opt/nvgpu/ 2>&1
    fi
    echo "=== PROBE WRAPPER: done ==="
} >> "$LOG" 2>&1

# 同时尽力往串口写一份
cat "$LOG" > /dev/ttyS0 2>/dev/null

sync
while true; do sleep 3600; done