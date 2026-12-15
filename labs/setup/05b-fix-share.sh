#!/usr/bin/env bash
# 实验 0 / 步骤 5b：补齐 share 里缺失的 soname 软链与 ICD 清单
#
# **为什么需要这一步（实测根因，2026-11-26）**：
#   nvgpu-userspace 报 "11 listed but not installed on this host"，其中包括
#   nvidia_icd.json / nvidia_layers.json / 10_nvidia_wayland.json 等。
#   但 host 上 **确实有** /etc/vulkan/icd.d/nvidia_icd.json ——
#   工具找的是 /usr/share/vulkan/icd.d/，而本机驱动把它装在了 /etc/vulkan/icd.d/。
#   两个路径对 Vulkan loader 都合法，但对**收集工具**不等价。
#
#   同时 share/lib 只有版本化名字（libcuda.so.595.99.02），
#   缺 soname 软链（libcuda.so.1 / libGLX_nvidia.so.0）。
#
# **这正是课程反复强调的静默失败类型**：
#   缺 nvidia_icd.json → loader 只枚举 lavapipe，"Vulkan works" 实际测的是 CPU 光栅器
#   缺 libGLX_nvidia.so.0 → ICD 加载失败
#   症状都不指名缺失的文件。
#
# 本脚本按 manifest 补齐：能链接的建软链，能找到的 JSON 从任一合法路径搬过来。
#
# 用法：./05b-fix-share.sh [share 目录] [manifest]
set -euo pipefail

SHARE=${1:-/var/lib/nvgpu}
MANIFEST=${2:-/usr/share/nvidia/files.d/sandboxutils-filelist.json}
LOG=${SHARE}/../setup-05b.log
exec > >(tee -a "$LOG") 2>&1

echo "=== 步骤 5b：补齐 share ===  $(date -Is)"
[ -d "$SHARE/lib" ] || { echo "FAIL: $SHARE/lib 不存在（先跑 05）"; exit 1; }

VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | sed -n '1p')
echo "驱动版本: $VER"

# ── 1. soname 软链 ────────────────────────────────────────────────
echo
echo "--- 1. 补 soname 软链 ---"
# 对 share/lib 里每个 libX.so.<version>，若存在形如 libX.so.N 的惯用 soname 则建链
created=0
for f in "$SHARE"/lib/*.so."$VER"; do
    [ -e "$f" ] || continue
    base=$(basename "$f")                 # libcuda.so.595.99.02
    stem=${base%.so.$VER}                 # libcuda
    # 常见 soname 主版本：.so.1（多数）、.so.0（GLX/EGL/GLES）
    for maj in 1 0; do
        link="$SHARE/lib/$stem.so.$maj"
        if [ ! -e "$link" ]; then
            # 只在 host 上确实存在该 soname 时才建（避免造出悬空链接）
            if ldconfig -p 2>/dev/null | awk '{print $1}' | grep -qx "$stem.so.$maj"; then
                ln -sf "$base" "$link"
                echo "  + $stem.so.$maj -> $base"
                created=$((created+1))
                break
            fi
        fi
    done
done
echo "新建软链: $created"

# ── 2. ICD / layer / vendor JSON ──────────────────────────────────
echo
echo "--- 2. 补 JSON 清单（从任一合法路径）---"
# 目标路径必须保留目录尾巴（Vulkan loader 只认 vulkan/icd.d/，见 S2 讲义）
declare -A WANT=(
    ["nvidia_icd.json"]="share/vulkan/icd.d/nvidia_icd.json"
    ["nvidia_icd_vksc.json"]="share/vulkan/icd.d/nvidia_icd_vksc.json"
    ["nvidia_layers.json"]="share/vulkan/implicit_layer.d/nvidia_layers.json"
    ["10_nvidia.json"]="share/glvnd/egl_vendor.d/10_nvidia.json"
)
SEARCH_DIRS="/etc/vulkan/icd.d /usr/share/vulkan/icd.d /etc/vulkan/implicit_layer.d
             /usr/share/vulkan/implicit_layer.d /usr/share/glvnd/egl_vendor.d
             /etc/glvnd/egl_vendor.d"

for name in "${!WANT[@]}"; do
    dst="$SHARE/${WANT[$name]}"
    if [ -e "$dst" ]; then
        echo "  ok      ${WANT[$name]}"
        continue
    fi
    found=""
    for d in $SEARCH_DIRS; do
        [ -f "$d/$name" ] && { found="$d/$name"; break; }
    done
    if [ -n "$found" ]; then
        install -m 644 -D "$found" "$dst"
        echo "  + ${WANT[$name]}  <- $found"
    else
        echo "  MISSING $name （host 上找不到，非致命：只影响对应功能）"
    fi
done

# ── 3. 校验 guest-nvidia-env.sh 的三项硬要求 ──────────────────────
echo
echo "--- 3. 校验（guest-nvidia-env.sh 的 nvgpu_env_check 三项）---"
rc=0
for f in share/vulkan/icd.d/nvidia_icd.json \
         share/glvnd/egl_vendor.d/10_nvidia.json \
         lib/libGLX_nvidia.so.0; do
    printf "  %-46s " "$f"
    if [ -e "$SHARE/$f" ]; then echo OK; else echo "**MISSING**"; rc=1; fi
done
printf "  %-46s " "lib/libcuda.so.1"
[ -e "$SHARE/lib/libcuda.so.1" ] && echo OK || { echo "**MISSING**（CUDA 需要）"; rc=1; }

echo
if [ "$rc" = 0 ]; then
    echo "=== share 就绪 ==="
else
    echo "=== 仍有缺失，见上 ==="
fi
exit $rc