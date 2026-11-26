#!/usr/bin/env bash
# S5 实验：重建 RM 对象树，并与仓库记录的 T4 抓包对照
#
# Tier 1（裸机）。复用 labs/common/nv-ioctl-sniff.c。
#   ① 抓 RM_ALLOC 序列
#   ② 把 hClass 翻成符号名（查本项目 rmallow 表）
#   ③ 按 hParent 重建树
#   ④ 与 device/src/nvidia/tests.rs:998-1008 记录的 T4 链对照
#   ⑤ paramsSize 分布（S6 伏笔）
#
# 注意：所有以 head 结尾的管线都加 `|| true`。
# 否则在 set -o pipefail 下 head 提前关闭管道会让上游收 SIGPIPE(141)，脚本静默早退。
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMMON=$HERE/../../common
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}
REPO=${REPO:-/root/gpu-virt-lab/virtio-nvgpu}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }

echo "=== 准备 ==="
if [ -f "$HERE/../s01-ioctl-count/cudaloop.cu" ]; then
    nvcc -O2 -o "$WORK/prog" "$HERE/../s01-ioctl-count/cudaloop.cu"; ARGS="10 0"
else
    cat > "$WORK/p.cu" <<'CU'
#include <cstdio>
#include <cuda_runtime.h>
__global__ void k(float*p){p[threadIdx.x]=threadIdx.x;}
int main(){float*d,h[32];cudaMalloc(&d,sizeof(h));k<<<1,32>>>(d);
cudaMemcpy(h,d,sizeof(h),cudaMemcpyDeviceToHost);cudaFree(d);printf("ok %.1f\n",h[31]);return 0;}
CU
    nvcc -O2 -o "$WORK/prog" "$WORK/p.cu"; ARGS=""
fi
cc -O2 -shared -fPIC -o "$WORK/sniff.so" "$COMMON/nv-ioctl-sniff.c" -ldl
NV_SNIFF_OUT="$WORK/sniff.log" LD_PRELOAD="$WORK/sniff.so" "$WORK/prog" $ARGS
LOG="$WORK/sniff.log"

echo
echo "=== ① RM_ALLOC 序列（前 8 条）==="
grep -m8 'NVOS64 RM_ALLOC' "$LOG" || true

echo
echo "=== ② hClass → 符号名 ==="
LOOKUP="$WORK/classnames.txt"
: > "$LOOKUP"
if [ -d "$REPO/gen/src/rmallow" ]; then
    grep -rhoE 'AllowClass::new\(0x[0-9a-fA-F]+,[^)]*\),? *// *[A-Za-z0-9_]+' \
        "$REPO/gen/src/rmallow/" 2>/dev/null \
      | sed -E 's/AllowClass::new\((0x[0-9a-fA-F]+),.*\/\/ *([A-Za-z0-9_]+).*/\1 \2/' \
      | sort -u > "$LOOKUP" || true
fi
echo "lookup 条数: $(wc -l < "$LOOKUP")"
for c in $(grep -o 'hClass=0x[0-9a-f]*' "$LOG" | sed 's/hClass=//' | sort -u); do
    norm=$(printf '0x%08x' "$((c))")
    name=$(awk -v k="$norm" 'tolower($1)==k {print $2; exit}' "$LOOKUP" 2>/dev/null || true)
    printf "  %s  %s\n" "$c" "${name:-<表中无此 class（可能非允许类）>}"
done

echo
echo "=== ③ 按 hParent 重建树（前 10 条）==="
grep -m10 'NVOS64 RM_ALLOC' "$LOG" 2>/dev/null | awk '{
    new=""; cls=""; par="";
    for(i=1;i<=NF;i++){
        if($i ~ /^hObjectNew=/){split($i,a,"=");new=a[2]}
        if($i ~ /hClass=/){gsub(/\*/,"",$i);split($i,a,"=");cls=a[2]}
        if($i ~ /^hParent=/){split($i,a,"=");par=a[2]}
    }
    printf "  parent=%s  ->  new=%s  class=%s\n", par, new, cls
}' || true

echo
echo "=== ④ 与仓库记录的 T4 抓包对照 ==="
TESTS="$REPO/device/src/nvidia/tests.rs"
if [ -f "$TESTS" ]; then
    sed -n '998,1008p' "$TESTS"
else
    echo "(未找到 $TESTS；设 REPO=<virtio-nvgpu 路径>)"
fi
echo "--- 本机是否出现记录中的各级 class ---"
for c in 0x0041 0x0080 0x2080 0xc461; do
    printf "  %s: " "$c"; grep -c "hClass=$c" "$LOG" || true
done

echo
echo "=== ⑤ paramsSize 分布（S6 伏笔）==="
grep -o 'paramsSize=[0-9]*' "$LOG" | sort | uniq -c | sort -rn | head -10 || true
printf "paramsSize==0 且 pAllocParms!=NULL 次数: "; grep -c '需按 hClass 查 size' "$LOG" || true

echo
echo "WORK=$WORK  日志=$LOG"