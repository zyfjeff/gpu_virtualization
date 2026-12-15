#!/usr/bin/env bash
# 实验 0 / 步骤 6：端到端冒烟 —— guest 里能看到 GPU 吗
#
# 复现 scripts/run-guest.sh 的启动模式（实测确认的配置形状）：
#   backend 以**非特权用户**跑（它拒绝 root），setpriv 降权
#   等 socket 出现后 VMM 才连接
#   nesbox --config JSON：boot-source / drives / machine-config / gpu-forward / shared-directories
#
# 用法：./06-verify.sh [工作根目录] [探针名]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
PROBE=${2:-smoke.sh}
REPO=$ROOT/virtio-nvgpu
KERNEL=$ROOT/linux-7.2/vmlinux
IMG=$ROOT/guest/rootfs.ext4
SHARE=${GPU_SHARE:-/var/lib/nvgpu}
NESBOX=${NESBOX:-/usr/local/bin/nesbox-nvgpu}   # wrapper，含 LD_LIBRARY_PATH
BACKEND=${BACKEND:-/usr/local/bin/vhost-user-nvgpu}
NVGPU_USER=${NVGPU_USER:-nvgpu-test}
LOGS=$ROOT/logs
SOCK=$ROOT/nvgpu.sock
TAG=smoke-$(date +%H%M%S)
CAPS=${CAPS:-graphics,compute,video,utility}

mkdir -p "$LOGS"
echo "=== 实验 0 / 步骤 6：端到端冒烟 ===  $(date -Is)"

# ── 前置检查 ──────────────────────────────────────────────────────
for f in "$KERNEL" "$IMG" "$BACKEND" "$NESBOX"; do
    [ -e "$f" ] || { echo "FAIL: 缺 $f"; exit 1; }
done
[ -d "$SHARE/lib" ] || { echo "FAIL: 共享目录未就绪 $SHARE/lib（先跑 05）"; exit 1; }

# ── 非特权用户（backend 拒绝 root）────────────────────────────────
if ! id "$NVGPU_USER" >/dev/null 2>&1; then
    echo "创建用户 $NVGPU_USER"
    useradd -m -s /bin/bash "$NVGPU_USER"
fi
# 它必须能打开 /dev/nvidia* 与 render node
for d in /dev/nvidia0 /dev/nvidiactl /dev/dri/renderD129; do
    [ -e "$d" ] && setfacl -m "u:$NVGPU_USER:rw" "$d" 2>/dev/null || true
done
# backend 以非特权用户跑，**socket 所在目录必须属它且路径可遍历**。
# 实测坑：/root 是 dr-xr-x---，非特权用户**无法遍历**，即使子目录 chown 给它也不行。
# 所以 run 目录放 /tmp（与 scripts/rig/box-run.sh 的 `RUN=$(mktemp -d)` 一致）。
RUNDIR=$(mktemp -d /tmp/nvgpu-run.XXXXXX)
chown "$NVGPU_USER":"$NVGPU_USER" "$RUNDIR"
chmod 755 "$RUNDIR"
SOCK=$RUNDIR/nvgpu.sock
rm -f "$SOCK"
echo "socket 目录: $RUNDIR（属 $NVGPU_USER，位于 /tmp 以保证可遍历）"

# ── 把冒烟探针放进镜像 ────────────────────────────────────────────
HERE=$(cd "$(dirname "$0")" && pwd)
MNT=$ROOT/mnt-verify
mkdir -p "$MNT"
mountpoint -q "$MNT" && umount "$MNT"
mount -o loop "$IMG" "$MNT"
mkdir -p "$MNT/opt/nvgpu"
install -m 755 "$HERE/smoke.sh" "$MNT/opt/nvgpu/smoke.sh"
# 确保模块与环境脚本在位
[ -f "$REPO/driver/virtio_gpu_nv.ko" ] && \
    install -m 644 "$REPO/driver/virtio_gpu_nv.ko" "$MNT/opt/nvgpu/"
[ -f "$REPO/scripts/rig/guest/guest-nvidia-env.sh" ] && \
    install -m 644 "$REPO/scripts/rig/guest/guest-nvidia-env.sh" "$MNT/opt/nvgpu/"
umount "$MNT"

# ── nesbox 配置 ───────────────────────────────────────────────────
cat > "$LOGS/$TAG.json" <<JSON
{
  "boot-source": {
    "kernel_image_path": "$KERNEL",
    "boot_args": "console=hvc0 root=/dev/vda rw init=/opt/nvgpu/$PROBE ${GUEST_ARGS:-}"
  },
  "drives": [
    { "drive_id": "rootfs", "path_on_host": "$IMG", "is_root_device": true, "is_read_only": false }
  ],
  "machine-config": { "vcpu_count": 2, "mem_size_mib": 2048 },
  "gpu-forward": { "socket": "$SOCK" },
  "shared-directories": [
    { "tag": "nvidia", "path-on-host": "$SHARE", "read-only": true }
  ]
}
JSON
echo "config: $LOGS/$TAG.json"

# ── 启动 backend（降权）───────────────────────────────────────────
# **实验机限制（实测 2026-11-26）**：host 内核 6.6.102 未编入 Landlock
#   （/boot/config-$(uname -r): `# CONFIG_SECURITY_LANDLOCK is not set`，
#     /sys/kernel/security/lsm = capability,yama,bpf）
#   backend 因此**拒绝启动**（fail closed，S15 第 2 层）。
#
# 这里用项目自带的 **TEST-ONLY** 开关 NVGPU_ALLOW_NO_LANDLOCK=1。
# 依据 device/src/sandbox.rs:214-220 的原注释：
#   "TEST-ONLY escape hatch … for bring-up/testing. It still drops privileges
#    (non-root, no capabilities, no_new_privs) and applies seccomp; only the
#    Landlock path confinement is skipped. **Do NOT set this in production.**"
#
# 即：第 1 层 posture、seccomp、第 3 层 allowlist、第 4 层配额**全部仍生效**，
#     只跳过 Landlock 的文件系统路径约束。
# **课程讲义必须标注本环境缺第 2 层的一半**，不得声称演示了完整四层。
ALLOW_NO_LANDLOCK=${ALLOW_NO_LANDLOCK:-1}
echo "--- 启动 backend（用户 $NVGPU_USER，caps=$CAPS）---"
if [ "$ALLOW_NO_LANDLOCK" = "1" ]; then
    echo "NOTE: NVGPU_ALLOW_NO_LANDLOCK=1（test-only；host 无 Landlock，seccomp 仍生效）"
fi
RUST_LOG=${RUST_LOG:-info} \
NVGPU_ALLOW_NO_LANDLOCK="$ALLOW_NO_LANDLOCK" \
setpriv --reuid="$NVGPU_USER" --regid="$NVGPU_USER" --init-groups \
    "$BACKEND" --socket "$SOCK" --caps "$CAPS" \
    > "$LOGS/$TAG.backend.log" 2>&1 &
BPID=$!
trap 'kill $BPID 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do [ -S "$SOCK" ] && break; sleep 0.1; done
if [ ! -S "$SOCK" ]; then
    echo "FAIL: backend 未创建 $SOCK"
    tail -20 "$LOGS/$TAG.backend.log"
    exit 1
fi
echo "socket 就绪"

# ── 启动 guest ────────────────────────────────────────────────────
echo "--- 启动 guest（timeout 180s）---"
# nesbox 的 shared-directories 需要 **Rust 版 virtiofsd**（--socket-path/--shared-dir/--sandbox）。
# 本机 /usr/libexec/virtiofsd 是 QEMU 的 C 版，参数不兼容 → "fuse: invalid argument"。
# 见 03b-virtiofsd.sh。NESBOX_VIRTIOFSD 是 nesbox 支持的显式指定（vmm/src/virtiofsd.rs:40）。
export NESBOX_VIRTIOFSD=${NESBOX_VIRTIOFSD:-/usr/local/bin/virtiofsd}
if [ ! -x "$NESBOX_VIRTIOFSD" ]; then
    echo "FAIL: 缺 Rust virtiofsd（$NESBOX_VIRTIOFSD）；先跑 03b-virtiofsd.sh"
    exit 1
fi
timeout "${GUEST_TIMEOUT:-180}" "$NESBOX" --config "$LOGS/$TAG.json" \
    > "$LOGS/$TAG.console.log" 2>&1 || true
sleep 1

# ── 判读 ──────────────────────────────────────────────────────────
echo
echo "=== guest console（关键行）==="
grep -iE "GUEST SMOKE|virtio-gpu-nv|Tesla|nvidia-smi|INSMOD|NO NODES|MISSING|FAILED|Driver Version" \
    "$LOGS/$TAG.console.log" 2>/dev/null | head -30 || tail -25 "$LOGS/$TAG.console.log"

echo
echo "=== backend 日志（关键行）==="
grep -iE "host driver|GET_SYS_FILES|served|refus|error|window|aperture" \
    "$LOGS/$TAG.backend.log" 2>/dev/null | head -20 || tail -15 "$LOGS/$TAG.backend.log"

echo
echo "=== 判据 ==="
# guest 探针输出写在 rootfs 的 /smoke.log（console 只有内核行），必须挂载读取
MNT2=$ROOT/mnt-judge
mkdir -p "$MNT2"
mountpoint -q "$MNT2" && umount "$MNT2"
GLOG=""
if mount -o loop "$IMG" "$MNT2" 2>/dev/null; then
    [ -f "$MNT2/smoke.log" ] && GLOG=$(cat "$MNT2/smoke.log")
    umount "$MNT2"
fi
if echo "$GLOG" | grep -q "Tesla T4"; then
    echo "PASS: guest 里 nvidia-smi 认出了 Tesla T4"
    echo "$GLOG" | grep -E "NVIDIA-SMI|Tesla T4|nvidia-smi exit|insmod exit" | sed -n '1,6p'
    echo "--- backend 消息统计 ---"
    grep -aE "served [0-9]+ message" "$LOGS/$TAG.backend.log" | tail -1
    echo "--- allowlist 拒绝（S15 的活体证据）---"
    grep -aE "refused" "$LOGS/$TAG.backend.log" | tail -3
else
    echo "尚未 PASS。日志：$LOGS/$TAG.{console,backend}.log"
    echo "guest 探针日志在镜像内 /smoke.log"
    echo "常见原因：share 里混入 ELF32 库 / PATH 未设 / caps 缺 compute"
fi