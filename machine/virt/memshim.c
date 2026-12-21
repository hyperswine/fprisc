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
 * attribute keeps the loop below from becoming a call to itself, and the
 * other three have it for the same reason.
 *
 * Every message and turn copies its cells through memcpy, and cells are
 * aligned: aligned blocks go a word at a time. A misaligned pair stays with
 * bytes, since a core may trap on a misaligned word.
 */
#include <stddef.h>
#include <stdint.h>

typedef uintptr_t __attribute__((may_alias)) word;
#define WORD sizeof(word)
#define LOOPS_STAY __attribute__((optimize("no-tree-loop-distribute-patterns")))

LOOPS_STAY void *memset(void *dst, int c, size_t n) {
  unsigned char *d = dst;
  while (n && (uintptr_t)d % WORD) *d++ = (unsigned char)c, n--;
  uintptr_t fill = (unsigned char)c * (~(uintptr_t)0 / 255);
  for (; n >= WORD; n -= WORD, d += WORD) *(word *)d = fill;
  while (n--) *d++ = (unsigned char)c;
  return dst;
}

LOOPS_STAY void *memcpy(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  if (((uintptr_t)d ^ (uintptr_t)s) % WORD == 0) {
    while (n && (uintptr_t)d % WORD) *d++ = *s++, n--;
    for (; n >= WORD; n -= WORD, d += WORD, s += WORD) *(word *)d = *(const word *)s;
  }
  while (n--) *d++ = *s++;
  return dst;
}

LOOPS_STAY void *memmove(void *dst, const void *src, size_t n) {
  unsigned char *d = dst;
  const unsigned char *s = src;
  /* memcpy reads each word before it writes at or below it */
  if (d <= s) return memcpy(dst, src, n);
  d += n; s += n;
  if (((uintptr_t)d ^ (uintptr_t)s) % WORD == 0) {
    while (n && (uintptr_t)d % WORD) *--d = *--s, n--;
    for (; n >= WORD; n -= WORD) { d -= WORD; s -= WORD; *(word *)d = *(const word *)s; }
  }
  while (n--) *--d = *--s;
  return dst;
}

__attribute__((weak, optimize("no-tree-loop-distribute-patterns")))
size_t strlen(const char *s) {
  size_t n = 0;
  while (s[n]) n++;
  return n;
}
