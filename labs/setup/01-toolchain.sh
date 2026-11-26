#!/usr/bin/env bash
# 实验 0 / 步骤 1：工具链与仓库就位（Tier 2 前置）
#
# 在 GPU 主机上跑。幂等：已装的跳过。
#
# 做什么：
#   1. 校验 T1 通路（nvcc / strace / libcuda）—— 实测本机已装，只是不在 PATH
#   2. 装 Rust（backend device/ 与 VMM nesbox 都是 Rust）
#   3. 同步 virtio-nvgpu + 兄弟依赖 vhost-vvu
#   4. clone nesbox（项目实际用的 VMM）与 open-gpu-kernel-modules
#
# 不做什么：
#   - 不替换宿主 KVM。00-probe-kvm.c 已证明现有 /dev/kvm 提供完整标准 API。
#
# 用法：./01-toolchain.sh [工作根目录]     默认 /root/gpu-virt-lab
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
LOG=$ROOT/setup-01.log
mkdir -p "$ROOT"
exec > >(tee -a "$LOG") 2>&1

echo "=== 实验 0 / 步骤 1：工具链与仓库 ==="
echo "ROOT=$ROOT  $(date -Is)"

# ── 1. T1 通路校验 ────────────────────────────────────────────────
echo
echo "--- T1 校验 ---"
CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
if [ -x "$CUDA_BIN/nvcc" ]; then
    export PATH="$CUDA_BIN:$PATH"
    echo "nvcc: $(nvcc --version | tail -2 | head -1)"
else
    echo "WARN: $CUDA_BIN/nvcc 不存在；T1 CUDA 实验需先装 toolkit"
fi
command -v strace >/dev/null && echo "strace: ok" || echo "WARN: 缺 strace"
ldconfig -p 2>/dev/null | grep -q 'libcuda\.so\.1' && echo "libcuda: ok" || echo "WARN: 缺 libcuda"
nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || echo "WARN: nvidia-smi 失败"

# ── 2. Rust ───────────────────────────────────────────────────────
echo
echo "--- Rust ---"
if command -v cargo >/dev/null 2>&1; then
    echo "已装: $(cargo --version)"
elif [ -x "$HOME/.cargo/bin/cargo" ]; then
    echo "已装于 ~/.cargo: $("$HOME/.cargo/bin/cargo" --version)"
else
    echo "安装 rustup（stable）..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --default-toolchain stable --profile minimal
fi
# 后续步骤需要 cargo 在 PATH
export PATH="$HOME/.cargo/bin:$PATH"
cargo --version || { echo "FAIL: cargo 不可用"; exit 1; }
rustc --version

# ── 3. 同步 virtio-nvgpu 与 vhost-vvu ─────────────────────────────
# Cargo.toml 用 [patch.crates-io] vhost = { path = "../vhost-vvu" }
# → 两者必须是兄弟目录
echo
echo "--- 仓库 ---"
SRC_REPO=${SRC_REPO:-/root/code/virtio-nvgpu}
SRC_VHOST=${SRC_VHOST:-/root/code/vhost-vvu}
DST_REPO=$ROOT/virtio-nvgpu
DST_VHOST=$ROOT/vhost-vvu

sync_repo() {
    local src=$1 dst=$2 name=$3
    if [ ! -d "$src" ]; then
        echo "WARN: 本地源 $src 不存在，跳过 $name（需手动 clone）"
        return 0
    fi
    mkdir -p "$dst"
    # 只送 git 跟踪的文件 + 必要的未跟踪依赖；排除 target/ 与 .git（rig.sh 同做法）
    if command -v rsync >/dev/null; then
        rsync -a --delete \
            --exclude 'target/' --exclude '.git/' --exclude '*.ko' \
            --exclude '*.o' --exclude '*.mod*' --exclude 'modules.order' \
            --exclude 'Module.symvers' --exclude 'compile_commands.json' \
            "$src/" "$dst/"
    else
        (cd "$src" && git ls-files -z 2>/dev/null | xargs -0 tar cf - 2>/dev/null) \
            | (cd "$dst" && tar xf -) || cp -a "$src/." "$dst/"
    fi
    echo "$name → $dst"
}

sync_repo "$SRC_REPO"  "$DST_REPO"  "virtio-nvgpu"
sync_repo "$SRC_VHOST" "$DST_VHOST" "vhost-vvu"

# ── 4. nesbox 与 ogkm ─────────────────────────────────────────────
echo
echo "--- VMM: nesbox ---"
NESBOX=$ROOT/nesbox
if [ -d "$NESBOX/.git" ]; then
    echo "已存在: $NESBOX"
    git -C "$NESBOX" log --oneline -1
else
    git clone --depth 1 https://github.com/nestrilabs/nesbox "$NESBOX" \
        && git -C "$NESBOX" log --oneline -1 \
        || echo "WARN: nesbox clone 失败（检查网络/仓库名）"
fi

echo
echo "--- open-gpu-kernel-modules ---"
OGKM=$ROOT/open-gpu-kernel-modules
if [ -d "$OGKM/.git" ]; then
    echo "已存在: $OGKM"
else
    # 完整 clone 较大；S4/S16 需要按 tag checkout，故不用 --depth 1
    git clone --filter=blob:none https://github.com/NVIDIA/open-gpu-kernel-modules "$OGKM" \
        || echo "WARN: ogkm clone 失败"
fi
if [ -d "$OGKM/.git" ]; then
    echo "可用 tag（探测本机 595.99.02 是否有对应 tag）:"
    git -C "$OGKM" tag -l '595*' 2>/dev/null | head -20 || true
fi

echo
echo "=== 步骤 1 完成 ==="
echo "下一步: 02-build-backend.sh（编 vhost-user-nvgpu）"
echo "日志: $LOG"