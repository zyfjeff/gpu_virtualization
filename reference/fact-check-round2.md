# 事实核查报告 · 第二轮 —— driver 锚点 + 真机实时核查

> **核查日期**：2026-12-15
> **核查源**：`/root/code/virtio-nvgpu`（driver/device/gen 源码）+ 实验机 `47.95.243.244`（595.99.02 实时）+ 本地 ogkm 620.73.04
> **与第一轮的关系**：第一轮（`fact-check-620.md`，2026-11-27）主要对照 **ogkm** 核语义断言；
> 本轮补上 **virtio-nvgpu driver 代码锚点**（行号引用密集但上轮未系统验）+ **真机实时核查** + **C probe 取 sizeof**（补第一轮 §七 遗留）。
> **方法**：两个并行核查 agent 逐条 grep/read driver 源码（S3-S8 / S9-S16），主线程做真机核查与 C probe。
> 行号漂移不算错误（讲义已标注旧快照）；重点核**符号名/值/逻辑/引文**。

---

## 一、结论摘要

| 类别 | 数量 | 说明 |
|---|---|---|
| **driver 锚点确认** | **27 / 32** | 值/逻辑/引文全部对上，仅行号漂移 |
| **真实错误** | **0** | 未发现新的讲义事实错误 |
| **精确化注记** | 3 | 见 §三（均已补进讲义） |
| **真机头部事实** | 全部仍成立 | 见 §四 |
| **新增硬数据点** | 1 | sizeof 漂移序列补 620，见 §五 |

**总体判断：讲义技术内容可靠，本轮零事实错误。** 32 条 driver 锚点里 27 条完全确认，
其余 5 条是"出处/措辞/可选补充"级别的精确化，不涉及机制论断。
第一轮已确认的核心论断（flags==0 最特权、client 双重身份、doorbell、GSS 位模式、UVM 世界观）本轮再次间接印证。

---

## 二、driver 锚点确认清单（27 条）

**S3/S5**：NVOS54 布局 sizeof=32（virtio_gpu_nv.c:366-374）；NVOS64 paramsSize@32/status@40/reserved@44 sizeof=48（:376-397，static_assert + 44→48 ABI 注释）；ROOT_CLASSES=[0,1,0x41]（mod.rs:31-32）；tests.rs:998-1013 T4 抓包链 + A_PARAMS_SIZE=32/A_STATUS=40/ALLOC_OUTER=48。

**S6**：nvgpu_host_alloc_param_size 活表优先+fallback（:2089-2097）；FALLBACK_SIZE=512（nvgpu_rmalloc_classes.h:18）；595→615 涨 2 word war story（:2078-2088）；头注释 595.58.03 + 209 case。

**S7**：nvgpu_fd_translation_entry{nr,payload_offset}（:328-331）；translate_fd 全链 fget→private_data→handle→原位替换（:2272-2336）；-1 sentinel 原样转发（:2306-2317）；事件 nested fd@16 翻译覆盖 **0x05+0x79 两类**（:2195-2230，讲义已写两类）。

**S8**：registration_route 三 route + VID_HEAP union 先读 function（:2537-2565）；pin FOLL_WRITE|FOLL_LONGTERM + short pin 整体失败 + MAX_PIN_PAGES=65536（:2407-2452）；emit_page_runs 段合并 + MAX_PAGE_RUNS=1024 拒绝非截断（:2468-2493）；guestmem.rs:133 stitch PROT_NONE 预留 + MAP_SHARED|MAP_FIXED；osdesc.rs:247-252 只改 address_at 一个字段 + refuse_registration 写 0x56（:335）。

**S9**：nvgpu_mmap 两路 + VM_PFNMAP + 基址+偏移（:3012-3099）；window id1/aperture id2（:5763/5774）；window.rs:16 四路 + DRM unrecorded 注释；shm.rs:612 WindowPlacer + 三 zone UC32/WC768/WB224（:171-177）；:3074-3079 offset-not-GPA 注释逐字。

**S10**：rpc_spin_us=10 / poll_spin_us=0（:480/484）+ 实测注释 33/49/62 vs 53（:463-467）；NULL poll 100% 空转 war story（:704-707）；nvgpu_poll:1544 + wq/pending/node:709-711 + event_vq 回调:1517。

**S11**：tests.rs:1004 TURING_USERMODE_A mapped at 64 KiB（doorbell 孔径）。

**S14**：nvgpu_vm_ops 仅 .close（:3008-3010）；GEM io_remap_pfn_range（:3658-3660）。

**S16**：fetch_sys_files 五节 + 三 magic NVAL/NVUV/NVOD（:4959-5284）；magic 守护因 resp_buf 全零（:5152-5158）；五模块 select 取最近老表。

---

## 三、精确化注记（3 处，已补进讲义）

1. **S16 §3.4 拒绝位置**：`if !sel.exact` 在 `mod.rs`（`set_host_driver_version`）**只打 warn**；
   真正拒绝在 **`nested.rs:293-302`**（`!exact && in_any_table` → `NV_ERR_NOT_SUPPORTED`）。
   讲义逻辑对，落点需分清。**已加注记。**
2. **S16 §3.3 注释-代码矛盾**：agent 独立复核**属实**——section4 注释称"section3 缺失也读"，
   代码 section3 magic 不匹配即 `goto out`（:5168-5172）跳过 4/5。**这是源码自身的注释错误，讲义如实指出 → 讲义正确。**
3. **S9 WindowPlacer**：trait 另有第五方法 `revalidate_pools`（shm.rs:655），讲义列四个不算错，**已在 S16 注记顺带补**。

**出处澄清（非错误）**：NVOS00 命名结构在 ogkm `nvos.h:168`（已确认存在）；driver 里 RM_FREE 用 `free_params[4]`+偏移注释实现，
讲义用 NVOS00 这个 NVIDIA 标准结构名是正确的，无需改。

---

## 四、真机实时核查（595.99.02，全部仍成立）

| 事实 | 实测 |
|---|---|
| BAR1 | 256 MiB，Region 0(16M)/1(256M)/3(32M)，**无 Region 2** ✓ |
| GSP | Turing T4 报 GSP Firmware Version 595.99.02 ✓ |
| Vulkan ICD | `libGLX_nvidia.so.0` ✓ |
| libvulkan_nvidia.so | 不存在（ldconfig 0 匹配）✓ |
| 显存 vs BAR1 | 15360 MiB vs 256 MiB（60 倍）✓ |

---

## 五、新增硬数据点（C probe 实测，补第一轮 §七 遗留）

**`sizeof(NV_CHANNELGPFIFO_ALLOCATION_PARAMETERS)` 三版本序列**（编译 C probe，非静态推断）：

| release | sizeof | 方式 |
|---|---|---|
| 580.126.20 | 368 | 第一轮讲义 |
| **595.99.02** | **368** | 本轮真机 C probe ✓ |
| **620.73.04** | **376** | 本轮本地 C probe ✓ |

**漂移发生在 595→620 之间（+8 字节）**，与 S6 的 GPFIFO 家族 595→615 +8 一致。
**`NV_MAX_SUBDEVICES = 8`**（nvlimits.h:42，两版本一致）✓ —— 补第一轮 §七 遗留。

---

## 六、本轮方法论结论

1. **driver 锚点与 ogkm 锚点同样可靠**：32 条零事实错误，行号漂移是唯一普遍现象（再次印证"行号易腐、符号名+值为主锚"）。
2. **源码注释也会错**（S16 section4 注释-代码矛盾）——讲义"以代码为准并标注"的纪律是对的。
3. **C probe 是 sizeof 的唯一可靠来源**：静态推断会错，编译探针实测 368/376 钉死漂移。
4. **真机事实跨时间稳定**：头部 machine-facts 全部仍成立。
5. 累计自我纠错/打假已达多处（libvulkan_nvidia 不存在、S9 带宽推翻、S14 失败模式不符、PRIV 代际、type=0 是 UVM、client handle RM 赋值、权限来自 open、S16 退化表范围），**"文档/推导都是待验证断言"这条纪律贯穿全程**。