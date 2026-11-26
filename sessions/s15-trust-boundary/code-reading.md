# S15 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`
> **主素材：primer §9（行 2674-2776）+ §11（行 2929-3279）+ `SECURITY.md`**

## 1. 信任边界（10 min，必读）

| 位置 | 读什么 |
|---|---|
| **`ARCHITECTURE.md:167-171`** | **"It isn't hardware isolation"**；无 IOMMU；GPU MMU 分离；**host NVIDIA 驱动在信任基里**；passthrough/vGPU 更强 |
| `README.md` "Before you use it" | **"roughly the same trust boundary Docker containers have"** |
| **`SECURITY.md` 全文（69 行）** | 项目明确承诺与不承诺的隔离属性 |
| `docs/gpu-sharing-design-comparison.md` §15.1 | 七选项按隔离强度排 |

## 2. 为什么降权不够（15 min）

| 位置 | 读什么 |
|---|---|
| **primer `:2938-2955`** | §11.1 **为什么降权不够：另一个 principal** |
| **primer `:2766-2776`** | §9.5 **RM 的权限模型里没有「多租户」这个概念**；"一个本地用户能不能问本地机器" |
| primer `:230` | ⚠️ `libnvidia-ml` 的查询返回**关于 host 的信息**；`NV2080_CTRL_CMD_GPU_GET_PIDS` RM 认为非特权但答 host 进程列表 |
| `scripts/run-guest.sh` 头注释 | **"it refuses to start as root, because the host driver would make every guest process an RM administrator"** |

## 3. 第 1、2 层：posture 与 sandbox（15 min）

| 位置 | 读什么 |
|---|---|
| **`device/src/posture.rs`** | 拒绝 root、降权 |
| **`device/src/sandbox.rs`** | **seccomp + Landlock** |
| `ARCHITECTURE.md:67-68` | **"locks itself down with seccomp and Landlock *before* it opens the GPU"** ← 顺序重要 |
| primer `:2956-3009` | §11.2 |
| `scripts/rig/box-run.sh` | `setpriv --reuid/--regid/--init-groups` |

## 4. 第 3 层：选表 + 两道门 + DENY（25 min，本讲重点）

| 位置 | 读什么 |
|---|---|
| **`device/src/nvidia/mod.rs:534-558`** | **缺表则拒绝启动**；"without it the backend would forward every control RM is willing to run for a service account, **which is most of them**" |
| primer `:3010-3031` | §11.3 选表 |
| **`device/src/nvidia/ioctl.rs:86-137`** | `abi::rmallow::denied(cmd)`；`CtrlAllow::Exact(want)` / `UpTo(max)` |
| primer `:3032-3071` | §11.4 **两道门：ABI 门与规则门** |
| **`gen/rmallow_extract.py:5-31`** | 判据原文 + **`flags==0` 陷阱** |
| `gen/rmallow_extract.py:104-110` / `gen/src/rmallow/mod.rs:26-29` | 防误判的实现 |
| primer `:3072-3101` | §11.5 提取器判据与 catch-all；**"最严者胜"** |
| **primer `:3141-3165`** | §11.7 **8 条手写 DENY** |
| `gen/src/rmallow/mod.rs` `DENY` | 那 8 条 |

## 5. flags 定义与陷阱（10 min，S4 已给源码证据）

| 位置 | 读什么 |
|---|---|
| ogkm `control.h:175, 199, 205, 224, 236` | **`KERNEL_PRIVILEGED=0x0`** / `PRIVILEGED=0x4` / `NON_PRIVILEGED=0x8` / `PRIVILEGED_IF_RS_ACCESS_DISABLED=0x20` / `INTERNAL=0x80` |
| ogkm `resource_desc_flags.h:27, 43, 50, 52` | **`RS_FLAGS_NONE=0`** / `INTERNAL_ONLY=NVBIT(7)` / `ALLOC_NON_PRIVILEGED=NVBIT(8)` / `ALLOC_PRIVILEGED=NVBIT(9)` |
| **primer `:2750-2764`** | §9.4 完整论述 + 正确判据公式 |
| primer `:2727-2749` | §9.3 两套 NVOC 标志的数据源 |
| primer `:589` | ⚠️ **两套 flags 撞名**：`RS_FLAGS_ALLOC_GSP_PLUGIN_FOR_VGPU_GSP`=NVBIT(13) vs `RMCTRL_FLAGS_GSP_PLUGIN_FOR_VGPU_GSP`=0x10000 |

## 6. 第 4 层：配额（10 min）

| 位置 | 读什么 |
|---|---|
| `vhost-user-nvgpu --help`（实测） | `--vram-limit-mib`：**"announced in device config, so a VMM given one refuses to start a guest on a backend that is not enforcing it"** ← 双向确认 |
| **`ARCHITECTURE.md:186-188`** | **"VRAM limits are approximate"**；漏 RM 内部内存，**每 guest 几十 MiB** |
| primer `:3166-3173` | §11.8 配额 |
| `device/src/vram.rs` | 实现 |

## 7. 合起来看（10 min）

| 位置 | 读什么 |
|---|---|
| **primer `:3174-3221`** | §11.9 **一个特权命令的十步** |
| **primer `:3222-3261`** | §11.10 **一个具体失败：guest 是 root 也没用** |
| primer `:3262-3279` | §11.11 可观测性 |
| primer `:3102-3140` | §11.6 非精确表 drift refusal → **S16** |

## 8. 本讲不要读

- 活表机制全貌 → **S16**
- osdesc 拒绝路径 → S8
- UVM caps → S13

---

## 走读产出

1. 没有 IOMMU 时隔离靠什么？为什么 host 驱动在信任基里？
2. 为什么降权到非 root 仍不够？"另一个 principal"指什么？
3. RM 的权限规则回答的是什么问题？它缺哪一维？
4. 举一个"RM 认为非特权但答案关于 host"的命令。
5. `flags==0` 为什么是最特权？正确判据怎么写？
6. 一个 cmd 被多 class 导出且 flags 不同时怎么办？
7. 四层各是什么？为什么 sandbox 要在打开 GPU **之前**？
8. 8 条手写 DENY 为什么生成规则抓不到？
9. 配额为什么是近似值？VMM 与 backend 怎么双向确认？