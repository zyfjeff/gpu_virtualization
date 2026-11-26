# S6 代码走读清单

> 仓库根：`/root/code/virtio-nvgpu`；primer = `docs/nvidia-driver-primer.md`

## 1. class ID 为什么是 ABI（15 min，必读）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:593-793` | §3.4 **命令号里编码着 class ID：为什么到处都是 `NV2080`** | 本讲问题 1 |
| primer `:786` | **"class ID 是 ABI。闭源用户态库、nvidia-smi、CUDA、Vulkan ICD 全都硬编码了它，GSP 固件的 RPC 协议也是。重编号等于把所有东西一起换。"** | 本讲核心论断 |
| primer `:946-963` | §4.1 两套 escape 命名空间靠范围不撞（**约定式而非机制式隔离**） | 同类"稀疏编号改不动"的道理 |

## 2. paramsSize == 0 与两级 fallback（20 min，与实验对照）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| primer `:831-838` | §3.6 **RM 经常忽略调用者声明的 paramsSize，按 class 从自己描述符取尺寸** | 本讲问题 3 |
| `driver/gen/nvgpu_rmalloc_classes.h:1-20` | 头注释：**auto-generated from 595.58.03**、DO NOT EDIT、`NVGPU_RMALLOC_FALLBACK_SIZE 512` | fallback 表的身份与保守上界 |
| `driver/gen/nvgpu_rmalloc_classes.h:237-239` | `default: return NVGPU_RMALLOC_FALLBACK_SIZE;` | 第三级 fallback |
| `driver/virtio_gpu_nv.c:2078-2088` | **war story：NV_CHANNEL_GROUP 在 595→615 涨 2 word，guest 转发 20 字节而结构体是 28 字节，RM 从 buffer 末尾之外读那 8 字节** | **本讲实验验证并扩展了这条注释** |
| `driver/virtio_gpu_nv.c:2089-2097` | `nvgpu_host_alloc_param_size`：先查活表，再落内建表 | 两级 fallback |
| `driver/virtio_gpu_nv.c:2130-2139` | `if (user_alloc && nested_size == 0)` 才查表；`nested_size > 1MiB` 拒绝 | **paramsSize 非 0 时直接信 UMD**（它自己 sizeof 出来的，比任何表准） |

## 3. 尾部填充也是 ABI（10 min）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:376-398` | `NVOS64_PARAMETERS` 完整定义 + **`reserved` 注释**：`__packed` 去掉自然对齐 → guest 发 44 字节 / host 期待 48 → **463 次调用实测全 48**（615.71.09） | 尺寸/填充是 ABI |
| `driver/virtio_gpu_nv.c:397-398` | `static_assert(sizeof(...) == 48)` | 编译期守护 |
| `device/src/nvidia/tests.rs:1016-1022` | `A_PARAMS_SIZE=32` / `A_STATUS=40` / `ALLOC_OUTER=48` | **S3 sniffer 修正偏移的依据** |

## 4. 活表从哪来（15 min，S16 伏笔）

| 位置 | 读什么 | 为什么 |
|---|---|---|
| `driver/virtio_gpu_nv.c:5151-5207` | `fetch_sys_files` **Section 3**：magic `NVAL`(0x4e56414c) + count + (class_id, params_size) 对 | 活表的线上格式 |
| `:5178-5186` | **count 超上限仍推进 p**（"another section follows and a section read at the wrong offset reads noise"） | 解析纪律 |
| `device/src/nvidia/files.rs:218-259` | `write_alloc_size_section` + 注释 **"That table cannot be right … It is the backend that knows which release the host runs"** | backend 侧权威源 |
| `gen/rmallow_extract.py` 头注释末段 | **"Sizes are not transcribed … writes a C probe … compiles it with the host's cc"** | 为什么 sizeof 必须让编译器算 |
| `gen/nvgpu_gen.py:215 resolve_param_sizes_via_compile` | guest fallback 表也用 C probe 生成 | **两条管线同方法** |
| primer `:822-829` | §3.5 末尾的漂移例（0x906f 368/376、0xa06c 20/28） | **本讲实验证明它比这更广泛：12 个 class** |

## 5. 本讲不要读

- `fetch_sys_files` 的其余四个 section → **S16**（uvm/osdesc 已在各自讲次）
- `select(v)` 与 `exact=false` 的退化逻辑 → **S16**
- `nvgpu_ioctl_rm_control` 的 deep pointer / v1v2 rewrite → **S7**
- primer §3.7 完整分配链 → **S5**（已讲）

---

## 走读产出

1. 为什么 class ID 改不动？哪些组件硬编码了它？
2. 命令号 `0x2080182a` 怎么拆？编码 class ID 有哪三个收益？
3. UMD 为什么不填 paramsSize？代理为什么必须自己知道 size？
4. 拷少 / 拷多各有什么后果？哪个是静默的？
5. `nvgpu_host_alloc_param_size` 的三级 fallback 分别是什么？
6. 为什么 paramsSize 非 0 时不查表？
7. `NVOS64` 的 `reserved` 4 字节能删吗？删了会怎样？有什么实测证据？
8. 本讲实验测到 595→615 有多少个 class 的 sizeof 变了？primer 举了几个？
9. guest fallback 与 595 系列零差异，这削弱还是强化论断？为什么？