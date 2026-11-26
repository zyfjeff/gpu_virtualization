#!/usr/bin/env bash
# S14 实验（Tier 1 裸机对照组）：managed memory 在裸机上应完全正常
#
# **这是对照组，必须先做。** 否则无法区分"本项目的问题"与"CUDA/驱动的问题"。
# 同一程序在 guest 里跑（Tier 2）时，步骤3 预期 FAIL 且无错误码。
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}
MIB=${MIB:-16}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }

echo "=== 编译 ==="
nvcc -O2 -o "$WORK/managed" "$HERE/managed.cu"

echo
echo "=== 裸机运行（对照组，预期全 PASS）==="
"$WORK/managed" "$MIB" || echo "(退出码非 0 —— 裸机上不应发生，见 expected.md)"

echo
echo "=== 加大 buffer 再试（确认迁移被触发）==="
"$WORK/managed" 64 || true

echo
echo "WORK=$WORK"
echo "Tier 2: 把 $WORK/managed 拷进 guest 跑，对比步骤3 的结果"