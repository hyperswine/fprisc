// Packed tensors use native-endian float32 and bfloat16. The caller checks
// lengths and dimension products, and provides distinct, aligned output.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#ifdef __APPLE__
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>
extern int sol_ml_mps(int,int,int,const float*,const float*,float*);
#endif

#ifdef __APPLE__
static int setting(const char *name, const char *value) {
    const char *s = getenv(name);
    return s && !strcmp(s,value);
}

#endif

int sol_ml_mm(int m,int k,int n,const float *a,const float *b,float *out) {
    const size_t count=(size_t)m*n;
    if (!count) return 0;
    if (!k) { memset(out,0,count*sizeof(float)); return 0; }
    int gpu=0;
#ifdef __APPLE__
    // Limit offload for skinny products where copying dominates.
    // Harmonic mean estimates arithmetic per byte of input and output.
    int large=3.0/(1.0/m+1.0/k+1.0/n) >= 2559.99;
    if (!setting("SOL_GPU","0") && !setting("SOL_METAL","0") &&
        !setting("SOL_ML_BACKEND","cpu") && (large || setting("SOL_ML_BACKEND","metal")))
        gpu=sol_ml_mps(m,k,n,a,b,out);
    if (!gpu)
        cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasNoTrans,m,n,k,1,a,k,b,n,0,out,n);
#else
    memset(out,0,count*sizeof(float));
    for(int i=0;i<m;i++) for(int p=0;p<k;p++){
        float x=a[(size_t)i*k+p];
        for(int j=0;j<n;j++) out[(size_t)i*n+j]+=x*b[(size_t)p*n+j];
    }
#endif
    return gpu;
}

void sol_ml_fill(size_t n,float value,float *out) {
    for(size_t i=0;i<n;i++) out[i]=value;
}
void sol_ml_bias(size_t m,size_t n,const float *x,const float *bias,float *out) {
    for(size_t i=0;i<m;i++)
        for(size_t j=0;j<n;j++) out[i*n+j]=x[i*n+j]+bias[j];
}

// Accumulate in double. A single float accumulator stops absorbing small
// terms once the total grows: ten million 0.1f summed to about 1087937.
// Apple keeps vDSP for speed but only over short chunks, so each float
// partial stays small before it joins the double total.
float sol_ml_sum(const float *x,size_t n) {
    double s=0;
#ifdef __APPLE__
    enum { chunk=256 };
    for(size_t i=0;i<n;i+=chunk) {
        float part=0;
        size_t len=n-i<chunk?n-i:chunk;
        vDSP_sve(x+i,1,&part,len);
        s+=part;
    }
#else
    for(size_t i=0;i<n;i++) s+=x[i];
#endif
    return (float)s;
}

// Quantize once, round to nearest with ties to even. Preserve sign, signed
// zero and infinities, and keep NaNs quiet even for a low-only payload.
uint16_t sol_ml_bfloat(float x) {
    uint32_t u;
    memcpy(&u,&x,4);
    if ((u & 0x7fffffffU)>0x7f800000U) return (uint16_t)((u>>16)|64);
    return (uint16_t)((u+0x7fffU+((u>>16)&1U))>>16);
}
float sol_ml_widen(uint16_t x) {
    uint32_t u=(uint32_t)x<<16;
    float y;
    memcpy(&y,&u,4);
    return y;
}
void sol_ml_pack(size_t n,const float *a,uint16_t *out) {
    for(size_t i=0;i<n;i++) out[i]=sol_ml_bfloat(a[i]);
}
void sol_ml_unpack(size_t n,const uint16_t *a,float *out) {
    for(size_t i=0;i<n;i++) out[i]=sol_ml_widen(a[i]);
}
void sol_ml_unary(int op,size_t n,const float *x,float alpha,float *out) {
    for(size_t i=0;i<n;i++) {
        float v=x[i];
        switch(op) {
        case 0: out[i]=v*alpha; break;
        case 1: out[i]=v<0?0:v; break;
        case 2: out[i]=sqrtf(v); break;
        case 3: out[i]=v+alpha; break;
        case 4: out[i]=1.0f/(1.0f+expf(-v)); break;
        case 5: out[i]=tanhf(v); break;
        }
    }
}
void sol_ml_binary(int op,size_t n,const float *x,const float *y,float *out) {
    for(size_t i=0;i<n;i++) {
        switch(op) {
        case 0: out[i]=x[i]+y[i]; break;
        case 1: out[i]=x[i]-y[i]; break;
        case 2: out[i]=x[i]*y[i]; break;
        case 3: out[i]=x[i]/y[i]; break;
        case 4: out[i]=x[i]>0?y[i]:0; break;
        }
    }
}
// Rows are examples. Log-softmax stays in the shifted domain even when
// adding the normalizer back to the maximum would lose small differences.
void sol_ml_rows(int op,size_t rows,size_t cols,const float *x,float *out) {
    for(size_t i=0;i<rows;i++) {
        const float *a=x+i*cols;
        if(op==0) {out[i]=sol_ml_sum(a,cols); continue;}
        if(op==1) {
            for(size_t j=0;j<cols;j++) out[j*rows+i]=a[j];
            continue;
        }
        float *b=out+i*cols;
        float peak=a[0];
        for(size_t j=1;j<cols;j++) if(a[j]>peak) peak=a[j];
        for(size_t j=0;j<cols;j++) b[j]=expf(a[j]-peak);
        float sum=sol_ml_sum(b,cols);
        if(op==2) for(size_t j=0;j<cols;j++) b[j]/=sum;
        else {
            float z=logf(sum);
            for(size_t j=0;j<cols;j++) b[j]=(a[j]-peak)-z;
        }
    }
}
