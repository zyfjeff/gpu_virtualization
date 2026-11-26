/* dlopen-probe.c — 决定性诊断：dlopen 失败的真实原因（dlerror）。
 *
 * 为什么需要：nvidia-smi 只报 "couldn't find libnvidia-ml.so library"，
 * 这句话不区分「找不到文件」与「找到了但加载失败」。dlerror() 才给真因。
 *
 * 编译：cc -O2 -o dlopen-probe dlopen-probe.c -ldl
 * 用法：LD_LIBRARY_PATH=<dir> ./dlopen-probe libnvidia-ml.so [libcuda.so.1 ...]
 */
#include <stdio.h>
#include <dlfcn.h>

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: %s <soname> [...]\n", argv[0]); return 2; }
    int rc = 0;
    for (int i = 1; i < argc; i++) {
        void *h = dlopen(argv[i], RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            printf("OK   %s -> %p\n", argv[i], h);
            dlclose(h);
        } else {
            printf("FAIL %s\n     dlerror: %s\n", argv[i], dlerror());
            rc = 1;
        }
    }
    return rc;
}