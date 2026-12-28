/* Calls every export of tests/baremetal/raw_i32.fpr from C, before the
 * program's own main, in a bare-metal image of the core runtime (so the
 * adapters are machine/virt/rawunit.c's, not machine/builtin/arc.c's). */
#include "fpr.h"

#define OP2(n) extern int64_t ri_##n(int64_t, int64_t);
OP2(floorDiv) OP2(promoteAdd) OP2(promoteSub) OP2(promoteMul) OP2(promoteDiv)
OP2(add) OP2(sub) OP2(mul) OP2(andBits) OP2(orBits) OP2(xorBits)
#define CMP2(n) extern int ri_##n(int64_t, int64_t);
CMP2(eq) CMP2(ne) CMP2(lt) CMP2(gt) CMP2(le) CMP2(ge) CMP2(ltU) CMP2(gtU) CMP2(leU) CMP2(geU)
OP2(shl) OP2(shr) OP2(sar)
extern int64_t ri_signed(int64_t), ri_unsigned(int64_t), ri_register(const void *), ri_truncated(int64_t);
extern int64_t ri_notBits(int64_t), ri_negate(int64_t);
extern void ri_store(void *, int64_t);
extern int ri_testBit(int64_t, int64_t);
extern V __real_fpr_fn_main(void);
void hal_putc(char c);

static void say(const char *s) { while (*s) hal_putc(*s++); }
static void need(int ok, const char *what) {
  if (ok) return;
  say("RAW I32 FAIL: "); say(what); say("\n");
  fpr_cpanic("raw I32 unit");
}
/* the upper halves must not matter: an I64 gives its low 32 bits */
static const uint64_t words[] = {
  0, 1, 2, 31, 0x7ffffffe, 0x7fffffff, 0x80000000, 0x80000001, 0xfffffffe, 0xffffffff,
  0x100000000, 0x180000000, 0x12345678deadbeef, 0x8000000000000000, 0xffffffff00000000,
  0xffffffff80000000, 0xffffffffffffffff, 0x5555555555555555, 0xaaaaaaaaaaaaaaaa };
#define N (sizeof words / sizeof *words)

V __wrap_fpr_fn_main(void) {
  const int64_t top = (INT64_C(1) << 62) - 1;
  need(ri_floorDiv(-7, 3) == -3 && ri_floorDiv(7, -3) == -3 &&
       ri_floorDiv(-1, 2) == -1 && ri_floorDiv(-6, 3) == -2 &&
       ri_floorDiv(-7, -3) == 2, "floor division");
  need(ri_promoteAdd(top, 1) == top, "promoted add");
  need(ri_promoteSub(top, 1) == top, "promoted sub");
  need(ri_promoteMul(top, 1) == -top - 1, "promoted mul");
  need(ri_promoteDiv(top, 1) == (INT64_C(1) << 61), "promoted div");
  say("RAW INT HOLDS\n");
  for (uw i = 0; i < N; i++) {
    int64_t x = (int64_t)words[i];
    uint32_t a = (uint32_t)x;
    int32_t sa = (int32_t)a;
    need(ri_signed(x) == (int64_t)sa, "ofI64/toI64");
    need(ri_unsigned(x) == (int64_t)(uint64_t)a, "ofI64/toI64U");
    need(ri_notBits(x) == (int64_t)(int32_t)~a, "not");
    need(ri_negate(x) == (int64_t)(int32_t)(0u - a), "neg");
    uint32_t cell[2] = { 0, 0x5a5a5a5a };
    ri_store(cell, x);
    need(cell[0] == a && cell[1] == 0x5a5a5a5a, "write32");
    need(ri_register(cell) == (int64_t)(uint64_t)a, "read32 as an unsigned Int");
    /* an Int argument is 63 bits */
    int64_t n = (int64_t)((uint64_t)x << 1) >> 1;
    need(ri_truncated(n) == (int64_t)(int32_t)(uint32_t)n, "trunc");
    for (int k = 0; k < 32; k++) {
      need(ri_shl(x, k) == (int64_t)(int32_t)(a << k), "shl");
      need(ri_shr(x, k) == (int64_t)(int32_t)(a >> k), "shr");
      need(ri_sar(x, k) == (int64_t)(sa >> k), "sar");
      need(ri_testBit(x, k) == (int)((a >> k) & 1), "testBit");
    }
    for (uw j = 0; j < N; j++) {
      int64_t y = (int64_t)words[j];
      uint32_t b = (uint32_t)y;
      int32_t sb = (int32_t)b;
#define SAME(f, e) need(ri_##f(x, y) == (int64_t)(int32_t)(e), #f)
      SAME(add, a + b); SAME(sub, a - b); SAME(mul, a * b);
      SAME(andBits, a & b); SAME(orBits, a | b); SAME(xorBits, a ^ b);
#define HOLDS(f, e) need(ri_##f(x, y) == (e), #f)
      HOLDS(eq, a == b); HOLDS(ne, a != b);
      HOLDS(lt, sa < sb); HOLDS(gt, sa > sb); HOLDS(le, sa <= sb); HOLDS(ge, sa >= sb);
      HOLDS(ltU, a < b); HOLDS(gtU, a > b); HOLDS(leU, a <= b); HOLDS(geU, a >= b);
    }
  }
  say("RAW I32 HOLDS\n");
  return __real_fpr_fn_main();
}
