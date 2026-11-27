# S3 实验：预期输出与判读

**Tier 1（裸机）** · 脚本：[`labs/baremetal/s03-abi-contract/run.sh`](../../../labs/baremetal/s03-abi-contract/run.sh)
工具：[`labs/common/nv-ioctl-sniff.c`](../../../labs/common/nv-ioctl-sniff.c)（自包含 LD_PRELOAD，只需 libc）

## 前置

`export PATH=/usr/local/cuda/bin:$PATH` + `strace` + `cc`。**无需安装。**

```sh
cd labs/baremetal/s03-abi-contract
export PATH=/usr/local/cuda/bin:$PATH
./run.sh          # 默认 N=10；N=1000 ./run.sh 可验证 ioctl 数不随 N 变（S1 结论）
```

## 预期输出（2026-11-26 实测，Tesla T4 / 595.99.02 / CUDA 13.2）

```
=== ① type 过滤 ===
总 ioctl:  537
type='F':  445
非 'F' 的分布（全部 type=0，即 UVM ioctl，见 S1 §4.5）:
     26 _IOC(_IOC_NONE, 0, 0x49, 0)
     26 _IOC(_IOC_NONE, 0, 0x21, 0)
     20 _IOC(_IOC_NONE, 0, 0x1b, 0)
      9 _IOC(_IOC_NONE, 0, 0x17, 0)
      2 _IOC(_IOC_NONE, 0, 0x25, 0)
      1 _IOC(_IOC_NONE, 0, 0x4b, 0)
      1 _IOC(_IOC_NONE, 0, 0x48, 0)
      1 _IOC(_IOC_NONE, 0, 0x44, 0)
sniffer 记录条数: 共 443 条

=== ② ret=0 但 status≠0 ===
实例数: 1
[161] fd=8 cmd=0xc020462a dir=3 type=0x46('F') nr=0x2a size=32 ret=0
    bytes: 03 59 d4 c1 03 00 00 5c 2a 18 80 20 00 00 00 00
           a0 24 84 19 fd 7f 00 00 70 00 00 00 56 00 00 00
    NVOS54 RM_CONTROL: hClient=0xc1d45903 hObject=0x5c000003 cmd=0x2080182a
                       flags=0x0 params=0x7ffd198424a0 paramsSize=112 **status=0x00000056**
    !! ioctl 返回 0 但 RM status=0x56 —— **两者独立**

=== ③ handle 与对象树 ===
hObjectNew=0xc1d45902 hClass=0x0041 hRoot=0x00000000 hParent=0x00000000
hObjectNew=0xc1d45903 hClass=0x0041 hRoot=0x00000000 hParent=0x00000000
hObjectNew=0x5c000001 hClass=0xcb33 hRoot=0xc1d45903 hParent=0xc1d45903
hObjectNew=0x5c000002 hClass=0x0080 hRoot=0xc1d45903 hParent=0xc1d45903
hObjectNew=0x5c000003 hClass=0x2080 hRoot=0xc1d45903 hParent=0x5c000002

=== ④ paramsSize==0 但 pAllocParms!=NULL ===
次数: 120

=== ⑤ hClass 分布 ===
     26 hClass=0x003e   NV01_MEMORY_SYSTEM
     20 hClass=0xc5b5
     20 hClass=0xc46f
     15 hClass=0x0040   NV01_MEMORY_LOCAL_USER
      8 hClass=0xc5c0
      8 hClass=0x0079   NV01_EVENT_OS_EVENT
      4 hClass=0xa06c
      4 hClass=0x90f1
      ...

=== ⑥ 参数块内嵌 fd ===
NV_ESC_REGISTER_FD: **ctl_fd=8** (offset 0)
```

## 判读：什么算通过

| # | 判据 | 不变性质 |
|---|---|---|
| ① | 总 ioctl **>** type='F' 数；非 'F' 的全部 type=0 | **必须按 type 过滤**，只看 nr 会误判 |
| ② | 出现 ≥1 条 `ret=0` 且 `status≠0`；status 字节在 **offset 28** | **ioctl 返回值与 RM status 独立** |
| ③ | `hObjectNew` 非内核递增小整数；`hParent` 形成层级；出现 `hClass=0x0041`/`0x0080`/`0x2080` | **handle 由调用者选定；对象树存在** |
| ④ | `paramsSize==0 且 pAllocParms!=NULL` 出现**多次**（本机 120） | **UMD 大量不填 size** → S6 |
| ⑤ | hClass 分布含内存类（0x3e/0x40）与事件类（0x79） | 空程序也要建大量对象 |
| ⑥ | `REGISTER_FD` 的参数里有 fd 值 | **fd 是进程本地命名** → S7 |

### 关于 445 vs 443 的差异

`grep -c '0x46'` 数的是**含 "0x46" 字样的行**，可能误匹配地址等；sniffer 的 **443** 是按 `IOC_TYPE(request)=='F'` 精确判定的，**以 sniffer 为准**。这个差异本身是教学点：**字符串匹配不等于字段解析**。

### 绝对值不是判据

537 / 445 / 120 / 具体 handle 值 / `status=0x56` 都随驱动版本、CUDA 版本、运行次数变化。
**不变的是六条性质**（上表右列）。特别是：

- `status=0x56`(`NV_ERR_NOT_SUPPORTED`) 这个具体实例**可能在别的 release 上变成 0**（若该 release 支持 `cmd=0x2080182a`）。**若没抓到，不代表论断错** —— 论断是"两者**可以**不一致"，不是"必然不一致"。可用 `NV_SNIFF_OUT` 日志全量搜 `status=0x` 非零项确认。

## 若不通过，怎么查

| 现象 | 可能原因 | 下一步 |
|---|---|---|
| sniffer 无输出 | `LD_PRELOAD` 路径错 / 程序静态链接 libc | 确认 `.so` 路径绝对；`ldd prog` 应有 libc |
| sniffer 条数为 0 | 程序未真正调 CUDA | 确认 `cudaMalloc` 执行 |
| ② 实例数 0 | 该 release 支持全部被调命令 | 正常，见上；改验"status 字段存在于 offset 28/40" |
| ③ 无 0x0041 | CUDA 版本用了别的 root class（0x0/0x1） | 三者都属 `ROOT_CLASSES`，都算通过 |
| ④ 次数 0 | 该 CUDA 版本老实填 paramsSize | 记录版本；S6 的问题在该配置下不显现 |
| 编译 sniffer 失败 | 缺 `-ldl` / `-fPIC` | 用脚本里的完整命令 |
| 程序崩溃 | sniffer 拷贝出参时 sz 过大 | 工具已限 `sz<=4096`；若仍崩，调小上限 |

## 工具本身的局限（诚实标注）

- 只解码 `nr ∈ {0x2a, 0x2b, 0x29, 0x27, 0x4e, 0xc9}`，其余标"未解码"
- 只处理 `type=='F'`；modeset(`'m'`)、DRM(`'d'`) 不覆盖 → S9 需要时再扩
- `memcpy(local, arg, n)` 假定参数块是**平坦连续**的；对 `NV_ESC_IOCTL_XFER_CMD`(211) 这种间接传递不适用
- 多线程下 `count` 非原子，序号可能乱；**不影响字段解码正确性**

## 与其他讲次的衔接

- `hClass=0x0041/0x0080/0x2080` → **S5**（client/device/subdevice 对象模型）
- `cmd=0x2080182a` 前缀 = class ID → **S6**（命令号里编码 class ID）
- `paramsSize==0` 120 次 → **S6**（`nvgpu_host_alloc_param_size` 两级 fallback）
- `status=0x56` = `NV_ERR_NOT_SUPPORTED` → **S15**（backend 拒绝时写 status 而非 errno）
- 指针 / handle / fd 三类进程本地命名 → **S7**
- `ROOT_CLASSES` 一次造两样（RsClient 容器 + RmClientResource 对象）→ **S5**