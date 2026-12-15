/* 练习2（交互版）：只 open nvidia1，分别 alloc deviceId=0 / 1，验证权限是否精确到卡 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
typedef uint32_t u32; typedef uint64_t u64;
struct NVOS64 { u32 hRoot,hObjectParent,hObjectNew,hClass; u64 pAllocParms,pRightsRequested;
                u32 paramsSize,flags,status,reserved; } __attribute__((packed));
struct NVOS00 { u32 hRoot,hObjectParent,hObjectOld,status; } __attribute__((packed));
struct NV0080 { u32 deviceId,hClientShare,hTargetClient,hTargetDevice,flags,pad0;
                u64 vaSpaceSize,vaStartInternal,vaLimitInternal; u32 vaMode,pad1; } __attribute__((packed));
#define CMD(nr,sz) _IOC(_IOC_READ|_IOC_WRITE,'F',(nr),(sz))
static int fd;
static u32 try_device(u32 hClient, u32 hObj, u32 deviceId){
    struct NV0080 d; memset(&d,0,sizeof d); d.deviceId=deviceId;
    struct NVOS64 a; memset(&a,0,sizeof a);
    a.hRoot=hClient; a.hObjectParent=hClient; a.hObjectNew=hObj; a.hClass=0x0080;
    a.pAllocParms=(u64)(uintptr_t)&d; a.paramsSize=sizeof d;
    int rc=ioctl(fd,CMD(0x2b,48),&a);
    printf("ALLOC device deviceId=%u -> ioctl=%d status=0x%x\n",deviceId,rc,a.status);
    return a.status;
}
int main(void){
    fd=open("/dev/nvidiactl",O_RDWR);
    int fd1=open("/dev/nvidia1",O_RDWR);   /* 只开 GPU1 */
    printf("open nvidiactl=%d nvidia1=%d (nvidia0 未打开)\n",fd,fd1);
    struct NVOS64 a; memset(&a,0,sizeof a);
    a.hObjectNew=0x1000; a.hClass=0x0041;
    ioctl(fd,CMD(0x2b,48),&a);
    u32 hClient=a.hObjectNew;
    printf("client=0x%x\n",hClient);
    try_device(hClient,0x2000,0);   /* (a) 想要 GPU0 */
    try_device(hClient,0x2001,1);   /* (b) 想要 GPU1 */
    struct NVOS00 f; memset(&f,0,sizeof f);
    f.hRoot=hClient; f.hObjectParent=hClient; f.hObjectOld=hClient;
    ioctl(fd,CMD(0x29,16),&f);
    printf("FREE client status=0x%x\n",f.status);
    close(fd1); close(fd); return 0;
}
