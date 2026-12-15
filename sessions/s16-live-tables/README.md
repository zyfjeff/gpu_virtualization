# S16｜ABI 会变，怎么办？—— 活表与 drift refusal

> **Part VI — 收束** · 约 2h · Tier 1 + Tier 2 实验
> **回收 S6 长线残留**，并**回到 S1 的问题给出完整回答**
> **本讲自包含**：所需机制与代码全部写在这里。出处以 `文件:行` 标注。
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S6 量化了 ABI 漂移：595→615 有 **12 个 class** 的 sizeof 变了（全 +8），535→580 有 **23 个**（含一个 **-1568**）。

于是最后一问：

> **整套版本知识怎么管理？**

三个具体问题：

1. **为什么 `rmctrl` 用静态表（guest 也自带一份），而 `alloc_sizes` 用活表？** 同一个项目里两种策略，是设计不一致吗？
2. **本机跑 595.99.02，而 backend 只有 535.129.03 / 580.178.04 / 595.71.05 / 595.104.02 / 615.71.09 五张表。** 会发生什么？
3. **加一个新 release 要改哪些东西？** 需要改手写代码吗？

---

## 2. 第一性原理

### 2.1 编译期无法知道运行时版本

这是全部设计的根约束。guest 模块编译时，host 可能跑任何 release。

两条路：
- **A. guest 自带多版本静态表，按 `driver_version` 索引**
- **B. backend 带表，probe 期发给 guest**

**本项目对 `rmctrl` 用 A，对 `alloc_sizes`/`uvm_cmds`/`osdesc` 用 B。** 为什么？

### 2.2 判据是"降级模式安全吗"

| | rmctrl | alloc_sizes |
|---|---|---|
| 表的内容 | 哪些 RM control 的参数里带一个 RM 会解引用的指针 | 每个 class 的参数 sizeof |
| 表缺失/选错的后果 | guest 不知道要不要附带 deep pointer 段 → **backend 拒绝该 control** | guest 拷错字节数 → **RM 读越界垃圾** |
| 降级模式 | **拒绝**（安全） | **静默错误**（危险） |
| 策略 | **静态表可接受**（A） | **必须活表**（B） |

**推论：判据不是"表大不大"，而是"选错表时会不会静默出错"。**

- 拒绝是安全的：调用失败，用户看到错误，可以排查
- 静默拷错字节是危险的：RM 读到垃圾当有效字段，行为漂移，无错误

`driver/virtio_gpu_nv.c:2078-2088` 的 war story 正是后者（S6 已引）。

### 2.3 为什么 rmctrl 还额外需要"静态"

除了降级安全，rmctrl 还有一个约束：**guest 需要在发请求前就知道要不要附带 deep pointer 段**。这个判断在热路径上。

而且 `rmctrl_extract.py` **一次写两边**（`gen/README.md` 生成器表：输出 `src/rmctrl/` **和** `../driver/rmctrl/`），5 个版本一一对应。**这是刻意重复，不是遗漏。**

### 2.4 为什么活表放 backend 而不是 guest

即便降级危险，也可以选 A（guest 自带多版本表）。为什么不？

1. **backend 本来就需要这些表给自己用**。`rmallow` 不只是 sizeof，还是**允许列表**（S15 的规则门）；`uvm` 表 backend 也用来校验请求。**既然 backend 必须带，再让 guest 带一份就是纯重复。**
2. **生成依赖重**。生成表需要 ogkm checkout + C 工具链 + Python。放 backend 构建链路里，guest 模块构建只需内核头文件树（`make -C driver KDIR=...`）。
3. **运维解耦**。host 换新驱动 → 只重编 backend。guest 镜像里的 `.ko` 不动。
4. **失败模式更硬**。backend `select(v)` 返回 None → **拒绝启动**（S15 §3.2）。没有"带错表静默跑"的可能。
5. **`exact` 语义只在 backend 有意义**。退化用老表时要收紧行为，这需要同时知道"表是哪个版本"和"host 是哪个版本"。

### 2.5 版本匹配与退化

`gen/README.md`：

> "The backend selects the table for the host's release at start. **A release with no profile of its own gets the nearest older one**, and where an older table would be **wrong rather than incomplete**, the backend **refuses instead**."

**"wrong rather than incomplete" 是关键区分**：
- **incomplete**（老表没描述新 release 加的 control）→ 可以退化，拒绝那些新 control 即可
- **wrong**（老表描述的 sizeof 与新 release 不同）→ **不能退化**，必须拒绝

---

## 3. 代码印证

### 3.1 五个 section 的 GET_SYS_FILES

`nvgpu_fetch_sys_files @ :4959`，一次消息拉回五节：

| Section | 内容 | 格式 | 消费者 |
|---|---|---|---|
| 1 | sysfs 文件（PCI config space） | **positional**，`(path_len, content_len, path, content)` 循环，`(0,0)` 终止 | `nvgpu_pci_init` |
| 2 | DRI 设备列表 | **positional**，count + 52B 记录 + name | `nvgpu_dri_init` |
| 3 | **alloc_sizes** | **magic `NVAL` 0x4e56414c** + count + (class_id, params_size) | `nvgpu_host_alloc_param_size` |
| 4 | **uvm_cmds** | **magic `NVUV` 0x4e565556** + count + (num, params_size, fd_kind, fd_at) | `nvgpu_uvm_ioctl` |
| 5 | **osdesc** | **magic `NVOD` 0x4e564f44** + 22 word | `nvgpu_registration_route` |

### 3.2 为什么 3/4/5 要 magic 而 1/2 不用

`:5151-5158` 注释：

> "Guarded by a magic word rather than by position. The DRI section above is positional, and a backend that does not write it does not fail — the guest reads whatever follows the terminator as a count. **This section cannot be read that way: a backend too old to send it leaves zeroed buffer here, and a count read out of zeroes would look like an answer.**"

**因为 `resp_buf` 是 `kvzalloc` 的全零**，"count=0" 与"section 缺失"在字节层不可区分。magic 把"缺失"变成明确信号。

### 3.3 一个注释与代码对不上的地方（诚实标注）

Section 4 的注释（`:5210-5214`）说：

> "Magic-guarded for the same reason as section 3, and **read even when section 3 was absent** — the magic says which section this is, so a backend that sends one and not the other is read correctly either way."

**但代码在 section 3 magic 不匹配时直接 `goto out`**（`:5172`），section 4/5 根本不会被读。

要让代码符合注释，section 3 失败时应 `p` 不动、继续试 section 4 的 magic。**当前实现下"只发 4 不发 3"这种组合不工作。**

实际不出问题的原因：现实里 backend 要么三节都发、要么都不发。**但注释与代码语义对不上，是一处可澄清/修正的点。**

> **课程方法论**：读代码时遇到注释与实现矛盾，**以代码为准并标注**，不要替它圆场。

### 3.4 选表与 exact

`device/src/nvidia/mod.rs:534-571`

```rust
let Some(allow) = abi::rmallow::select(v) else { return Err("no RM allowlist") };
...
if !sel.exact {
    // The table is an older release's. It cannot describe a control
    // this release added, so a control any release describes and this
    // table does not is refused rather than forwarded.
}
```

各表的 `select(v)` 在 `gen/src/{rmctrl,rmallow,uvm,osdesc,vidmem}/mod.rs`，`PROFILES` 按升序存放，`select` 用 `.iter().rev().find(|p| p.version <= v)` 取**最近的老表**。

> **精确化注记（源码核查）**：上面 `if !sel.exact` 的注释描述的是*意图*；
> 在 `mod.rs`（函数 `set_host_driver_version`，约 520 起）里 `!exact` 分支**只打 warn**，
> **真正的拒绝执行在 `device/src/nvidia/nested.rs:293-302`**（`!exact && in_any_table` → `NV_ERR_NOT_SUPPORTED`）。
> 即"老表没描述的 control 拒绝而非转发"的落点在 nested 转发路径，不在选表处。逻辑与讲义一致，位置需分清。
> 另：`WindowPlacer` trait 除 place/withdraw/place_pool/withdraw_pool 外还有第五个方法 `revalidate_pools`（S9）。

### 3.5 加一个 release 要改什么

`gen/README.md` "Adding a release"：

```sh
1. checkout ogkm at the release tag
2. 跑每个生成器，把新文件加进该表的 mod.rs
   ./rmctrl_extract.py  --ogkm ... --version NEW > src/rmctrl/vNEW.rs   # 同时写 ../driver/rmctrl/vNEW.h
   ./rmallow_extract.py --ogkm ... --version NEW > src/rmallow/vNEW.rs
   ./uvm_extract.py     --ogkm ... --version NEW > src/uvm/vNEW.rs
   ./osdesc_extract.py  --ogkm ... --version NEW > src/osdesc/vNEW.rs
   ./vidmem_extract.py  --ogkm ... --version NEW > src/vidmem/vNEW.rs
3. cargo test -p abi      # 表内部一致性 + 与相邻 release 对比 + fixtures
4. 在跑该 release 的 host 上跑 rig 的 probe set
```

**必须更新**：`gen/src/{versions,rmctrl,rmallow,uvm,osdesc}/vNEW.rs`（前 5 张缺了 backend 拒启动）+ `vidmem`（可降级）+ 顺带产出的 `driver/rmctrl/vNEW.h`（guest `.ko` 需重编）

**不用动**：`driver/gen/nvgpu_rmalloc_classes.h`（fallback，新 backend 必发 section 3，永远查不到它）、`driver/virtio_gpu_nv.c`、`device/` 业务代码

**→ 版本知识收敛到 `gen/` 一处，guest 模块本身版本无关（除 rmctrl 这个刻意重复）。**

---

## 4. 实验

### 4.1 Tier 1：本机 595.99.02 的真实 drift 案例

**这是机器自带的教学靶子**（S4 已确认 tag 存在）。

```sh
cd labs/baremetal/s06-abi-drift
./diff-tables.py /root/code/virtio-nvgpu
```

**实测结论**（S6）：
- backend 表集合：535.129.03 / 580.178.04 / **595.71.05** / **595.104.02** / 615.71.09
- 本机 **595.99.02** 落在 595.71.05 与 595.104.02 之间，**无精确匹配**
- → `select(v)` 退化选 **595.71.05**，`exact = false`

**但 S6 还测到一个细微事实**：guest fallback（595.58.03）与 595 系列两张表 **sizeof 零差异**。所以对本机而言，退化表**恰好是正确的**。

**判读**：`exact=false` 触发的是**收紧行为**（老表没描述的 control 拒绝），不是"sizeof 一定错"。**两者要分开看。**

### 4.2 Tier 1 延伸：为 595.99.02 生成新表

**tag 已确认存在**（S4 实验：`git ls-remote --tags | grep 595.99.02` → 2 条）。

```sh
cd /root/gpu-virt-lab/open-gpu-kernel-modules   # 已 checkout 595.99.02
cd /root/gpu-virt-lab/virtio-nvgpu/gen
./rmallow_extract.py --ogkm /root/gpu-virt-lab/open-gpu-kernel-modules \
    --version 595.99.02 > /tmp/v595_99_02.rs
# 对比 /tmp/v595_99_02.rs 与 src/rmallow/v595_71_05.rs
```

**预期**：若 595.99.02 与 595.71.05 之间 sizeof 无变化，两表应高度一致 → **印证"退化表恰好正确"**。若有差异，就找到了真实的 drift。

**这是把 S6 的"表间对比"升级为"表 vs 真值"对比。**

> **实测结果（python3.11 跑 rmallow_extract.py @ 595.99.02 ogkm）**：
> 生成表 927 行，209 classes（147 allowed / 61 refused / 1 not compiled）。与 v595_71_05.rs 规范化对比：
> - **AllowClass（alloc sizeof）：完全一致** ✓ —— S6"退化表恰好正确"**对 alloc_sizes 成立**
> - **AllowCtrl（control 参数尺寸）：2 处真实漂移**：
>   `0x00801306` 80→88 (+8)、`0xa0810124` 56→80 (+24)
>
> **细化论断**："本机退化表恰好正确"**仅对 alloc_sizes 成立**；control 参数尺寸在 595 系列内部
> （595.71→595.99）已有 2 处漂移。原文把范围说宽了。**这反而强化 S16 核心：漂移连同一版本系列内部都在发生**，
> `exact=false` 收紧 + 活表不是过度设计。
> （注：实验机默认 python3.6 不支持 `subprocess.capture_output`，须用 python3.11 跑提取器。）

### 4.3 Tier 2：观察 GET_SYS_FILES 五节

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-cuda.sh
# guest dmesg 里找：
#   "the host's RM sizes %d allocation class(es)"
#   "the host release takes %d UVM call(s)"
#   "memory may be registered by address, class 0x%04x"
# backend 日志里找：
#   "GET_SYS_FILES: RM's allocation sizes for N class(es)"
#   "GET_SYS_FILES: N UVM command(s), M carrying a descriptor"
```

**判读**：五节都到位 → guest 的 alloc_sizes / uvm_cmds / osdesc 全部来自活表，而非编译内建。

---

## 5. 收束：回到 S1 的问题

十六讲走完，现在能完整回答 S1 那个问题了：

> **你会虚拟化网卡，那你会虚拟化 GPU 吗？**

**答案：不能照搬，因为 GPU 与网卡在三个第一性约束上不同。**

| 约束 | 网卡 | GPU | 导致的讲次 |
|---|---|---|---|
| **谁编程硬件** | guest 内核填描述符，格式公开 | **闭源 UMD 写命令缓冲，格式闭源** | S1/S2/S11 |
| **数据归属地** | 数据在 guest 内存，**设备是访客**；出口在 host | **数据在显存，guest 是访客** —— guest RAM 里没有 framebuffer，须新建映射（VMM 无现成表可查） | S1/S9 |
| **完成通知** | 中断可注入 guest | **中断在 host，guest 收不到** | S10 |

**所以正解是虚拟化 ABI，不是虚拟化设备：**

```
UMD 原封不动留在 guest（S2）
  ↓ 它脚下的 /dev/nvidia* 被换成 virtio-nvgpu（S1/S3）
  ↓ 设置期 ioctl 经 ctrl_vq 转发（S3/S7）
      指针 → 拷内容或共享物理页（S7/S8）
      handle → 跨文件翻译（S5/S7）
      fd → guest 侧 fget 换 handle（S7）
  ↓ 数据面一次握手换永久共享（S9）
      window（显存替身孔径）+ aperture（UVM 池指定地址）
  ↓ 运行期提交 = 三次内存写 + 一次 MMIO 写，零 ioctl（S11）
  ↓ 完成通知经 event_vq 反向送达（S10）
```

**而这套设计的边界也是第一性原理决定的：**

- **managed memory 不行**（S14）：`remap_pfn_range` + 无 `.fault` = 页表不可再生，与"页按需迁移"互斥
- **不是硬件隔离**（S15）：无 IOMMU，GPU MMU 是唯一隔离，host 驱动在信任基里
- **ABI 会漂**（S6/S16）：所以版本知识收敛到 `gen/`，活表优先，降级模式必须安全

**最后一句**：这门课的方法不是"记住 NVIDIA 怎么做"，而是**从约束推出必然性，再用代码和实测验证**。十六讲里每一个设计决定，都能追溯到一条约束；每一处静默失败，都源于某个归属或语义的错配。

---

## 附：本讲的第一性原理链条

```
编译期无法知道运行时 release
  → 两条路：guest 自带多版本静态表 / backend 带表 probe 期发
  → **判据是"选错表时会不会静默出错"**
      ├─ rmctrl：选错 → backend 拒绝该 control → **安全** → 静态表可接受
      └─ alloc_sizes：选错 → 拷错字节 → RM 读垃圾 → **危险** → 必须活表

活表放 backend 而非 guest
  → backend 本来就需要（allowlist 是规则门）→ 避免重复
  → 生成依赖重（ogkm + cc + python）→ 不污染 guest 构建
  → 运维解耦（换 host 驱动只重编 backend）
  → 失败更硬（缺表拒启动，而非静默降级）

版本无精确匹配 → 取最近老表 + exact=false
  → 区分 incomplete（老表没描述新 control）vs wrong（sizeof 不同）
      → incomplete 可退化（拒绝新 control）
      → wrong 必须拒绝

本机 595.99.02 无精确表 → 退化 595.71.05
  → 但 S6 实测 sizeof 零差异 → **退化表恰好正确**
  → exact=false 触发的是收紧行为，不是"sizeof 一定错"

加新 release = 跑生成器 + 加 mod.rs + cargo test + rig probe
  → 手写代码不动 → 版本知识收敛到 gen/ 一处
```