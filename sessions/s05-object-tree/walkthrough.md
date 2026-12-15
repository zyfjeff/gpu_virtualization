# S5 完整例子：亲手建一棵 RM 对象树，并干成一件事

> 承接反馈："课程缺一个从 open 到完成小功能的完整例子。"本文就是。
> 代码：[`rm_hello.c`](../../labs/baremetal/s05-object-tree/rm_hello.c)（不依赖 CUDA，直接 ioctl）。
> 运行：`cc -O2 -o rm_hello rm_hello.c && ./rm_hello`（需 root 或 GPU 设备访问权限）。
> **2026-11-28 在 Tesla T4 / 595.99.02 真机调通，exit=0。**

---

## 1. 目标与完整链路

**小功能**：分配 4 KiB 显存，CPU 写 16 个 u32、读回验证，然后整棵树回收。

```
open("/dev/nvidiactl")                     ← RM 总入口
open("/dev/nvidia0") + REGISTER_FD(0xc9)   ← 把 ctl fd 注册给卡节点，获得该 GPU 访问权
RM_ALLOC 0x0041  NV01_ROOT_CLIENT          ← 身份根（handle 由 RM 赋值！读回）
RM_ALLOC 0x0080  NV01_DEVICE_0             ← 一张 GPU（handle 调用者定）
RM_ALLOC 0x2080  NV20_SUBDEVICE_0          ← 子设备（handle 调用者定）
RM_ALLOC 0x0040  NV01_MEMORY_LOCAL_USER    ← 显存对象（handle 调用者定）
RM_MAP_MEMORY 0x4e (NVOS33+embedded_fd)    ← 登记 CPU 映射，返回偏移
mmap(fd_gpu, len=映射长, offset=0)          ← 建立用户态映射（BAR1 孔径）
*(volatile u32*)map = ...                  ← ★ 小功能：CPU 写读显存
RM_FREE 0x29 (hObjectOld=hClient)          ← 级联回收整棵树
```

## 2. 真机输出（逐行判读）

```
REGISTER_FD(ctl_fd=3) on nvidia0 -> 0
ALLOC class=0x0041 obj=0x1000->0xc1d02cdc parent=0x0     -> status=0x0   ← RM 改写了 handle！
ALLOC class=0x0080 obj=0x2000->0x2000 parent=0xc1d02cdc  -> status=0x0   ← 调用者 handle 保留
ALLOC class=0x2080 obj=0x3000->0x3000 parent=0x2000      -> status=0x0
ALLOC class=0x0040 obj=0x4000->0x4000 parent=0x3000      -> status=0x0
    显存实际 size=65536 offset=0x3b80000                  ← 粒度向上取整 64KiB；FB 内物理偏移
MAP_MEMORY -> status=0x0 addr=0x38bfc00a0000              ← 这个"地址"不是用户指针（见坑⑥）
mmap(fd_gpu, len=4096, off=0) -> 0x7eff53462000           ← 真正的用户 VA 在这里
VRAM write/read: PASS (vram[0]=0xdead0000 vram[15]=0xdead000f)
FREE client -> status=0x0（device/subdevice/显存连带回收）
```

三个直接观察：
- **client handle 由 RM 赋值**（0x1000 → 0xc1d02cdc）；**普通对象 handle 由调用者选定且原样保留**。
  S3/S5 抓包里 `0xc1d0xxxx` 系列是 RM 的输出，`0x5c00000x` 系列才是调用者风格。
- **分配粒度**：要 4096，给 65536（T4 显存分配粒度 64 KiB），`size` 是 IN/OUT 字段。
- **MAP_MEMORY 与 mmap 是两步**：前者向 RM 登记映射（返回偏移），后者在卡 fd 上建立用户页表。

## 3. 调试全程：八个坑，每个都是一条 ABI 知识

这个例子是**真机调出来的**，不是抄出来的。每次失败的错误码都指向一条必须知道的规则：

| # | 现象 | 根因 | 出处/证据 |
|---|---|---|---|
| ① | ioctl EINVAL，strace 显示 size=**4** | 本机 `_IOWR` 对第三参取 sizeof，传数字 48 变成 sizeof(int)=4。**用 `_IOC(dir,type,nr,sz)` 直接编码** | strace 实测 |
| ② | client 后 device 报 **0x33** INVALID_OBJECT_HANDLE | 用了自己挑的 0x1000 当 client——**client handle 必须读回 RM 赋值** | NVOS64.hObjectNew 是 IN/OUT |
| ③ | device 报 **0x1b** INSUFFICIENT_PERMISSIONS（已是 root） | **没 open 卡节点。GPU 访问权来自 open(/dev/nvidiaN) 本身，不是 uid，也不是 REGISTER_FD**（练习 2 变量隔离实证） | 练习 2：不 open→0x1b；open 不注册→0 |
| ④ | 显存报 **0x39** INVALID_OWNER | NVMEM.owner=0 非法；填 client handle | `standard_mem.c:77`（非零、避开 RM 保留段） |
| ⑤ | MAP 报 **0x1f** INVALID_ARGUMENT | 56 字节版 NVOS33 在 **offset 48 有 embedded_fd**，填 0 非法；填卡 fd | 项目 `tests.rs:908,923`（IoctlNVOS33ParametersWithFD） |
| ⑥ | 解引用 pLinearAddress **段错误** | 返回值是 BAR 偏移，**不是用户 VA**；用户映射要经 mmap | nv-mmap.c |
| ⑦ | mmap(off=返回值) **EINVAL** | **vm_pgoff 必须 0**，非零直接拒 | `nv-mmap.c:478` |
| ⑧ | mmap(len=65536) **ENXIO** | 长度必须 = **RM_MAP_MEMORY 登记的映射长**（4096），不是分配 size | `nv-mmap.c` size check |

> **方法论**：RM 的 status 码（不是 errno）是调试的罗盘——每个码在 `nvstatuscodes.h` 有名字，
> 顺着名字去 ogkm 找校验点，就能定位缺了哪条规则。这正是 S3"双层结果"的实战价值。

## 4. 这个例子印证了 S5 的哪些论断

| S5 论断 | 本例证据 |
|---|---|
| 对象树四级：client→device→subdevice→memory | 四次 ALLOC 的 hParent 链 |
| 树是为了级联清理 | FREE client 一次，status=0，全树回收 |
| handle 是稳定名字，与地址无关 | 0x4000 全程命名显存；CPU 地址由 mmap 另行给出 |
| class 决定参数布局 | 0x80 要 56B、0x2080 要 4B、0x40 要 128B，各不相同 |
| 注册表规定树的 schema | subdevice 挂 device、memory 挂 subdevice，与 resource_list.h 的 Parents 一致 |

**修正一处讲义表述**：S5 §2.3 "handle 由调用者选定"对**普通对象**成立，对 **client 根**不成立（RM 赋值）。
`0xc1d0xxxx` 模式是 RM 的 client handle 分配器输出。已在 S5 §2.3 加注。

## 5. 延伸练习（已真机做完，2026-11-28）

代码：`rm_ex1.c`（级联边界）、`rm_ex2.c`（权限变量隔离）、`rm_ex3.c`（RM_CONTROL）。

### 练习 1：级联边界 —— 只 free subdevice

| 探测 | 结果 | 结论 |
|---|---|---|
| A：device 下新建 subdevice | status=0 | **祖先不受影响**，级联只向下 |
| B：被 free 的 subdevice 下挂显存 | **0x57 OBJECT_NOT_FOUND** | 对象已死；注意与 0x33 INVALID_OBJECT_HANDLE 是**两个不同的码** |
| C0：对原显存再 MAP | **0x57** | **显存确实被连带回收** ✓ |
| C：FREE 已死的显存 | **status=0** | **RM_FREE 幂等**：0 表示"调用后它不存在"，不表示"它曾存在" |

**twist（交互版新增，2026-11-29）：free 之后读那个 mmap 指针会怎样？**

**free 之后读那个 mmap 指针：读到 `0x0`，不崩**（原写入 `0xdead0000`）。直觉会预测段错误，实际不会。机制两段：

1. **为什么不崩**：VMA 还在；PTE 被撤销后读触发 fault，走 NVIDIA 自定义 fault handler
   （`nv-mmap.c`）——它从 **fd 上的映射上下文**取原物理页 `nv_insert_pfn` 重新插回，
   **不重新问 RM 对象是否存活**。映射记录挂在 file 上，比对象活得久。
2. **为什么是 0**：RM **scrub-on-free**——释放显存时清零，防下一个 client 读到上一个的数据。
   锚点：`mem_mgr.c:244`（"Scrub on Free is enabled by default for GK110+"，
   regkey `NV_REG_STR_RM_DISABLE_SCRUB_ON_FREE` 可关）；
   `ce_utils.c:503`（free 路径 `heapFree→_stdmemPmaFree→pmaFreePages→scrubSubmitPages`，**用 CE 提交清零**）。

> **这提前撞上了两讲的核心**：S14（映射比对象长寿 → 数据静默变化、无 errno）+
> S15（scrub 是软件安全边界，不是硬件隔离；关掉 regkey 就能泄漏）。
> 探测设计教训：**FREE 幂等 → 验存活要用 MAP/ALLOC 这类"对象不在就报错"的操作**。

### 练习 2：权限来自哪 —— 变量隔离

| 变体 | device alloc |
|---|---|
| (a) 不 open nvidia0 | **0x1b** |
| (b) open nvidia0，不 REGISTER_FD | **0** |
| (c) open + REGISTER_FD | 0 |

**结论：权限来自 open 卡节点本身**（per-file GPU 关联）。REGISTER_FD 是 ctl↔卡 fd 的关联机制，
不是 device alloc 的前提。**两个动作必须分开加才能定位权限来源** —— 一起加会误归因于注册。
另：重复使用已存在的 handle 报 **0x19 INSERT_DUPLICATE_NAME**。

**交互版加试（2026-12-14）：权限精确到哪张卡？** 只 open `/dev/nvidia1`：

| 操作 | 预测 | 实测 |
|---|---|---|
| alloc device deviceId=0 | 失败 | **0x1b** ✓ |
| alloc device deviceId=1 | 成功 | **0** ✓ |

权限**精确到打开了哪张卡**，不是"开了任意卡节点就行"。这是 S15 的地基
（guest root ≠ 能碰 host 的卡），也解释 guest driver 按 `gpu_slots[i].minor` 建节点（S2）。

### 练习 3：RM_CONTROL（NVOS54）

对 client 发 `NV0000_CTRL_CMD_SYSTEM_GET_BUILD_VERSION`（cmd=0x00000101，前缀 0x0000=root class）：

```
ioctl=0 status=0x0
title  : Private r597_06 rel/gpu_drv/r595/r597_06-386 unknown
driver : 595.99.02
```

再对 client 发 **subdevice 前缀**的命令（cmd=0x2080182a）：`ioctl=0 但 status=0x56`——
**亲手复现 S3 的双层结果**（S3 是被动抓到，这里是主动触发）。

**交互版加试（2026-12-14）：CONTROL 的 paramsSize 矩阵**（GET_BUILD_VERSION）：

| paramsSize | status | 版本写回 |
|---|---|---|
| 40（正确） | 0 | 有 |
| **0** | 0 | 有 |
| **0x3000（最大）** | 0 | 有 |
| **4（太小）** | 0 | 有 |

**RM 无视 paramsSize**——用 NVOC 方法表的 `paramSize=sizeof(...)` 内部知识处理参数。
（Scope：仅验此固定尺寸命令；可变长参数命令未验。）
**但代理不能无视**：guest driver 盲拷字节过 VM 边界，必须知道拷多少——
RM 靠内部类型信息，代理靠外部提取表（S4 C probe → S6 静态/活表）。
**复刻尺寸知识，不复刻逻辑**——S6 的核心问题。

**交互版 ①（2026-12-14）：用户自选 FB_GET_INFO_V2（cmd=0x20801303，subdevice 级）**

用户填 NVOS54：hObject=subdevice（从 0x2080 前缀判断 ✓）、paramsSize=1028 ✓、
fbInfoListSize=1、index=5（BAR1_SIZE）。预测"16G"被否证：

| 查询 | data | 换算 | 交叉验证 |
|---|---|---|---|
| BAR1_SIZE (5) | 262144 KB | **256 MiB** | S2 lspci Region 1 ✓ |
| TOTAL_RAM_SIZE (8) | 15728640 KB | **15360 MiB** | nvidia-smi ✓ |

**1028 彩蛋**：S3/S5 paramsSize 分布里的 `1028 ×15 次` 正是此结构（4 + 128×8）。
**概念校准**：BAR1 是通往显存的**孔径**（有页表的滑动窗口），不是显存本身，也不是"无关"——
两者差 60 倍即 S2 puzzle。混淆"BAR1=显存"是术语表对照区第一条。

### 练习 4：对照 S11 —— 让 GPU 干活还差什么

rm_hello 止步于"CPU 访问显存"。对照 S3/S5 抓包里其余的对象，正是 S11 提交管线的家当：

| 还差的对象（抓包计数） | S11 里的角色 |
|---|---|
| `0x90f1` FERMI_VASPACE_A ×6 | GPU 虚拟地址空间——pushbuffer/GPFIFO 用 GPU VA 寻址的前提 |
| `0x9067` FERMI_CONTEXT_SHARE_A | ctxshare，占 subcontext/VEID 槽位 |
| `0xa06c` KEPLER_CHANNEL_GROUP_A ×4 | TSG，channel 分组调度 |
| `0xc46f` TURING_CHANNEL_GPFIFO_A ×20 | **GPFIFO channel**——提交环本体 |
| `0xc461` TURING_USERMODE_A ×3 | **doorbell 页**（真实 GPU 寄存器） |
| `0xc5c0` TURING_COMPUTE_A ×8 | 计算引擎对象 |
| `0xc5b5` TURING_DMA_COPY_A ×20 | 复制引擎 CE |
| `0x003e`/`0x0040` 内存对象 ×41 | pushbuffer/GPFIFO/USERD/semaphore 的载体 |
| `0x0079` NV01_EVENT_OS_EVENT ×8 | 完成通知（→ S10） |

建齐这些之后，提交 = **写 pushbuffer + 更新 GP_PUT + 敲 doorbell**，全程零 ioctl（S1 的 622 恒定由此而来）。
亲手建 channel 是 S11 的延伸工程；本练习的交付是**把对象清单与提交机制一一对上**。