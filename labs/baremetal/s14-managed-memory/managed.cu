/*
 * managed.cu — S14 实验：managed memory 的"写能到、读不回"不对称。
 *
 * 三个步骤，分别检验不同路径：
 *   步骤 2: CPU 填 → GPU 读 → **显式 cudaMemcpy 读回** → 校验
 *           这条走"拷内容"路径，不依赖按需重建映射。**裸机与 VM 都应正确。**
 *   步骤 3: GPU 写 → **CPU 直接读**（不显式拷贝）→ 校验
 *           这条依赖"页迁回 + 重建 CPU 映射"。**裸机应正确；VM 预期陈旧/零。**
 *
 * 关键：步骤 3 失败时 **CUDA 不报任何错误**。这正是本讲的核心观察。
 *
 * 编译：nvcc -O2 -o managed managed.cu
 * 用法：./managed [MiB]     默认 16 MiB（太小可能不触发迁移）
 */
#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>

#define CK(x) do { cudaError_t e=(x); if(e!=cudaSuccess){ \
    fprintf(stderr,"CUDA error %s at line %d\n",cudaGetErrorString(e),__LINE__); \
    exit(1);} } while(0)

__global__ void fill_by_gpu(float *p, size_t n, float v)
{
    size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
    if (i < n) p[i] = v;
}

__global__ void check_by_gpu(const float *p, size_t n, float want, int *bad)
{
    size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
    if (i < n && p[i] != want) atomicAdd(bad, 1);
}

int main(int argc, char **argv)
{
    size_t mib = (argc > 1) ? strtoul(argv[1], nullptr, 10) : 16;
    size_t n = mib * 1024 * 1024 / sizeof(float);
    if (n == 0) { fprintf(stderr, "MiB must be > 0\n"); return 2; }

    float *m = nullptr;
    int *bad = nullptr;
    CK(cudaMallocManaged(&m, n * sizeof(float)));
    CK(cudaMalloc(&bad, sizeof(int)));
    CK(cudaMemset(bad, 0, sizeof(int)));

    printf("managed buffer: %zu MiB (%zu floats)\n", mib, n);

    /* ── 步骤 2: CPU 填 → GPU 读 → 显式拷贝读回 ── */
    for (size_t i = 0; i < n; i++) m[i] = 1.0f;
    check_by_gpu<<<(n + 255) / 256, 256>>>(m, n, 1.0f, bad);
    CK(cudaDeviceSynchronize());
    int hbad = 0;
    CK(cudaMemcpy(&hbad, bad, sizeof(int), cudaMemcpyDeviceToHost));
    printf("步骤2 CPU填→GPU读: GPU 看到 %d 个错值  %s\n",
           hbad, hbad == 0 ? "PASS" : "FAIL");

    /* 显式拷贝读回（这条路径在 VM 里也应正确） */
    float *host = (float *)malloc(n * sizeof(float));
    CK(cudaMemcpy(host, m, n * sizeof(float), cudaMemcpyDeviceToHost));
    size_t wrong = 0;
    for (size_t i = 0; i < n; i++) if (host[i] != 1.0f) wrong++;
    printf("步骤2 显式 cudaMemcpy 读回: %zu 个错值  %s\n",
           wrong, wrong == 0 ? "PASS" : "FAIL");

    /* ── 步骤 3: GPU 写 → CPU 直接读（不显式拷贝）── */
    CK(cudaMemset(bad, 0, sizeof(int)));
    fill_by_gpu<<<(n + 255) / 256, 256>>>(m, n, 7.0f);
    CK(cudaDeviceSynchronize());

    /* 关键：直接读 managed 指针，不用 cudaMemcpy */
    wrong = 0;
    float first = m[0], last = m[n - 1];
    for (size_t i = 0; i < n; i++) if (m[i] != 7.0f) wrong++;

    cudaError_t e = cudaGetLastError();
    printf("步骤3 GPU写→CPU直接读: %zu 个错值 (first=%.1f last=%.1f, expect 7.0)  %s\n",
           wrong, first, last, wrong == 0 ? "PASS" : "**FAIL — stale read**");
    printf("步骤3 CUDA 错误码: %s  ← **注意：即使读错，这里通常也是 no error**\n",
           cudaGetErrorString(e));

    printf("\n=== 判读 ===\n");
    printf("裸机: 步骤2 与步骤3 都应 PASS\n");
    printf("VM  : 步骤2 PASS，步骤3 **FAIL 且无错误码** → 印证 S14 的不对称\n");
    printf("若 VM 里步骤3 也 PASS：buffer 可能太小未触发迁移，加大 MiB 再试\n");

    free(host);
    CK(cudaFree(m));
    CK(cudaFree(bad));
    return (wrong == 0) ? 0 : 1;
}