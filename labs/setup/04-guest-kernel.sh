#!/usr/bin/env bash
# 实验 0 / 步骤 4：构建 guest 内核与 guest 模块
#
# 实测确定的事实（2026-11-26）：
#   - driver/guest-kernel.config 头部写明 **Linux/x86 7.2.0**，CC_VERSION_TEXT 是 gcc 16.2.1
#   - 该 config 是 scripts/build-guest-kernel.sh **构建后拷回来的记录**，不是输入
#     （脚本末尾：cp "$SRC/.config" "$HERE/driver/guest-kernel.config"）
#   - 本脚本**用这份 checked-in config 作输入**，以忠实复现被测配置，
#     而非从 defconfig 重新推导（后者可能随上游 defconfig 变化而漂移）
#   - linux-7.2.tar.xz 在 cdn.kernel.org 可得（实测 HTTP 200）
#   - 本机默认 gcc 10.2.1 偏老；装 gcc-toolset-12 备用
#
# 关键约束（来自 scripts/build-guest-kernel.sh 注释）：
#   - **CONFIG_PVH 必需**：nesbox 通过 PVH 入口启动 ELF vmlinux，没有它 VMM 拒绝镜像
#   - **必须 make modules 而非 modules_prepare**：modpost 要对着真 Module.symvers 解析符号，
#     只有真实模块构建才写它；否则每个导出符号都 "undefined"，模块永远链接不上
#   - 构建模块前要 rm driver/Module.symvers（别树的会被优先参考）
#
# 用法：./04-guest-kernel.sh [工作根目录] [jobs]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
JOBS=${2:-$(nproc)}
REPO=$ROOT/virtio-nvgpu
SRC=$ROOT/linux-7.2
KVER=${KVER:-7.2}
LOG=$ROOT/setup-04.log
exec > >(tee -a "$LOG") 2>&1

echo "=== 实验 0 / 步骤 4：guest 内核 + 模块 ===  $(date -Is)"
echo "ROOT=$ROOT JOBS=$JOBS KVER=$KVER"

[ -d "$REPO" ] || { echo "FAIL: 缺 $REPO（先跑 01）"; exit 1; }

# ── 1. 工具链 ─────────────────────────────────────────────────────
echo
echo "--- 工具链 ---"
dnf install -y gcc-toolset-12-gcc gcc-toolset-12-binutils make flex bison \
    elfutils-libelf-devel openssl-devel bc perl python3 tar xz diffutils \
    ncurses-devel dwarves 2>&1 | tail -4 || true
# 优先用 toolset-12（默认 gcc 10.2.1 对 7.2 可能偏老）
if [ -f /opt/rh/gcc-toolset-12/enable ]; then
    source /opt/rh/gcc-toolset-12/enable
    echo "启用 gcc-toolset-12"
fi
gcc --version | sed -n '1p'

# ── 2. 内核源码 ───────────────────────────────────────────────────
echo
echo "--- Linux $KVER 源码 ---"
if [ ! -d "$SRC" ]; then
    TARBALL=$ROOT/linux-$KVER.tar.xz
    if [ ! -f "$TARBALL" ]; then
        echo "下载 linux-$KVER.tar.xz ..."
        curl -fL --retry 3 -o "$TARBALL" \
            "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KVER.tar.xz"
    fi
    ls -lh "$TARBALL"
    tar -xf "$TARBALL" -C "$ROOT"
fi
[ -d "$SRC" ] || { echo "FAIL: 解压后无 $SRC"; exit 1; }
head -4 "$SRC/Makefile"

# ── 3. 用 checked-in config ───────────────────────────────────────
echo
echo "--- 应用 driver/guest-kernel.config ---"
CFG=$REPO/driver/guest-kernel.config
[ -f "$CFG" ] || { echo "FAIL: 缺 $CFG"; exit 1; }
head -4 "$CFG"
cp "$CFG" "$SRC/.config"
cd "$SRC"
make olddefconfig 2>&1 | tail -5

# 校验关键项（PVH 缺了 nesbox 会拒绝镜像）
echo "--- 关键配置校验 ---"
for k in CONFIG_PVH CONFIG_VIRTIO_PCI CONFIG_VIRTIO_BLK CONFIG_VIRTIO_FS \
         CONFIG_EXT4_FS CONFIG_DRM CONFIG_MODULES CONFIG_DEVTMPFS_MOUNT; do
    printf "  %-26s " "$k"
    grep -E "^$k=" .config || echo "**缺失或非 y**"
done
grep -q "^CONFIG_PVH=y" .config || { echo "FAIL: CONFIG_PVH 未启用，nesbox 无法启动"; exit 1; }

# ── 4. 构建内核 ───────────────────────────────────────────────────
echo
echo "--- make vmlinux modules（不是 modules_prepare！）---"
make -j"$JOBS" vmlinux modules 2>&1 | tail -20
[ -f "$SRC/vmlinux" ] || { echo "FAIL: 无 vmlinux"; exit 1; }
[ -f "$SRC/Module.symvers" ] || { echo "FAIL: 无 Module.symvers（模块会链接失败）"; exit 1; }
ls -lh "$SRC/vmlinux"
echo "vmlinux: $(file "$SRC/vmlinux" 2>/dev/null | cut -c1-100)"

# ── 5. 构建 guest 模块 ────────────────────────────────────────────
echo
echo "--- 构建 virtio_gpu_nv.ko ---"
# 别树的 Module.symvers 会被优先参考，必须清掉
rm -f "$REPO/driver/Module.symvers"
make -C "$REPO/driver" KDIR="$SRC" clean 2>&1 | tail -3
make -C "$REPO/driver" KDIR="$SRC" 2>&1 | tail -15

KO=$REPO/driver/virtio_gpu_nv.ko
if [ -f "$KO" ]; then
    echo
    echo "OK: $KO"
    ls -lh "$KO"
    modinfo "$KO" 2>/dev/null | grep -E "vermagic|description|license" || true
    echo "--- vermagic 必须与 guest 内核完全一致 ---"
    echo "kernel: $(cat "$SRC/include/config/kernel.release" 2>/dev/null)"
else
    echo "FAIL: 未产出 $KO"
    exit 1
fi

echo
echo "=== 步骤 4 完成 ==="
echo "vmlinux : $SRC/vmlinux"
echo "module  : $KO"
echo "下一步: 05-guest-rootfs.sh"