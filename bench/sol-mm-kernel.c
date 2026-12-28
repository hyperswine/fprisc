// Times sol_ml_mm against the plain loop it replaced and compares the bits.
// gcc -O2 -Icompiler/cbits bench/sol-mm-kernel.c -lEGL -lGLESv2 -lm -lpthread
// SOL_ML_BACKEND=cpu ./a.out [repeats]; SOL_ML_THREADS and SOL_ML_KERNEL apply.
#include "solml.c"
#include <stdio.h>
#include <time.h>
static void old_mm(int m,int k,int n,const float *a,const float *b,float *out){
    memset(out,0,(size_t)m*n*sizeof(float));
    for(int i=0;i<m;i++) for(int p=0;p<k;p++){ float x=a[(size_t)i*k+p];
        for(int j=0;j<n;j++) out[(size_t)i*n+j]+=x*b[(size_t)p*n+j]; } }
static double now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*1e3+t.tv_nsec/1e6; }
static unsigned rs=12345; static float rnd(void){ rs=rs*1664525u+1013904223u; return (float)(rs>>8)/8388608.0f-1.0f; }
int main(int argc,char **argv){
    int shapes[][3]={{1,1,1},{3,5,7},{37,131,411},{64,9,1030},{256,128,256},{256,256,512},{256,512,128},{256,512,1024},{256,1024,256},{512,256,1024},{1024,256,256},{129,1027,515}};
    int reps=argc>1?atoi(argv[1]):5;
    for(unsigned s=0;s<sizeof shapes/sizeof*shapes;s++){
        int m=shapes[s][0],k=shapes[s][1],n=shapes[s][2];
        float *a=malloc(4ull*m*k),*b=malloc(4ull*k*n),*o1=malloc(4ull*m*n),*o2=malloc(4ull*m*n);
        for(size_t i=0;i<(size_t)m*k;i++) a[i]=rnd();
        for(size_t i=0;i<(size_t)k*n;i++) b[i]=rnd();
        double t1=1e99,t2=1e99;
        for(int r=0;r<reps;r++){ double t=now(); old_mm(m,k,n,a,b,o1); t=now()-t; if(t<t1)t1=t;
                                 t=now(); sol_ml_mm(m,k,n,a,b,o2); t=now()-t; if(t<t2)t2=t; }
        printf("%4dx%4dx%4d old %8.3f ms new %8.3f ms  %5.1fx  %s\n",m,k,n,t1,t2,t1/t2,memcmp(o1,o2,4ull*m*n)?"BITS DIFFER":"identical");
        free(a);free(b);free(o1);free(o2);
    }
}
