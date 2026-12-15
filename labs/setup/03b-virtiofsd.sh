#!/usr/bin/env bash
# 实验 0 / 步骤 3b：构建 Rust virtiofsd（nesbox 的 shared-directories 需要它）
#
# **实测根因（2026-11-26）**：
#   nesbox 启动 guest 时报
#     fuse: invalid argument `/tmp/nesbox-XXXX/virtiofs-nvidia.sock'
#     Error: virtiofsd for "nvidia" exited early: exit status: 1
#   本机 /usr/libexec/virtiofsd 是 **QEMU 的 C 版**（270 KB，选项是 -o cache= / --syslog）。
#   而 nesbox 的 vmm/src/virtiofsd.rs:137-157 用的是 **Rust 版参数**：
#     --socket-path / --shared-dir / --sandbox none / --cache auto / --log-level / --readonly
#   C 版把 socket 路径当成 FUSE 选项 → invalid argument。
#
#   nesbox 支持 **NESBOX_VIRTIOFSD** 环境变量指定二进制路径（virtiofsd.rs:40）。
#
# 用法：./03b-virtiofsd.sh [工作根目录]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
VFD=$ROOT/virtiofsd
LOG=$ROOT/setup-03b.log
exec > >(tee -a "$LOG") 2>&1
export PATH="$HOME/.cargo/bin:$PATH"

echo "=== 步骤 3b：Rust virtiofsd ===  $(date -Is)"

dnf install -y libcap-ng-devel libseccomp-devel git 2>&1 | tail -3 || true

if [ ! -d "$VFD/.git" ]; then
    git clone --depth 1 https://gitlab.com/virtio-fs/virtiofsd.git "$VFD" \
      || git clone --depth 1 https://github.com/virtio-fs/virtiofsd.git "$VFD"
fi
cd "$VFD"
git log --oneline -1
cargo build --release 2>&1 | tail -12

BIN=$VFD/target/release/virtiofsd
if [ -x "$BIN" ]; then
    install -m 755 "$BIN" /usr/local/bin/virtiofsd
    echo "OK: /usr/local/bin/virtiofsd"
    ls -lh /usr/local/bin/virtiofsd
    /usr/local/bin/virtiofsd --version 2>&1 | sed -n '1,2p'
    echo "--- 确认支持 Rust 版参数 ---"
    /usr/local/bin/virtiofsd --help 2>&1 | grep -E "socket-path|shared-dir|sandbox|cache" | sed -n '1,6p'
else
    echo "FAIL: 未产出 $BIN"; exit 1
fi

echo
echo "=== 步骤 3b 完成 ==="
echo "运行 nesbox 时设 NESBOX_VIRTIOFSD=/usr/local/bin/virtiofsd"
echo "（/usr/local/bin 在 PATH 前部时也可不设，但显式设更稳）"