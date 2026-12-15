#!/usr/bin/env bash
# S12 实验：观测 GSP —— Turing 上它到底活不活跃
#
# Tier 1（裸机，只读）。七个观察：
#   ① nvidia-smi 报的 GSP Firmware Version
#   ② 模块类型（Open vs Proprietary）
#   ③ host 上的固件文件与大小（gsp_tu10x / gsp_ga10x）
#   ④ ogkm 仓库里有没有固件（应没有）
#   ⑤ kernel_gsp.c / rpc.c 行数（与 ogkm 580 对照 → 漂移）
#   ⑥ RPC_QUEUE_COUNT
#   ⑦ EnableGpuFirmware 开关（注意：不是 NV_REG_STR_RM_DISABLE_GSP_FW）
set -euo pipefail

OGKM=${OGKM:-/root/gpu-virt-lab/open-gpu-kernel-modules}

echo "=== ① GSP Firmware Version ==="
nvidia-smi -q 2>/dev/null | grep -i "GSP Firmware Version" | head -4 || echo "(nvidia-smi 无此项)"
echo "判读: **Turing T4 上应报出版本** → 纠正'GSP 是 Ampere+ 才有'的误解"

echo
echo "=== ② 模块类型 ==="
cat /proc/driver/nvidia/version 2>/dev/null | sed -n '1,2p'
echo "判读: 含 'Open Kernel Module' → 开源外壳 + 闭源固件"

echo
echo "=== ③ host 固件文件 ==="
VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | sed -n '1p')
echo "驱动版本: $VER"
ls -lh /lib/firmware/nvidia/"$VER"/ 2>/dev/null | head -8 || echo "(路径不同，试 find)"
echo "--- 本机卡架构对应的固件 ---"
nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | sed -n '1,2p'
echo "判读: Tesla T4 = TU104 → 用 **gsp_tu10x.bin**；gsp_ga10x 是 Ampere，装了但不用"

echo
echo "=== ④ ogkm 里有固件吗（应没有）==="
if [ -d "$OGKM" ]; then
    find "$OGKM" -name "gsp_*.bin" -o -name "ucodes_*.bin" 2>/dev/null | sed -n '1,3p'
    echo "(空 = 不在仓库，随驱动二进制发布，HOST ONLY)"
else
    echo "(ogkm 未克隆: $OGKM)"
fi

echo
echo "=== ⑤ 行数与版本漂移 ==="
if [ -d "$OGKM" ]; then
    KG="$OGKM/src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c"
    RPC="$OGKM/src/nvidia/src/kernel/vgpu/rpc.c"
    [ -f "$KG" ] && wc -l "$KG"
    [ -f "$RPC" ] && wc -l "$RPC"
    echo "对照 ogkm 580.126.20: kernel_gsp.c 5691 行, rpc.c 11650 行"
    echo "判读: 差值即**外壳也在漂移**的证据"
fi

echo
echo "=== ⑥ RPC_QUEUE_COUNT ==="
if [ -d "$OGKM" ]; then
    grep -rn "RPC_QUEUE_COUNT\|RPC_TASK_RM_QUEUE_IDX" \
        "$OGKM/src/nvidia/inc/kernel/gpu/gsp/message_queue.h" 2>/dev/null | sed -n '1,4p'
    echo "判读: 应为 1 —— 只有一条队列"
fi

echo
echo "=== ⑦ EnableGpuFirmware 开关 ==="
grep -i "EnableGpuFirmware\|EnableGsp" /proc/driver/nvidia/params 2>/dev/null | head -4 \
    || echo "(/proc/driver/nvidia/params 无此项)"
if [ -d "$OGKM" ]; then
    echo "--- 源码里的真键名 ---"
    grep -rn "NV_REG_STR_ENABLE_GPU_FIRMWARE\b" \
        "$OGKM/kernel-open/common/inc/nv-firmware-registry.h" 2>/dev/null | sed -n '1,3p'
    echo "判读: **没有 NV_REG_STR_RM_DISABLE_GSP_FW 这个键**（网上流传的是错的）"
fi

echo
echo "=== 完成 ==="