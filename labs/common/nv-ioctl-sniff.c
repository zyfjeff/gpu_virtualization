/*
 * nv-ioctl-sniff.c — 课程共享工具：LD_PRELOAD 拦截 ioctl，解码 NVIDIA ABI。
 *
 * 为什么需要它：strace 只告诉你"发了 ioctl"，不告诉你参数块里装了什么。
 * 而 S3 的核心论断是"契约的形状在参数块里，不在 ioctl 号里"，必须真读字节。
 *
 * 自包含：不依赖 nvidia_sniffer 仓库，只需 libc。
 *
 * 编译：cc -O2 -shared -fPIC -o nv-ioctl-sniff.so nv-ioctl-sniff.c -ldl
 * 用法：NV_SNIFF_OUT=/tmp/sniff.log LD_PRELOAD=./nv-ioctl-sniff.so ./your-cuda-program
 *
 * 输出（每行一条）：
 *   fd cmd_raw dir type nr size | 参数块前 N 字节 hex | 关键字段解码
 *
 * 解码覆盖：
 *   NVOS54 (RM_CONTROL, nr=0x2a, size=32): hClient hObject cmd flags params paramsSize status
 *   NVOS64 (RM_ALLOC,   nr=0x2b, size=48): hRoot hObjectParent hObjectNew hClass pAllocParms paramsSize status
 *   NVOS00 (RM_FREE,    nr=0x29, size=16): hRoot hObjectParent hObjectOld status
 *
 * 关键教学点：**status 是 RM 在出参里写的，独立于 ioctl 返回值。**
 * 本工具同时记录 ioctl 的返回值和参数块里的 status，让学生看到两者可以不一致。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <dlfcn.h>
#include <sys/ioctl.h>
#include <unistd.h>

/* Linux ioctl 号字段拆解（asm-generic/ioctl.h） */
#define IOC_NRBITS   8
#define IOC_TYPEBITS 8
#define IOC_SIZEBITS 14
#define IOC_NRSHIFT  0
#define IOC_TYPESHIFT (IOC_NRSHIFT + IOC_NRBITS)
#define IOC_SIZESHIFT (IOC_TYPESHIFT + IOC_TYPEBITS)
#define IOC_DIRSHIFT  (IOC_SIZESHIFT + IOC_SIZEBITS)
#define IOC_NR(x)   (((x) >> IOC_NRSHIFT)   & ((1u << IOC_NRBITS) - 1))
#define IOC_TYPE(x) (((x) >> IOC_TYPESHIFT) & ((1u << IOC_TYPEBITS) - 1))
#define IOC_SIZE(x) (((x) >> IOC_SIZESHIFT) & ((1u << IOC_SIZEBITS) - 1))
#define IOC_DIR(x)  (((x) >> IOC_DIRSHIFT)  & 3u)

#define NV_TYPE 'F'   /* 0x46 —— NVIDIA 前端与 RM escape 共用 */

static int (*real_ioctl)(int, unsigned long, ...);
static FILE *out;
static int enabled = 1;
static unsigned long count;
static unsigned long nv_count;

static void init(void)
{
    if (real_ioctl)
        return;
    real_ioctl = dlsym(RTLD_NEXT, "ioctl");
    const char *p = getenv("NV_SNIFF_OUT");
    out = p ? fopen(p, "w") : stderr;
    if (!out)
        out = stderr;
    if (getenv("NV_SNIFF_QUIET"))
        enabled = 0;
}

static uint32_t rd32(const unsigned char *p, size_t at, size_t len)
{
    uint32_t v = 0;
    if (at + 4 <= len)
        memcpy(&v, p + at, 4);
    return v;
}

static uint64_t rd64(const unsigned char *p, size_t at, size_t len)
{
    uint64_t v = 0;
    if (at + 8 <= len)
        memcpy(&v, p + at, 8);
    return v;
}

static void hexdump(char *buf, size_t bufsz, const unsigned char *p, size_t n)
{
    size_t o = 0;
    if (n > 48)
        n = 48;
    for (size_t i = 0; i < n && o + 3 < bufsz; i++)
        o += snprintf(buf + o, bufsz - o, "%02x ", p[i]);
    if (o && o < bufsz)
        buf[o - 1] = '\0';
}

int ioctl(int fd, unsigned long request, ...)
{
    init();

    void *arg;
    va_list ap;
    va_start(ap, request);
    arg = va_arg(ap, void *);
    va_end(ap);

    int ret = real_ioctl(fd, request, arg);

    unsigned nr = IOC_NR(request), type = IOC_TYPE(request), sz = IOC_SIZE(request);

    /* 只记 NVIDIA 的（type 'F'）。其余忽略，避免噪声。 */
    if (type != NV_TYPE || !arg || sz == 0 || sz > 4096)
        return ret;

    count++;
    nv_count++;

    unsigned char local[4096];
    size_t n = sz < sizeof(local) ? sz : sizeof(local);
    memcpy(local, arg, n);   /* ioctl 已返回，出参已写好 */

    char hex[160];
    hexdump(hex, sizeof(hex), local, n);

    fprintf(out, "[%lu] fd=%d cmd=0x%08lx dir=%u type=0x%02x('%c') nr=0x%02x size=%u ret=%d\n",
            count, fd, request, IOC_DIR(request), type, type, nr, sz, ret);
    fprintf(out, "    bytes: %s\n", hex);

    /* ── 按 escape 解码关键字段 ── */
    switch (nr) {
    case 0x2a:  /* NV_ESC_RM_CONTROL — NVOS54, 32B */
        if (sz >= 32) {
            uint32_t status = rd32(local, 28, n);
            fprintf(out,
                "    NVOS54 RM_CONTROL: hClient=0x%08x hObject=0x%08x cmd=0x%08x "
                "flags=0x%x params=0x%llx paramsSize=%u **status=0x%08x**\n",
                rd32(local, 0, n), rd32(local, 4, n), rd32(local, 8, n),
                rd32(local, 12, n), (unsigned long long)rd64(local, 16, n),
                rd32(local, 24, n), status);
            if (ret == 0 && status != 0)
                fprintf(out, "    !! ioctl 返回 0 但 RM status=0x%x —— **两者独立**\n", status);
        }
        break;
    case 0x2b:  /* NV_ESC_RM_ALLOC — NVOS64, 48B
                 * 布局（driver/virtio_gpu_nv.c:376-395，与 tests.rs:1016-1022 一致）：
                 *   @0 hRoot @4 hObjectParent @8 hObjectNew @12 hClass
                 *   @16 pAllocParms(8) @24 pRightsRequested(8)
                 *   @32 paramsSize @36 flags @40 status @44 reserved  = 48
                 * 注意 paramsSize 在 **32**，不是 24 —— 24 是 pRightsRequested。
                 */
        if (sz >= 48) {
            uint32_t status = rd32(local, 40, n);
            uint32_t psz = rd32(local, 32, n);
            uint64_t pap = rd64(local, 16, n);
            fprintf(out,
                "    NVOS64 RM_ALLOC: hRoot=0x%08x hParent=0x%08x hObjectNew=0x%08x "
                "**hClass=0x%04x** pAllocParms=0x%llx pRightsRequested=0x%llx "
                "paramsSize=%u flags=0x%x **status=0x%08x**\n",
                rd32(local, 0, n), rd32(local, 4, n), rd32(local, 8, n),
                rd32(local, 12, n), (unsigned long long)pap,
                (unsigned long long)rd64(local, 24, n),
                psz, rd32(local, 36, n), status);
            if (psz == 0 && pap != 0)
                fprintf(out, "    !! paramsSize==0 但 pAllocParms!=NULL —— **需按 hClass 查 size**（S6）\n");
            if (ret == 0 && status != 0)
                fprintf(out, "    !! ioctl 返回 0 但 RM status=0x%x —— **两者独立**\n", status);
        }
        break;
    case 0x29:  /* NV_ESC_RM_FREE — NVOS00, 16B */
        if (sz >= 16)
            fprintf(out,
                "    NVOS00 RM_FREE: hRoot=0x%08x hParent=0x%08x hObjectOld=0x%08x status=0x%08x\n",
                rd32(local, 0, n), rd32(local, 4, n), rd32(local, 8, n), rd32(local, 12, n));
        break;
    case 0x27:  /* NV_ESC_RM_ALLOC_MEMORY — NVOS02，内嵌 fd 在 offset 48 */
        if (sz >= 52)
            fprintf(out, "    NVOS02 RM_ALLOC_MEMORY: **embedded fd=%d** (offset 48)\n",
                    (int)rd32(local, 48, n));
        break;
    case 0x4e:  /* NV_ESC_RM_MAP_MEMORY — NVOS33 */
        fprintf(out, "    NVOS33 RM_MAP_MEMORY (返回 BAR1 孔径内偏移 → S9)\n");
        break;
    case 0xc9:  /* NV_ESC_REGISTER_FD */
        if (sz >= 4)
            fprintf(out, "    NV_ESC_REGISTER_FD: **ctl_fd=%d** (offset 0)\n", (int)rd32(local, 0, n));
        break;
    default:
        fprintf(out, "    (escape 0x%02x 未解码)\n", nr);
        break;
    }
    fflush(out);
    return ret;
}

/* 进程退出时给个汇总，便于与 strace 计数对照 */
__attribute__((destructor))
static void fini(void)
{
    if (out && enabled) {
        fprintf(out, "\n=== 汇总: NVIDIA ioctl(type='F') 共 %lu 条 ===\n", nv_count);
        fflush(out);
        if (out != stderr)
            fclose(out);
    }
}