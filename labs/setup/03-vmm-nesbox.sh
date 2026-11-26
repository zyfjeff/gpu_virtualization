#!/usr/bin/env bash
# 实验 0 / 步骤 3：构建 VMM（nesbox）
#
# 为什么需要这一步：项目实际用的 VMM 是 nesbox（scripts/rig/hosts.env.example:20），
# 不是 libkrun 也不是 QEMU。nesbox 是 Rust 项目，依赖 rutabaga_gfx[virgl_renderer]。
#
# 实测坑（本机 2026-11-26）：
#   rutabaga_gfx build.rs:18 要求 **virglrenderer >= 1.3.0**，
#   而 alinux3/epel 只有 **0.8.2**（2020 年的快照）→ pkg-config 探测失败，
#   报 "The system library `virglrenderer` required by crate `rutabaga_gfx` was not found"。
#   **即使 virglrenderer-devel 已装也会报 not found** —— 是版本不够，不是没装。
#   另外还 probe "gbm" → 需要 mesa-libgbm-devel。
#
# 所以必须源码构建 virglrenderer >= 1.3.0。
#
# 用法：./03-vmm-nesbox.sh [工作根目录]
set -euo pipefail

ROOT=${1:-/root/gpu-virt-lab}
NESBOX=$ROOT/nesbox
VIRGL=$ROOT/virglrenderer
VIRGL_TAG=${VIRGL_TAG:-1.3.0}
LOG=$ROOT/setup-03.log
exec > >(tee -a "$LOG") 2>&1
export PATH="$HOME/.cargo/bin:$PATH"

echo "=== 实验 0 / 步骤 3：构建 nesbox ===  $(date -Is)"

[ -d "$NESBOX" ] || { echo "FAIL: 缺 $NESBOX（先跑 01）"; exit 1; }

# ── 1. 构建依赖 ───────────────────────────────────────────────────
echo
echo "--- 安装构建依赖 ---"
dnf install -y meson ninja-build libepoxy-devel mesa-libgbm-devel libdrm-devel \
    python3 pkgconf-pkg-config gcc gcc-c++ make git 2>&1 | tail -5 || true

# ── 2. virglrenderer >= 1.3.0 ─────────────────────────────────────
echo
echo "--- virglrenderer（需 >= 1.3.0，epel 的 0.8.2 不够）---"
if pkg-config --atleast-version=1.3.0 virglrenderer 2>/dev/null; then
    echo "已满足: $(pkg-config --modversion virglrenderer)"
else
    echo "当前: $(pkg-config --modversion virglrenderer 2>/dev/null || echo '无')  → 源码构建 $VIRGL_TAG"
    if [ ! -d "$VIRGL/.git" ]; then
        git clone --depth 1 --branch "$VIRGL_TAG" \
            https://gitlab.freedesktop.org/virgl/virglrenderer.git "$VIRGL" \
        || git clone --depth 1 --branch "$VIRGL_TAG" \
            https://github.com/freedesktop/virglrenderer.git "$VIRGL" \
        || { echo "FAIL: virglrenderer clone 失败"; exit 1; }
    fi
    cd "$VIRGL"
    # 装到 /usr/local，pkg-config 默认搜索路径包含它
    meson setup build --prefix=/usr/local -Dplatforms=egl,glesv2 2>&1 | tail -8 \
        || meson setup build --prefix=/usr/local 2>&1 | tail -8
    ninja -C build 2>&1 | tail -8
    ninja -C build install 2>&1 | tail -5
    ldconfig
    cd "$ROOT"
fi
echo "virglrenderer 版本: $(pkg-config --modversion virglrenderer 2>&1)"
# 实测坑②：新库装到 /usr/local/lib64，但系统 /usr/lib64/pkgconfig 里的旧 0.8.2
# 优先级更高 → pkg-config 仍报 0.8.2。必须显式前置 PKG_CONFIG_PATH。
export PKG_CONFIG_PATH=/usr/local/lib64/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}
echo "前置 PKG_CONFIG_PATH 后: $(pkg-config --modversion virglrenderer 2>&1)"
pkg-config --atleast-version=1.3.0 virglrenderer \
    && echo "✓ 满足 rutabaga 要求" \
    || { echo "FAIL: 仍 < 1.3.0"; exit 1; }
echo "gbm: $(pkg-config --modversion gbm 2>&1)"

# ── 3. 构建 nesbox ────────────────────────────────────────────────
# **文档与代码不一致（实测 2026-11-26，nesbox v0.3.1 / e074acd）**：
#   README quick start 写 `cargo build --release --no-default-features  # NVIDIA host`。
#   但在 v0.3.1 上 **--no-default-features 编译失败**：
#     error[E0432]: unresolved imports `virtio_devices::GpuDevice`, `GpuSnapshot`,
#                   `CommandKindCounts`, `GPU_COMMAND_NAMES`, `PhaseSnapshot`
#   即该版本的 GPU 设备模型在默认 features 里，**必须用默认 features 构建**。
#   README 的指示相对此版本已过时。→ 用默认构建（会拉入 rutabaga_gfx[virgl_renderer]，
#   因此上面第 2 步的 virglrenderer >= 1.3.0 是必需的）。
echo
echo "--- cargo build --release (默认 features；v0.3.1 上 --no-default-features 会编译失败) ---"
cd "$NESBOX"
cargo build --release 2>&1 | tail -25

BIN=$NESBOX/target/release/nesbox
if [ -x "$BIN" ]; then
    echo
    echo "OK: $BIN"
    ls -lh "$BIN"
else
    echo "FAIL: 未产出 $BIN"
    echo "提示: 若仍缺库，看上面 pkg-config 报错；rutabaga 还 probe gbm/gfxstream 等"
    exit 1
fi

# ── 4. 运行时库路径（实测坑③）─────────────────────────────────────
# 构建期 pkg-config 找到新库 ≠ 运行期 ld.so 找到新库。
# 默认 ldd 仍解析到 /lib64/libvirglrenderer.so.1 (0.8.2)，运行时报
#   undefined symbol: virgl_renderer_resource_export_blob
# 用 wrapper 显式前置 LD_LIBRARY_PATH，**不改系统全局 ld.so 配置**（可逆、无副作用）。
echo
echo "--- 安装 wrapper（解决运行时库路径）---"
cat > /usr/local/bin/nesbox-nvgpu <<WRAP
#!/usr/bin/env bash
# nesbox wrapper：前置 /usr/local/lib64，使其加载 virglrenderer >= 1.3.0
# 而非系统旧版 0.8.2（后者缺 virgl_renderer_resource_export_blob 符号）。
export LD_LIBRARY_PATH=/usr/local/lib64:/usr/local/lib:\${LD_LIBRARY_PATH:-}
exec "$BIN" "\$@"
WRAP
chmod 755 /usr/local/bin/nesbox-nvgpu
echo "已安装: /usr/local/bin/nesbox-nvgpu"
echo "--- 验证 ---"
ldd "$BIN" 2>/dev/null | grep virgl || true
/usr/local/bin/nesbox-nvgpu --help 2>&1 | head -4 || true

echo
echo "=== 步骤 3 完成 ==="
echo "运行 nesbox 请用 /usr/local/bin/nesbox-nvgpu（而非裸二进制）"
echo "下一步: 04-guest-kernel.sh（需 Linux 源码树 + CONFIG_PVH）"