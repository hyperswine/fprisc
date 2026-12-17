/* Check the actual RV32 tagged and promoted representations in QEMU. */
#include "../../runtime/i32.c"

static __attribute__((noreturn)) void finish(int line) {
  *(volatile uint32_t *)0x100000 = line ? ((uint32_t)line << 16) | 0x3333 : 0x5555;
  for (;;) {}
}
#define CK(c) do { if (!(c)) finish(__LINE__); } while (0)

static uint64_t arena[64];
static unsigned used;
V fpr_alloc(V bytes) {
  unsigned at=used;
  used+=(bytes+7)/8;
  CK(used<=64);
  return (V)&arena[at];
}
void fpr_cpanic(const char *msg) { (void)msg; finish(254); }

static void wide(V v, unsigned sign, uint32_t magnitude) {
  CK(ISPTR(v) && TID(v)==T_BIGINT);
  const bigint_t *b=(const bigint_t *)v;
  CK(b->len==1 && b->var==sign && b->limbs[0]==magnitude);
}
void check(void) {
  CK(toInt(fpr_i32_pack(0xc0000000u))==TAG(-1073741824));
  CK(toIntU(fpr_i32_pack(0x3fffffffu))==TAG(1073741823));
  wide(toInt(fpr_i32_pack(0xbfffffffu)),1,1073741825u);
  wide(toInt(fpr_i32_pack(0x80000000u)),1,2147483648u);
  wide(toInt(fpr_i32_pack(0x7fffffffu)),0,2147483647u);
  wide(toIntU(fpr_i32_pack(0x40000000u)),0,1073741824u);
  wide(toIntU(fpr_i32_pack(0xffffffffu)),0,4294967295u);
  finish(0);
}

static char stack[4096] __attribute__((aligned(16), used));
static __attribute__((used, aligned(4))) void trap(void) { finish(255); }
/* QEMU starts at 0x80000000: the check places .boot there. */
__attribute__((naked, section(".boot"))) void _start(void) {
  __asm__("la sp, stack\n li t0, 4096\n add sp, sp, t0\n la t0, trap\n csrw mtvec, t0\n j check");
}
