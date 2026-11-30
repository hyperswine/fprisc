/* Every pointer the buddy hands out must be able to hold a heap object: a heap
 * pointer's low three bits are zero (fpr.h ISPTR; compiled `case` tests them).
 * Freestanding, for qemu-system-riscv32 -machine virt; run by
 * tests/sol-checks/rv32-buddy.sol.  It ends through virt's test device:
 * exit 0 all held, exit N the failing line, 255 a fault. */
#include "../../runtime/buddy.c"

void *memcpy(void *d, const void *s, size_t n) {
  for (size_t i = 0; i < n; i++) ((char *)d)[i] = ((const char *)s)[i];
  return d;
}
static __attribute__((noreturn)) void finish(int line) {
  *(volatile uint32_t *)0x100000 = line ? ((uint32_t)line << 16) | 0x3333 : 0x5555;
  for (;;) {}
}
#define CK(c) do { if (!(c)) finish(__LINE__); } while (0)

#define UNITS 16
static char arena[UNITS * 4096] __attribute__((aligned(4096)));
static uw usable(int order) { return block_size(order) - FPR_BUDDY_HEADER; }
static void can_hold_objects(void *p, int order) {
  CK(p && ISPTR((V)p));
  CK(buddy_block_order(p) == order && buddy_block_usable_size(p) == usable(order));
  CK((char *)p + usable(order) <= arena + sizeof arena);
}

void check(void) {
  CK(sizeof(uw) == 4);
  buddy_init(arena, sizeof arena);
  for (int order = 0; order < 3; order++) {
    int busy;
    char *a = buddy_alloc(usable(order)), *b = buddy_alloc_try(usable(order), &busy);
    can_hold_objects(a, order);
    can_hold_objects(b, order);
    /* the whole payload is the caller's: writing it spoils no header */
    for (uw i = 0; i < usable(order); i++) a[i] = (char)0xa5;
    can_hold_objects(b, order);
    /* one byte more is the next order, at the same alignment */
    char *c = buddy_alloc(usable(order) + 1);
    can_hold_objects(c, order + 1);
    buddy_free(b);
    /* grown in place or moved, the payload keeps its bytes and alignment */
    a = buddy_realloc(a, usable(order + 1));
    can_hold_objects(a, order + 1);
    CK(a[0] == (char)0xa5 && a[usable(order) - 1] == (char)0xa5);
    buddy_free(a);
    buddy_free(c);
    CK(buddy_free_bytes() == sizeof arena);
  }
  CK(buddy_reserve_range(arena + 4096, 8192) == arena + 4096);
  buddy_release_range(arena + 4096, 8192);
  CK(buddy_free_bytes() == sizeof arena);
  finish(0);
}

static char stack[4096] __attribute__((aligned(16), used));
static __attribute__((used, aligned(4))) void trap(void) { finish(255); }
/* QEMU starts at 0x80000000: the check places .boot there. */
__attribute__((naked, section(".boot"))) void _start(void) {
  __asm__("la sp, stack\n li t0, 4096\n add sp, sp, t0\n la t0, trap\n csrw mtvec, t0\n j check");
}
