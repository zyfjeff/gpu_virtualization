#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>
int main(int argc,char**argv){
  int n=atoi(argv[1]); void* p[4096];
  for(int i=0;i<n;i++) cudaMalloc(&p[i],1<<20);
  printf("allocated %d x 1MiB, 首指针=%p 末指针=%p\n",n,p[0],p[n-1]);
  for(int i=0;i<n;i++) cudaFree(p[i]);
  return 0;}
