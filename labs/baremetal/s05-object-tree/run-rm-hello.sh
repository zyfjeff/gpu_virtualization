#!/usr/bin/env bash
# S5 完整例子：亲手建 RM 对象树 + CPU 写读显存（不依赖 CUDA）
# 判读与调试全程见 sessions/s05-object-tree/walkthrough.md
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$(mktemp -d)}
cc -O2 -o "$WORK/rm_hello" "$HERE/rm_hello.c"
echo "=== rm_hello：open → client → device → subdevice → 显存 → map → 写读 → free ==="
stdbuf -o0 "$WORK/rm_hello"
echo "WORK=$WORK"