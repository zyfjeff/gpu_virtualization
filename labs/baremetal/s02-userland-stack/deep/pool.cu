#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <cuda_runtime.h>
static double now(){timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec*1e-9;}
int main(int argc,char**argv){
  int mode=atoi(argv[1]), N=atoi(argv[2]); const size_t SZ=1<<20;
  cudaStream_t s; cudaStreamCreate(&s);
  void* warm; cudaMalloc(&warm,SZ); cudaFree(warm);   // 先初始化，排除启动开销
  double t0=now();
  if(mode==0){ for(int i=0;i<N;i++){void*p;cudaMalloc(&p,SZ);cudaFree(p);} }
  else { for(int i=0;i<N;i++){void*p;cudaMallocAsync(&p,SZ,s);cudaFreeAsync(p,s);} cudaStreamSynchronize(s); }
  double t1=now();
  printf("%s N=%d  总 %.3f s  每次 %.1f us\n", mode?"cudaMallocAsync":"cudaMalloc     ",N,t1-t0,(t1-t0)*1e6/N);
  return 0;}
