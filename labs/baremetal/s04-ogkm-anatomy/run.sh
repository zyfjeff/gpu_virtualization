#!/usr/bin/env bash
# S4 实验：解剖 open-gpu-kernel-modules —— 开源的到底是什么
#
# Tier 1（裸机，只读）。七个探测：
#   ① 仓库与两大目录体量（kernel-open vs src）
#   ② resource_list.h 的 RS_ENTRY 数（class 表）
#   ③ NVOC 生成表数量（control flags）
#   ④ UVM 是否完全开源
#   ⑤ kernel_gsp.c 行数（与 ogkm 580.126.20 对照 → 版本漂移）
#   ⑥ gsp_*.bin 是否在仓库里（应不在）
#   ⑦ 两套 flags 定义文件是否存在 + flags==0 陷阱实例
#
# 用法：./run.sh [ogkm 目录]
set -euo pipefail

OGKM=${1:-${OGKM:-/root/gpu-virt-lab/open-gpu-kernel-modules}}

if [ ! -d "$OGKM" ]; then
    cat <<EOF
FAIL: 找不到 ogkm 目录: $OGKM

先克隆（按本机驱动版本选 tag；本机实测 595.99.02 的 tag 存在）：
  git clone --depth 1 --branch 595.99.02 \\
      https://github.com/NVIDIA/open-gpu-kernel-modules "$OGKM"

探测可用 tag：
  git ls-remote --tags https://github.com/NVIDIA/open-gpu-kernel-modules | grep 595
EOF
    exit 1
fi

echo "=== ogkm: $OGKM ==="
git -C "$OGKM" log --oneline -1 2>/dev/null || true
git -C "$OGKM" describe --tags 2>/dev/null || true
cat "$OGKM/version.mk" 2>/dev/null | sed -n '1,4p'

echo
echo "=== ① 体量：kernel-open vs src ==="
# 分开 du：GNU du 对嵌套参数会去重，一次传父子目录只打印父目录
du -sh "$OGKM" 2>/dev/null
du -sh "$OGKM/kernel-open" 2>/dev/null
du -sh "$OGKM/src" 2>/dev/null
echo "判读: src 远大于 kernel-open，但**两者都仍是外壳**（核心在固件）"

echo
echo "=== ② class 表：resource_list.h ==="
RL="$OGKM/src/nvidia/src/kernel/rmapi/resource_list.h"
if [ -f "$RL" ]; then
    ls -l "$RL" | awk '{print "字节数:", $5}'
    printf "RS_ENTRY 数: "; grep -c "RS_ENTRY" "$RL" || true
    echo "--- 前 3 条 RS_ENTRY ---"
    grep -m3 -A2 "RS_ENTRY(" "$RL" | sed -n '1,12p'
else
    echo "未找到 $RL"
fi

echo
echo "=== ③ NVOC 生成表（control flags 数据源）==="
printf "g_*_nvoc.c 个数: "; ls "$OGKM"/src/nvidia/generated/g_*_nvoc.c 2>/dev/null | wc -l
echo "--- 一条 exported method 实例（看 flags/methodId/paramSize）---"
grep -m1 -B2 -A4 'methodId=\*/' "$OGKM"/src/nvidia/generated/g_subdevice_nvoc.c 2>/dev/null | sed -n '1,10p'

echo
echo "=== ④ UVM 是否完全开源 ==="
UVM="$OGKM/kernel-open/nvidia-uvm"
if [ -d "$UVM" ]; then
    printf "文件数: "; ls "$UVM" | wc -l
    echo "--- 架构相关代码（MMU/fault buffer/CE）是否在 ---"
    ls "$UVM" | grep -iE "mmu|fault|ce_|hmm|migration" | sed -n '1,8p'
else
    echo "未找到 $UVM"
fi

echo
echo "=== ⑤ kernel_gsp.c 行数（版本漂移证据）==="
KG="$OGKM/src/nvidia/src/kernel/gpu/gsp/kernel_gsp.c"
[ -f "$KG" ] && wc -l "$KG"
echo "对照: ogkm 580.126.20 时为 5691 行"
RPC="$OGKM/src/nvidia/src/kernel/vgpu/rpc.c"
[ -f "$RPC" ] && { printf "rpc.c（注意在 vgpu/ 下）: "; wc -l < "$RPC"; }
echo "--- RPC_QUEUE_COUNT ---"
grep -rn "RPC_QUEUE_COUNT\|RPC_TASK_RM_QUEUE_IDX" "$OGKM/src/nvidia/inc/kernel/gpu/gsp/" 2>/dev/null | sed -n '1,4p'

echo
echo "=== ⑥ gsp_*.bin 在仓库里吗？（应不在）==="
find "$OGKM" -name "gsp_*.bin" -o -name "ucodes_*.bin" 2>/dev/null | sed -n '1,3p'
echo "(空 = 不在仓库，固件随驱动二进制发布，HOST ONLY)"
echo "--- 本机 host 上的固件 ---"
ls /lib/firmware/nvidia/*/gsp_*.bin 2>/dev/null | head -3 || echo "(未找到，路径可能不同)"

echo
echo "=== ⑦ 两套 flags 定义文件 + flags==0 陷阱 ==="
for f in src/nvidia/inc/kernel/rmapi/control.h \
         src/nvidia/src/kernel/rmapi/resource_desc_flags.h; do
    [ -f "$OGKM/$f" ] && echo "存在: $f" || echo "缺失: $f"
done
echo "--- RMCTRL_FLAGS_KERNEL_PRIVILEGED 的值（应为 0）---"
grep -n "RMCTRL_FLAGS_KERNEL_PRIVILEGED\|RMCTRL_FLAGS_NON_PRIVILEGED" \
    "$OGKM/src/nvidia/inc/kernel/rmapi/control.h" 2>/dev/null | sed -n '1,4p'
echo "--- RS_FLAGS_NONE 的值（应为 0）---"
grep -n "RS_FLAGS_NONE\|RS_FLAGS_ALLOC_NON_PRIVILEGED" \
    "$OGKM/src/nvidia/src/kernel/rmapi/resource_desc_flags.h" 2>/dev/null | sed -n '1,4p'
echo "判读: 两个 0 意味着 **flags==0 是最特权，不是最宽松**（S15）"

echo
echo "=== 完成 ==="