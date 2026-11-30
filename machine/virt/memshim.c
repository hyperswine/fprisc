/* memshim.c — freestanding mem* and strlen for the virt machine layer.
 *
 * Even with -ffreestanding -fno-builtin, GCC is entitled to emit calls to
 * memset/memcpy/memmove (C11 note: the implementation may assume these
 * exist). gcc 13.2 does so in runtime/core/vec.c (struct/column zeroing in
 * h_fromList/h_eqS/h_gather). The posix build gets them from libc and the
 * qosapp build from support.c; the virt build had none.
 *
 * gcc 10 and later also turn a counting loop into a strlen call
 * (-ftree-loop-distribute-patterns), which a runtime C string length does.
 * strlen is weak: some boards that link this file carry their own
 * (machine/tangnano20k/unsupported.c, the ESP32-C3 radio support). Its
 * attribute keeps the loop below from becoming a call to itself.
 */
#include <stddef.h>

void *memset(void *dst, int c, size_t n) {
  unsigned char *d = dst;
  while (n--) *d++ = (unsigned char)c;
  return dst;
}

void *memcpy(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  while (n--) *d++ = *s++;
  return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  if (d < s) { while (n--) *d++ = *s++; }
  else { d += n; s += n; while (n--) *--d = *--s; }
  return dst;
}

__attribute__((weak, optimize("no-tree-loop-distribute-patterns")))
size_t strlen(const char *s) {
  size_t n = 0;
  while (s[n]) n++;
  return n;
}
