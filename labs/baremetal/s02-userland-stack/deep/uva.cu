#include <cstdio>
#include <cuda_runtime.h>
__global__ void fill(float* p,int n){int i=blockIdx.x*blockDim.x+threadIdx.x; if(i<n) p[i]=i*1.0f;}
int main(){
  const int N=1024; float*d=0; float h[N];
  cudaMalloc(&d,N*sizeof(float));
  cudaPointerAttributes a{}; cudaPointerGetAttributes(&a,d);
  printf("device 指针 = %p\n",(void*)d);
  printf("cudaPointerGetAttributes: memoryType=%d (1=host 2=device)  device=%d\n",(int)a.type,a.device);
  fill<<<(N+255)/256,256>>>(d,N);
  cudaError_t e=cudaDeviceSynchronize();
  printf("GPU kernel 写该指针: %s\n",cudaGetErrorString(e));
  e=cudaMemcpy(h,d,N*sizeof(float),cudaMemcpyDeviceToHost);
  printf("cudaMemcpy D2H: %s\n",cudaGetErrorString(e));
  printf("读回: h[0]=%.1f h[1]=%.1f h[1023]=%.1f  %s\n",h[0],h[1],h[1023],
         (h[0]==0&&h[1]==1&&h[1023]==1023)?"PASS":"FAIL");
  return 0;
}
