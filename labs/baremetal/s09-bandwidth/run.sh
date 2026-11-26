#!/usr/bin/env bash
# S9 实验（Tier 1）：量化"拷贝 vs 共享"的带宽差
#
# 目的：把 S1 的带宽论证（4K@60fps ≈ 2 GB/s）落到实测数字上。
#   ① CPU memcpy 带宽（系统内存 → 系统内存）
#   ② cudaMemcpy H2D / D2H 带宽（ pageable ）
#   ③ cudaMemcpy H2D / D2H 带宽（ pinned，cudaMallocHost ）
#   ④ 对照帧需求
#
# 判读：若跨界拷贝要走的带宽低于帧需求，则"必须共享物理页"得证。
# 注意：本实验测的是**裸机**拷贝带宽，作为 VM 跨界拷贝的**上界参照**
#       （VM 跨界还要加 VM exit / 序列化成本，只会更慢）。
set -euo pipefail

CUDA_BIN=${CUDA_BIN:-/usr/local/cuda/bin}
export PATH="$CUDA_BIN:$PATH"
WORK=${WORK:-$(mktemp -d)}
MIB=${MIB:-256}

command -v nvcc >/dev/null || { echo "FAIL: nvcc 不在 PATH"; exit 1; }

cat > "$WORK/bw.cu" <<'CU'
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cuda_runtime.h>
#define CK(x) do{cudaError_t e=(x);if(e!=cudaSuccess){fprintf(stderr,"err %s\n",cudaGetErrorString(e));exit(1);}}while(0)

static double timeit(void (*fn)(void*), void *arg, int iters) {
    cudaEvent_t a, b;
    CK(cudaEventCreate(&a)); CK(cudaEventCreate(&b));
    fn(arg); CK(cudaDeviceSynchronize());          // warmup
    CK(cudaEventRecord(a));
    for (int i = 0; i < iters; i++) fn(arg);
    CK(cudaEventRecord(b)); CK(cudaEventSynchronize(b));
    float ms = 0; CK(cudaEventElapsedTime(&ms, a, b));
    cudaEventDestroy(a); cudaEventDestroy(b);
    return ms / 1000.0 / iters;
}

struct Ctx { void *dst; const void *src; size_t n; };
static void h2d(void *p){ Ctx*c=(Ctx*)p; CK(cudaMemcpy(c->dst,c->src,c->n,cudaMemcpyHostToDevice)); }
static void d2h(void *p){ Ctx*c=(Ctx*)p; CK(cudaMemcpy(c->dst,c->src,c->n,cudaMemcpyDeviceToHost)); }

int main(int argc, char **argv) {
    size_t mib = (argc>1)?strtoul(argv[1],nullptr,10):256;
    size_t n = mib*1024*1024;
    int iters = 20;

    void *pageable = malloc(n), *pinned = nullptr, *dev = nullptr;
    memset(pageable, 1, n);
    CK(cudaMallocHost(&pinned, n)); memset(pinned, 1, n);
    CK(cudaMalloc(&dev, n));

    Ctx c; c.n = n;
    printf("buffer = %zu MiB, iters = %d\n\n", mib, iters);

    c.dst = dev; c.src = pageable;
    double t = timeit(h2d, &c, iters);
    printf("H2D pageable : %7.3f ms  → %6.2f GB/s\n", t*1000, n/t/1e9);
    c.src = pinned;
    t = timeit(h2d, &c, iters);
    printf("H2D pinned   : %7.3f ms  → %6.2f GB/s\n", t*1000, n/t/1e9);

    c.dst = pageable; c.src = dev;
    t = timeit(d2h, &c, iters);
    printf("D2H pageable : %7.3f ms  → %6.2f GB/s\n", t*1000, n/t/1e9);
    c.dst = pinned;
    t = timeit(d2h, &c, iters);
    printf("D2H pinned   : %7.3f ms  → %6.2f GB/s\n", t*1000, n/t/1e9);

    /* CPU memcpy 参照 */
    void *dst = malloc(n);
    cudaEvent_t a,b; CK(cudaEventCreate(&a)); CK(cudaEventCreate(&b));
    CK(cudaEventRecord(a));
    for (int i=0;i<iters;i++) memcpy(dst, pageable, n);
    CK(cudaEventRecord(b)); CK(cudaEventSynchronize(b));
    float ms=0; CK(cudaEventElapsedTime(&ms,a,b));
    t = ms/1000.0/iters;
    printf("CPU memcpy   : %7.3f ms  → %6.2f GB/s\n", t*1000, n/t/1e9);

    printf("\n=== 对照帧需求 ===\n");
    double frame = 3840.0*2160*4;
    printf("4K RGBA 一帧 = %.1f MB；60 fps → %.2f GB/s\n", frame/1e6, frame*60/1e9);
    printf("判读: 跨界拷贝带宽若低于此值，则必须共享物理页（S9）\n");
    printf("注意: 这是**裸机**上界；VM 跨界还要加 VM exit/序列化，只会更慢\n");

    free(pageable); free(dst); CK(cudaFreeHost(pinned)); CK(cudaFree(dev));
    return 0;
}
CU

echo "=== 编译并运行 ==="
nvcc -O2 -o "$WORK/bw" "$WORK/bw.cu"
"$WORK/bw" "$MIB"

echo
echo "WORK=$WORK"