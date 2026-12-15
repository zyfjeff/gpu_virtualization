#!/usr/bin/env bash
# 实验 0 / 步骤 5c：把 share 里的 ELF32 库换成 64 位
#
# **实测根因（2026-11-26）**：
#   guest 里 nvidia-smi 报 "couldn't find libnvidia-ml.so library"。
#   用 labs/common/dlopen-probe.c 打印真实 dlerror() 才看到真因：
#       wrong ELF class: ELFCLASS32
#   share 里 **27 个库全是 ELF32**。host 同时装了 32/64 位（/lib 与 /lib64），
#   nvgpu-userspace 取到了 32 位版。
#
#   **在 host 上跑同一个 share 却成功** —— 因为 ldconfig 默认走 /lib64 的 64 位版，
#   掩盖了 share 本身是 32 位的事实。这是"观测环境掩盖缺陷"的典型案例。
#
# 修法：按 basename 在 /lib64、/usr/lib64 找 64 位同名文件替换。
# 注意 ldconfig -p 只列 soname（.so.1），不列版本化全名（.so.595.99.02），
# 所以必须直接搜文件系统。
#
# 用法：./05c-fix-elf-class.sh [share 目录]
set -euo pipefail

S=${1:-/var/lib/nvgpu/lib}
LOG=${S}/../setup-05c.log
exec > >(tee -a "$LOG") 2>&1

echo "=== 步骤 5c：修正 ELF class ===  $(date -Is)"
[ -d "$S" ] || { echo "FAIL: 缺 $S"; exit 1; }

echo "--- 修正前统计 ---"
n32=0; n64=0
for f in "$S"/*.so.*; do
    [ -L "$f" ] && continue
    case "$(readelf -h "$f" 2>/dev/null | grep -oE 'ELF(32|64)')" in
        ELF32) n32=$((n32+1));; ELF64) n64=$((n64+1));;
    esac
done
echo "ELF32=$n32  ELF64=$n64"

echo "--- 替换 ---"
fixed=0; miss=""
for f in "$S"/*.so.*; do
    [ -L "$f" ] && continue
    [ "$(readelf -h "$f" 2>/dev/null | grep -oE 'ELF32')" = "ELF32" ] || continue
    b=$(basename "$f")
    cand=""
    for d in /lib64 /usr/lib64 /usr/lib/x86_64-linux-gnu; do
        [ -f "$d/$b" ] && { cand="$d/$b"; break; }
    done
    if [ -n "$cand" ] && [ "$(readelf -h "$cand" 2>/dev/null | grep -oE 'ELF64')" = "ELF64" ]; then
        install -m 755 "$cand" "$f"
        echo "  + $b  <- $cand"
        fixed=$((fixed+1))
    else
        miss="$miss $b"
    fi
done
echo "替换: $fixed"
[ -n "$miss" ] && echo "仍缺 64 位版:$miss"

echo "--- 复检 ---"
left=0
for f in "$S"/*.so.*; do
    [ -L "$f" ] && continue
    [ "$(readelf -h "$f" 2>/dev/null | grep -oE 'ELF32')" = "ELF32" ] && { echo "  仍 ELF32: $(basename "$f")"; left=$((left+1)); }
done
echo "剩余 ELF32: $left"

echo
echo "--- 补 soname 软链（ldconfig 已知的）---"
VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | sed -n '1p')
n=0
for f in "$S"/*.so."$VER"; do
    [ -e "$f" ] || continue
    b=$(basename "$f"); stem=${b%.so.$VER}
    for suf in .so.1 .so.0 .so; do
        L="$S/$stem$suf"
        if [ ! -e "$L" ] && ldconfig -p 2>/dev/null | awk '{print $1}' | grep -qx "$stem$suf"; then
            ln -sf "$b" "$L"; echo "  + $stem$suf"; n=$((n+1))
        fi
    done
done
echo "新建软链: $n"

[ "$left" = 0 ] && echo "=== share ELF class 就绪 ===" || { echo "=== 仍有 ELF32，见上 ==="; exit 1; }