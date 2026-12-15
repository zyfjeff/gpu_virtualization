#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unistd.h>
#include <sys/wait.h>
#include <cuda_runtime.h>

static bool in_maps(void* p){
  FILE* f=fopen("/proc/self/maps","r"); char line[512]; bool hit=false;
  unsigned long a=(unsigned long)p;
  while(fgets(line,sizeof line,f)){
    unsigned long lo,hi; if(sscanf(line,"%lx-%lx",&lo,&hi)==2 && a>=lo && a<hi){hit=true;break;}
  }
  fclose(f); return hit;
}
// 在子进程里试解引用，父进程收信号
static void try_read(const char* tag, void* p){
  pid_t pid=fork();
  if(pid==0){ volatile float v = *(volatile float*)p; (void)v; _exit(0); }
  int st=0; waitpid(pid,&st,0);
  if(WIFEXITED(st)) printf("  CPU 解引用: 成功 (读到值)\n");
  else if(WIFSIGNALED(st)) printf("  CPU 解引用: 被信号 %d 杀死 (%s)\n", WTERMSIG(st), strsignal(WTERMSIG(st)));
}
int main(){
  const size_t N=1<<20;
  void *d=0,*h=0,*m=0;
  cudaMalloc(&d,N);
  cudaMallocHost(&h,N);
  cudaMallocManaged(&m,N);
  memset(h,0,N); memset(m,0,N);
  struct { const char* name; void* p; } cases[]={
    {"cudaMalloc      (device)",d},
    {"cudaMallocHost  (pinned host)",h},
    {"cudaMallocManaged",m},
  };
  for(auto c:cases){
    printf("%s\n  指针 = %p\n  在 /proc/self/maps 里? %s\n",
           c.name, c.p, in_maps(c.p)?"是":"否");
    try_read(c.name,c.p);
    printf("\n");
  }
  return 0;
}
