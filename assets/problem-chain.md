# 问题链图

> 课程的核心结构：**每一讲的问题由上一讲的残留问题逼出来**。
> 渲染：任何支持 mermaid 的查看器（GitHub / VS Code / typora）。

## 主链

```mermaid
flowchart TD
    S1["S1 你会虚拟化网卡<br/>那你会虚拟化 GPU 吗？"]
    S2["S2 cudaMalloc 时<br/>到底发生了什么？"]
    S3["S3 UMD 与 KMD 之间<br/>唯一的契约是什么？"]
    S4["S4 开源驱动里<br/>到底开源了什么？"]
    S5["S5 RM 为什么是对象管理器<br/>而不是设备驱动？"]
    S6["S6 class ID<br/>为什么改不动？"]
    S7["S7 指针/handle/fd<br/>为什么过不了 VM 边界？"]
    S8["S8 谁来 pin 页？<br/>为什么只能是 guest 内核？"]
    S9["S9 为什么帧不能拷贝？"]
    S10["S10 中断在 host<br/>guest 怎么等？"]
    S11["S11 命令怎么到 GPU？<br/>写内存 + 敲门铃"]
    S12["S12 RM 的逻辑在哪跑？<br/>GSP-RM"]
    S13["S13 UVM 为什么是独立世界？"]
    S14["S14 为什么 cudaMallocManaged<br/>不能用？"]
    S15["S15 这不是硬件隔离<br/>信任边界与权限重放"]
    S16["S16 ABI 会变，怎么办？<br/>活表与 drift refusal"]

    S1 -->|"内核 ABI 到底是什么？"| S2
    S2 -->|"ioctl 参数是什么结构？"| S3
    S3 -->|"指针/handle/fd 是什么？"| S4
    S4 -->|"对象怎么命名管理？"| S5
    S5 -->|"handle 为何文件作用域？"| S7
    S6 -->|"显存怎么被 CPU 看到？"| S9
    S5 -->|"class ID 为何改不动？"| S6
    S7 -->|"内存本身怎么共享？"| S8
    S8 -->|"帧数据也这么搬吗？"| S9
    S9 -->|"GPU 写完了怎么知道？"| S10
    S10 -->|"命令怎么提交？"| S11
    S11 -->|"RM 逻辑在哪跑？"| S12
    S12 -->|"UVM 也在 GSP 上吗？"| S13
    S13 -->|"为何不支持 managed？"| S14
    S14 -->|"安全边界在哪？"| S15
    S15 -->|"ABI 演化怎么跟？"| S16
    S16 -.->|"收束：回到 S1 完整回答"| S1

    style S1 fill:#ffe6cc
    style S16 fill:#d5e8d4
    style S14 fill:#f8cecc
    style S15 fill:#f8cecc
```

## 两条长线残留

```mermaid
flowchart LR
    S4["S4 开源了什么"] -.->|"RM 核心逻辑不在开源部分<br/>那在哪跑？"| S12["S12 GSP-RM"]
    S6["S6 class ID 改不动"] -.->|"驱动版本变了怎么办？"| S16["S16 活表"]
    style S4 fill:#dae8fc
    style S6 fill:#dae8fc
    style S12 fill:#d5e8d4
    style S16 fill:#d5e8d4
```

## 三种跨边界机制（S16 收束）

```mermaid
flowchart TB
    subgraph G["Guest"]
        APP["应用"]
        UMD["闭源 UMD<br/>libcuda / libGLX_nvidia"]
        DRV["virtio_gpu_nv.ko"]
        APP --> UMD --> DRV
    end
    subgraph H["Host"]
        BE["vhost-user-nvgpu backend<br/>非特权 + seccomp"]
        RM["host NVIDIA 驱动<br/>Open Kernel Module"]
        GSP["GSP 固件<br/>闭源核心"]
        GPU["GPU"]
        BE --> RM --> GSP --> GPU
    end
    DRV <-->|"① ctrl_vq<br/>同步 RPC：设置期 ioctl"| BE
    BE -->|"② event_vq<br/>异步通知：GPU 完成"| DRV
    DRV <-.->|"③ window / aperture<br/>共享物理页：数据面零拷贝"| GPU
    style DRV fill:#ffe6cc
    style BE fill:#ffe6cc
    style GSP fill:#f8cecc
```

## 每讲的五段式

```mermaid
flowchart LR
    A["1 问题<br/>有张力的具体问题"] --> B["2 第一性原理<br/>从约束推必然性"]
    B --> C["3 代码印证<br/>file:line + war story"]
    C --> D["4 实验<br/>脚本 + 预期 + 判读"]
    D --> E["5 残留问题<br/>指向下一讲"]
    E -.->|下一讲| A
    style B fill:#d5e8d4
```

**纪律：第 2 段必须先于第 3 段。** 先推出必然性，代码只是印证。