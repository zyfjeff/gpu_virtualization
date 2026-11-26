# S16 实验：预期输出与判读

**Tier 1 已真跑验证**（复用 S6 脚本）· **Tier 2 已真跑（五节全部送达）**

## 实验 A：本机 595.99.02 的真实 drift 案例（已验证）

```sh
cd labs/baremetal/s06-abi-drift
./diff-tables.py /root/code/virtio-nvgpu
```

### 实测结论（S6 已跑）

| 项 | 值 |
|---|---|
| backend 表集合 | 535.129.03 / 580.178.04 / **595.71.05** / **595.104.02** / 615.71.09 |
| 本机驱动 | **595.99.02** |
| 精确匹配 | **无** |
| `select(v)` 退化选 | **595.71.05**（最近的老表） |
| `exact` | **false** |

### 但有一个细微事实（S6 实测）

**guest fallback（595.58.03）与 595 系列两张表 sizeof 零差异。**

所以对本机而言，**退化表恰好是正确的**。

### 判读（关键区分）

**`exact=false` 触发的是"收紧行为"，不是"sizeof 一定错"。** 两者要分开看：

| | 含义 | 本机情况 |
|---|---|---|
| `exact=false` 的**行为** | 老表没描述的 control **拒绝而非转发** | 生效 |
| `exact=false` 的**风险** | 老表描述的 sizeof 可能与新 release 不同 | **本机恰好无差异** |

**通过判据**：能说出这两者的区别，并指出"退化表恰好正确"是巧合而非保证（换 615 host 就 12 处错）。

## 实验 B：为 595.99.02 生成新表（tag 已确认存在）

**S4 实验已确认**：`git ls-remote --tags | grep 595.99.02` → 2 条（tag + deref）。

```sh
# ogkm 已 checkout 595.99.02（实验 0 步骤 1 做的浅克隆）
cd /root/gpu-virt-lab/virtio-nvgpu/gen
./rmallow_extract.py --ogkm /root/gpu-virt-lab/open-gpu-kernel-modules \
    --version 595.99.02 > /tmp/v595_99_02.rs

# 与退化选中的表对比
diff <(grep -o 'AllowClass::new(0x[0-9a-f]*, [0-9]*' /tmp/v595_99_02.rs | sort) \
     <(grep -o 'AllowClass::new(0x[0-9a-f]*, [0-9]*' src/rmallow/v595_71_05.rs | sort)
```

### 预期

| 情况 | 含义 |
|---|---|
| **两表高度一致** | 印证"退化表恰好正确"；595.71.05 → 595.99.02 之间 sizeof 无变化 |
| **有差异** | **找到真实 drift**；记录哪些 class、差多少 |

**这是把 S6 的"表间对比"升级为"表 vs 真值"对比。**

### 注意

- 提取器需要 **python3 + cc**（本机都有）
- 它会**编译 C probe** 取 sizeof（`gen/rmallow_extract.py` 头注释："Sizes are not transcribed"）
- 若提取器因"未分类的新条目"停下（README 说"a release that adds an unclassified entry stops the script, so a person reads it first"），**这是设计行为**，需人工分类

## 实验 C（Tier 2）：观察 GET_SYS_FILES 五节

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-cuda.sh
```

### 要抓的日志行

**guest dmesg**（`driver/virtio_gpu_nv.c`）：
```
:5204  "virtio-gpu-nv: the host's RM sizes %d allocation class(es)"
:5279  "virtio-gpu-nv: the host release takes %d UVM call(s)"
:5355  "virtio-gpu-nv: memory may be registered by address, class 0x%04x"
:5142  "virtio-gpu-nv: DRI %s (%u:%u) slot %u, nvidia gpu_id=0x%x, page kind %u/%u, sector layout %u"
```

**backend 日志**（`device/src/nvidia/files.rs`）：
```
:254   "GET_SYS_FILES: RM's allocation sizes for {} class(es)"
:338   "GET_SYS_FILES: {} UVM command(s), {} carrying a descriptor"
:407   "GET_SYS_FILES: memory may be registered by address on 3 routes, class {:#06x}"
:439   "GET_SYS_FILES: {} DRI device(s)"
```

### 判读

- [ ] 五节都到位 → guest 的 alloc_sizes / uvm_cmds / osdesc **全部来自活表**
- [ ] 若出现 `:5169` **"backend sent no allocation sizes; using the table built into this module"** → 说明走了 fallback，**要查为什么**
- [ ] 若出现 `:5225` **"backend sent no UVM command table; UVM calls will be refused"** → CUDA 会起不来

## 延伸（学生自己做）

1. **验证注释与代码的矛盾**：构造一个只发 section 4 不发 section 3 的应答，看 guest 是否读到 section 4。**预期：读不到**（`:5172` 是 `goto out`），与 `:5210-5214` 的注释矛盾
2. **加一个假想的新 release**：走一遍 `gen/README.md` 的四步，确认**手写代码一行都不用改**
3. **对照 fixtures**：`gen/fixtures/580.178.04.tsv` 来自 Tesla T4，与本机同款卡 → 可比性最高。检查生成表与 fixture 是否一致

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| 提取器停下 | 新 release 有未分类条目 | **设计行为**，人工读并分类 |
| 生成表与 595.71.05 差异大 | 真实 drift | 记录；这正是活表存在的理由 |
| guest 走了 fallback | backend 太老 / section 3 没发 | 查 backend 版本与 `write_alloc_size_section` 的 `self.rmallow` 是否为 None |
| ogkm tag 不存在 | 该 release 无 tag | 降级为"只观测 drift refusal"（S6 已足够） |

## 收束

本讲是最后一讲。**README §5 回到 S1 的问题给出完整回答** —— 十六讲的问题链在此闭合。

## ✅ T2 实测：五节全部送达（2026-11-26）

backend 日志实测：
```
GET_SYS_FILES: 2 DRI device(s)
GET_SYS_FILES: RM's allocation sizes for 123 class(es)
GET_SYS_FILES: 68 UVM command(s), 7 carrying a descriptor
GET_SYS_FILES: memory may be registered by address on 3 routes, class 0x0071
```

guest dmesg 对应：
```
virtio-gpu-nv: the host's RM sizes 123 allocation class(es)
virtio-gpu-nv: the host release takes 68 UVM call(s)
virtio-gpu-nv: memory may be registered by address, class 0x0071
virtio-gpu-nv: DRI renderD129 (226:129) gpu_id=0x4100, page kind 6/2, sector layout 1
virtio-gpu-nv: window at 0x00003ff000000000, 1073741824 bytes
virtio-gpu-nv: UVM aperture at 0x00003ff040000000, 1073741824 bytes
```

**判读全部满足**：
- [x] 五节都到位 → alloc_sizes / uvm_cmds / osdesc **全部来自活表**
- [x] **未出现** `backend sent no allocation sizes; using the table built into this module`
      → **没有走 fallback**，编译内建表未被使用
- [x] **未出现** `backend sent no UVM command table` → UVM 可用（CUDA 10/10 已证）

**注意 123 vs 209**：活表送来 **123** 个 class，而 guest 内建 fallback 表有 **209** 个。
差异来自 backend 的 allowlist 只收**非特权类**（S15），而 fallback 表收全部 class。
**这正是"活表优先"的具体体现** —— 两者内容本就不同。

## 环境状态

**T2 已就绪**，见 [`SETUP.md`](../../../SETUP.md)。