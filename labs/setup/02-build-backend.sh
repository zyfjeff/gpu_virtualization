#!/usr/bin/env bash
# 实验 0 / 步骤 2：编 vhost-user-nvgpu backend
#
# 前置：01-toolchain.sh 已跑（Rust 就位、virtio-nvgpu 与 vhost-vvu 为兄弟目录）
#
# 关键约束：
#   - Cargo.toml 用 [patch.crates-io] vhost = { path = "../vhost-vvu" }
#     → 两仓库必须同级，否则 cargo 解析失败
#   - bin vhost-user-nvgpu 需要 feature "vhost-user"
#   - workspace edition 2024 → 需 Rust >= 1.85
#   - backend **拒绝以 root 运行**；构建可以 root，运行必须降权（见 05-verify.sh）
#
# 用法：./02-build-backend.sh [工作根目录]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
REPO=$ROOT/virtio-nvgpu
VHOST=$ROOT/vhost-vvu
LOG=$ROOT/setup-02.log
exec > >(tee -a "$LOG") 2>&1

export PATH="$HOME/.cargo/bin:$PATH"

echo "=== 实验 0 / 步骤 2：编 backend ===  $(date -Is)"

[ -d "$REPO" ]  || { echo "FAIL: 缺 $REPO（先跑 01）"; exit 1; }
[ -d "$VHOST" ] || { echo "FAIL: 缺 $VHOST —— 必须是 $REPO 的兄弟目录"; exit 1; }
cargo --version || { echo "FAIL: cargo 不可用"; exit 1; }

echo "repo : $REPO"
echo "vhost: $VHOST  (兄弟目录 ✓)"

cd "$REPO"

# 先跑 abi 表的自检测试：这些表是课程 S6/S16 的核心素材，
# 且 cargo test -p abi 会校验表内部一致性与相邻 release 对比。
echo
echo "--- cargo test -p abi（表一致性）---"
cargo test -p abi --release 2>&1 | tail -25 || echo "WARN: abi 测试有失败，见上"

echo
echo "--- 编 vhost-user-nvgpu ---"
cargo build --release -p device --features vhost-user --bin vhost-user-nvgpu 2>&1 | tail -30

BIN=$REPO/target/release/vhost-user-nvgpu
if [ -x "$BIN" ]; then
    echo
    echo "OK: $BIN"
    ls -lh "$BIN"
    # 装到非特权用户可达的位置（不能放 /root 下）
    install -m 755 "$BIN" /usr/local/bin/vhost-user-nvgpu
    echo "已安装: /usr/local/bin/vhost-user-nvgpu"
    /usr/local/bin/vhost-user-nvgpu --help 2>&1 | head -25 || true
else
    echo "FAIL: 未产出 $BIN"
    exit 1
fi

echo
echo "=== 步骤 2 完成 ==="
echo "下一步: 03-guest-kernel.sh"