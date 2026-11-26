# S15｜这不是硬件隔离 —— 信任边界与权限重放

> **Part VI — 收束：失败、边界、演化** · 约 2h · Tier 2 实验
> 承接 S14 残留问题：*guest 能不能通过 backend 做到它在裸机上做不到的事？*
> 复用来源：primer §9.1-9.5、§11.1-11.11、`SECURITY.md`、`ARCHITECTURE.md:167-171`
> 代码锚点见 [code-reading.md](code-reading.md)

---

## 1. 问题

S14 展示了一个"四方都成功但语义错了"的失败。本讲问一个更根本的：

> **这套东西的安全边界在哪？**

`ARCHITECTURE.md:167-171` 说得很直白：

> "**It isn't hardware isolation.** There's no IOMMU between guest GPU work and the host. The GPU's own MMU separates them, so **the host NVIDIA driver is part of the trusted base**. … passthrough or vGPU is stronger."

`README.md` 更直接：**"It's roughly the same trust boundary Docker containers have."**

三个具体问题：

1. **backend 以服务账号跑在 host 上。** RM 会答应它很多请求 —— 那些请求若来自 guest 自己的 uid 会被拒。**这算不算提权？**
2. **RM 的权限模型能直接拿来用吗？** 它回答的是什么问题？
3. **`flags == 0` 为什么是最特权？** 这个陷阱怎么防？

---

## 2. 第一性原理

### 2.1 没有 IOMMU 意味着什么

passthrough 的隔离靠 **IOMMU**：设备 DMA 被限制在分配给该 VM 的物理页内。

本项目**没有 IOMMU 介入** —— GPU 直接 DMA 到 host 物理地址（包括 window 背后的页、stitch 出的别名映射）。

隔离靠的是 **GPU 自己的 MMU**（每个 channel 有自己的 VA 空间，S11 的 `FERMI_VASPACE_A`）。

推论：**GPU MMU 的正确性由 host NVIDIA 驱动保证** → **host 驱动在信任基里**。它若有漏洞，隔离就破了。

**这不是可以靠 backend 加固弥补的** —— backend 管不到 GPU MMU 的页表。

### 2.2 另一个 principal：降权不够

一个自然的想法：backend 别用 root 跑，降权到普通用户，不就安全了？

**不够。** primer §11.1 的标题就是"**为什么降权不够：另一个 principal**"。

推演：

```
guest 里的进程 uid=1000（普通用户）
  → 它若在裸机直接调 RM，RM 按 uid=1000 判权限
  → 某些命令会被拒

但在本项目里：
  guest 调用 → virtio-nvgpu → **backend 进程**（uid=nvgpu-test，能打开 /dev/nvidia*）
  → RM 看到的调用者是 **backend**，不是 guest 进程
  → RM 按 backend 的权限判
```

**RM 检查的 principal 变了。** 即使 backend 降权到非 root，它仍然是一个**能打开 GPU 设备节点的账号**，比 guest 里那个"什么设备都摸不到"的进程权限大。

推论：**backend 必须自己重放 RM 的权限规则**，在转发前判断"这个调用，guest 那个 uid 在裸机上能不能做"。

### 2.3 RM 的权限模型里没有"多租户"

primer §9.5 是本讲最关键的一段：

> RM 的每条规则回答的都是同一个问题：**一个本地用户能不能问本地机器。** 在裸机上这个问答是自洽的 —— 你在这台机器上，你问这台机器的事。它从来没有被要求回答「**一个租户能不能问宿主机的机器**」，因为 **RM 的世界里没有租户**。
>
> 任何把 RM 放到代理后面的方案，都必须在 RM 之外自己补上这一维。

具体后果（primer §1.2 的 ⚠️）：

> `libnvidia-ml` 的很多查询会返回**关于 host 的信息**（比如哪些进程在用 GPU）。`NV2080_CTRL_CMD_GPU_GET_PIDS` 等命令 RM 认为**非特权**，但答的是 **host 的进程列表**。

**"非特权"≠"无害"。** RM 的非特权只意味着"本地用户可问"，不意味着"答案只关于你自己"。

### 2.4 `flags == 0` 为什么是最特权

S4 已给出源码证据：

```
control.h:175              RMCTRL_FLAGS_KERNEL_PRIVILEGED   0x000000000
resource_desc_flags.h:27   RS_FLAGS_NONE                    0
```

**直觉上"没有任何标志位"= 无限制。RM 的编码恰恰相反 —— 它是最高特权。**

推论：规则必须写成"**测试 non-privileged 位被置位**"，而非"测试 privileged 位没被置位"：

```
允许 ⟺ (flags & NON_PRIVILEGED) != 0  &&  (flags & 各种 PRIVILEGED/INTERNAL) == 0
```

写成 `flags == 0 → 允许` 会放行 RM 表里**所有最特权的命令**。

`gen/rmallow_extract.py:29-31` 与 `gen/src/rmallow/mod.rs:26-29` 都在防这个。

---

## 3. 代码印证：四层防护

primer §11 把 backend 的防护分成四层。

### 3.1 第 1、2 层：posture 与 sandbox

| 层 | 文件 | 做什么 |
|---|---|---|
| 1 | `device/src/posture.rs` | 进程姿态：**拒绝以 root 运行**、降权到服务账号 |
| 2 | `device/src/sandbox.rs` | **seccomp + Landlock**：限制 syscall 与文件系统访问，**在打开 GPU 之前**锁死 |

`ARCHITECTURE.md:67-68`：

> "Each VM gets its own backend process which **refuses to run as root**, and locks itself down with **seccomp and Landlock before it opens the GPU**."

**顺序很重要**：先锁再开设备。反过来就留了窗口。

`scripts/rig/box-run.sh` 用 `setpriv --reuid="$GPU_USER" --regid="$GPU_USER" --init-groups` 降权；`run-guest.sh` 注释解释为什么：

> "it refuses to start as root, because **the host driver would make every guest process an RM administrator**."

### 3.2 第 3 层之前：选表

`device/src/nvidia/mod.rs:534-558`：**缺表则拒绝启动**，不是降级运行。

```rust
let Some(sel)   = abi::rmctrl::select(v)  else { return Err("no RM pointer table") };
let Some(allow) = abi::rmallow::select(v) else { return Err("no RM allowlist") };
let Some(uvm)   = abi::uvm::select(v)     else { return Err("no UVM command table") };
let Some(osdesc)= abi::osdesc::select(v)  else { return Err("no OS-descriptor table") };
```

注释（`:538-540`）：

> "Likewise for the allowlist: **without it the backend would forward every control RM is willing to run for a service account, which is most of them.**"

### 3.3 第 3 层：两道门 —— ABI 门与规则门

primer §11.4。backend 对每个转发调用先过两道门：

1. **ABI 门**：这个 cmd 在表里吗？size 对吗？（`device/src/nvidia/ioctl.rs:92-137`，`CtrlAllow::Exact(want)` / `UpTo(max)`）
2. **规则门**：这个 cmd/class 允许 guest 用吗？（`abi::rmallow::denied(cmd)`，`ioctl.rs:86`）

### 3.4 规则从哪来：提取器的判据

`gen/rmallow_extract.py` 头注释把判据写得很严：

> * A control is listed only if **every** exported-method entry naming it sets `RMCTRL_FLAGS_NON_PRIVILEGED` and **none** sets `PRIVILEGED`, `INTERNAL` or `PRIVILEGED_IF_RS_ACCESS_DISABLED`. **One command can be exported by several classes with different flags; the strictest wins.**
> * A class is listed only if it sets `RS_FLAGS_ALLOC_NON_PRIVILEGED` and none of `INTERNAL_ONLY`, `ALLOC_PRIVILEGED`, `ALLOC_KERNEL_PRIVILEGED`, and its required access rights are `RS_ACCESS_NONE`.

**"最严者胜"** 是关键：一个命令被多个 class 导出、flags 不同时，取最严的。

### 3.5 非精确表：drift refusal

`mod.rs:571+`：`if !sel.exact` → 表是更老 release 的，**它没描述的 control 一律拒绝而非转发**。

> "The table is an older release's. It cannot describe a control this release added, so a control any release describes and this table does not is **refused rather than forwarded**."

**→ S16 主线，本机 595.99.02 正是这种情况。**

### 3.6 第 3 层最后一块：8 条手写 DENY

primer §11.7。生成的 allowlist 之外，还有 **8 条手写拒绝**（`abi::rmallow::DENY`）。

为什么需要手写？因为 §2.3 那一维 —— **RM 认为非特权但答案关于 host 的命令**，生成规则抓不到，必须人工识别。

### 3.7 第 4 层：配额

`--vram-limit-mib`（`vhost-user-nvgpu --help` 实测）：

> "Video memory the guest may hold, in MiB. Omitted, it may take the whole card. **The limit is announced in device config, so a VMM given one refuses to start a guest on a backend that is not enforcing it.**"

**双向确认**：VMM 与 backend 必须一致，否则拒绝启动。

`ARCHITECTURE.md:186-188` 诚实标注局限：

> "**VRAM limits are approximate.** `--vram-limit-mib` misses memory RM allocates internally, which is **tens of MiB per guest**."

### 3.8 一个具体失败：guest 是 root 也没用

primer §11.10 的标题就是这个。**guest 里的 root 不等于 host 的 root**，backend 的规则门不看 guest 的 uid 是否 0，只看 cmd/class 是否在 allowlist。

---

## 4. 实验（Tier 2）

**复用项目探针**：

```sh
# 能力门：每个 cap 集合恰好显示应有的节点
./scripts/rig/rig.sh caps

# 配额：三方都报 N，分配到 N 即 OOM
BACKEND_ARGS="--caps graphics,compute,video,utility --vram-limit-mib 512" \
GUEST_ARGS="VRAM_LIMIT_MIB=512" \
  ./scripts/rig/rig.sh probe rig-probe-vramlimit.sh
```

**通过判据**（`scripts/rig/README.md`）：

| 探针 | 判据 |
|---|---|
| `rig-probe-caps.sh` | 每个 capability 集合**恰好**显示它应有的节点 |
| `rig-probe-vramlimit.sh` | `nvidia-smi`、Vulkan heap、CUDA **三方都报 N**；CUDA 与 Vulkan 分配各自**停在 N 并报 OOM**；每行 PASS。**无限制时两者都跑到卡的实际大小** |

### 4.1 要观察的四层

| 层 | 怎么验 |
|---|---|
| 1 posture | 试着以 root 跑 backend → **应拒绝启动** |
| 2 sandbox | 看 backend 日志的 seccomp/Landlock 初始化；确认在打开 GPU **之前** |
| 3 规则门 | guest 里调一个特权 cmd → **应被拒**，即使 guest 是 root |
| 4 配额 | 分配到 N 即 OOM；注意**实测会超出 N 几十 MiB**（RM 内部内存，已知局限） |

### 4.2 延伸（学生自己做）

1. 在 guest 里跑 `nvidia-smi`，看它报的进程列表是 **guest 的还是 host 的** → 验证 §2.3
2. 查 `abi::rmallow::DENY` 那 8 条，逐条说明为什么生成规则抓不到它
3. 对照 `SECURITY.md`，列出**本项目明确不承诺**的隔离属性

---

## 5. 残留问题

信任边界清楚了：不是硬件隔离，host 驱动在信任基里，backend 必须自己重放权限规则并补上"多租户"这一维。

但第 3 层防护依赖那些表，而 S6 已经证明 **sizeof 会随 release 漂移**。最后一个长线问题：

> **整套版本知识怎么管理？**
>
> S6 发现 guest 自带一份钉死 595.58.03 的 fallback 表，backend 有 5 个版本的活表。
> **为什么 rmctrl 用静态表（guest 也自带一份），而 alloc_sizes 用活表？**
> 而且 **本机跑的 595.99.02 根本不在那 5 个版本里** —— 会发生什么？

→ **S16｜ABI 会变，怎么办？—— 活表与 drift refusal**（回收 S6 长线残留，并回到 S1 的问题）

---

## 附：本讲的第一性原理链条

```
没有 IOMMU → GPU 直接 DMA 到 host 物理地址
  → 隔离靠 GPU 自己的 MMU
  → MMU 正确性由 host NVIDIA 驱动保证
      → **host 驱动在信任基里**，backend 加固弥补不了

backend 是另一个 principal
  → RM 看到的调用者是 backend（能开 GPU 节点的账号），不是 guest 进程
  → 降权到非 root **仍比 guest 进程权限大**
      → backend 必须自己重放 RM 权限规则

RM 的规则回答"本地用户能不能问本地机器"
  → **RM 世界里没有租户**
  → "非特权" ≠ "无害"（GET_PIDS 答的是 host 进程列表）
      → 必须在 RM 之外补这一维 → 8 条手写 DENY

flags == 0 是 KERNEL_PRIVILEGED / RS_FLAGS_NONE
  → 直觉反了
  → 判据必须测 NON_PRIVILEGED **被置位**，而非 PRIVILEGED 没被置位
  → 一个 cmd 被多 class 导出时**最严者胜**

四层防护：posture（拒 root）→ sandbox（seccomp+Landlock，**先锁再开设备**）
          → 选表（缺表拒启动）+ ABI 门 + 规则门 + 8 条 DENY
          → 配额（VMM 与 backend 双向确认；**近似值，漏 RM 内部内存**）
```