/* rawunit.c -- what an FP-RISC RAW LIBRARY UNIT needs from the image it joins.
 *
 * machine/virt's PLIC and CLINT drivers are FP-RISC (plic.fpr, clint.fpr): raw
 * library units over typed layouts (docs/2026-09-19-LAYOUTS.md), compiled
 * `--arc --raw --lib` so their exports are the C symbols the runtime calls.
 * Such a unit was only ever linked into the builtin runtime, which supplies
 * three things the core image does not:
 *
 *  - the SLOW PATHS of the guarded raw primitives.  The compiler inlines
 *    `Mem.read32` as an alignment check and a load; a failed check branches to
 *    an out-of-line adapter.  Every one of them is an error -- a misaligned
 *    access, a shift of 64 or more -- so here each is that error, by name.
 *  - the I32 operations the compiler does not inline (ScalarAdapters.hs has
 *    the inlined ones). On RV64 an I32 is a tagged immediate, so each is the
 *    core's own operation, which allocates nothing.
 *  - fpr_builtin_alloc_adt, which the constructor stubs every unit carries
 *    (Cons, Ok, Tup2, ...) refer to.  A raw unit is checked allocation-free and
 *    never calls them; if one ever did, it says so.
 */
#include "fpr.h"

#define RAW1(name, why) V fpr_fn__x24arc_x2e##name(V a) { (void)a; fpr_cpanic(why); }
#define RAW2(name, why) V fpr_fn__x24arc_x2e##name(V a, V b) { (void)a; (void)b; fpr_cpanic(why); }

RAW1(memread64, "raw unit: unaligned 64-bit read")
RAW1(memread32, "raw unit: unaligned 32-bit read")
RAW1(memread16, "raw unit: unaligned 16-bit read")
RAW2(memwrite64, "raw unit: unaligned 64-bit write")
RAW2(memwrite32, "raw unit: unaligned 32-bit write")
RAW2(memwrite16, "raw unit: unaligned 16-bit write")
RAW2(I64shl, "raw unit: shift out of range")
RAW2(I64shrU, "raw unit: shift out of range")
RAW2(I64setBit, "raw unit: bit index out of range")
RAW2(I64clearBit, "raw unit: bit index out of range")
RAW2(I64testBit, "raw unit: bit index out of range")

/* Int + - * / TRAP on overflow (docs/2026-10-12-INT-OVERFLOW.md): the
 * inline guards of a raw unit branch to these adapters when the result
 * would not fit (or the divisor is 0 or -1); the core primitives do the
 * exact check and panic naming the operands.  They allocate nothing. */
extern V fpr_prim_fn__x2b(V a, V b);
extern V fpr_prim_fn__x2d(V a, V b);
extern V fpr_prim_fn__x2a(V a, V b);
extern V fpr_prim_fn__x2f(V a, V b);
V fpr_fn__x24arc_x2eadd(V a, V b) { return fpr_prim_fn__x2b(a, b); }
V fpr_fn__x24arc_x2esub(V a, V b) { return fpr_prim_fn__x2d(a, b); }
V fpr_fn__x24arc_x2emul(V a, V b) { return fpr_prim_fn__x2a(a, b); }
V fpr_fn__x24arc_x2ediv(V a, V b) { return fpr_prim_fn__x2f(a, b); }

/* The compiler selects I32 conversions, + - & | ^, not, neg and comparisons
 * in place; their adapters are here too so that no reference is left open.
 * The allocating ones (ofInt, toInt, str, parse, ...) have no place here.
 * An rv32 image links no raw unit and boxes its I32s. */
#if __riscv_xlen == 64
#define I32_1(name, sym) extern V fpr_g_I32_x2e##sym##_call1(V); \
  V fpr_fn__x24arc_x2eI32##name(V a) { return fpr_g_I32_x2e##sym##_call1(a); }
#define I32_2(name, sym) extern V fpr_g_I32_x2e##sym##_call2(V, V); \
  V fpr_fn__x24arc_x2eI32##name(V a, V b) { return fpr_g_I32_x2e##sym##_call2(a, b); }
I32_1(truncN, truncN)
I32_1(not, not)
I32_1(neg, neg)
I32_1(clz, clz)
I32_1(ctz, ctz)
I32_1(popcnt, popcnt)
I32_2(add, _x2b)
I32_2(sub, _x2d)
I32_2(mul, _x2a)
I32_2(div, _x2f)
I32_2(rem, rem)
I32_2(divU, divU)
I32_2(remU, remU)
I32_2(lt, _x3c)
I32_2(gt, _x3e)
I32_2(le, _x3c_x3d)
I32_2(ge, _x3e_x3d)
I32_2(eq, _x3d_x3d)
I32_2(ne, _x21_x3d)
I32_2(ltU, ltU)
I32_2(gtU, gtU)
I32_2(leU, leU)
I32_2(geU, geU)
I32_2(and, and)
I32_2(or, or)
I32_2(xor, xor)
I32_2(shl, shl)
I32_2(shrU, shrU)
I32_2(shr, shr)
I32_2(rotl, rotl)
I32_2(rotr, rotr)
I32_2(setBit, setBit)
I32_2(clearBit, clearBit)
I32_2(testBit, testBit)
I32_2(mask, mask)
/* an I64 crosses this ABI as its raw 64 bits, where the core's own bridges box it */
V fpr_fn__x24arc_x2eI32ofI64(V a) { return TAG((sw)(int32_t)(uint32_t)a); }
V fpr_fn__x24arc_x2eI32toI64(V a) { return (V)UNTAG(a); }
V fpr_fn__x24arc_x2eI32toI64U(V a) { return (V)(uint32_t)UNTAG(a); }
#endif

V fpr_builtin_alloc_adt(V bytes, uw fields) {
  (void)bytes; (void)fields;
  fpr_cpanic("raw unit: tried to allocate (it is linked without an allocator of its own)");
}
