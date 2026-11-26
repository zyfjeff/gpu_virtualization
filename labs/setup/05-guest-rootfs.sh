#!/usr/bin/env bash
# 实验 0 / 步骤 5：guest rootfs + host 用户态共享目录
#
# 这一步解决了 plan 里标注的阻塞："rig README 假定 GPU_ROOTFS_BASE 已存在，
# 只描述 stage-guest.sh 往里加什么，未说如何造 base"。
#
# 实测确定的需求（来自 scripts/rig/guest/guest-nvidia-env.sh 与 image/stage-guest.sh）：
#
#   host 侧共享目录 GPU_SHARE=/var/lib/nvgpu（guest 内挂到 /mnt/nvidia，virtiofs tag "nvidia"）:
#     lib/                              驱动自己的库（libGLX_nvidia.so.0 / libcuda.so.1 …）
#     share/vulkan/icd.d/nvidia_icd.json
#     share/glvnd/egl_vendor.d/10_nvidia.json   ← **缺它则 Vulkan 静默失败**
#
#   guest rootfs 侧:
#     基础用户态（init/sh/coreutils）
#     /opt/nvgpu/{virtio_gpu_nv.ko, guest-nvidia-env.sh, 探针}
#     /usr/lib/libdrm.so.2              ← 缺它 ICD 不开 /dev/dri，静默无 surface 支持
#     /usr/share/xkeyboard-config-2     ← 缺它 libxkbcommon panic 且不指名
#     /usr/share/libinput
#     Vulkan loader (libvulkan.so.1) + vulkaninfo
#
# **三个静默失败**（每个都"症状不指名缺失的文件"）：
#   1. 缺 __EGL_VENDOR_LIBRARY_DIRS → dlopen 成功、vk_icdGetInstanceProcAddr 解析成功，
#      但全局入口点全 NULL：vkCreateInstance=(nil)、negotiate()=-3、
#      loader 报 ERROR_INCOMPATIBLE_DRIVER —— **读起来像版本问题其实不是**，
#      且一个 ioctl 都不发，backend 日志全空
#   2. 缺 libdrm.so.2 → ICD 不开 /dev/dri，不 advertise VK_EXT_external_memory_dma_buf
#   3. 缺 xkeyboard-config → libxkbcommon panic，panic 不指名任何缺失文件
#
# 用法：./05-guest-rootfs.sh [工作根目录] [镜像大小GiB]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
SIZE_GIB=${2:-8}
REPO=$ROOT/virtio-nvgpu
SHARE=${GPU_SHARE:-/var/lib/nvgpu}
RFS=$ROOT/rootfs
IMG=$ROOT/guest/rootfs.ext4
LOG=$ROOT/setup-05.log
exec > >(tee -a "$LOG") 2>&1

echo "=== 实验 0 / 步骤 5：rootfs + 用户态共享 ===  $(date -Is)"

# ── 1. host 用户态共享（用项目自带工具，不手搓）────────────────────
echo
echo "--- 1. 收集 host NVIDIA 用户态 → $SHARE ---"
MANIFEST=${MANIFEST:-/usr/share/nvidia/files.d/sandboxutils-filelist.json}
if [ ! -f "$MANIFEST" ]; then
    echo "WARN: 驱动 manifest 不存在: $MANIFEST"
    echo "      查找中..."
    find /usr/share/nvidia -name "*filelist*.json" 2>/dev/null | head -3 || true
    echo "      若确实没有，需从驱动安装包提取；本步无法继续"
    exit 1
fi
echo "manifest: $MANIFEST"

USERSPACE=$REPO/target/release/nvgpu-userspace
if [ ! -x "$USERSPACE" ]; then
    export PATH="$HOME/.cargo/bin:$PATH"
    (cd "$REPO" && cargo build --release -p device --bin nvgpu-userspace 2>&1 | tail -3)
fi
mkdir -p "$SHARE"
# compute 必须显式命名，否则 CUDA 库不被搬（默认 graphics,video,utility）
"$USERSPACE" --manifest "$MANIFEST" --stage "$SHARE" \
    --caps graphics,compute,video,utility --verbose 2>&1 | tail -25

echo "--- 校验三个关键文件 ---"
for f in lib/libGLX_nvidia.so.0 lib/libcuda.so.1 \
         share/vulkan/icd.d/nvidia_icd.json \
         share/glvnd/egl_vendor.d/10_nvidia.json; do
    printf "  %-46s " "$f"
    [ -e "$SHARE/$f" ] && echo OK || echo "**MISSING**"
done

# ── 2. 最小 guest rootfs ──────────────────────────────────────────
echo
echo "--- 2. 构建最小 rootfs（dnf --installroot）---"
mkdir -p "$RFS"
if [ ! -x "$RFS/bin/sh" ]; then
    dnf -y --installroot="$RFS" --releasever=3 --setopt=install_weak_deps=False \
        install bash coreutils util-linux procps-ng iproute \
                vulkan-loader vulkan-tools libdrm mesa-libgbm \
                xkeyboard-config libinput e2fsprogs kmod \
        2>&1 | tail -12
else
    echo "已存在，跳过"
fi

# 基础目录与挂载点
mkdir -p "$RFS"/{opt/nvgpu,mnt/nvidia,proc,sys,dev,tmp,run,etc}
chmod 1777 "$RFS/tmp"
# guest 内 virtiofs 挂到 /mnt/nvidia（guest-nvidia-env.sh 的 NVGPU_SHARE 默认值）
cat > "$RFS/etc/fstab" <<'FSTAB'
proc    /proc       proc    defaults    0 0
sysfs   /sys        sysfs   defaults    0 0
nvidia  /mnt/nvidia virtiofs ro,defaults 0 0
FSTAB
# 最小 inittab 风格：探针由 kernel init= 直接指定，这里只备一个救援 shell
[ -e "$RFS/sbin/init" ] || ln -sf /bin/bash "$RFS/sbin/init" 2>/dev/null || true
echo "rootfs 大小: $(du -sh "$RFS" 2>/dev/null | cut -f1)"

# ── 3. 打成 ext4 镜像 ─────────────────────────────────────────────
echo
echo "--- 3. 创建 ext4 镜像 (${SIZE_GIB} GiB) ---"
mkdir -p "$(dirname "$IMG")"
if [ ! -f "$IMG" ]; then
    truncate -s "${SIZE_GIB}G" "$IMG"
    mkfs.ext4 -F -q "$IMG"
fi
MNT=$ROOT/mnt-rootfs
mkdir -p "$MNT"
mountpoint -q "$MNT" && umount "$MNT"
mount -o loop "$IMG" "$MNT"
# 用 tar 保留权限与符号链接
(cd "$RFS" && tar cf - .) | (cd "$MNT" && tar xf -)
mkdir -p "$MNT"/{opt/nvgpu,mnt/nvidia,proc,sys,dev}
umount "$MNT"
echo "镜像: $IMG ($(ls -lh "$IMG" | awk '{print $5}'))"

# ── 4. stage 模块与探针（用项目自带脚本）──────────────────────────
echo
echo "--- 4. stage 模块与探针 ---"
KO=$REPO/driver/virtio_gpu_nv.ko
if [ ! -f "$KO" ]; then
    echo "WARN: 模块尚未构建（先跑 04-guest-kernel.sh）；跳过 stage"
else
    # stage-guest.sh 期望 DRIVER_DIR 里有 .ko，HERE 是 scripts/rig/image
    export ROOTFS="$IMG" MNT="$MNT" DRIVER_DIR="$REPO/driver"
    # 它 install 的探针列表里有些文件可能不存在（如 guest-probe-trace.sh），
    # 逐个补建软链或跳过；先直接跑，失败则手工 stage 关键项
    if ! "$REPO/scripts/rig/image/stage-guest.sh" install 2>&1 | tail -12; then
        echo "WARN: stage-guest.sh 失败，手工 stage 关键项"
        mount -o loop "$IMG" "$MNT"
        mkdir -p "$MNT/opt/nvgpu"
        install -m 644 "$KO" "$MNT/opt/nvgpu/"
        install -m 644 "$REPO/scripts/rig/guest/guest-nvidia-env.sh" "$MNT/opt/nvgpu/"
        for p in "$REPO"/scripts/rig/guest/*.sh; do
            install -m 755 "$p" "$MNT/opt/nvgpu/" 2>/dev/null || true
        done
        # libdrm.so.2 从 host 搬（缺它 Vulkan 静默失败）
        SRC=$(ldconfig -p 2>/dev/null | awk '$1=="libdrm.so.2"{print $NF; exit}')
        if [ -n "$SRC" ]; then
            install -m 755 -D "$(readlink -f "$SRC")" \
                "$MNT/usr/lib/$(basename "$(readlink -f "$SRC")")"
            ln -sf "$(basename "$(readlink -f "$SRC")")" "$MNT/usr/lib/libdrm.so.2"
            echo "staged libdrm.so.2"
        fi
        umount "$MNT"
    fi
fi

echo
echo "=== 步骤 5 完成 ==="
echo "share : $SHARE"
echo "image : $IMG"
echo "下一步: 06-verify.sh（端到端冒烟）"