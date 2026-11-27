# 事实核查报告 —— 对照 ogkm 620.73.04

> **核查源**：`/root/code/open-gpu-kernel-modules`，**NVIDIA_VERSION = 620.73.04**，commit `a4b95f6a`
> **核查日期**：2026-11-27
> **核查方式**：逐条 grep/read 源码，比对讲义中的**值**、**代码原文**、**引文**、**行号**
>
> **三个版本互不相同，这是本次核查的前提**：
> | 版本 | 角色 |
> |---|---|
> | **580.126.20** | 讲义多数【已核实】断言的原始出处 |
> | **595.99.02** | 实验机实际运行版本 |
> | **620.73.04** | **本次核查源** |
>
> 因此必须区分三类结论：
> - **语义断言**（值、机制、代码逻辑）—— 应跨版本成立，**这是核查重点**
> - **行号引用** —— 必然漂移，**不算错误**，但记录漂移量
> - **版本特定断言**（如 sizeof=368）—— 可能已变，需标注

---

## 一、结论摘要

| 类别 | 数量 | 说明 |
|---|---|---|
| **语义断言确认** | **28 项** | 值/代码/引文全部对上，其中 **11 项行号也精确命中** |
| **真实错误** | **2 处** | 已修正，见 §三 |
| **路径需更正** | 3 处 | 见 §四 |
| **行号漂移** | 普遍 | 见 §五，最大 +186 |
| **新增漂移数据点** | 2 项 | 见 §六，可直接补进 S6/S16 |

**总体判断：讲义的技术内容可靠。** 两处错误都是**代际/命名细节**，不涉及机制论断；
所有核心论断（flags==0 最特权、client 双重身份、doorbell 机制、GSS 位模式、UVM 世界观）
**均在 620 源码里得到直接确认**。

---

## 二、语义断言确认清单

### 行号也精确命中的（11 项）

| 断言 | 讲义引用 | 620 实际 | 结论 |
|---|---|---|---|
| `RMCTRL_FLAGS_KERNEL_PRIVILEGED = 0x0` | control.h:175 | **175** | ✅ 精确 |
| `RMCTRL_FLAGS_PRIVILEGED = 0x4` | :199 | **199** | ✅ |
| `RMCTRL_FLAGS_NON_PRIVILEGED = 0x8` | :205 | **205** | ✅ |
| `PRIVILEGED_IF_RS_ACCESS_DISABLED = 0x20` | :224 | **224** | ✅ |
| `RMCTRL_FLAGS_INTERNAL = 0x80` | :236 | **236** | ✅ |
| `RS_FLAGS_NONE = 0` | resource_desc_flags.h:27 | **27** | ✅ |
| `RS_FLAGS_INTERNAL_ONLY = NVBIT(7)` | :43 | **43** | ✅ |
| `RS_FLAGS_ALLOC_NON_PRIVILEGED = NVBIT(8)` | :50 | **50** | ✅ |
| `RS_FLAGS_ALLOC_PRIVILEGED = NVBIT(9)` | :52 | **52** | ✅ |
| `RS_FLAGS_ALLOC_GSP_PLUGIN_FOR_VGPU_GSP = NVBIT(13)` | :70 | **70** | ✅ |
| `RPC_QUEUE_COUNT = 1` | message_queue.h:31-32 | **31-32** | ✅ |
| `NV_FIRMWARE_FOR_NAME` 宏 | nv.c:27 | **27**，代码逐字 | ✅ |
| `"EnableGpuFirmware"` 键名 | nv-firmware-registry.h:55 | **55** | ✅ |
| firmware MODE/POLICY 值 | :57-63 | **57-63** | ✅ 值与行号全对（**但常量名有误，见 §三**） |
| `NV906F_GP_ENTRY__SIZE 8` | cl906f.h:135 | **135** | ✅ |
| `UVM_PARENT_ID_MAX_PROCESSORS (…+1)` | uvm_processors.h:283-285 | **284-285** | ✅ |

### 值/代码/引文确认，行号有漂移（17 项）

| 断言 | 620 实际 | 漂移 |
|---|---|---|
| `NV_GPU_NUM_BARS 3` / `REGS 0` / `FB 1` / `IMEM 2` | nv.h:**293-296** | +9 |
| `NV_GPU_BAR1 1` / `NV_GPU_BAR3 3` | nv-pci.h:**39-40** | +9 |
| `NV_IS_SUSER() capable(CAP_SYS_ADMIN)` | nv-linux.h:**524** | −12 |
| `secInfo.privLevel = osIsAdministrator() ? …` | escape.c:**385** | **+81** |
| `rmControlValidateClientPrivilegeAccess` | control.c:**678** | +1 |
| **flags==0 → KERNEL_PRIVILEGED 判定逻辑** | control.c:**687-712** | 见下方引文 |
| `_serverAllocValidatePrivilege` | alloc_free.c:**624** | +12 |
| `bClientAlloc` 三个 `NV01_ROOT*` 判据 | rs_server.c:**753-755** | +25 |
| `if (bClientAlloc) → serverAllocClient` | rs_server.c:**791-793** | 确认 |
| `serverAllocClient` | rs_server.c:**614** | 引 595-676，接近 |
| "Context share and vaspace handles can't be active at the same time." | kernel_channel.c:**327** | +21 |
| "TSG channel should specify a context share object…" | :**:445** | +24 |
| "TSG channels can't use an explicit vaspace" | :**449** | 确认 |
| `FillGpEntry` | nvidia-push.c:**198** | −5 |
| doorbell 写入 `pUserMode + NVC361_NOTIFY_CHANNEL_PENDING` | nvidia-push.c:**480** | −37 |
| `NVC361_NV_USERMODE__SIZE 65536` / `NOTIFY_CHANNEL_PENDING 0x90` | clc361.h:**30/33** | 引 27-33，命中 |
| `NV_RAMUSERD_GP_GET (34*32…)` / `GP_PUT (35*32…)` / `BASE_SHIFT 9` / `CHAN_SIZE 512` | dev_ram.h:**47-50** | 引 39-52，命中 |
| `NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN (0xc36f0108)` | ctrlc36f.h:**79** | 值精确 |
| "ringing a doorbell" 注释 | nv_gpu_ops.c:**5771** | **+178** |
| `workSubmissionOffset/Token` 两行赋值 | nv_gpu_ops.c:**5802-5803** | **+186** |
| `GetExtendedBase` = `NvU64_HI32(offset) >> 8` | nvidia-push-init.c:**1180-1183** | −63，**代码逐字** |
| "Force the virtual mapping … 40-bit boundary …" | nvidia-push-init.c:**737-742** | −32，**引文逐字** |
| `NV_PUSH_NUM_GPFIFO_ENTRIES_PER_KICKOFF 2` | nvidia-push-priv.h:**65** | −12 |
| NOP 补齐到 2 的倍数 | nvidia-push-init.c:**1217-1220** | 确认 |
| `RM_GSS_LEGACY_MASK 0x00008000` | rmapi_deprecated.h:**41** | **值精确** |
| `RM_GSS_LEGACY_MASK_PRIVILEGED 0x0000C000` | :**43** | **值精确** |
| `(cmd & MASK_PRIVILEGED) == MASK_PRIVILEGED` | rmapi_gss_legacy_control.c:**57** | **逻辑逐字** |
| `IsGssLegacyCall` / 转发 dispatch | rmapi_deprecated_control.c:**95 / 118-121** | 引 133-136 |
| `RMCFG_FEATURE_GSP_CLIENT_RM 1` | rmconfig.h:**292** | −4 |
| `GSP_FW_WPR_META_VERIFIED 0xa0a0…` / `MAGIC 0xdc3a…` | gsp_fw_wpr_meta.h:**212/214** | +2，**值精确** |
| `nv_uvm_event_interrupt` | nv_uvm_interface.c:**1204** | +10 |
| `.isrTopHalf = uvm_isr_top_half_entry` | uvm_global.c:**50** | 机制确认（形态已重构，见 §六） |
| `NV2081_BINAPI` = `ALLOC_NON_PRIVILEGED` | resource_list.h:**524/530** | **孪生确认** |
| `NV2082_BINAPI_PRIVILEGED` = `ALLOC_PRIVILEGED` | :**536/542** | **孪生确认** |
| 前 3 条 RS_ENTRY 的 Internal Class = `RmClientResource` | :**63-86** | **确认** |
| "Don't allow MMIO mappings for unprivileged users" | osmemdesc.c:**495** | +43 |
| `ROUTE_TO_PHYSICAL 0x40` / `ROUTE_TO_VGPU_HOST 0x200` / `GSP_PLUGIN 0x10000` | control.h:**230/250/287** | −3（值全对） |

### 最强的一条：S15 核心论断得到源码注释直接背书

`src/nvidia/src/kernel/rmapi/control.c:687-712` 原文：

```c
    // permissions check for PRIVILEGED controls
    if (ctrlFlags & RMCTRL_FLAGS_PRIVILEGED)
    {
        if (pSecInfo->privLevel < RS_PRIV_LEVEL_USER_ROOT)
            return NV_ERR_INSUFFICIENT_PERMISSIONS;
    }

    // permissions check for KERNEL_PRIVILEGED (default) unless NON_PRIVILEGED, PRIVILEGED or INTERNAL is specified
    if (!(ctrlFlags & (RMCTRL_FLAGS_NON_PRIVILEGED | RMCTRL_FLAGS_PRIVILEGED | RMCTRL_FLAGS_INTERNAL)))
    {
        if (pSecInfo->privLevel < RS_PRIV_LEVEL_KERNEL)
            return NV_ERR_INSUFFICIENT_PERMISSIONS;
    }
```

**注释里 "(default)" 三个字，就是讲义"flags==0 是最特权"论断的源码级背书。**

---

## 三、真实错误（2 处，已修正）

### 错误 1：`GP_ENTRY1_PRIV` 消失的代际写错了

**讲义原文**（S11）：`GP_ENTRY1_PRIV … **Ampere 起消失**`，代际表把 Ampere 标为消失点。

**620 实测**：

| 代 | 头文件 | `GP_ENTRY1_PRIV` |
|---|---|---|
| Volta | `clc36f.h:269` | **有**，`8:8` |
| **Turing** | `clc46f.h:270-271` | **无** —— bit 8 整个跳过：`GET_HI 7:0` 直接接 `LEVEL 9:9` |
| Ampere | `clc56f.h:272-273` | 无 |

**结论：PRIV 在 Turing 就消失了，不是 Ampere。**

**根因**：来源文档自身矛盾 —— 它一行写"Volta 是最后一个带 PRIV 的"（**正确**），
另一行写"Ampere 消失"（**错误**）。课程继承了错误的那行。

**已修正**：S11 位域表与代际表均改为 Turing，并给出 `clc46f.h:270-271` 的具体证据。

> **这是"文档也是待验证的断言"的又一实例** —— 与 S2 的 `libvulkan_nvidia.so` 不存在同类。
> 而且**来源内部自相矛盾时，两行都可能被照抄**，必须自己验。

### 错误 2：firmware MODE 常量名多了 `STR_`

**讲义原文**（S12 README + code-reading）：
```c
#define NV_REG_STR_ENABLE_GPU_FIRMWARE_MODE_DISABLED   0x0
```

**620 实际**（`nv-firmware-registry.h:57-63`）：
```c
#define NV_REG_ENABLE_GPU_FIRMWARE_MODE_MASK              0x0000000F
#define NV_REG_ENABLE_GPU_FIRMWARE_MODE_DISABLED          0x00000000
#define NV_REG_ENABLE_GPU_FIRMWARE_MODE_ENABLED           0x00000001
#define NV_REG_ENABLE_GPU_FIRMWARE_MODE_DEFAULT           0x00000002
#define NV_REG_ENABLE_GPU_FIRMWARE_POLICY_MASK            0x000000F0
#define NV_REG_ENABLE_GPU_FIRMWARE_POLICY_ALLOW_FALLBACK  0x00000010
```

**`STR_` 前缀只属于字符串键名**（`NV_REG_STR_ENABLE_GPU_FIRMWARE` = `"EnableGpuFirmware"`），
**MODE/POLICY 值常量没有 `STR_`**。

**值全部正确**（0x0/0x1/0x2/0x10），**行号 57-63 也精确命中** —— 只有名字错了。

**已修正**：两处均去掉 `STR_`。另补上讲义未提的 `MODE_MASK 0x0F` 与 `POLICY_MASK 0xF0`
（它们解释了本机实测值 `18 = 0x12` 怎么拆：低 nibble `0x2`=DEFAULT，高 nibble `0x1`=ALLOW_FALLBACK）。

---

## 四、路径需更正（3 处）

| 文件 | 讲义/来源写的 | **620 实际路径** |
|---|---|---|
| `alloc_free.c` | `src/nvidia/src/libraries/resserv/src/` | **`src/nvidia/src/kernel/rmapi/alloc_free.c`** |
| `gsp_fw_wpr_meta.h` | `src/nvidia/inc/kernel/gpu/gsp/` | **`src/nvidia/arch/nvalloc/common/inc/gsp/`** |
| `rmapi_deprecated_control.c` | 未给全路径 | **`src/nvidia/interface/deprecated/`** |

`rs_server.c` 的路径 `src/nvidia/src/libraries/resserv/src/` **是对的**（与 alloc_free.c 不同目录，易混）。

---

## 五、行号漂移统计

**行号漂移是预期现象，不是错误** —— 讲义已标注引自 580.126.20。但漂移量本身是教学素材：

| 文件 | 漂移量 |
|---|---|
| `nv_gpu_ops.c` | **+178 ~ +186** |
| `escape.c` | **+81** |
| `nvidia-push-init.c` | **−63** |
| `osmemdesc.c` | +43 |
| `nvidia-push.c`（doorbell 写入） | −37 |
| `rs_server.c` | +25 |
| `kernel_channel.c` | +21 ~ +24 |
| `nv-linux.h` | −12 |
| `nv.h` / `nv-pci.h` | +9 |
| `control.h`（ROUTE 块） | −3 |
| **`control.h`（权限块）/ `resource_desc_flags.h` / `message_queue.h` / `nv.c` / `cl906f.h`** | **0（精确命中）** |

**规律**：**ABI 定义类的头文件极其稳定**（权限标志、位域、队列常量一行没动），
**实现类的 .c 文件漂移大**（函数增删导致整体位移）。

→ **这正好印证 S6 的论断**：**标识符与布局稳定，实现可变。**
→ 也说明**按行号引用源码天然易腐**，讲义应以**符号名 + 值**为主锚点，行号仅作辅助。

---

## 六、新增漂移数据点（可补进 S6/S16）

### 1. `RS_ENTRY` 数量的三版本序列

| release | RS_ENTRY 数 |
|---|---|
| 580.126.20 | 209 |
| 595.99.02 | 212 |
| **620.73.04** | **225** |

**三个版本单调增长，595→620 增加 13 个 class。** 这是 S6"ABI 会漂"的又一硬数据，
且是**class 数量**维度（此前只有 sizeof 维度）。

### 2. UVM 回调表在 620 被重构

| | 580（讲义所示） | **620 实际** |
|---|---|---|
| 变量名 | `g_exported_uvm_ops` | **`g_exported_uvm_events`** |
| 类型 | `struct UvmOpsUvmEvents` | **`struct UvmEventsLinux`** |
| 风格 | 逐字段赋值 | **static 指定初始化器** |
| 注册函数 | `nvUvmInterfaceRegisterUvmCallbacks` | **`nvUvmInterfaceRegisterUvmEvents`** |
| `startDevice`/`stopDevice = NULL` | 有 | **已移除** |
| 注册包装 | 直接在 `uvm_init` 里 | **`uvm_register_callbacks()` + `g_ops_registered` 标志** |

**机制完全不变**（UVM 不自己注册中断，交回调表给 RM）—— **讲义论断成立**。
但**所示代码是 580 形态，在 620 已不存在**。

620 实际代码（`kernel-open/nvidia-uvm/uvm_global.c:48-69`）：

```c
static struct UvmEventsLinux g_exported_uvm_events =
{
    .isrTopHalf = uvm_isr_top_half_entry,
    .suspend = uvm_suspend_entry,
    .resume = uvm_resume_entry,
    .drainP2P = uvm_suspend_and_drainP2P_entry,
    .resumeP2P = uvm_resumeP2P_entry,
};

static bool g_ops_registered = false;

static NV_STATUS uvm_register_callbacks(void)
{
    NV_STATUS status = NV_OK;
    status = uvm_rm_locked_call(nvUvmInterfaceRegisterUvmEvents(&g_exported_uvm_events));
    if (status != NV_OK)
        return status;
    g_ops_registered = true;
    return NV_OK;
}
```

→ **这是"开源代码也会重构"的实例**，可补进 S13 作为版本演化的补充案例。

---

## 七、未能在本次核查中确认的项

| 项 | 原因 |
|---|---|
| `sizeof(NV_CHANNEL_ALLOC_PARAMS) = 368` | 需编译 C probe；本次为纯静态核查。**且 620 上很可能已变**（595→615 已从 368→376） |
| `NV_MAX_SUBDEVICES = 8` | 未查 `nvlimits.h` |
| Blackwell `clc96f.h` 的 `Ignored00[0x23]` 布局 | 未逐字比对 |
| `uvm_va_block.c` 的 `service_copy` 可为空 | 未查（UVM 大文件，行号漂移大） |
| 缺页链八层的各函数行号 | 未逐一查（同上） |
| `gsp_tu10x.bin` / `gsp_ga10x.bin` 变体名 | 属驱动二进制发布物，不在 ogkm 仓库 |

**这些不构成"错误"，只是本次未覆盖。** 若需补全，建议按 S6 的方法**编译 C probe** 取 sizeof，
而非静态推断。

---

## 八、给课程的方法论结论

1. **核心技术论断全部站得住。** 28 项语义断言确认，2 处错误都是细节层面。
2. **来源文档自身可能自相矛盾**（PRIV 代际），照抄任一行都可能错 —— **必须自己验**。
3. **行号是易腐锚点。** ABI 头文件稳定、实现文件漂移大；应以**符号名 + 值**为主。
4. **多版本对照本身就是教材。** 本次意外获得 RS_ENTRY 209→212→225 与 UVM 回调表重构两个新数据点。
5. **"文档也是待验证的断言"这条纪律，本次又验证了一次**（累计四处：libvulkan_nvidia.so 不存在、
   S9 带宽论证被推翻、S14 失败模式与文档不符、PRIV 代际写错）。