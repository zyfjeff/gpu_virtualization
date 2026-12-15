#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>
static void q(const char* tag,void* p){
  cudaPointerAttributes a{};
  cudaError_t e=cudaPointerGetAttributes(&a,p);
  if(e!=cudaSuccess) printf("%-34s %p -> 错误: %s\n",tag,p,cudaGetErrorString(e));
  else printf("%-34s %p -> type=%d (0=未登记 1=host 2=device) dev=%d\n",tag,p,(int)a.type,a.device);
}
static void mapsaround(void* p){
  FILE*f=fopen("/proc/self/maps","r");char l[512];unsigned long a=(unsigned long)p;
  while(fgets(l,sizeof l,f)){unsigned long lo,hi;
    if(sscanf(l,"%lx-%lx",&lo,&hi)==2&&a>=lo&&a<hi){printf("    VMA: %s",l);break;}}
  fclose(f);
}
int main(){
  void* plain=malloc(1<<20);
  q("普通 malloc（CUDA 从未登记）",plain);
  void* d=0; cudaMalloc(&d,1<<20);
  q("cudaMalloc 后",d);
  printf("  该指针所在 VMA:\n"); mapsaround(d);
  void* inside=(void*)((unsigned long)d-(1<<20));
  q("保留区内但未分配的地址",inside);
  printf("  该地址所在 VMA:\n"); mapsaround(inside);
  cudaFree(d);
  printf("  cudaFree 之后，原指针所在 VMA:\n"); mapsaround(d);
  q("cudaFree 之后（VMA 可能还在）",d);
  return 0;
}
