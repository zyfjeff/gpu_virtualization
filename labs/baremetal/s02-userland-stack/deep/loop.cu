#include <cstdio>
#include <cuda_runtime.h>
int main(){void*d=0;cudaMalloc(&d,1<<20);
  volatile int sink=0;
  for(int i=0;i<200000;i++){cudaPointerAttributes a{};
    cudaPointerGetAttributes(&a,d); sink+=(int)a.type;}
  printf("20万次查询完成 sink=%d\n",sink);return 0;}
