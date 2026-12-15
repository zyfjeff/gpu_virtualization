/* S7 延伸实验（交互版）：REGISTER_FD 填一个存在但无关的 fd（/dev/null），验证"fd 最安静" */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#define REG_FD _IOC(_IOC_READ|_IOC_WRITE,'F',0xc9,4)
static void try_reg(int gpu_fd, int32_t ctl_fd, const char *tag){
    errno=0;
    int rc=ioctl(gpu_fd, REG_FD, &ctl_fd);
    printf("%-28s ctl_fd=%d -> ioctl=%d errno=%d(%s)\n",
           tag, ctl_fd, rc, errno, rc?"strerror":"ok");
    if(rc) perror("  detail");
}
int main(void){
    int fd_ctl=open("/dev/nvidiactl",O_RDWR);
    int fd_gpu=open("/dev/nvidia0",O_RDWR);
    int fd_null=open("/dev/null",O_RDWR);
    printf("fd_ctl=%d fd_gpu=%d fd_null=%d\n",fd_ctl,fd_gpu,fd_null);
    try_reg(fd_gpu, fd_null, "无关fd(/dev/null)");   /* 用户预测：ioctl=0 不报错 */
    try_reg(fd_gpu, fd_ctl,  "正确fd(nvidiactl)对照");
    close(fd_null); close(fd_gpu); close(fd_ctl);
    return 0;
}
