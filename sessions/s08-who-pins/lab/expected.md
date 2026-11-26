# S8 实验：预期输出与判读

**Tier 2（需实验 0 环境）** · 复用项目探针，不另造

## 怎么跑

```sh
export RIG_TARGET=<target> TAG=<me>
BACKEND_ARGS="--caps graphics,compute,video,utility" \
  ./scripts/rig/rig.sh probe rig-probe-osdesc.sh
```

探针：`scripts/rig/guest/rig-probe-osdesc.sh` + `scripts/rig/guest/osdescprobe.c`
（由 `box-stage.sh` 在 GPU host 上静态编译并放进 guest 的 `/opt/nvgpu`）

## 通过判据

`scripts/rig/README.md` 原文：

> `rig-probe-osdesc.sh` | **memory registered by CPU address, read back**

即：按 CPU 地址注册一块内存，写入后能原样读回。

## 要观察的五个点

| # | 观察点 | 在哪看 | 预期 |
|---|---|---|---|
| 1 | guest 认出注册 | guest dmesg：`virtio-gpu-nv: registered %lu page(s) as object %#x/%#x` | 有输出，键是 `(hclient, hmemory)` |
| 2 | GPA 段数 | guest dmesg：`%lu pages in %u run(s)` | **连续 buffer → run 数很小**（理想 1） |
| 3 | backend stitch | backend 日志：`guest address {:#x}+{:#x} is host address {:#x}` | **地址被改写** |
| 4 | 读回一致 | 探针输出 | 写入字节原样读回 |
| 5 | 拒绝路径 | 故意发不带 page runs 的注册 | backend 写 **`status=0x56`**，**不是 errno** |

## 关键日志行对照

**guest 侧**（`driver/virtio_gpu_nv.c`）：
```
:2509  "virtio-gpu-nv: %lu pages in %u run(s)"
:2731  "virtio-gpu-nv: registered %lu page(s) as object %#x/%#x"
:2577  "virtio-gpu-nv: unpinning %lu page(s) for object %#x/%#x"
:2598  "virtio-gpu-nv: close leaves %lu pinned page(s) for %#x/%#x"
```

**backend 侧**（`device/src/nvidia/osdesc.rs`）：
```
:239   "{}: guest address {:#x}+{:#x} is host address {:#x}"
:289   "{}: {:#x} bytes held for object {:#x}/{:#x}"
:314   "free {client:#x}/{o:#x}: releasing the guest memory it registered"
:326   "close handle={file}: releasing the guest memory registered as {c:#x}/{o:#x}"
```

**拒绝时的完整说明**（`:356-365`，第一次会详细打印）：
```
"it registers memory by a CPU address ({kind}), and an address from a guest
 names this process's memory, not the guest's. {} bytes at {:#x} were asked for, and {why}."
```

## 延伸实验（学生自己做）

| 实验 | 预期 | 依据 |
|---|---|---|
| 改 buffer 大小与对齐，观察段数 | 连续 → 1 段；散射 → 段数上升 | `:2468` 合并逻辑 |
| 用**非整页地址**注册 | `-EINVAL` | `:2413` |
| 注册 **>256 MiB** | `-E2BIG` | `NVGPU_MAX_PIN_PAGES=65536` |
| 注册后**不 free 就 close** | `nvgpu_pins_drain` 与 `drop_registrations_for_file` **都触发** | 三处释放时机 |
| 发**不带 page runs** 的注册 | backend 拒绝，`status=0x56` | `osdesc.rs:140-147` |
| 用 `type != virtual_address` 的描述符 | guest `-ENOTTY`；backend 也拒 | `:2639-2646` |

## 若不通过

| 现象 | 原因 | 下一步 |
|---|---|---|
| 探针报注册失败 | `--caps` 缺 compute？osdesc 表没到位？ | 查 guest dmesg 有无 `memory may be registered by address, class 0x%04x` |
| guest dmesg 无 "registered" | route 没匹配上 | 查 `osdesc.valid`；三条 route 的判别条件 |
| backend 日志无 stitch | deep block 不是 PAGE_RUNS | 查 `deep_ptr_offset` 是否 `0xfffffffe` |
| 读回不一致 | **这正是 S14 的症状** | 区分：osdesc 是 pin 住不迁移，应一致；若不一致查段表是否覆盖完整 |
| `CUDA_ERROR_UNKNOWN` | **caps 缺 compute** | 先查 caps（rig README 专门警告） |

## ✅ T2 实测结果（2026-11-26，已真跑通过）

环境：3× Tesla T4 / 595.99.02 / guest Linux 7.2.0 / nesbox v0.3.1（含 TSC CPUID 补丁）/
backend 为**原始未修改代码**。

```
PASS   RM_ALLOC by address is answered, not served        rc=0 status=0x56
PASS   RM_ALLOC_MEMORY registers the guest's own memory   rc=0 status=0x0 handle=0xc1d0012f
PASS   VID_HEAP_CONTROL registers the guest's own memory  rc=0 status=0x0 handle=0xcaf00002
PASS   a descriptor that is not a user address is refused rc=-1 errno=25 status=0x0
osdescprobe: 0 failed
osdescprobe rc=0
```

**逐条印证讲义**：

| 实测 | 讲义论断 | 出处 |
|---|---|---|
| `RM_ALLOC` 路 **status=0x56** | 该路"answered, not served"，backend 写 `NV_ERR_NOT_SUPPORTED` | `osdesc.rs:34`、§3.11 |
| `RM_ALLOC_MEMORY` / `VID_HEAP_CONTROL` **status=0x0 + handle** | 这两条真注册成功，返回 RM 给的 handle | §3.10 |
| 非用户地址描述符 **errno=25** | `25 = ENOTTY`，guest 侧 `:2639-2646` 拒绝 | §3.3 |
| **三条 route 都被覆盖** | osdesc 表识别三条路径 | §3.1 |

backend 侧：`served 17 message(s): ioctl=11 open=2 close=2 get_proc_files=1 get_sys_files=1`，
`GET_SYS_FILES: memory may be registered by address on 3 routes, class 0x0071`。

**运行方式**（因原生探针 `exec >/dev/console` 会吞输出，用课程 wrapper 落盘）：
```sh
# 探针二进制静态编译后 staged 到 /opt/nvgpu/
cc -O2 -static -o osdescprobe scripts/rig/guest/osdescprobe.c
# 用 labs/vm/run-probe.sh 作为 init，PROBE_BIN=osdescprobe
GUEST_ARGS="console=ttyS0,115200 earlyprintk=serial,ttyS0,115200 loglevel=8" \
  ./labs/setup/06-verify.sh <root> run-probe.sh
# 结果在镜像内 /probe.log
```

## 环境状态

**T2 已就绪**，见 [`SETUP.md`](../../../SETUP.md)。本探针 **4/4 PASS**。

## 与其他讲次

- 段表格式与 sentinel → S7（deep block）、S16（GET_SYS_FILES section 5）
- `FOLL_LONGTERM` 与 managed memory 互斥 → **S14**
- window / aperture 映射 → **S9**
- 拒绝写 status 而非 errno → S3（实测抓到 0x56）、S15