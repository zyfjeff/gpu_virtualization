#!/usr/bin/env bash
# S2 拓展实验：cudaMalloc 到底做了什么（README §5 / code-reading §8）
#
# Tier 1（裸机）。五个子实验，全部只读，不改动系统。
#   ① vma    三种分配的 VMA 权限与 backing；managed/host 在父进程测，device 在子进程测
#   ② uva    同一指针值：CPU 段错误 vs GPU kernel 读写正常
#   ③ attr   属性查询不查 VMA 的三条证伪判据
#   ④ loop   20 万次属性查询的 ioctl 计数（应为零增长）
#   ⑤ nalloc 分配次数 vs 映射次数（RM_MAP_MEMORY 应恒定）
#   ⑥ pool   cudaMalloc vs cudaMallocAsync 的 ioctl 与耗时
#
# ptr-fork-confound.cu 是首轮的错误版本（在 fork 子进程里测 managed，得到假段错误），
# 保留作为 code-reading §8.6 那个实验方法陷阱的物证，默认不跑。
#
# 用法：./run.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }
command -v strace >/dev/null || { echo "FAIL: 需要 strace"; exit 1; }

echo "=== 编译 ==="
for f in vma uva attr loop nalloc pool; do
  nvcc -o "$WORK/$f" "$HERE/$f.cu"
  echo "  $f OK"
done

echo
echo "=== ① 三种分配的 VMA（权限位与 backing 才是判据）==="
"$WORK/vma"

echo
echo "=== ② 同一指针值：CPU 段错误 vs GPU 正常 ==="
"$WORK/uva"

echo
echo "=== ③ 属性查询不查 VMA：三条证伪判据 ==="
"$WORK/attr"

echo
echo "=== ④ 20 万次属性查询的 ioctl 计数 ==="
"$WORK/loop"
strace -c -e trace=ioctl "$WORK/loop" 2>&1 | sed -n '1,8p'
echo "判读：ioctl 总数应等于初始化固定开销（~618），20 万次查询零增长"

echo
echo "=== ⑤ 分配次数 vs 映射次数 ==="
printf "%-6s %-14s %-18s %-20s %s\n" N RM_ALLOC RM_MAP_MEMORY RM_ALLOC_MEMORY ioctl总数
for N in 1 10 100; do
  strace -f -e trace=ioctl -o "$WORK/st.$N" "$WORK/nalloc" "$N" >/dev/null 2>&1
  printf "%-6s %-14s %-18s %-20s %s\n" "$N" \
    "$(grep -c '0x46, 0x2b' "$WORK/st.$N")" \
    "$(grep -c '0x46, 0x4e' "$WORK/st.$N")" \
    "$(grep -c '0x46, 0x27' "$WORK/st.$N")" \
    "$(grep -c 'ioctl(' "$WORK/st.$N")"
done
echo "判读：RM_MAP_MEMORY 必须恒定（实测 33）—— BAR1 映射不在 cudaMalloc 里"
echo "      RM_ALLOC 次线性增长 —— 驱动内部有子分配/池化"

echo
echo "=== ⑥ cudaMalloc vs cudaMallocAsync（N=2000）==="
echo "-- 计时（不带 strace，避免观测开销污染）--"
"$WORK/pool" 0 2000
"$WORK/pool" 1 2000
echo "-- ioctl 计数 --"
for M in 0 1; do
  strace -f -e trace=ioctl -o "$WORK/p.$M" "$WORK/pool" "$M" 2000 >/dev/null 2>&1
  printf "  mode=%s (%s)  ioctl总数=%-8s RM_ALLOC=%-8s RM_FREE=%s\n" "$M" \
    "$([ "$M" = 0 ] && echo cudaMalloc || echo cudaMallocAsync)" \
    "$(grep -c 'ioctl(' "$WORK/p.$M")" \
    "$(grep -c '0x46, 0x2b' "$WORK/p.$M")" \
    "$(grep -c '0x46, 0x29' "$WORK/p.$M")"
done
echo "判读：async 的 ioctl 总数应≈初始化开销（实测 633 vs 622）—— ①②③ 全免，不只是省物理分配"
echo "      RM_FREE 应从 ~2000 掉到个位数 —— free 只还给池子，不还驱动"

echo
echo "=== 完成 ==="
echo "中间产物在 $WORK"