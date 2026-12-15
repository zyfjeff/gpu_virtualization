/* 练习3①（交互版）：用户填的 FB_GET_INFO_V2，查 BAR1_SIZE(index=5) */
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
struct NV0080 { u32 deviceId,hClientShare,hTargetClient,hTargetDevice,flags,pad0;
                u64 vaSpaceSize,vaStartInternal,vaLimitInternal; u32 vaMode,pad1; } __attribute__((packed));
struct NV2080 { u32 subDeviceId; } __attribute__((packed));
struct FBINFO { u32 index,data; };
struct FBV2 { u32 fbInfoListSize; struct FBINFO list[128]; };
_Static_assert(sizeof(struct FBV2)==1028,"FBV2");
#define CMD(nr,sz) _IOC(_IOC_READ|_IOC_WRITE,'F',(nr),(sz))
static int fd;
static u32 alloc(u32 root,u32 parent,u32 new,u32 class,void *p,u32 ps){
    struct NVOS64 a; memset(&a,0,sizeof a);
    a.hRoot=root;a.hObjectParent=parent;a.hObjectNew=new;a.hClass=class;
    a.pAllocParms=(u64)(uintptr_t)p;a.paramsSize=ps;
    ioctl(fd,CMD(0x2b,48),&a);
    if(a.status) printf("ALLOC 0x%x FAIL status=0x%x\n",class,a.status);
    return a.hObjectNew;
}
int main(void){
    fd=open("/dev/nvidiactl",O_RDWR);
    int fg=open("/dev/nvidia0",O_RDWR); (void)fg;
    u32 hC=alloc(0,0,0x1000,0x0041,NULL,0);
    struct NV0080 d; memset(&d,0,sizeof d);
    u32 hD=alloc(hC,hC,0x2000,0x0080,&d,sizeof d);
    struct NV2080 s; memset(&s,0,sizeof s);
    u32 hS=alloc(hC,hD,0x3000,0x2080,&s,sizeof s);

    struct FBV2 fb; memset(&fb,0,sizeof fb);
    fb.fbInfoListSize=1;          /* 用户填：查 1 项 */
    fb.list[0].index=5;           /* 用户选：BAR1_SIZE */
    struct NVOS54 c; memset(&c,0,sizeof c);
    c.hClient=hC; c.hObject=hS;   /* 用户填：subdevice */
    c.cmd=0x20801303;
    c.params=(u64)(uintptr_t)&fb; c.paramsSize=1028;
    int rc=ioctl(fd,CMD(0x2a,32),&c);
    printf("FB_GET_INFO_V2(BAR1_SIZE) -> ioctl=%d status=0x%x\n",rc,c.status);
    printf("  index=%u data=%u (0x%x)\n",fb.list[0].index,fb.list[0].data,fb.list[0].data);
    printf("  若单位KB: %u MiB | 若单位MB: %u MiB\n",fb.list[0].data/1024,fb.list[0].data);
    close(fg); close(fd); return 0;
}
