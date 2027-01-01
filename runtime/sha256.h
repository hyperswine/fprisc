/* Intent: one SHA-256 block implementation shared by Sol and hosted
 * std/digest. Callers own state, buffering, length checks and padding. */
#ifndef FPR_SHA256_H
#define FPR_SHA256_H
#include <stdint.h>

static uint32_t fpr_sha256_rotr(uint32_t x, unsigned n) { return (x >> n) | (x << (32-n)); }
static uint32_t fpr_sha256_be32(const unsigned char *p) {
    return ((uint32_t)p[0]<<24) | ((uint32_t)p[1]<<16) | ((uint32_t)p[2]<<8) | p[3];
}
static const uint32_t fpr_sha256_k[64] = {
    1116352408U,1899447441U,3049323471U,3921009573U,961987163U,1508970993U,2453635748U,2870763221U,
    3624381080U,310598401U,607225278U,1426881987U,1925078388U,2162078206U,2614888103U,3248222580U,
    3835390401U,4022224774U,264347078U,604807628U,770255983U,1249150122U,1555081692U,1996064986U,
    2554220882U,2821834349U,2952996808U,3210313671U,3336571891U,3584528711U,113926993U,338241895U,
    666307205U,773529912U,1294757372U,1396182291U,1695183700U,1986661051U,2177026350U,2456956037U,
    2730485921U,2820302411U,3259730800U,3345764771U,3516065817U,3600352804U,4094571909U,275423344U,
    430227734U,506948616U,659060556U,883997877U,958139571U,1322822218U,1537002063U,1747873779U,
    1955562222U,2024104815U,2227730452U,2361852424U,2428436474U,2756734187U,3204031479U,3329325298U
};
static void fpr_sha256_compress(uint32_t state[8], const unsigned char *p) {
    uint32_t w[64];
    for (unsigned i=0;i<16;i++) w[i]=fpr_sha256_be32(p+4*i);
    for (unsigned i=16;i<64;i++) {
        uint32_t x=w[i-15], y=w[i-2];
        w[i]=w[i-16]+(fpr_sha256_rotr(x,7)^fpr_sha256_rotr(x,18)^(x>>3))+w[i-7]+(fpr_sha256_rotr(y,17)^fpr_sha256_rotr(y,19)^(y>>10));
    }
    uint32_t a=state[0],b=state[1],c=state[2],d=state[3],e=state[4],f=state[5],g=state[6],h=state[7];
    for (unsigned i=0;i<64;i++) {
        uint32_t t1=h+(fpr_sha256_rotr(e,6)^fpr_sha256_rotr(e,11)^fpr_sha256_rotr(e,25))+((e&f)^((~e)&g))+fpr_sha256_k[i]+w[i];
        uint32_t t2=(fpr_sha256_rotr(a,2)^fpr_sha256_rotr(a,13)^fpr_sha256_rotr(a,22))+((a&b)^(a&c)^(b&c));
        h=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2;
    }
    state[0]+=a; state[1]+=b; state[2]+=c; state[3]+=d;
    state[4]+=e; state[5]+=f; state[6]+=g; state[7]+=h;
}
#endif
