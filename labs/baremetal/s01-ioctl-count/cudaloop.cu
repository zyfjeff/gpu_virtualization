/*
 * cudaloop.cu — S1 实验：工作本身不跨界，只有设置跨界。
 *
 * 用法：./cudaloop <N> [memcpy_each]
 *   N            kernel 启动次数
 *   memcpy_each  非 0 则每次迭代都做一次 4 字节 D2H 拷贝（默认 0：只在最后拷一次）
 *
 * 设计意图：
 *   设置阶段（建 context、加载 module、分配显存）的 ioctl 次数是**固定的**，
 *   与 N 无关。提交阶段（写命令缓冲 + 敲门铃）走的是**已经映射好的内存**，
 *   不产生 ioctl。所以若"ioctl 次数不随 N 增长"，就证明了：
 *   转发内核 ABI 的跨界成本是 O(1)，而转发图形 API 的成本是 O(N)。
 *
 * 这正是 virtio-nvgpu 与 Venus/virgl 的分野。
 */
#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>

__global__ void bump(float *p, int n)
{
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n)
        p[i] += 1.0f;
}

#define CK(x) do { cudaError_t e = (x); if (e != cudaSuccess) { \
    fprintf(stderr, "CUDA error %s at %s:%d\n", cudaGetErrorString(e), __FILE__, __LINE__); \
    exit(1); } } while (0)

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: %s <N> [memcpy_each]\n", argv[0]); return 2; }
    long N = strtol(argv[1], nullptr, 10);
    int each = (argc > 2) ? atoi(argv[2]) : 0;
    if (N <= 0) { fprintf(stderr, "N must be > 0\n"); return 2; }

    const int n = 1024;
    float *d = nullptr, h = 0.0f;

    /* ── 设置阶段：这里的 ioctl 次数与 N 无关 ── */
    CK(cudaMalloc(&d, n * sizeof(float)));
    CK(cudaMemset(d, 0, n * sizeof(float)));

    /* ── 提交阶段：N 次启动。走已映射内存 + doorbell，不应产生 ioctl ── */
    for (long i = 0; i < N; i++) {
        bump<<<4, 256>>>(d, n);
        if (each)
            CK(cudaMemcpy(&h, d, sizeof(float), cudaMemcpyDeviceToHost));
    }
    CK(cudaDeviceSynchronize());

    /* ── 收尾：一次拷贝 + 释放 ── */
    CK(cudaMemcpy(&h, d, sizeof(float), cudaMemcpyDeviceToHost));
    CK(cudaFree(d));

    /* bump 每次 +1，共 N 次；memcpy 只读不写，故结果恒为 N（与 each 无关） */
    printf("N=%ld memcpy_each=%d result=%.1f (expect %.1f) %s\n",
           N, each, h, (double)N,
           (h == (float)N) ? "PASS" : "FAIL");
    return (h == (float)N) ? 0 : 1;
}