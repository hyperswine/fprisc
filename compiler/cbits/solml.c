// Packed tensors use native-endian float32 and bfloat16. The caller checks
// lengths and dimension products, and provides distinct, aligned output.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#ifdef __APPLE__
#define ACCELERATE_NEW_LAPACK
#include <Accelerate/Accelerate.h>
extern int sol_ml_mps(int,int,int,const float*,const float*,float*);
#else
#include <pthread.h>
#include <unistd.h>
#ifdef __linux__
#include <sched.h>
#endif
#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <immintrin.h>
#define SOL_ML_AVX2 1
#endif
#endif

static int setting(const char *name, const char *value) {
    const char *s = getenv(name);
    return s && !strcmp(s,value);
}

// Opt-in Linux GLES 3.1 backend. GLVND dispatches the existing -lGL entry
// points to the ES context. Keep the FP64 vector backend independent.
#if defined(__linux__) && defined(__has_include)
#if __has_include(<GLES3/gl31.h>)
#define SOL_ML_ES31
#include <EGL/egl.h>
#include <GLES3/gl31.h>
#include <pthread.h>
#include <stdio.h>

static pthread_mutex_t es_lock=PTHREAD_MUTEX_INITIALIZER;
static EGLDisplay es_d;
static EGLContext es_ctx;
static GLuint es_prog;
static GLint es_dims, es_groups;
static GLint64 es_limit;
static int es_ready;

// Five read-only slots (input and two weight/bias pairs), one hidden
// tensor, one readback. Only immutable content matches are reusable.
// Host shadows are bounded and never borrow pointers from the VM.
enum { INPUT, W1, B1, W2, B2, HIDDEN, RESULT, SLOTS };
static GLuint es_buf[SLOTS];
static size_t sizes[SLOTS];
static void *shadow[HIDDEN];
static GLint es_op;

static GLuint compile_compute(const char *src) {
    GLuint sh=glCreateShader(GL_COMPUTE_SHADER);
    glShaderSource(sh,1,&src,NULL);
    glCompileShader(sh);
    GLint ok=0;
    char log[2048]={0};
    glGetShaderiv(sh,GL_COMPILE_STATUS,&ok);
    if (!ok) {
        glGetShaderInfoLog(sh,sizeof log,NULL,log);
        fprintf(stderr,"[sol-gles] compile: %s\n",log);
        glDeleteShader(sh);
        return 0;
    }
    GLuint program=glCreateProgram();
    glAttachShader(program,sh);
    glLinkProgram(program);
    glDeleteShader(sh);
    glGetProgramiv(program,GL_LINK_STATUS,&ok);
    if (!ok) {
        glGetProgramInfoLog(program,sizeof log,NULL,log);
        fprintf(stderr,"[sol-gles] link: %s\n",log);
        glDeleteProgram(program);
        return 0;
    }
    return program;
}

static int es_init(void) {
    EGLConfig cfg;
    EGLint count;
    EGLint attrs[]={EGL_RENDERABLE_TYPE,EGL_OPENGL_ES3_BIT,
                    EGL_SURFACE_TYPE,EGL_PBUFFER_BIT,EGL_NONE};
    EGLint ver[]={EGL_CONTEXT_MAJOR_VERSION,3,EGL_CONTEXT_MINOR_VERSION,1,EGL_NONE};
    es_d=eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (!eglInitialize(es_d,NULL,NULL) ||
        !eglChooseConfig(es_d,attrs,&cfg,1,&count) || !count) return 0;
    es_ctx=eglCreateContext(es_d,cfg,EGL_NO_CONTEXT,ver);
    if (!es_ctx || !eglMakeCurrent(es_d,EGL_NO_SURFACE,EGL_NO_SURFACE,es_ctx)) return 0;
    const char *renderer=(const char *)glGetString(GL_RENDERER);
    if (!renderer) return 0;
    if (setting("SOL_ML_TRACE","1") || setting("SOL_ML_BACKEND","gles"))
        fprintf(stderr,"[sol-gles] %s | %s\n",renderer,glGetString(GL_VERSION));
    if (strstr(renderer,"llvmpipe") || strstr(renderer,"softpipe") ||
        strstr(renderer,"Software") || strstr(renderer,"Basic Render")) return 0;
    glGetIntegeri_v(GL_MAX_COMPUTE_WORK_GROUP_COUNT,0,&es_groups);
    glGetInteger64v(GL_MAX_SHADER_STORAGE_BLOCK_SIZE,&es_limit);
    const char *src=
        "#version 310 es\n"
        "layout(local_size_x=64) in;\n"
        "layout(std430,binding=0) readonly buffer A { highp float a[]; };\n"
        "layout(std430,binding=1) readonly buffer B { highp float b[]; };\n"
        "layout(std430,binding=2) writeonly buffer C { highp float c[]; };\n"
        "layout(std430,binding=3) readonly buffer D { highp float bias[]; };\n"
        "uniform highp int op;\n"
        "uniform highp uvec3 dims;\n"
        "void main(){ uint t=gl_GlobalInvocationID.x,k=dims.y,n=dims.z;\n"
        " if(t>=dims.x*n) return;\n"
        " uint base=(t/n)*k,col=t%n; highp float v=0.0;\n"
        " for(uint p=0u;p<k;++p) v+=a[base+p]*b[p*n+col];\n"
        " if(op>=0) v+=bias[col];\n"
        " if(op==1 && v<0.0) v=0.0; else if(op==2) v=tanh(v);\n"
        " c[t]=v; }\n";
    es_prog=compile_compute(src);
    if (!es_prog) return 0;
    glUseProgram(es_prog);
    es_dims=glGetUniformLocation(es_prog,"dims");
    es_op=glGetUniformLocation(es_prog,"op");
    glGenBuffers(SLOTS,es_buf);
    return es_op>=0 && es_dims>=0 && glGetError()==GL_NO_ERROR;
}

static int upload(int slot,const void *data,size_t bytes,int *copies) {
    if (bytes>(size_t)es_limit || bytes/4>UINT32_MAX) return 0;
    if (sizes[slot]==bytes && shadow[slot] && !memcmp(shadow[slot],data,bytes))
        return 1;
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,es_buf[slot]);
    glBufferData(GL_SHADER_STORAGE_BUFFER,bytes,data,GL_STATIC_DRAW);
    free(shadow[slot]);
    shadow[slot]=NULL;
    sizes[slot]=0;
    if (glGetError()!=GL_NO_ERROR) return 0;
    if (bytes<=8*1024*1024) {
        shadow[slot]=malloc(bytes);
        if (shadow[slot]) memcpy(shadow[slot],data,bytes);
    }
    sizes[slot]=bytes;
    ++*copies;
    return 1;
}

static int dispatch(int m,int k,int n,int x,int w,int b,int dst,int op) {
    size_t count=(size_t)m*n, groups=(count+63)/64;
    if (groups>(size_t)es_groups || count>UINT32_MAX || count>(size_t)es_limit/4)
        return 0;
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,es_buf[dst]);
    if (sizes[dst]!=count*4) {
        glBufferData(GL_SHADER_STORAGE_BUFFER,count*4,NULL,
                     dst==HIDDEN ? GL_DYNAMIC_COPY : GL_STREAM_READ);
        if (glGetError()!=GL_NO_ERROR) return 0;
        sizes[dst]=count*4;
    }
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,es_buf[x]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,1,es_buf[w]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,2,es_buf[dst]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER,3,es_buf[b]);
    glUniform3ui(es_dims,m,k,n);
    glUniform1i(es_op,op);
    glDispatchCompute(groups,1,1);
    glMemoryBarrier(dst==HIDDEN ? GL_SHADER_STORAGE_BARRIER_BIT : GL_BUFFER_UPDATE_BARRIER_BIT);
    return glGetError()==GL_NO_ERROR;
}

// op -1: product only, 0: bias, 1: bias + ReLU, 2: bias + tanh.
// A nonzero n requests a second dense layer with linear output.
static int es_run(int m,int k,int h,int n,int op,const float *x,const float *w,
                  const float *b,const float *v,const float *c,float *out) {
    pthread_mutex_lock(&es_lock);
    EGLenum api=eglQueryAPI();
    EGLDisplay d=eglGetCurrentDisplay();
    EGLContext ctx=eglGetCurrentContext();
    EGLSurface draw=eglGetCurrentSurface(EGL_DRAW),read=eglGetCurrentSurface(EGL_READ);
    int rc=-1, copies=0;
    if (!eglBindAPI(EGL_OPENGL_ES_API)) goto done;
    if (!es_ready) es_ready=es_init()?1:-1;
    if (es_ready<0 || !eglMakeCurrent(es_d,EGL_NO_SURFACE,EGL_NO_SURFACE,es_ctx)) goto done;
    if (!upload(INPUT,x,4ull*m*k,&copies) || !upload(W1,w,4ull*k*h,&copies) ||
        (b && !upload(B1,b,4ull*h,&copies))) goto done;
    if (n && (!upload(W2,v,4ull*h*n,&copies) || !upload(B2,c,4ull*n,&copies))) goto done;
    if (!dispatch(m,k,h,INPUT,W1,b?B1:W1,n?HIDDEN:RESULT,op)) goto done;
    if (n && !dispatch(m,h,n,HIDDEN,W2,B2,RESULT,0)) goto done;
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,es_buf[RESULT]);
    void *p=glMapBufferRange(GL_SHADER_STORAGE_BUFFER,0,sizes[RESULT],GL_MAP_READ_BIT);
    if (!p) goto done;
    memcpy(out,p,sizes[RESULT]);
    if (glUnmapBuffer(GL_SHADER_STORAGE_BUFFER) && glGetError()==GL_NO_ERROR) rc=2;
    if (setting("SOL_ML_TRACE","1"))
        fprintf(stderr,"[sol-gles] uploads=%d dispatches=%d readbacks=1\n",copies,n?2:1);
done:
    if (es_ctx && eglGetCurrentContext()==es_ctx)
        eglMakeCurrent(es_d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    if (!eglBindAPI(api) || (ctx && !eglMakeCurrent(d,draw,read,ctx))) rc=-1;
    if (rc<0) {
        for (int i=0;i<SLOTS;i++) sizes[i]=0;
    }
    pthread_mutex_unlock(&es_lock);
    return rc;
}
#endif
#endif

// Full-batch training uses four SSBOs, the ES 3.1 minimum. Never mutate
// inference cache slots. Only the parameter prefix crosses back to Sol.
#ifdef SOL_ML_ES31
static GLuint train_program;
static const char *train_src =
    "#version 310 es\n"
    "precision highp float;\n"
    "precision highp int;\n"
    "layout(local_size_x=64) in;\n"
    "layout(std430,binding=0) readonly buffer Samples { float x[]; };\n"
    "layout(std430,binding=1) readonly buffer Targets { float y[]; };\n"
    "// W,b,V,c followed by their first and second moments, then beta powers.\n"
    "layout(std430,binding=2) buffer Model { float p[]; };\n"
    "// Hidden activations, output derivatives and hidden derivatives.\n"
    "layout(std430,binding=3) buffer Work { float tmp[]; };\n"
    "uniform uvec4 shape;\n"
    "uniform int stage, activation, firstStep;\n"
    "uniform float rate;\n"
    "\n"
    "void main() {\n"
    "    uint i=gl_GlobalInvocationID.x;\n"
    "    uint m=shape.x, k=shape.y, h=shape.z, n=shape.w;\n"
    "    uint v=(k+1u)*h, sizeP=v+(h+1u)*n;\n"
    "    uint d=m*h, g=d+m*n, powers=3u*sizeP;\n"
    "    float sum=0.0;\n"
    "    if (stage==0) {\n"
    "        if (i>=m*h) return;\n"
    "        uint row=i/h, col=i%h;\n"
    "        for (uint j=0u;j<k;j++) sum+=x[row*k+j]*p[j*h+col];\n"
    "        sum+=p[k*h+col];\n"
    "        tmp[i]=activation==1 ? max(0.0,sum) : tanh(sum);\n"
    "    } else if (stage==1) {\n"
    "        if (i>=m*n) return;\n"
    "        uint row=i/n, col=i%n;\n"
    "        for (uint j=0u;j<h;j++) sum+=tmp[row*h+j]*p[v+j*n+col];\n"
    "        tmp[d+i]=(sum+p[v+h*n+col]-y[i])*(2.0/float(m*n));\n"
    "    } else if (stage==2) {\n"
    "        if (i>=m*h) return;\n"
    "        uint row=i/h, col=i%h;\n"
    "        // Use the old output weights before any thread updates a parameter.\n"
    "        for (uint j=0u;j<n;j++) sum+=tmp[d+row*n+j]*p[v+col*n+j];\n"
    "        float a=tmp[i];\n"
    "        tmp[g+i]=activation==1 ? (a>0.0 ? sum : 0.0) : sum*(1.0-a*a);\n"
    "        if (i==0u) {\n"
    "            p[powers]=firstStep!=0 ? 0.9 : p[powers]*0.9;\n"
    "            p[powers+1u]=firstStep!=0 ? 0.999 : p[powers+1u]*0.999;\n"
    "        }\n"
    "    } else {\n"
    "        if (i>=sizeP) return;\n"
    "        // One invocation owns one parameter. The last row of each weight\n"
    "        // matrix is its bias, equivalent to a constant input of one.\n"
    "        if (i<v) {\n"
    "            uint row=i/h, col=i%h;\n"
    "            for (uint j=0u;j<m;j++)\n"
    "                sum+=(row==k ? 1.0 : x[j*k+row])*tmp[g+j*h+col];\n"
    "        } else {\n"
    "            uint row=(i-v)/n, col=(i-v)%n;\n"
    "            for (uint j=0u;j<m;j++)\n"
    "                sum+=(row==h ? 1.0 : tmp[j*h+row])*tmp[d+j*n+col];\n"
    "        }\n"
    "        float a=firstStep!=0 ? 0.0 : p[sizeP+i];\n"
    "        float b=firstStep!=0 ? 0.0 : p[2u*sizeP+i];\n"
    "        a=0.9*a+0.1*sum;\n"
    "        b=0.999*b+0.001*(sum*sum);\n"
    "        p[sizeP+i]=a;\n"
    "        p[2u*sizeP+i]=b;\n"
    "        float corrected=a*(1.0/(1.0-p[powers]));\n"
    "        float denom=sqrt(b*(1.0/(1.0-p[powers+1u])))+0.00000001;\n"
    "        p[i]-=rate*(corrected/denom);\n"
    "    }\n"
    "}\n";

static int train_device(int m,int k,int h,int n,int op,int steps,float rate,
                        const float *x,const float *y,const float *w,const float *b,
                        const float *v,const float *c,float *out) {
    size_t mh=(size_t)m*h, mn=(size_t)m*n;
    size_t len[]={(size_t)k*h,h,(size_t)h*n,n};
    size_t count=len[0]+len[1]+len[2]+len[3];
    size_t cells[]={(size_t)m*k,mn,3*count+2,2*mh+mn};
    size_t work[]={mh,mn,mh,count};
    const float *src[]={x,y,NULL,NULL}, *params[]={w,b,v,c};
    GLuint buf[4]={0};
    int ok=0;
    for(int i=0;i<4;i++) {
        if (cells[i]>(size_t)es_limit/4 || cells[i]>UINT32_MAX ||
            (work[i]+63)/64>(size_t)es_groups) return 0;
    }
    if (!train_program) train_program=compile_compute(train_src);
    if (!train_program) return 0;
    glUseProgram(train_program);
    glGenBuffers(4,buf);
    for(int i=0;i<4;i++) {
        glBindBuffer(GL_SHADER_STORAGE_BUFFER,buf[i]);
        glBufferData(GL_SHADER_STORAGE_BUFFER,4*cells[i],src[i],i<2?GL_STATIC_DRAW:GL_DYNAMIC_COPY);
        glBindBufferBase(GL_SHADER_STORAGE_BUFFER,i,buf[i]);
    }
    glBindBuffer(GL_SHADER_STORAGE_BUFFER,buf[2]);
    size_t at=0;
    for(int i=0;i<4;i++) {
        glBufferSubData(GL_SHADER_STORAGE_BUFFER,at,4*len[i],params[i]);
        at+=4*len[i];
    }
    GLint phase=glGetUniformLocation(train_program,"stage");
    GLint first=glGetUniformLocation(train_program,"firstStep");
    glUniform4ui(glGetUniformLocation(train_program,"shape"),m,k,h,n);
    glUniform1i(glGetUniformLocation(train_program,"activation"),op);
    glUniform1f(glGetUniformLocation(train_program,"rate"),rate);
    if (glGetError()!=GL_NO_ERROR) goto done;
    for(int step=0;step<steps;step++) {
        glUniform1i(first,step==0);
        for(int i=0;i<4;i++) {
            glUniform1i(phase,i);
            glDispatchCompute((work[i]+63)/64,1,1);
            glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
        }
        if (glGetError()!=GL_NO_ERROR) goto done;
    }
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    void *p=glMapBufferRange(GL_SHADER_STORAGE_BUFFER,0,at,GL_MAP_READ_BIT);
    if (!p) goto done;
    memcpy(out,p,at);
    ok=glUnmapBuffer(GL_SHADER_STORAGE_BUFFER) && glGetError()==GL_NO_ERROR;
    if (ok && setting("SOL_ML_TRACE","1"))
        fprintf(stderr,"[sol-gles] Adam steps=%d dispatches=%lld uploads=6 readbacks=1\n",
                steps,4LL*steps);
done:
    glDeleteBuffers(4,buf);
    glUseProgram(es_prog);
    return ok;
}
#endif

// 0 instructs Sol to use its reference loop. Forced GLES never falls back.
int sol_ml_train(int m,int k,int h,int n,int op,int steps,float rate,
                 const float *x,const float *y,const float *w,const float *b,
                 const float *v,const float *c,float *out) {
    int forced=setting("SOL_ML_BACKEND","gles");
    const char *mode=getenv("SOL_ML_BACKEND");
    if (setting("SOL_GPU","0")) return forced ? -1 : 0;
    if (!forced && mode && *mode && strcmp(mode,"auto")) return 0;
#ifdef SOL_ML_ES31
    if (!forced && (m<64 || k<64 || h<64 || n<64 ||
        (double)m*k*h<1048576 || (double)m*h*n<1048576)) return 0;
    pthread_mutex_lock(&es_lock);
    EGLenum api=eglQueryAPI();
    EGLDisplay d=eglGetCurrentDisplay();
    EGLContext ctx=eglGetCurrentContext();
    EGLSurface draw=eglGetCurrentSurface(EGL_DRAW),read=eglGetCurrentSurface(EGL_READ);
    int ok=0;
    if (eglBindAPI(EGL_OPENGL_ES_API)) {
        if (!es_ready) es_ready=es_init()?1:-1;
        if (es_ready>0 && eglMakeCurrent(es_d,EGL_NO_SURFACE,EGL_NO_SURFACE,es_ctx))
            ok=train_device(m,k,h,n,op,steps,rate,x,y,w,b,v,c,out);
    }
    if (es_ctx && eglGetCurrentContext()==es_ctx)
        eglMakeCurrent(es_d,EGL_NO_SURFACE,EGL_NO_SURFACE,EGL_NO_CONTEXT);
    if (!eglBindAPI(api) || (ctx && !eglMakeCurrent(d,draw,read,ctx))) ok=0;
    pthread_mutex_unlock(&es_lock);
    if (ok) return 2;
#else
    (void)m; (void)k; (void)h; (void)n; (void)op; (void)steps; (void)rate;
    (void)x; (void)y; (void)w; (void)b; (void)v; (void)c; (void)out;
#endif
    return forced ? -1 : 0;
}


// Conservative WSL policy. Small or skinny products stay on the CPU.
// An explicit gles request reports failure instead of timing a CPU fallback.
static int try_es(int m,int k,int h,int n,int op,const float *x,const float *w,
                  const float *b,const float *v,const float *c,float *out) {
    int forced=setting("SOL_ML_BACKEND","gles");
    if (setting("SOL_GPU","0")) return forced ? -1 : 0;
    const char *mode=getenv("SOL_ML_BACKEND");
    if (!forced && mode && *mode && strcmp(mode,"auto")) return 0;
#ifdef SOL_ML_ES31
    // Two resident layers share one readback. On RX 7600 at batch 256,
    // width 64 beat CPU in both calibration rounds, width 32 did not.
    const double min_work=n ? 1048576.0 : 4194304.0;
    if (!forced && (m<64 || k<64 || h<64 || (n && n<64) ||
        (double)m*k*h<min_work || (n && (double)m*h*n<min_work))) return 0;
    int rc=es_run(m,k,h,n,op,x,w,b,v,c,out);
    return forced || rc>0 ? rc : 0;
#else
    (void)m; (void)k; (void)h; (void)n; (void)op; (void)x; (void)w;
    (void)b; (void)v; (void)c; (void)out;
    return forced ? -1 : 0;
#endif
}

#ifndef __APPLE__
// Portable matrix product. Every kernel and thread count must return the
// bits of the plain loop: out[i,j] starts at zero and gains a[i,p]*b[p,j]
// for p ascending, each a separately rounded multiply and add. So no kernel
// may fuse them (AVX2 is enabled without FMA) or reorder p. Threads own
// disjoint output rows, and each must have MM_THREAD_SHARE multiply-adds to
// repay its start: about a third of a millisecond. B is walked in tiles of rows small enough to stay
// in the L2 cache while every output row of the thread visits them.
enum { MM_TILE_BYTES=128*1024, MM_THREAD_SHARE=1<<23, MM_MAX_THREADS=64 };

static void mm_rows_plain(int i0,int i1,int k,int n,int tile,
                          const float *a,const float *b,float *out) {
    for(int p0=0;p0<k;p0+=tile) {
        int p1=k-p0<tile ? k : p0+tile;
        for(int i=i0;i<i1;i++) {
            float *o=out+(size_t)i*n;
            for(int p=p0;p<p1;p++) {
                float x=a[(size_t)i*k+p];
                const float *r=b+(size_t)p*n;
                for(int j=0;j<n;j++) o[j]+=x*r[j];
            }
        }
    }
}

#ifdef SOL_ML_AVX2
// Four rows of B per pass over an output row. The adds stay in p order.
__attribute__((target("avx2")))
static void mm_rows_avx2(int i0,int i1,int k,int n,int tile,
                         const float *a,const float *b,float *out) {
    for(int p0=0;p0<k;p0+=tile) {
        int p1=k-p0<tile ? k : p0+tile;
        for(int i=i0;i<i1;i++) {
            float *o=out+(size_t)i*n;
            const float *x=a+(size_t)i*k;
            int p=p0;
            for(;p+4<=p1;p+=4) {
                const float *r0=b+(size_t)p*n,*r1=r0+n,*r2=r1+n,*r3=r2+n;
                float x0=x[p],x1=x[p+1],x2=x[p+2],x3=x[p+3];
                __m256 v0=_mm256_set1_ps(x0),v1=_mm256_set1_ps(x1);
                __m256 v2=_mm256_set1_ps(x2),v3=_mm256_set1_ps(x3);
                int j=0;
                for(;j+8<=n;j+=8) {
                    __m256 s=_mm256_loadu_ps(o+j);
                    s=_mm256_add_ps(s,_mm256_mul_ps(v0,_mm256_loadu_ps(r0+j)));
                    s=_mm256_add_ps(s,_mm256_mul_ps(v1,_mm256_loadu_ps(r1+j)));
                    s=_mm256_add_ps(s,_mm256_mul_ps(v2,_mm256_loadu_ps(r2+j)));
                    s=_mm256_add_ps(s,_mm256_mul_ps(v3,_mm256_loadu_ps(r3+j)));
                    _mm256_storeu_ps(o+j,s);
                }
                for(;j<n;j++) {
                    float s=o[j];
                    s+=x0*r0[j]; s+=x1*r1[j]; s+=x2*r2[j]; s+=x3*r3[j];
                    o[j]=s;
                }
            }
            for(;p<p1;p++) {
                const float *r=b+(size_t)p*n;
                float x0=x[p];
                __m256 v0=_mm256_set1_ps(x0);
                int j=0;
                for(;j+8<=n;j+=8)
                    _mm256_storeu_ps(o+j,_mm256_add_ps(_mm256_loadu_ps(o+j),
                        _mm256_mul_ps(v0,_mm256_loadu_ps(r+j))));
                for(;j<n;j++) o[j]+=x0*r[j];
            }
        }
    }
}
#endif

typedef struct {
    int i0,i1,k,n,tile,avx2;
    const float *a,*b;
    float *out;
} mm_job;

static void *mm_run(void *arg) {
    mm_job *w=arg;
    memset(w->out+(size_t)w->i0*w->n,0,(size_t)(w->i1-w->i0)*w->n*sizeof(float));
#ifdef SOL_ML_AVX2
    if (w->avx2) { mm_rows_avx2(w->i0,w->i1,w->k,w->n,w->tile,w->a,w->b,w->out); return NULL; }
#endif
    mm_rows_plain(w->i0,w->i1,w->k,w->n,w->tile,w->a,w->b,w->out);
    return NULL;
}

// SOL_ML_THREADS sets the count. The default is the CPUs this process may
// use, at most 8: more gained nothing on the machines measured.
static int mm_threads(void) {
    const char *s=getenv("SOL_ML_THREADS");
    long t=s && *s ? strtol(s,NULL,10) : 0;
    if (t<1) {
#ifdef __linux__
        cpu_set_t set;
        t=sched_getaffinity(0,sizeof set,&set) ? 1 : CPU_COUNT(&set);
#else
        t=sysconf(_SC_NPROCESSORS_ONLN);
#endif
        if (t>8) t=8;
    }
    return t<1 ? 1 : t>MM_MAX_THREADS ? MM_MAX_THREADS : (int)t;
}

static void portable_mm(int m,int k,int n,const float *a,const float *b,float *out) {
    int tile=MM_TILE_BYTES/4/n & ~3;
    if (tile<4) tile=4;
    int avx2=0;
#ifdef SOL_ML_AVX2
    avx2=!setting("SOL_ML_KERNEL","plain") && __builtin_cpu_supports("avx2");
#endif
    double shares=(double)m*k*n/MM_THREAD_SHARE;
    int threads=shares<2 ? 1 : mm_threads();
    if (threads>1 && threads>shares) threads=(int)shares;
    if (threads>m) threads=m;
    mm_job jobs[MM_MAX_THREADS];
    pthread_t ids[MM_MAX_THREADS];
    int started[MM_MAX_THREADS];
    for(int t=0;t<threads;t++) {
        int i0=(int)((long long)m*t/threads), i1=(int)((long long)m*(t+1)/threads);
        jobs[t]=(mm_job){i0,i1,k,n,tile,avx2,a,b,out};
        // The caller runs the last share, and any share whose thread fails to start.
        started[t]=t+1<threads && !pthread_create(&ids[t],NULL,mm_run,&jobs[t]);
        if (!started[t]) mm_run(&jobs[t]);
    }
    for(int t=0;t<threads;t++) if (started[t]) pthread_join(ids[t],NULL);
}
#endif

static int host_mm(int m,int k,int n,const float *a,const float *b,float *out) {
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
    portable_mm(m,k,n,a,b,out);
#endif
    return gpu;
}

int sol_ml_mm(int m,int k,int n,const float *a,const float *b,float *out) {
    if (m && k && n) {
        int rc=try_es(m,k,n,0,-1,a,b,NULL,NULL,NULL,out);
        if (rc) return rc;
    }
    return host_mm(m,k,n,a,b,out);
}

static void activate(float *x,int m,int n,const float *b,int op) {
    for(int i=0;i<m;i++) for(int j=0;j<n;j++) {
        size_t ix=(size_t)i*n+j;
        float v=x[ix]+b[j];
        x[ix]=op==2 ? tanhf(v) : op==1 && v<0 ? 0 : v;
    }
}

// The caller validates every shape, including the intermediate allocation.
int sol_ml_dense(int m,int k,int h,int n,int op,const float *x,const float *w,
                 const float *b,const float *v,const float *c,float *out) {
    if (m && k && h) {
        int rc=try_es(m,k,h,n,op,x,w,b,v,c,out);
        if (rc) return rc;
    }
    float *a=n ? malloc(4ull*m*h) : out;
    if (!a) return -1;
    int backend=host_mm(m,k,h,x,w,a);
    activate(a,m,h,b,op);
    if (n) {
        backend |= host_mm(m,h,n,a,v,out);
        free(a);
        activate(out,m,n,c,0);
    }
    return backend;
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
