/* 练习3（交互版）：CONTROL 的 paramsSize 矩阵——RM 靠什么知道嵌套参数块大小 */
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
#define CMD(nr,sz) _IOC(_IOC_READ|_IOC_WRITE,'F',(nr),(sz))
static int fd; static u32 hClient;
static void ctl(const char *tag, u32 psize){
    char drv[256]={0},ver[256]={0},title[256]={0};
    struct BV bv; memset(&bv,0,sizeof bv);
    bv.sizeOfStrings=256; bv.pDriverVersion=(u64)(uintptr_t)drv;
    bv.pVersion=(u64)(uintptr_t)ver; bv.pTitle=(u64)(uintptr_t)title;
    struct NVOS54 c; memset(&c,0,sizeof c);
    c.hClient=hClient; c.hObject=hClient; c.cmd=0x00000101;
    c.params=(u64)(uintptr_t)&bv; c.paramsSize=psize;
    int rc=ioctl(fd,CMD(0x2a,32),&c);
    printf("%-16s paramsSize=%-6u ioctl=%d status=0x%-4x 写回=%s driver=\"%s\"\n",
           tag,psize,rc,c.status, drv[0]?"有":"无", drv);
}
int main(void){
    fd=open("/dev/nvidiactl",O_RDWR);
    struct NVOS64 a; memset(&a,0,sizeof a);
    a.hObjectNew=0x1000; a.hClass=0x0041;
    ioctl(fd,CMD(0x2b,48),&a); hClient=a.hObjectNew;
    ctl("a 正确值",40);
    ctl("b 零",0);
    ctl("c 最大值",0x3000);
    ctl("d 太小",4);
    close(fd); return 0;
}
