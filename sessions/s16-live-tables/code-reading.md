# S16 源码走读

> **本文件自包含**：关键代码与实测数据已内嵌。`文件:行` 是出处标注。机制讲解见 [README.md](README.md)。

---

## 1. 五个 section 的解析

**`driver/virtio_gpu_nv.c:4959-5365`** `nvgpu_fetch_sys_files`，一次 `NVGPU_MSG_GET_SYS_FILES`(=7) 拉回五节：

| Section | 内容 | 格式 | 行号 | 消费者 |
|---|---|---|---|---|
| 1 | sysfs 文件（PCI config space） | **positional**，`(path_len, content_len, path, content)` 循环，`(0,0)` 终止 | `:4989-5079` | `nvgpu_pci_init` |
| 2 | DRI 设备列表 | **positional**，count + 52B 记录 + name | `:5081-5149` | `nvgpu_dri_init` |
| 3 | **alloc_sizes** | **magic `NVAL` 0x4e56414c** + count + (class_id, params_size) | `:5151-5207` | `nvgpu_host_alloc_param_size` |
| 4 | **uvm_cmds** | **magic `NVUV` 0x4e565556** + count + (num, params_size, fd_kind, fd_at) | `:5209-5282` | `nvgpu_uvm_ioctl` |
| 5 | **osdesc** | **magic `NVOD` 0x4e564f44** + 22 word | `:5284-5359` | `nvgpu_registration_route` |

magic 常量在 `:86-98`。

---

## 2. 为什么 3/4/5 要 magic 而 1/2 不用

**`:5151-5158`**：

> "Guarded by a magic word rather than by position. The DRI section above is positional, and a backend that does not write it does not fail — the guest reads whatever follows the terminator as a count. **This section cannot be read that way: a backend too old to send it leaves zeroed buffer here, and a count read out of zeroes would look like an answer.**"

**读什么**：`resp_buf` 是 `kvzalloc` 的全零 → **"count=0" 与 "section 缺失" 在字节层不可区分**。magic 把"缺失"变成明确信号。

**count 超上限仍推进 p**（`:5178-5186`）：

> "More than this module can hold is not a reason to stop reading: p has to end up past every record either way, because **another section follows and a section read at the wrong offset reads noise**."

---

## 3. 一处注释与代码矛盾（诚实标注）

**Section 4 的注释**（`:5210-5214`）：

> "Magic-guarded for the same reason as section 3, and **read even when section 3 was absent** — the magic says which section this is, so a backend that sends one and not the other is read correctly either way."

**但代码在 section 3 magic 不匹配时直接 `goto out`**（`:5172`），section 4/5 根本不会被读。

要让代码符合注释，section 3 失败时应 `p` 不动、继续试 section 4 的 magic。
**当前实现下"只发 4 不发 3"这种组合不工作。**

实际不出问题的原因：现实里 backend 要么三节都发、要么都不发。
**但注释与代码语义对不上，是一处可澄清/修正的点。**

> **方法论**：读代码遇到注释与实现矛盾，**以代码为准并标注**，不要替它圆场。

---

## 4. osdesc 的保守校验

**`:5343-5351`**：

```c
const struct nvgpu_osdesc_route *r[3] = {
    &dev->osdesc.alloc, &dev->osdesc.alloc_memory, &dev->osdesc.vid_heap};
dev->osdesc.valid = true;
for (i = 0; i < 3; i++) {
  if ((u64)r[i]->address_at + 8 > r[i]->params_size ||
      (u64)r[i]->limit_at + 8 > r[i]->params_size) {
    dev_warn(... "registering memory by address stays refused");
    dev->osdesc.valid = false;      // ← 一条越界，整个 osdesc 作废
  }
}
```

**读什么**：**一条 route 越界 → 整个 osdesc 失效**，不是只废那一条。保守到偏执 ——
注册路径错一点就是 GPU 读到不该读的页，是安全边界不是功能降级。

---

## 5. backend 侧序列化

**`device/src/nvidia/files.rs:190-206`** 五节按序写出。

**`:218-259`** `write_alloc_size_section`：

> "That table cannot be right. `NV_CHANNEL_GROUP_ALLOCATION_PARAMETERS` grew two words between 595 and 615 … **It is the backend that knows which release the host runs**, so the sizes come from here."

**`:261-344`** `write_uvm_section`；**`:346-412`** `write_osdesc_section`（22 word，`w[9]` reserved）；
**`:414-439`** DRI section。

---

## 6. 选表与 exact

**`device/src/nvidia/mod.rs:520-575`**：

```rust
let Some(t) = abi::versions::table_for(v) else {
    return Err(format!("host driver {v} is older than every ABI profile"));
};
self.driver = Some(v); self.abi = Some(t);
let Some(sel)   = abi::rmctrl::select(v)  else { return Err("no RM pointer table") };
let Some(allow) = abi::rmallow::select(v) else { return Err("no RM allowlist") };
let Some(uvm)   = abi::uvm::select(v)     else { return Err("no UVM command table") };
let Some(osdesc)= abi::osdesc::select(v)  else { return Err("no OS-descriptor table") };
self.vidmem = abi::vidmem::select(v);      // ← Option，可降级
...
if !sel.exact {
    // The table is an older release's. It cannot describe a control
    // this release added, so a control any release describes and this
    // table does not is refused rather than forwarded.
}
```

**读什么**：**前 5 张缺任一即拒绝启动**，不是降级运行。`vidmem` 是 Option（只影响 `--vram-limit-mib` 准确度）。

各表的 `select(v)` 在 `gen/src/{rmctrl,rmallow,uvm,osdesc,vidmem}/mod.rs`，按 `PROFILES` 升序版本匹配。

---

## 7. 为什么 rmctrl 用静态表而 alloc_sizes 用活表

**判据是"降级模式安全吗"**：

| | rmctrl | alloc_sizes |
|---|---|---|
| 表内容 | 哪些 control 的参数带 RM 会解引用的指针 | 每个 class 的参数 sizeof |
| 选错后果 | guest 不知要不要带 deep pointer 段 → **backend 拒绝该 control** | guest 拷错字节 → **RM 读越界垃圾** |
| 降级模式 | **拒绝**（安全） | **静默错误**（危险） |
| 策略 | **静态表可接受** | **必须活表** |

**`driver/virtio_gpu_nv.c:599-603`**：

> "RM controls whose parameters carry a pointer RM dereferences, for this host release. **NULL when none covers it: the backend then refuses every such control**, and this half sends no segments for them."

**`:5578-5583`**：`nvgpu_rmctrl_table_for(driver_version)`，找不到只 warn。

**`gen/README.md` 生成器表**：`rmctrl_extract.py` 输出 **`src/rmctrl/` 和 `../driver/rmctrl/`** —— **一次写两边，刻意重复**。
5 个版本一一对应（`driver/rmctrl/v*.h` ↔ `gen/src/rmctrl/v*.rs`）。

**为什么活表放 backend 而非 guest**（即便降级危险也可选静态多版本表）：
1. **backend 本来就需要**（allowlist 是 S15 的规则门）→ 避免重复
2. **生成依赖重**（ogkm + cc + python）→ 不污染 guest 构建（只需 `make -C driver KDIR=...`）
3. **运维解耦**（换 host 驱动只重编 backend，guest `.ko` 不动）
4. **失败更硬**（缺表拒启动，而非静默降级）
5. **`exact` 语义只在 backend 有意义**（需同时知道表版本与 host 版本）

---

## 8. incomplete vs wrong

**`gen/README.md`**：

> "A release with no profile of its own gets the nearest older one, and where an older table would be **wrong rather than incomplete**, the backend refuses instead."

- **incomplete**（老表没描述新 release 加的 control）→ 可退化，拒绝那些新 control 即可
- **wrong**（老表描述的 sizeof 与新 release 不同）→ **不能退化**，必须拒绝

**一个兼容性缺口**：`gen/src/versions/`（前端 ioctl 尺寸）**只有 3 张表**（535.129.03、580.178.04、595.71.05），
而 rmctrl/rmallow/uvm/osdesc/vidmem 各 5 张。且 `versions` 模块**没有 `exact` 标志**，nearest-older 回退是**静默的**。

不是安全漏洞（每条 ioctl 仍过 `check_abi`，尺寸不符就拒，fail-closed），但是兼容性缺口。

---

## 9. 加一个 release 要改什么

**`gen/README.md`** "Adding a release" 四步：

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

**必须更新**：`gen/src/{versions,rmctrl,rmallow,uvm,osdesc}/vNEW.rs` + `vidmem`（可降级）+ `driver/rmctrl/vNEW.h`（guest `.ko` 重编）

**不用动**：`driver/gen/nvgpu_rmalloc_classes.h`（fallback，新 backend 必发 section 3，永远查不到它）、
`driver/virtio_gpu_nv.c`、`device/` 业务代码

**本机实测 `cargo test -p abi`：61 passed, 0 failed。**

---

## 10. 本机 drift 案例与五节实测

**本机 595.99.02 不在 5 个版本里**（535.129.03 / 580.178.04 / **595.71.05** / **595.104.02** / 615.71.09），
落在 595.71.05 与 595.104.02 之间 → `select(v)` 退化选 **595.71.05**，`exact=false`。

**但 S6 实测**：guest fallback（595.58.03）与 595 系列两张表 **sizeof 零差异** → **退化表恰好正确**。

**关键区分**：`exact=false` 触发的是**收紧行为**（老表没描述的 control 拒绝），**不是"sizeof 一定错"**。

**五节全部送达的实测日志**：

backend：
```
GET_SYS_FILES: 2 DRI device(s)
GET_SYS_FILES: RM's allocation sizes for 123 class(es)
GET_SYS_FILES: 68 UVM command(s), 7 carrying a descriptor
GET_SYS_FILES: memory may be registered by address on 3 routes, class 0x0071
```

guest dmesg：
```
virtio-gpu-nv: the host's RM sizes 123 allocation class(es)
virtio-gpu-nv: the host release takes 68 UVM call(s)
virtio-gpu-nv: memory may be registered by address, class 0x0071
virtio-gpu-nv: DRI renderD129 (226:129) gpu_id=0x4100, page kind 6/2, sector layout 1
virtio-gpu-nv: window at 0x00003ff000000000, 1073741824 bytes
virtio-gpu-nv: UVM aperture at 0x00003ff040000000, 1073741824 bytes
```

**未出现** `backend sent no allocation sizes; using the table built into this module`（`:5169`）
→ **没走 fallback**，编译内建表未被使用。

**123 vs 209**：活表只含非特权类（allowlist 过滤，S15），fallback 表含全部 class。**两者内容本就不同。**

---

## 走读产出

1. 五节各是什么？哪些 positional、哪些 magic-guarded？为什么？
2. 为什么 kvzalloc 全零让 "count=0" 与"缺失"不可区分？
3. count 超上限为什么仍推进 p？
4. **section 4 的注释与代码哪里矛盾？以哪个为准？**
5. 为什么一条 osdesc route 越界要废掉整个 osdesc？
6. `select(v)` 无精确匹配时怎么办？`exact=false` 触发什么？
7. incomplete 与 wrong 的区别？为什么前者可退化后者不可？
8. 为什么 rmctrl 用静态表而 alloc_sizes 用活表？判据是什么？
9. 加新 release 要改哪些文件？哪些不用动？
10. 本机 595.99.02 无精确表，sizeof 一定错吗？