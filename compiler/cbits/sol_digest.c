/* Hosted byte encodings and SHA-256. No platform crypto library dependency.
 * SHA-256 follows the same schedule/rounds as std/digest.fpr, on uint32_t.
 * Contexts are private fixed-size copies; no pointers escape into Sol bytes. */
#include <stdint.h>
#include <stddef.h>
#include <string.h>

typedef struct {
    uint32_t h[8];
    uint64_t total;
    size_t used;
    unsigned char pending[64];
} sol_sha256;

#include "../../runtime/sha256.h"

size_t sol_sha256_size(void) { return sizeof(sol_sha256); }
void sol_sha256_init(void *context) {
    static const uint32_t initial[8]={1779033703U,3144134277U,1013904242U,2773480762U,1359893119U,2600822924U,528734635U,1541459225U};
    sol_sha256 *s=context;
    memset(s,0,sizeof(*s)); memcpy(s->h,initial,sizeof(initial));
}
int sol_sha256_update(void *context, const unsigned char *p, size_t n) {
    sol_sha256 *s=context;
    if ((uint64_t)n > UINT64_MAX/8-s->total) return 1;
    s->total+=(uint64_t)n;
    if (s->used) {
        size_t take=64-s->used; if (take>n) take=n;
        memcpy(s->pending+s->used,p,take); s->used+=take; p+=take; n-=take;
        if (s->used==64) { fpr_sha256_compress(s->h,s->pending); s->used=0; }
    }
    while (n>=64) { fpr_sha256_compress(s->h,p); p+=64; n-=64; }
    if (n) { memcpy(s->pending,p,n); s->used=n; }
    return 0;
}
void sol_sha256_finish(void *context, unsigned char *out) {
    sol_sha256 *s=context;
    uint64_t bits=s->total*8;
    s->pending[s->used++]=128;
    if (s->used>56) { memset(s->pending+s->used,0,64-s->used); fpr_sha256_compress(s->h,s->pending); s->used=0; }
    memset(s->pending+s->used,0,56-s->used);
    for (unsigned i=0;i<8;i++) s->pending[63-i]=(unsigned char)(bits>>(i*8));
    fpr_sha256_compress(s->h,s->pending);
    for (unsigned i=0;i<8;i++) for (unsigned j=0;j<4;j++) out[4*i+j]=(unsigned char)(s->h[i]>>(24-8*j));
}

static const unsigned char hex[]="0123456789abcdef";
void sol_hex_encode(const unsigned char *in, size_t n, unsigned char *out) {
    for (size_t i=0;i<n;i++) { out[2*i]=hex[in[i]>>4]; out[2*i+1]=hex[in[i]&15]; }
}
static int unhex(unsigned char c) {
    if (c>='0'&&c<='9') return c-'0';
    if (c>='a'&&c<='f') return c-'a'+10;
    if (c>='A'&&c<='F') return c-'A'+10;
    return -1;
}
long long sol_hex_decode(const unsigned char *in, size_t n, unsigned char *out) {
    if (n%2) return -1;
    for (size_t i=0;i<n;i+=2) {
        int a=unhex(in[i]), b=unhex(in[i+1]);
        if (a<0||b<0) return -1;
        out[i/2]=(unsigned char)((a<<4)|b);
    }
    return (long long)(n/2);
}
static const unsigned char b64[]="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
void sol_base64_encode(const unsigned char *in, size_t n, unsigned char *out) {
    size_t i=0,j=0;
    while (i<n) {
        size_t left=n-i;
        uint32_t word=(uint32_t)in[i++]<<16;
        if (left>1) word|=(uint32_t)in[i++]<<8;
        if (left>2) word|=in[i++];
        out[j++]=b64[word>>18]; out[j++]=b64[(word>>12)&63];
        out[j++]=left>1?b64[(word>>6)&63]:'='; out[j++]=left>2?b64[word&63]:'=';
    }
}
static int unbase64(unsigned char c) {
    if (c>='A'&&c<='Z') return c-'A';
    if (c>='a'&&c<='z') return c-'a'+26;
    if (c>='0'&&c<='9') return c-'0'+52;
    if (c=='+') return 62;
    if (c=='/') return 63;
    return -1;
}
long long sol_base64_decode(const unsigned char *in, size_t n, unsigned char *out) {
    if (n%4) return -1;
    size_t j=0;
    for (size_t i=0;i<n;i+=4) {
        int a=unbase64(in[i]),b=unbase64(in[i+1]);
        int c=unbase64(in[i+2]),d=unbase64(in[i+3]);
        if (a<0||b<0) return -1;
        if (in[i+2]=='=') {
            if (i+4!=n || in[i+3]!='=' || (b&15)) return -1;
            out[j++]=(unsigned char)((a<<2)|(b>>4));
        } else if (in[i+3]=='=') {
            if (i+4!=n || c<0 || (c&3)) return -1;
            out[j++]=(unsigned char)((a<<2)|(b>>4)); out[j++]=(unsigned char)((b<<4)|(c>>2));
        } else {
            if (c<0||d<0) return -1;
            out[j++]=(unsigned char)((a<<2)|(b>>4)); out[j++]=(unsigned char)((b<<4)|(c>>2));
            out[j++]=(unsigned char)((c<<6)|d);
        }
    }
    return (long long)j;
}
