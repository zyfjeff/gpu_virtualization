#!/usr/bin/env bash
# S1 实验：ioctl 次数是否随工作量 N 增长？
#
# 在 GPU 主机上跑（Tier 1，裸机，不需要 VM）。
#   ./run.sh [远程主机]        不带参数则本地跑
#
# 判读见 expected.md。核心问题：
#   若 ioctl 次数 ≈ 常数 → 工作不跨界，转发 ABI 的成本 O(1)
#   若 ioctl 次数 ∝ N    → 每次提交都跨界，转发 API 的成本 O(N)
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}
NS=${NS:-"1 10 100 1000 10000"}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH（试 CUDA_BIN=/usr/local/cuda/bin）"; exit 1; }
command -v strace >/dev/null || { echo "FAIL: 需要 strace"; exit 1; }

echo "=== 编译 ==="
nvcc -O2 -o "$WORK/cudaloop" "$HERE/cudaloop.cu"
echo "ok: $WORK/cudaloop"

run_one() {
    local n=$1 each=$2 tag=$3
    "$WORK/cudaloop" "$n" "$each" > "$WORK/out.$tag" 2>&1 || {
        echo "FAIL: 运行失败"; cat "$WORK/out.$tag"; return 1; }
    strace -f -c -e trace=ioctl -o "$WORK/count.$tag" \
        "$WORK/cudaloop" "$n" "$each" > "$WORK/res.$tag" 2>&1
    strace -f -e trace=ioctl -o "$WORK/trace.$tag" \
        "$WORK/cudaloop" "$n" "$each" > /dev/null 2>&1
    local calls
    calls=$(grep -c 'ioctl(' "$WORK/trace.$tag" || true)
    printf "%-8s %-6s %-10s %s\n" "$n" "$each" "$calls" "$(cat "$WORK/res.$tag")"
}

echo
echo "=== A: 每次迭代只启动 kernel（最后拷一次）==="
printf "%-8s %-6s %-10s %s\n" "N" "each" "ioctl数" "程序输出"
for n in $NS; do run_one "$n" 0 "a$n"; done

echo
echo "=== B: 每次迭代都做一次 4 字节 D2H 拷贝 ==="
printf "%-8s %-6s %-10s %s\n" "N" "each" "ioctl数" "程序输出"
for n in $NS; do run_one "$n" 1 "b$n"; done

echo
echo "=== ioctl 号分布（N=1000, A 组）==="
grep -o 'ioctl([0-9]*, [A-Z_0-9]*' "$WORK/trace.a1000" 2>/dev/null \
    | awk '{print $2}' | sort | uniq -c | sort -rn | head -12 || true

echo
echo "=== 原始 strace 计数汇总（N=1000, A 组）==="
cat "$WORK/count.a1000" 2>/dev/null | sed -n '1,12p'

echo
echo "WORK=$WORK （保留原始 trace 供走读）"