#!/usr/bin/env python3
"""
S6 实验：量化 ABI 漂移 —— 同一个 class 在不同 release 的 params sizeof 差多少。

数据源（都是本项目已 checked-in 的生成表）：
  A. guest fallback : driver/gen/nvgpu_rmalloc_classes.h   （钉 595.58.03）
  B. backend 各版本 : gen/src/rmallow/v*.rs                （AllowClass::new(id, size, required)）

用法：
  ./diff-tables.py <virtio-nvgpu 根目录>

只读分析，不修改任何项目文件。
"""
import re
import sys
from pathlib import Path


def parse_guest_header(p: Path):
    """case 0xNNNN: return SIZE;  /* NAME */"""
    out = {}
    for m in re.finditer(
        r'case\s+(0x[0-9a-fA-F]+)\s*:\s*return\s+(\d+)\s*;\s*/\*\s*([A-Za-z0-9_]+)',
        p.read_text(),
    ):
        out[int(m.group(1), 16)] = (int(m.group(2)), m.group(3))
    return out


def parse_rmallow(p: Path):
    """AllowClass::new(0xNNNN, SIZE, bool),  // NAME"""
    out = {}
    for m in re.finditer(
        r'AllowClass::new\((0x[0-9a-fA-F]+),\s*(\d+),\s*(?:true|false)\),?\s*//\s*([A-Za-z0-9_]+)',
        p.read_text(),
    ):
        out[int(m.group(1), 16)] = (int(m.group(2)), m.group(3))
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    root = Path(sys.argv[1])
    gh = root / "driver/gen/nvgpu_rmalloc_classes.h"
    if not gh.exists():
        print(f"FAIL: 找不到 {gh}")
        return 1

    guest = parse_guest_header(gh)
    ver = next((l for l in gh.read_text().splitlines()[:8]
                if "auto-generated from" in l), "?")
    print("=== A. guest fallback 表 ===")
    print(f"  {gh}")
    print(f"  {ver.strip()}")
    print(f"  解析到 {len(guest)} 个 class")

    rmdir = root / "gen/src/rmallow"
    tables = {}
    # 按真实版本号排序，而非文件名字母序
    # （字母序会把 v595_104_02 排在 v595_71_05 前面，导致"相邻版本"顺序错）
    def vkey(p: Path):
        m = re.match(r'v(\d+)_(\d+)_(\d+)', p.stem)
        return tuple(int(x) for x in m.groups()) if m else (0, 0, 0)

    for f in sorted(rmdir.glob("v*.rs"), key=vkey):
        t = parse_rmallow(f)
        if t:
            tables[f.stem] = t
            print(f"\n=== B. backend 表 {f.stem} ===  {len(t)} 个 class")
    if not tables:
        print(f"FAIL: {rmdir} 下没解析到任何 v*.rs 表")
        return 1

    # ── guest fallback vs 每个 backend 版本 ──
    print("\n" + "=" * 72)
    print("=== C. guest fallback 与各 backend 版本的 sizeof 差异 ===")
    print("=" * 72)
    for name, t in tables.items():
        common = set(guest) & set(t)
        diffs = [(c, guest[c][0], t[c][0], guest[c][1] or t[c][1])
                 for c in sorted(common) if guest[c][0] != t[c][0]]
        print(f"\n--- vs {name} ---")
        print(f"  共同 class: {len(common)}   sizeof 不同: {len(diffs)}")
        if diffs:
            print(f"  {'class':>10}  {'guest':>6}  {'backend':>7}  {'差':>5}  名字")
            for c, a, b, n in diffs:
                print(f"  0x{c:08x}  {a:>6}  {b:>7}  {b-a:>+5}  {n}")
        only_guest = set(guest) - set(t)
        only_be = set(t) - set(guest)
        print(f"  仅 guest 有: {len(only_guest)}   仅 backend 有: {len(only_be)}")

    # ── backend 版本之间的漂移 ──
    print("\n" + "=" * 72)
    print("=== D. backend 相邻版本之间的 sizeof 漂移 ===")
    print("=" * 72)
    names = list(tables)
    for i in range(len(names) - 1):
        a, b = names[i], names[i + 1]
        ta, tb = tables[a], tables[b]
        common = set(ta) & set(tb)
        diffs = [(c, ta[c][0], tb[c][0], ta[c][1] or tb[c][1])
                 for c in sorted(common) if ta[c][0] != tb[c][0]]
        print(f"\n--- {a} → {b} ---")
        print(f"  共同 class: {len(common)}   sizeof 变化: {len(diffs)}")
        for c, x, y, n in diffs:
            print(f"  0x{c:08x}  {x:>6} → {y:<6} ({y-x:+d})  {n}")

    # ── 重点核对 primer §3.5 举的两个例子 ──
    print("\n" + "=" * 72)
    print("=== E. 核对 primer §3.5 举的漂移例子 ===")
    print("=" * 72)
    for c, label in [(0x906F, "GF100_CHANNEL_GPFIFO"), (0xA06C, "KEPLER_CHANNEL_GROUP_A")]:
        g = guest.get(c, (None, "?"))[0]
        print(f"\n  0x{c:04x} {label}")
        print(f"    guest fallback (595.58.03): {g}")
        for name, t in tables.items():
            print(f"    {name:>16}: {t.get(c, (None,))[0]}")

    print("\n=== 判读 ===")
    print("  任何非零差异都证明：**同一个 class 的 sizeof 会随 release 变**。")
    print("  → 编译期写死的表不可能对所有 release 正确（S6 核心论断）。")
    print("  → 这就是为什么 alloc_sizes 走 backend 活表，而 guest 表只作 fallback。")
    return 0


if __name__ == "__main__":
    sys.exit(main())