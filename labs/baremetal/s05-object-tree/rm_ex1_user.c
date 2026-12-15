/* rm_hello.c — S5 完整例子：不用 CUDA，亲手把 RM 对象树建出来并完成一个小功能
 *
 * 链路：open(nvidiactl) → client(0x41) → device(0x80) → subdevice(0x2080)
 *       → 显存(0x40) → MAP_MEMORY(0x4e) → CPU 写读显存 → FREE client（级联）
 *
 * 结构体布局对照 ogkm：NVOS64/NVOS00/NVOS33 (nvos.h)、
 * NV0080_ALLOC_PARAMETERS (cl0080.h)、NV2080_ALLOC_PARAMETERS (cl2080.h)、
 * NV_MEMORY_ALLOCATION_PARAMS (nvos.h:1622)。
 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>

typedef uint32_t u32; typedef uint64_t u64;

struct NVOS64 { u32 hRoot, hObjectParent, hObjectNew, hClass;
                u64 pAllocParms, pRightsRequested;
                u32 paramsSize, flags, status, reserved; } __attribute__((packed));
struct NVOS00 { u32 hRoot, hObjectParent, hObjectOld, status; } __attribute__((packed));
struct NVOS33 { u32 hClient, hDevice, hMemory, pad0;
                u64 offset, length, pLinearAddress;
                u32 status, flags, embedded_fd, pad1; } __attribute__((packed));
struct NV0080 { u32 deviceId, hClientShare, hTargetClient, hTargetDevice, flags, pad0;
                u64 vaSpaceSize, vaStartInternal, vaLimitInternal; u32 vaMode, pad1; } __attribute__((packed));
struct NV2080 { u32 subDeviceId; } __attribute__((packed));
struct NVMEM  { u32 owner, type, flags, width, height; int32_t pitch;
                u32 attr, attr2, format, comprCovg, zcullCovg, pad0;
                u64 rangeLo, rangeHi, size, alignment, offset, limit, address;
                u32 ctagOffset, hVASpace, internalflags, tag; int32_t numaNode; u32 pad1; } __attribute__((packed));

_Static_assert(sizeof(struct NVOS64)==48, "NVOS64");
_Static_assert(sizeof(struct NVOS00)==16, "NVOS00");
_Static_assert(sizeof(struct NVOS33)==56, "NVOS33");
_Static_assert(sizeof(struct NV0080)==56, "NV0080");
_Static_assert(sizeof(struct NVMEM)==128, "NVMEM");

#define ESC_ALLOC 0x2b
#define ESC_FREE  0x29
#define ESC_MAP   0x4e
#define CMD(nr, sz) _IOC(_IOC_READ|_IOC_WRITE, 'F', (nr), (sz))

static int fd;
static int alloc(u32 root, u32 parent, u32 *new, u32 class, void *params, u32 psize)
{
    struct NVOS64 p; memset(&p, 0, sizeof p);
    p.hRoot=root; p.hObjectParent=parent; p.hObjectNew=*new; p.hClass=class;
    p.pAllocParms=(u64)(uintptr_t)params; p.paramsSize=psize;
    int rc = ioctl(fd, CMD(ESC_ALLOC, 48), &p);
    printf("ALLOC class=0x%04x obj=0x%x->0x%x parent=0x%x -> ioctl=%d status=0x%x%s\n",
           class, *new, p.hObjectNew, parent, rc, p.status, p.status?"  <<<< FAIL":"");
    *new = p.hObjectNew;   /* client 根 handle 由 RM 赋值，必须读回；普通对象保持调用者值 */
    return p.status ? -1 : 0;
}

int main(void)
{
    fd = open("/dev/nvidiactl", O_RDWR);
    if (fd < 0) { perror("open nvidiactl"); return 1; }

    /* ⓪ 打开卡节点并把 ctl fd 注册给它（UMD 同款动作，S3 抓到的 ctl_fd=8 就是它）
     *    没有这步，RM 认为 client 无权访问这张 GPU → device alloc 报 0x1b */
    int fd_gpu = open("/dev/nvidia0", O_RDWR);
    if (fd_gpu < 0) { perror("open nvidia0"); return 1; }
    int32_t ctl_fd = fd;
    int rc0 = ioctl(fd_gpu, _IOC(_IOC_READ|_IOC_WRITE, 'F', 0xc9, 4), &ctl_fd);
    printf("REGISTER_FD(ctl_fd=%d) on nvidia0 -> %d\n", ctl_fd, rc0);

    u32 hClient=0x1000, hDevice=0x2000, hSubdev=0x3000, hMem=0x4000;

    /* ① client：身份与命名空间的根（参数可空；handle 由 RM 赋值，读回） */
    if (alloc(0, 0, &hClient, 0x0041, NULL, 0)) return 1;

    /* ② device：一张 GPU */
    struct NV0080 d; memset(&d, 0, sizeof d); d.deviceId = 0;
    if (alloc(hClient, hClient, &hDevice, 0x0080, &d, sizeof d)) return 1;

    /* ③ subdevice：硬件查询/操作的主体 */
    struct NV2080 s; memset(&s, 0, sizeof s); s.subDeviceId = 0;
    if (alloc(hClient, hDevice, &hSubdev, 0x2080, &s, sizeof s)) return 1;

    /* ④ 显存：4 KiB NV01_MEMORY_LOCAL_USER */
    struct NVMEM m; memset(&m, 0, sizeof m);
    m.owner = hClient;   /* 非零、避开 RM 保留段（standard_mem.c:77）；惯例填 client */
    m.width = 4096; m.height = 1; m.pitch = 4096; m.size = 4096;
    if (alloc(hClient, hSubdev, &hMem, 0x0040, &m, sizeof m)) return 1;
    printf("    显存实际 size=%llu offset=0x%llx\n",
           (unsigned long long)m.size, (unsigned long long)m.offset);

    /* ⑤ MAP_MEMORY：拿 CPU 可访问的 BAR1 孔径地址 */
    struct NVOS33 mp; memset(&mp, 0, sizeof mp);
    mp.hClient=hClient; mp.hDevice=hDevice; mp.hMemory=hMem;
    mp.offset=0; mp.length=4096; mp.embedded_fd=fd_gpu;
    int rc = ioctl(fd, CMD(ESC_MAP, 56), &mp);
    printf("MAP_MEMORY -> ioctl=%d status=0x%x addr=0x%llx%s\n",
           rc, mp.status, (unsigned long long)mp.pLinearAddress,
           mp.status?"  <<<< FAIL":"");
    if (rc || mp.status) return 1;

    /* ⑥ 用户映射经 mmap 建立（nv-mmap.c）：offset 必须 0，长度必须 = 实际分配 size，
     *    映射上下文已由 RM_MAP_MEMORY 登记到 embedded_fd 上 */
    void *map = mmap(NULL, mp.length, PROT_READ|PROT_WRITE, MAP_SHARED, fd_gpu, 0);
    if (map == MAP_FAILED) { perror("mmap BAR1"); return 1; }
    printf("mmap(fd_gpu, len=%llu, off=0) -> %p\n", (unsigned long long)mp.length, map);

    /* ⑦ 小功能：CPU 经 BAR1 窗口写显存、读回验证 */
    volatile u32 *vram = (volatile u32 *)map;
    for (int i = 0; i < 16; i++) vram[i] = 0xdead0000 + i;
    __sync_synchronize();
    int ok = 1;
    for (int i = 0; i < 16; i++)
        if (vram[i] != (u32)(0xdead0000 + i)) { ok = 0; break; }
    printf("VRAM write/read: %s (vram[0]=0x%x vram[15]=0x%x)\n",
           ok?"PASS":"FAIL", vram[0], vram[15]);

    /* 练习1：只 free subdevice，观察级联边界 */
    struct NVOS00 f; memset(&f, 0, sizeof f);
    f.hRoot=hClient; f.hObjectParent=hDevice; f.hObjectOld=hSubdev;
    rc = ioctl(fd, CMD(ESC_FREE, 16), &f);
    printf("FREE subdevice(0x%x) -> status=0x%x\n", hSubdev, f.status);

    printf("--- 探测A：device 还活着吗？在它下面新建 subdevice 0x3001（预期 status=0）\n");
    u32 hSub2 = 0x3001;
    alloc(hClient, hDevice, &hSub2, 0x2080, &s, sizeof s);

    printf("--- 探测B：被 free 的 subdevice 还能挂孩子吗？（预期 0x33 INVALID_OBJECT_HANDLE）\n");
    u32 hMem2 = 0x4001;
    alloc(hClient, hSubdev, &hMem2, 0x0040, &m, sizeof m);

    printf("--- 探测C0：显存还活着吗？free subdevice 后再 MAP 它（活着=0，被连带=非0）\n");
    struct NVOS33 mp2; memset(&mp2, 0, sizeof mp2);
    mp2.hClient=hClient; mp2.hDevice=hDevice; mp2.hMemory=hMem;
    mp2.offset=0; mp2.length=4096; mp2.embedded_fd=fd_gpu;
    rc = ioctl(fd, CMD(ESC_MAP, 56), &mp2);
    printf("MAP memory(0x%x) after subdevice free -> status=0x%x\n", hMem, mp2.status);

    printf("--- twist：fork 子进程读 mmap 指针 vram[0]（用户预测：段错误）\n");
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        volatile u32 *p = (volatile u32 *)map;
        u32 v = p[0];
        printf("child: read vram[0]=0x%x (没崩！)\n", v);
        _exit(0);
    }
    int wstatus = 0; waitpid(pid, &wstatus, 0);
    if (WIFSIGNALED(wstatus))
        printf("child: 被信号 %d 杀死 (%s)\n", WTERMSIG(wstatus),
               WTERMSIG(wstatus)==11?"SIGSEGV 段错误":WTERMSIG(wstatus)==7?"SIGBUS 总线错误":"其他");
    else
        printf("child: 正常退出 exit=%d\n", WEXITSTATUS(wstatus));

    printf("--- 探测C：尝试 free 显存 0x4000（若 C0 已死仍返回 0 → FREE 幂等）\n");
    struct NVOS00 f2; memset(&f2, 0, sizeof f2);
    f2.hRoot=hClient; f2.hObjectParent=hSubdev; f2.hObjectOld=hMem;
    rc = ioctl(fd, CMD(ESC_FREE, 16), &f2);
    printf("FREE memory(0x%x) -> status=0x%x\n", hMem, f2.status);

    printf("--- 收尾：FREE client 回收剩余\n");
    struct NVOS00 f3; memset(&f3, 0, sizeof f3);
    f3.hRoot=hClient; f3.hObjectParent=hClient; f3.hObjectOld=hClient;
    rc = ioctl(fd, CMD(ESC_FREE, 16), &f3);
    printf("FREE client -> status=0x%x\n", f3.status);

    close(fd);
    return ok ? 0 : 1;
}