#!/usr/bin/env bash
# S3 实验：真读 NVIDIA ioctl 参数块字节
#
# Tier 1（裸机）。用 labs/common/nv-ioctl-sniff.c（LD_PRELOAD）拦截 ioctl，
# 解码 NVOS54/NVOS64/NVOS00，并对照 strace 验证 type 过滤的必要性。
#
# 六个子实验：
#   ① type 过滤：总 ioctl 数 vs type='F' 数
#   ② ret=0 但 status≠0 的实例（双层结果）
#   ③ handle 由调用者选定 + 对象树
#   ④ paramsSize==0 但 pAllocParms!=NULL 的次数
#   ⑤ hClass 分布
#   ⑥ 参数块内嵌 fd
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMMON=$HERE/../../common
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}
N=${N:-10}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }
command -v strace >/dev/null || { echo "FAIL: 需要 strace"; exit 1; }

echo "=== 准备：编译 CUDA 程序 + sniffer ==="
# 复用 S1 的 cudaloop（若存在），否则自带一个最小程序
if [ -f "$HERE/../s01-ioctl-count/cudaloop.cu" ]; then
    nvcc -O2 -o "$WORK/prog" "$HERE/../s01-ioctl-count/cudaloop.cu"
    ARGS="$N 0"
else
    cat > "$WORK/prog.cu" <<'CU'
#include <cstdio>
#include <cuda_runtime.h>
__global__ void k(float*p){p[threadIdx.x]=threadIdx.x;}
int main(){float*d,h[32];cudaMalloc(&d,sizeof(h));k<<<1,32>>>(d);
cudaMemcpy(h,d,sizeof(h),cudaMemcpyDeviceToHost);cudaFree(d);
printf("h[31]=%.1f\n",h[31]);return 0;}
CU
    nvcc -O2 -o "$WORK/prog" "$WORK/prog.cu"
    ARGS=""
fi
cc -O2 -shared -fPIC -o "$WORK/sniff.so" "$COMMON/nv-ioctl-sniff.c" -ldl
echo "ok"

echo
echo "=== 跑：LD_PRELOAD 拦截 ==="
NV_SNIFF_OUT="$WORK/sniff.log" LD_PRELOAD="$WORK/sniff.so" "$WORK/prog" $ARGS
LOG="$WORK/sniff.log"

echo
echo "=== ① type 过滤：strace 总数 vs type='F' 数 ==="
strace -f -e trace=ioctl -o "$WORK/st.txt" "$WORK/prog" $ARGS >/dev/null 2>&1
printf "总 ioctl:  "; grep -c 'ioctl(' "$WORK/st.txt" || true
printf "type='F':  "; grep -c '0x46' "$WORK/st.txt" || true
echo "非 'F' 的分布（应全部 type=0）:"
grep -o '_IOC([^)]*)' "$WORK/st.txt" | grep -v '0x46' | sort | uniq -c | sort -rn | sed -n '1,8p'
printf "sniffer 记录条数: "; tail -2 "$LOG" | grep -o '共 [0-9]* 条' || true

echo
echo "=== ② ret=0 但 status≠0（双层结果）==="
CNT=$(grep -c '两者独立' "$LOG" || true)
echo "实例数: $CNT"
grep -B3 '两者独立' "$LOG" | sed -n '1,12p' || echo "(本次运行未出现；见 expected.md 说明)"

echo
echo "=== ③ handle 由调用者选定 + 对象树 ==="
grep 'NVOS64 RM_ALLOC' "$LOG" | sed -n '1,5p'
echo "--- ROOT_CLASSES (hClass=0x0000/0x0001/0x0041) 出现次数 ---"
grep -o 'hClass=0x00\(00\|01\|41\)\b' "$LOG" | sort | uniq -c || true

echo
echo "=== ④ paramsSize==0 但 pAllocParms!=NULL ==="
printf "次数: "; grep -c '需按 hClass 查 size' "$LOG" || true

echo
echo "=== ⑤ hClass 分布 ==="
grep -o 'hClass=0x[0-9a-f]*' "$LOG" | sort | uniq -c | sort -rn | sed -n '1,14p'

echo
echo "=== ⑥ 参数块内嵌 fd ==="
grep -m3 'embedded fd\|ctl_fd' "$LOG" || echo "(本次未出现)"

echo
echo "WORK=$WORK"
echo "完整日志: $LOG"