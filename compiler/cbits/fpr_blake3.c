/* BLAKE3 for module identity: the official portable C implementation
 * (compiler/cbits/blake3, see VENDORED.md) built as one unit with every SIMD
 * back end disabled. fpr_blake3 writes the first out_len bytes of the
 * extendable output (BLAKE3's default hash is its first 32 bytes; a module
 * hash is the first 16). */
#define BLAKE3_NO_SSE2 1
#define BLAKE3_NO_SSE41 1
#define BLAKE3_NO_AVX2 1
#define BLAKE3_NO_AVX512 1
#define BLAKE3_USE_NEON 0
#include "blake3/blake3.c"
#include "blake3/blake3_dispatch.c"
#include "blake3/blake3_portable.c"

void fpr_blake3(const unsigned char *in, size_t len, unsigned char *out, size_t out_len) {
  blake3_hasher h;
  blake3_hasher_init(&h);
  blake3_hasher_update(&h, in, len);
  blake3_hasher_finalize(&h, out, out_len);
}
