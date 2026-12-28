// Times each packed call of one reference training step, best of 7.
// gcc -O3 -Icompiler/cbits bench/sol-train-step.c -lEGL -lGLESv2 -lm -lpthread
// SOL_ML_BACKEND=cpu ./a.out [input width, default 512] [1 ReLU | 2 tanh]
// The two indented rows repeat the row above them with a copied transpose.
#include "solml.c"
#include <stdio.h>
#include <time.h>
static double now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*1e3+t.tv_nsec/1e6; }
static unsigned rs=12345; static float rnd(void){ rs=rs*1664525u+1013904223u; return (float)(rs>>8)/8388608.0f-1.0f; }
static float *mk(size_t n,float sc){ float *p=malloc(4*n); for(size_t i=0;i<n;i++) p[i]=rnd()*sc; return p; }
#define T(name,call) { double best=1e9; for(int r=0;r<reps;r++){ double t=now(); call; t=now()-t; if(t<best)best=t; } printf("%-34s %7.3f ms\n",name,best); total+=best; }
int main(int argc,char**argv){
    int m=256,k=argc>1?atoi(argv[1]):512,h=2*k,n=k/2,op=argc>2?atoi(argv[2]):1,reps=7; double total=0;
    float *x=mk((size_t)m*k,1),*y=mk((size_t)m*n,1),*fw=mk((size_t)k*h,.05f),*fb=mk(h,0),*lw=mk((size_t)h*n,.04f),*lb=mk(n,0);
    float *a=mk((size_t)m*h,0),*o=mk((size_t)m*n,0),*d=mk((size_t)m*n,0),*d2=mk((size_t)m*n,0),*back=mk((size_t)m*h,0),*dz=mk((size_t)m*h,0);
    float *g1=mk((size_t)k*h,0),*g2=mk((size_t)h*n,0),*mo=mk((size_t)k*h,0.01f),*vo=mk((size_t)k*h,0.01f); for(size_t i=0;i<(size_t)k*h;i++) vo[i]=fabsf(vo[i]);
    float *out3=mk(3*(size_t)k*h,0),*cs=mk(h,0),*tmp=mk((size_t)k*h,0);
    T("dense hidden (mm+act)", sol_ml_dense(m,k,h,0,op,x,fw,fb,NULL,NULL,a));
    T("dense output", sol_ml_dense(m,h,n,0,0,a,lw,lb,NULL,NULL,o));
    T("sub", sol_ml_binary(1,(size_t)m*n,o,y,d2));
    T("scale", sol_ml_unary(0,(size_t)m*n,d2,0.001f,d));
    T("d * lw^T (mmt 2)", sol_ml_mmt(2,m,n,h,d,lw,back));
    T("relu backward", sol_ml_binary(4,(size_t)m*h,a,back,dz));
    T("x^T * dz (mmt 1)", sol_ml_mmt(1,k,m,h,x,dz,g1));
    T("  same, copied transpose + mm", (sol_ml_rows(1,m,k,x,tmp),sol_ml_mm(k,m,h,tmp,dz,g1)));
    T("adam hidden weights", sol_ml_adam((size_t)k*h,0.002f,10,1000,fw,g1,mo,vo,out3));
    T("column sums dz", sol_ml_rows(4,m,h,dz,cs));
    T("a^T * d (mmt 1)", sol_ml_mmt(1,h,m,n,a,d,g2));
    T("  same, copied transpose + mm", (sol_ml_rows(1,m,h,a,tmp),sol_ml_mm(h,m,n,tmp,d,g2)));
    T("adam output weights", sol_ml_adam((size_t)h*n,0.002f,10,1000,lw,g2,mo,vo,out3));
    T("column sums d", sol_ml_rows(4,m,n,d,cs));
    printf("sum of all rows %.3f ms\n",total);
}
