#!/usr/bin/env bash
# S2 实验：从 cudaMalloc 到 /dev/nvidiactl 的用户态栈
#
# Tier 1（裸机）。六个子实验，全部只读，不改动系统。
#   ① ldd 看不见 GPU 栈
#   ② LD_DEBUG 暴露 dlopen 的 libcuda
#   ③ libvulkan_nvidia.so 是否存在（验证 ARCHITECTURE.md:10 的表述）
#   ④ 真实 Vulkan ICD 指向谁
#   ⑤ BAR 尺寸 vs 物理显存 + Region 编号陷阱
#   ⑥ 设备节点清单
#
# 用法：./run.sh [GPU BDF]      默认 41:00.0（本机 T4 之一）
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
BDF=${1:-41:00.0}
WORK=${WORK:-$(mktemp -d)}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }

echo "=== 编译一个最小 CUDA 程序 ==="
cat > "$WORK/probe.cu" <<'CU'
#include <cstdio>
#include <cuda_runtime.h>
__global__ void k(float *p) { p[threadIdx.x] = threadIdx.x; }
int main() {
    float *d = nullptr, h[32];
    if (cudaMalloc(&d, 32 * sizeof(float)) != cudaSuccess) { puts("cudaMalloc FAIL"); return 1; }
    k<<<1, 32>>>(d);
    cudaMemcpy(h, d, sizeof(h), cudaMemcpyDeviceToHost);
    cudaFree(d);
    printf("h[31]=%.1f\n", h[31]);
    return 0;
}
CU
nvcc -O2 -o "$WORK/probe" "$WORK/probe.cu"
"$WORK/probe"

echo
echo "=== ① ldd：动态依赖里有 GPU 库吗？ ==="
ldd "$WORK/probe" 2>&1 | sed -n '1,12p'
echo "---  grep cuda|nvidia ---"
ldd "$WORK/probe" 2>&1 | grep -iE "cuda|nvidia" || echo "(无匹配 —— 这是预期：cudart 静态链接)"

echo
echo "=== ② LD_DEBUG=libs：运行时真实加载 ==="
LD_DEBUG=libs LD_DEBUG_OUTPUT="$WORK/lddbg" "$WORK/probe" >/dev/null 2>&1 || true
grep -oh "calling init: /[^ ]*\|find library=[^ ]*" "$WORK"/lddbg.* 2>/dev/null \
    | grep -iE "cuda|nvidia" | sort -u || echo "(无匹配)"
rm -f "$WORK"/lddbg.*

echo
echo "=== ③ libvulkan_nvidia.so 存在吗？（验证 ARCHITECTURE.md:10）==="
printf "ldconfig 匹配数: "; ldconfig -p 2>/dev/null | grep -c "libvulkan_nvidia" || true
echo "find 结果（空=不存在）:"
find /usr /lib /lib64 /opt -name "libvulkan_nvidia*" 2>/dev/null | head -3 || true

echo
echo "=== ④ 真实 Vulkan ICD ==="
for d in /etc/vulkan/icd.d /usr/share/vulkan/icd.d; do
    [ -d "$d" ] && { echo "--- $d ---"; ls "$d"; cat "$d"/nvidia_icd.json 2>/dev/null || true; }
done

echo
echo "=== ⑤ BAR vs 显存（BDF=$BDF）==="
lspci -v -s "$BDF" 2>/dev/null | grep -E "controller|Region|Memory at|I/O ports" | sed -n '1,8p'
echo "--- 物理显存 ---"
nvidia-smi -i 0 --query-gpu=memory.total --format=csv,noheader 2>/dev/null
echo "判读: BAR1(Region 1) 应远小于显存；应看到 Region 0/1/3 而**没有 Region 2**"

echo
echo "=== ⑥ 设备节点 ==="
ls /dev/nvidia* /dev/dri/render* 2>/dev/null
echo "--- GPU 张数 vs nvidiaN 节点数 ---"
nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null | wc -l
ls /dev/nvidia[0-9]* 2>/dev/null | wc -l
echo "判读: 两者可能不等 —— minor 号不是 GPU 序号"

echo
echo "WORK=$WORK"