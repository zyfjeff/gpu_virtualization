# S16 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`
> **主素材：`gen/README.md` + `driver/virtio_gpu_nv.c:4959-5365`**

## 1. 生成管线全貌（15 min，必读）

| 位置 | 读什么 |
|---|---|
| **`gen/README.md` 全文** | 7 个生成器各读什么写什么；**"tables are checked in"**；**"A release with no profile of its own gets the nearest older one, and where an older table would be wrong rather than incomplete, the backend refuses instead"** |
| `gen/README.md` "Adding a release" | 四步：checkout tag → 跑生成器 + 加 mod.rs → `cargo test -p abi` → rig probe |
| `gen/README.md` "Fixtures" | `fixtures/*.tsv` 是 `nvidia_sniffer` 真硬件抓的；**"evidence only for the release and GPU architecture that produced it"**；`580.178.04.tsv` 来自 **Tesla T4**（本机同款） |

## 2. 五个 section（25 min，本讲核心）

| 位置 | 读什么 |
|---|---|
| **`driver/virtio_gpu_nv.c:4959-5365 nvgpu_fetch_sys_files`** | 全部五节 |
| `:4989-5079` | Section 1 sysfs（**positional**，`(0,0)` 终止）；只挑 `bus/pci/devices/<addr>/config` |
| `:5081-5149` | Section 2 DRI（**positional**，52B 记录 + name） |
| **`:5151-5207`** | Section 3 alloc_sizes，**magic `NVAL`**；`:5151-5158` 解释**为什么要 magic**（kvzalloc 全零 → count=0 与缺失不可区分） |
| `:5178-5186` | **count 超上限仍推进 p**（"a section read at the wrong offset reads noise"） |
| **`:5209-5282`** | Section 4 uvm_cmds，**magic `NVUV`** |
| **`:5210-5214`** | ⚠️ **注释说"3 缺失也读 4"，但 `:5172` 是 `goto out`** —— **注释与代码矛盾，以代码为准** |
| **`:5284-5359`** | Section 5 osdesc，**magic `NVOD`**，22 word |
| `:5343-5351` | **一条 route 越界 → 整个 osdesc.valid=false**（保守到偏执） |
| `:86-98` | 三个 magic 与 msg type 常量 |

## 3. backend 侧序列化（15 min）

| 位置 | 读什么 |
|---|---|
| **`device/src/nvidia/files.rs:190-206`** | 五节按序写出 |
| `:208-259` | `write_alloc_size_section` + **"That table cannot be right … It is the backend that knows which release the host runs"** |
| `:261-344` | `write_uvm_section`；**一条命令最多一个 fd** |
| `:346-412` | `write_osdesc_section`；22 word 布局；`w[9]` reserved |
| `:414-439` | DRI section |

## 4. 选表与 exact（20 min）

| 位置 | 读什么 |
|---|---|
| **`device/src/nvidia/mod.rs:520-575`** | 版本解析 → `self.abi` → **五处 `select(v)`，缺则 `return Err`** → `if !sel.exact` 收紧 |
| `gen/src/rmallow/mod.rs` `PROFILES` / `select` | 升序版本匹配 |
| `gen/src/{rmctrl,uvm,osdesc,vidmem}/mod.rs` | 各自的 select |
| **primer `:3102-3140`** | §11.6 **非精确表：drift refusal 与 release 覆盖** |
| primer `:3711-3721` | §14.2 **ABI 不稳定的活教材** |

## 5. 为什么 rmctrl 用静态表（15 min，本讲的关键区分）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:599-603` | `rmctrl` 字段注释：**"NULL when none covers it: the backend then refuses every such control"** | **降级 = 拒绝（安全）** |
| `:5578-5583` | `nvgpu_rmctrl_table_for(driver_version)`；找不到只 warn | |
| `driver/rmctrl/v*.h` | 5 个版本，与 `gen/src/rmctrl/v*.rs` 一一对应 | |
| **`gen/README.md` 生成器表** | **`rmctrl_extract.py` 输出 `src/rmctrl/` 和 `../driver/rmctrl/`** | **一次写两边，刻意重复** |
| `:2078-2088` | alloc_sizes 的 war story：**降级 = 拷错字节（危险）** | 对比 |
| `driver/gen/nvgpu_rmalloc_classes.h` | 钉 595.58.03，**只作 fallback** | |

## 6. 本讲不要读

- 各 section 消费者的实现 → 已在 S6/S8/S13 讲过
- 权限规则 → **S15**
- 假 PCI / procfs / sysfs 实现 → S2/S9 已列入口

---

## 走读产出

1. 五个 section 各是什么？哪些 positional、哪些 magic-guarded？为什么？
2. 为什么 kvzalloc 的全零缓冲让"count=0"与"缺失"不可区分？
3. count 超上限为什么仍要推进 p？
4. **section 4 的注释与代码哪里矛盾？以哪个为准？**
5. 为什么一条 osdesc route 越界要废掉整个 osdesc？
6. `select(v)` 无精确匹配时怎么办？`exact=false` 触发什么？
7. **incomplete 与 wrong 的区别是什么？为什么前者可退化后者不可？**
8. 为什么 rmctrl 用静态表而 alloc_sizes 用活表？判据是什么？
9. 加一个新 release 要改哪些文件？哪些不用动？
10. 本机 595.99.02 无精确表，会发生什么？sizeof 一定错吗？