# S1 路线总览图：虚拟化方案按栈层次归类

> 所有路线的本质区别只有一个：**guest/host 边界切在栈的哪一层**。
> 渲染：任何支持 mermaid 的查看器（GitHub / VS Code / typora）。
> 详细对比与来源见 [`reference/virt-routes.md`](../reference/virt-routes.md)。

## 层次图

```mermaid
flowchart TB
    APP["应用（cuBLAS / FFmpeg / compositor）"]
    API["① API 层<br/>CUDA · OpenGL · Vulkan"]
    UMD["闭源 UMD<br/>libcuda.so · libGLX_nvidia.so.0"]
    ABI["② 内核 ABI —— 唯一窄腰<br/>ioctl + mmap（/dev/nvidia*）"]
    KMD["KMD<br/>nvidia.ko（RM）· nvidia-uvm.ko"]
    HWIF["③ 硬件接口<br/>MMIO · DMA · 中断"]
    GPU["GPU 硬件<br/>SM · NVENC/NVDEC · GSP · 显存"]

    APP --> API --> UMD --> ABI --> KMD --> HWIF --> GPU

    R2A["路线2a 图形 API remoting<br/>virgl / Venus"] -. "每个图形调用序列化重放" .-> API
    R2B["路线2b CUDA API remoting<br/>rCUDA / vCUDA / GVirtuS / BitFusion"] -. "每个 CUDA 调用 RPC" .-> API
    R4["路线4 容器层 hook<br/>HAMi / libvgpu.so<br/>（进程内配额，非 VM 虚拟化）"] -. "hook dlsym" .-> API
    R5["路线5 内核 ABI 转发 ★本课程<br/>virtio-nvgpu · gVisor nvproxy"] -. "只转发设置期 ioctl<br/>运行期零跨界" .-> ABI
    R1A["路线1a 纯模拟硬件<br/>无已知 NVIDIA 实现"] -. "trap doorbell + 解析命令<br/>引擎语义闭源 → 堵死" .-> HWIF
    R1B["路线1b 控制面模拟 + 数据面直通<br/>kayfabe（guest 跑原厂驱动）"] -. "只 trap BAR0 写<br/>假 GSP+模拟 RM 自己答控制面<br/>孪生 channel：pushbuffer 不解析上真引擎" .-> HWIF
    R6["路线6 中介直通<br/>NVIDIA vGPU（GRID）<br/>guest 跑官方真驱动"] -. "中介 MMIO / 调度" .-> HWIF
    R0["路线0 直通<br/>VFIO：整卡给一个 VM，无共享"] -. "不切，直达硬件" .-> GPU
    R7["路线7 硬件分区<br/>MIG（Ampere+；T4 不支持）"] -. "物理切分 SM/显存" .-> GPU

    classDef chosen fill:#d4edda,stroke:#28a745,stroke-width:2px;
    classDef dead fill:#f8d7da,stroke:#dc3545;
    classDef alt fill:#fff3cd,stroke:#ffc107,stroke-width:2px;
    classDef baseline fill:#e2e3e5,stroke:#6c757d;
    class R5 chosen;
    class R1A dead;
    class R1B alt;
    class R0,R7 baseline;
```

## 读图三句话

1. **越往上切，接口面越宽**：① 层逐 API（CUDA remoting 管不了 Vulkan，图形 remoting 管不了 CUDA），
   且要永远追 API 演化；**② 层是唯一窄腰**——所有 API 汇聚于此，一套机制覆盖全生态（S2 验证）。
2. **越往下切，越需要闭源知识或硬件支持**：③ 层**纯**模拟硬件要懂闭源引擎语义（堵死，无已知 NVIDIA 实现）；
   vGPU 要 NVIDIA 官方 guest/host 协议与授权；MIG 要 Ampere+ 硬件。
   **黄色（kayfabe）是同一层上的另一条活路**：它不解析命令流，改为**自己模拟 GSP + RM 来答控制面**，
   数据面用孪生 channel 直通。代价是要维护逐代 chip 模型与 RPC 布局（详见 [`virt-routes.md` §1.1](../reference/virt-routes.md)）。
3. **绿色是本课程的选择**：闭源 UMD 原封不动留在 guest，只虚拟化它脚下的 ioctl + mmap。
   与黄色的关键差别是**控制面谁答**：本项目转发给 host 真 RM（只需一张 ABI 表），kayfabe 自己答（需模拟 GSP/RM）。
   可检验预言：ioctl 次数与工作量无关（S1 实测 622 恒定，N=1..10000）。

## 第二根轴：内存所有权方向

层次图回答"边界切在哪"，还有一根横切轴回答"buffer 归谁、设备能不能直接 DMA"：
传统 virtio = guest 分配、host bounce 拷贝；本项目 = 设备可达侧分配、另一侧映射（零拷贝）。
见 [`reference/virt-routes.md` §3](../reference/virt-routes.md) 与 S9 §2.1。

## 速查表

| 路线 | 切层 | 运行期跨界 | guest 持真 GPU 指针 | 代表 |
|---|---|---|---|---|
| 0 直通 | 不切 | 无 | ✓ | VFIO |
| 1a 纯模拟硬件 | ③ | 每次提交 | ✗ | **无已知 NVIDIA 实现**（堵死） |
| **1b 控制面模拟+数据面直通** | ③（仅 BAR0 写） | **仅 doorbell trap** | **✓** | **kayfabe**（guest 跑原厂驱动） |
| 2a 图形 remoting | ① | 每图形调用* | ✗ | virgl / Venus |
| 2b CUDA remoting | ① | 每 CUDA 调用* | ✗ | rCUDA / vCUDA / GVirtuS |
| 4 容器 hook | ①（进程内） | 无 | ✓ | HAMi |
| **5 ABI 转发** | **②** | **仅设置期** | **✓** | **virtio-nvgpu / nvproxy** |
| 6 中介直通 | ③（部分） | 调度中介 | ✓ | NVIDIA vGPU |
| 7 硬件分区 | 硬件 | 无 | ✓ | MIG |

\* 可批处理/CUDA graphs 摊薄传输，摊不掉逐调用重放（virt-routes §2.5 有本机实测）。