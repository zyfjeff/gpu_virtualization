# S11 提交机制图：对象层级 + 数据流

> 把 S11 的 GPFIFO / channel / USERD / doorbell / pushbuffer 等概念可视化。
> 渲染：任何支持 mermaid 的查看器（GitHub / VS Code / typora）。
> 配套讲义 [`sessions/s11-command-submission/`](../sessions/s11-command-submission/README.md)。

## 图 1：对象层级（建 channel 时一次性建好，提交时不碰）

```mermaid
flowchart TB
    TSG["TSG · KEPLER_CHANNEL_GROUP_A (0xa06c)<br/>一组 channel 一起调度（时间片单位）"]
    CH["channel · TURING_CHANNEL_GPFIFO_A (0xc46f)<br/>提交通道：持有 GPFIFO 环地址/项数"]
    CTX["ctxshare · FERMI_CONTEXT_SHARE_A (0x9067)<br/>占一个 VEID 槽位，多引擎共享上下文"]
    VA["VA space · FERMI_VASPACE_A (0x90f1)<br/>GPU 虚拟地址空间"]
    ENG["引擎对象<br/>TURING_COMPUTE_A (0xc5c0) / TURING_DMA_COPY_A (0xc5b5)"]
    UM["usermode 页 · TURING_USERMODE_A (0xc461)<br/>doorbell 寄存器所在（MMIO）"]
    MEM["内存对象 (0x3e/0x40)<br/>承载 pushbuffer / GPFIFO / USERD / semaphore"]

    TSG -->|"可选：channel 归入 TSG"| CH
    CH -->|"hContextShare（与 hVASpace 互斥）"| CTX
    CTX -->|"持有句柄"| VA
    CH -->|"engineType"| ENG
    CH -->|"hUserdMemory[8]（每 subdevice 一个）"| MEM
    CH -.->|"建 channel 时换 token"| UM

    classDef setup fill:#e2e3e5,stroke:#6c757d;
    class TSG,CH,CTX,VA,ENG setup;
    classDef mem fill:#d4edda,stroke:#28a745;
    class MEM,UM mem;
```

**灰色 = 一次性骨架**（RM 建完，提交不碰）；**绿色 = 提交时实际访问的载体**。
handle 链：`channel → ctxshare → VA space`（ctxshare 与 vaspace 句柄互斥，进 TSG 只能用 ctxshare）。

## 图 2：一次提交的数据流（3 内存写 + 1 MMIO 写 + 2 屏障，零 ioctl）

```mermaid
flowchart TB
    subgraph CPU["CPU 侧 · guest UMD（纯用户态）"]
        PB["pushbuffer<br/>命令方法流（内存, GPU VA）"]
        GPF["GPFIFO 环<br/>entry = 地址+长度位域（内存, GPU VA）"]
        UD["USERD<br/>GP_PUT · CPU 写（内存）"]
        SEM["semaphore · progress tracker<br/>GPU 写回进度（内存, CPU 可见）"]
        DB["doorbell 寄存器<br/>usermode 页 +0x90（MMIO, CPU VA）"]
    end

    subgraph GPU["GPU 侧"]
        HOST["HOST 前端 · 命令调度器"]
        MMU["GPU MMU<br/>GPU VA → 物理"]
        ENG["引擎执行方法"]
    end

    PB -->|"① 写 12 dword 方法"| PB
    GPF -->|"② 填 entry[4] 指向 pushbuffer 段<br/>③ 填 entry[5] progress tracker"| GPF
    UD -->|"④ 写 GP_PUT = 6"| UD
    DB -->|"⑤ sfence 后写 token（每 subdevice 一次）"| HOST
    HOST -->|"⑥ 读 GPFIFO[GP_GET..GP_PUT]"| GPF
    HOST -->|"⑦ 经 MMU DMA 读 pushbuffer"| MMU
    MMU --> PB
    HOST --> ENG
    ENG -->|"⑧ 执行，写回进度"| SEM
    ENG -->|"⑨ 回写 GP_GET"| UD
    SEM -.->|"CPU 读 semaphore 判进度<br/>（Volta+ 不读 USERD GP_GET）"| CPU

    classDef mem fill:#d4edda,stroke:#28a745;
    classDef mmio fill:#fff3cd,stroke:#ffc107;
    class PB,GPF,UD,SEM mem;
    class DB mmio;
```

**绿色 = 普通内存**（GPU 经 DMA 读，走 GPU 页表）；**黄色 = MMIO 寄存器**（唯一非内存的，CPU 写一次通知 GPU）。

## 概念速查

| 概念 | 内存/寄存器 | 谁写 | 作用 |
|---|---|---|---|
| **pushbuffer** | 内存 | CPU（UMD） | 命令方法流，GPU 执行的内容 |
| **GPFIFO** | 内存（环） | CPU 填 entry | 每项指向一段 pushbuffer（地址+长度位域） |
| **USERD** | 内存 | CPU 写 GP_PUT；GPU 写 GP_GET | 双向控制块：环的生产/消费指针 |
| **doorbell** | **MMIO 寄存器** | CPU 写 token | 通知 HOST"有新命令"，token 区分 channel |
| **semaphore（progress tracker）** | 内存 | GPU 写回 | CPU 读它判进度（entry[5] 那段 release） |
| **channel** | RM 对象 | 建一次 | 提交通道，持有 GPFIFO 地址/项数 |
| **TSG** | RM 对象 | 建一次 | 一组 channel 的调度单位 |
| **ctxshare** | RM 对象 | 建一次 | 共享上下文，持有 VA space 句柄 |
| **VA space** | RM 对象 | 建一次 | GPU 虚拟地址空间 |

## 两个关键反直觉点

1. **提交不经过 RM**：RM 只在**建 channel** 和**换 token** 时出场（设置期 ioctl）。channel 建好后，提交是纯用户态内存写 + MMIO 写 → **S1 的"622 恒定"由此而来**。
2. **Volta+ CPU 不读 USERD 的 GP_GET 判进度**，而是读 GPU 写回的 **semaphore**。USERD 的 GP_GET 是给 GPU/HOST 看的。

## 与其他图的关联

- 路线总览（虚拟化方案分层）：[`s1-routes-map.md`](s1-routes-map.md)
- 问题链（16 讲依赖）：[`problem-chain.md`](problem-chain.md)
- 本图的对象正是 S5 对象树实验抓到的那些 class；数据流是 S1 恒定 ioctl 的机制解释。