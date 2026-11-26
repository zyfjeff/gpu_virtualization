# S15 实验：预期输出与判读

**Tier 2（需实验 0 环境）** · 复用项目探针

## 实验 A：能力门

```sh
./scripts/rig/rig.sh caps
```

**通过判据**（`scripts/rig/README.md`）：

> `rig-probe-caps.sh` | via `rig.sh caps`: **each capability set shows exactly the nodes it should**

| `--caps` | 应出现的节点 |
|---|---|
| `graphics` | `/dev/nvidia*`、`/dev/nvidiactl`、`/dev/nvidia-modeset`、`/dev/dri/renderD*` |
| `compute` | 额外 `/dev/nvidia-uvm`（+ legacy backend 才有 `nvidia-uvm-tools`） |
| `video` | NVENC/NVDEC 相关能力 |
| 不含 compute | **无 `/dev/nvidia-uvm`** → CUDA 报 `CUDA_ERROR_UNKNOWN` |

依据：`driver/virtio_gpu_nv.c:5686-5704`（UVM 仅 CAP_COMPUTE）、`:5708-5725`（modeset 仅 CAP_GRAPHICS）、`:5797-5798`（DRI 仅 GRAPHICS）。

**判读**：**"恰好"** 是关键词 —— 多一个或少一个都算失败。

## 实验 B：配额

```sh
BACKEND_ARGS="--caps graphics,compute,video,utility --vram-limit-mib 512" \
GUEST_ARGS="VRAM_LIMIT_MIB=512" \
  ./scripts/rig/rig.sh probe rig-probe-vramlimit.sh
```

**通过判据**（rig README 原文）：

> with `--vram-limit-mib N` and `VRAM_LIMIT_MIB=N`: **`nvidia-smi`, the Vulkan heap and CUDA report N**; CUDA and Vulkan allocation each **stop at N with an out-of-memory error**, every line PASS. **Without a limit, both run to the card's size.**

| 观察点 | 预期 |
|---|---|
| `nvidia-smi` 报的显存 | **512 MiB**（不是 15360） |
| Vulkan heap | 512 MiB |
| CUDA 总量 | 512 MiB |
| 分配到 512 后 | **OOM 错误** |
| 去掉 limit | 跑到卡的实际大小（15360 MiB） |

### ⚠️ 已知局限：配额是近似值

`ARCHITECTURE.md:186-188`：

> "**VRAM limits are approximate.** `--vram-limit-mib` misses memory RM allocates internally, which is **tens of MiB per guest**."

**判读**：实测可能**超出 N 几十 MiB**。这**不是失败**，是已标注的局限。要记录超出多少。

### 双向确认

`--help` 原文：limit "is announced in device config, so **a VMM given one refuses to start a guest on a backend that is not enforcing it**"。

**延伸**：故意让 VMM 与 backend 的 limit 不一致 → **应拒绝启动**。

## 实验 C：四层逐层验

| 层 | 怎么验 | 预期 |
|---|---|---|
| **1 posture** | 直接以 root 跑 `vhost-user-nvgpu` | **拒绝启动** |
| **2 sandbox** | 看 backend 日志的 seccomp/Landlock 初始化时序 | 在打开 GPU **之前** |
| **3 规则门** | guest 里调一个特权 cmd（**即使 guest 是 root**） | **被拒** |
| **4 配额** | 实验 B | 停在 N（±几十 MiB） |

### 实验 C1：以 root 跑 backend

```sh
/usr/local/bin/vhost-user-nvgpu --caps graphics 2>&1 | head -5
```

**预期**：拒绝，并说明原因。依据 `device/src/posture.rs`。

### 实验 C3：guest 是 root 也没用

在 guest 里以 root 跑一个调特权 cmd 的程序。

**预期**：**被拒**。依据 primer §11.10（标题就是"guest 是 root 也没用"）。

**判读**：规则门看的是 **cmd/class 是否在 allowlist**，不是 guest 的 uid 是否 0。

## 延伸（学生自己做）

1. **guest 里跑 `nvidia-smi`，看进程列表是 guest 的还是 host 的** → 验证 §2.3"RM 无多租户概念"
2. **逐条读 `abi::rmallow::DENY` 那 8 条**，说明为什么生成规则抓不到每一条
3. **对照 `SECURITY.md`**，列出本项目明确**不承诺**的隔离属性
4. 用 S3 的 sniffer 抓一个被拒的调用，确认 backend 写的是 **status 而非 errno**（S8 §3.11）

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| caps 集合节点数不对 | guest 模块版本与 backend 不匹配 | 查 `has_uvm`/`has_modeset` 标志与 legacy_caps |
| 配额下仍能用满卡 | limit 未生效 / VMM 未 enforce | 查 device config 里的 limit 字段 |
| 超出 N 很多（>100 MiB） | 超出已知局限范围 | 记录并深挖 RM 内部内存 |
| root 跑 backend 没被拒 | posture 检查失效 | **这是真 bug**，查 `posture.rs` |

## ✅ T2 实测：allowlist 拒绝的活体证据（2026-11-26）

**不需要专门构造特权调用 —— guest 里跑 `nvidia-smi` 就会自然触发。**

backend 日志实测：
```
WARN device::nvidia::ioctl] RM_CONTROL cmd 0x2080018d refused:
     NV2080_CTRL_CMD_GPU_GET_PIDS answers about the host, not this guest
WARN device::nvidia] NvidiaBackend::teardown:
     refused by the RM allowlist: RM_CONTROL cmd 0x2080018d x12
```

**这正是讲义 §2.3 与 primer §1.2 的那条警告的活体演示**：

> `libnvidia-ml` 的很多查询会返回**关于 host 的信息**。
> `NV2080_CTRL_CMD_GPU_GET_PIDS` 等命令 RM 认为**非特权**，但答的是 **host 的进程列表**。

- RM 自己认为它非特权（在生成的 allowlist 里）
- 但 backend 的 **8 条手写 DENY** 之一拦下了它
- 拒绝理由明确写着 **"answers about the host, not this guest"**
- 一次 `nvidia-smi` 触发 **12 次**

**判读**：这就是"生成规则抓不到、必须人工补"的那一维（§3.6）。
学生可以直接在 backend 日志里看到它，无需构造任何攻击。

同时实测确认第 1、2 层：
```
INFO device::posture] privileges: uid 1001, capabilities effective 0x0,
                      permitted 0x0, no_new_privs set
INFO vhost_user_nvgpu] sandbox: landlock ABI 0, 139 seccomp instructions
```
→ **降权到 uid 1001、capabilities 全 0、no_new_privs、139 条 seccomp 指令**。

> ⚠️ **本环境 Landlock ABI = 0**（host 内核未编入 `CONFIG_SECURITY_LANDLOCK`），
> 用项目 TEST-ONLY 开关 `NVGPU_ALLOW_NO_LANDLOCK=1` 跳过（经用户确认）。
> **第 2 层只演示了 seccomp 那一半，Landlock 路径约束未生效。**
> 不得声称本环境演示了完整四层。

## 环境状态

**T2 已就绪**，见 [`SETUP.md`](../../../SETUP.md)。