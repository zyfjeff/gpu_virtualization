#include <cstdio>
#include <cstring>
#include <unistd.h>
#include <sys/wait.h>
#include <cuda_runtime.h>
static void mapsline(void* p){
  FILE* f=fopen("/proc/self/maps","r"); char l[512]; unsigned long a=(unsigned long)p;
  while(fgets(l,sizeof l,f)){unsigned long lo,hi;
    if(sscanf(l,"%lx-%lx",&lo,&hi)==2 && a>=lo && a<hi){printf("  VMA: %s",l);break;}}
  fclose(f);
}
static void child_read(const char* tag,void* p){
  pid_t pid=fork();
  if(pid==0){volatile float v=*(volatile float*)p;(void)v;_exit(0);}
  int st=0;waitpid(pid,&st,0);
  printf("  子进程读: %s\n", WIFEXITED(st)?"成功":"被信号杀死");
}
int main(){
  const size_t N=1<<20; void *d=0,*h=0,*m=0;
  cudaMalloc(&d,N); cudaMallocHost(&h,N); cudaMallocManaged(&m,N);
  memset(h,0,N); memset(m,0,N);
  printf("cudaMalloc       %p\n",d); mapsline(d); child_read("d",d);
  printf("cudaMallocHost   %p\n",h); mapsline(h);
  printf("  父进程直接读: "); fflush(stdout);
  { volatile float v=*(volatile float*)h; printf("成功 v=%f\n",(double)v); }
  printf("cudaMallocManaged %p\n",m); mapsline(m);
  printf("  父进程直接读: "); fflush(stdout);
  { volatile float v=*(volatile float*)m; printf("成功 v=%f\n",(double)v); }
  printf("  父进程写后再读: "); fflush(stdout);
  { *(volatile float*)m=3.5f; volatile float v=*(volatile float*)m; printf("v=%f\n",(double)v); }
  child_read("m",m);
  return 0;
}
