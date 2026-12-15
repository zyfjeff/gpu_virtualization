/* 练习3：RM_CONTROL（NVOS54）真发一条查询命令 + 复现双层结果 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
typedef uint32_t u32; typedef uint64_t u64;
struct NVOS64 { u32 hRoot,hObjectParent,hObjectNew,hClass; u64 pAllocParms,pRightsRequested;
                u32 paramsSize,flags,status,reserved; } __attribute__((packed));
struct NVOS54 { u32 hClient,hObject,cmd,flags; u64 params; u32 paramsSize,status; } __attribute__((packed));
struct BV { u32 sizeOfStrings,pad0; u64 pDriverVersion,pVersion,pTitle; u32 changelist,official; } __attribute__((packed));
_Static_assert(sizeof(struct NVOS54)==32,"NVOS54");
_Static_assert(sizeof(struct BV)==40,"BV");
#define CMD(nr,sz) _IOC(_IOC_READ|_IOC_WRITE,'F',(nr),(sz))
int main(void){
    int fd=open("/dev/nvidiactl",O_RDWR);
    struct NVOS64 a; memset(&a,0,sizeof a);
    a.hObjectNew=0x1000; a.hClass=0x0041;
    ioctl(fd,CMD(0x2b,48),&a);
    u32 hClient=a.hObjectNew;
    printf("client=0x%x status=0x%x\n",hClient,a.status);

    char drv[256]={0},ver[256]={0},title[256]={0};
    struct BV bv; memset(&bv,0,sizeof bv);
    bv.sizeOfStrings=256; bv.pDriverVersion=(u64)(uintptr_t)drv;
    bv.pVersion=(u64)(uintptr_t)ver; bv.pTitle=(u64)(uintptr_t)title;

    struct NVOS54 c; memset(&c,0,sizeof c);
    c.hClient=hClient; c.hObject=hClient;
    c.cmd=0x00000101;            /* NV0000_CTRL_CMD_SYSTEM_GET_BUILD_VERSION，前缀 0x0000=root */
    c.params=(u64)(uintptr_t)&bv; c.paramsSize=sizeof bv;
    int rc=ioctl(fd,CMD(0x2a,32),&c);
    printf("CONTROL GET_BUILD_VERSION -> ioctl=%d status=0x%x\n",rc,c.status);
    printf("  title  : %s\n  version: %s\n  driver : %s\n",title,ver,drv);

    /* 双层结果复现：对 client 发 subdevice 前缀(0x2080)的命令 */
    struct NVOS54 c2; memset(&c2,0,sizeof c2);
    c2.hClient=hClient; c2.hObject=hClient;
    c2.cmd=0x2080182a; c2.params=(u64)(uintptr_t)&bv; c2.paramsSize=112;
    rc=ioctl(fd,CMD(0x2a,32),&c2);
    printf("CONTROL 错配 class 前缀 -> ioctl=%d 但 status=0x%x  ← 双层结果活体\n",rc,c2.status);
    close(fd); return 0;
}
