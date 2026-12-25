/* bits.c — bitwise primitives on Int.
 *
 * Mechanism only: each is one or two machine instructions on a small Int.
 * Codegen inlines band/bor/bxor on proven-small TInt operands and uses a
 * tagged fast path (OBitVal) otherwise, whose slow path is these C bodies
 * (also what a closure or a generic call reaches). band/bor/bxor implement
 * exact two's-complement-infinite ops, including T_BIGINT, via fpr_int_band
 * / bor / bxor. Shifts are exact on any Int (fpr_int_shl / fpr_int_shr):
 * a << k is a * 2^k, a >> k is floor(a / 2^k), and a negative count is a
 * named trap. So are the bit-index primitives: an Int is an endless row of
 * bits, its sign repeated at the top, so there is no last index and the only
 * refusal is of a negative one. They stopped at the word once, and
 * `BITSET 0 62` then answered a negative number.  The Array Bit tier (bitsLE/bitsBE/bitlen/toInt)
 * had no users and is gone.
 */
#include "fpr.h"

/* the bits a small Int holds beside its sign: up to here a set bit stays one */
#define SMALL_BITS ((sw)(sizeof(sw) * 8 - 2))
/* bit k of an Int as a machine shift, or -1 where only the exact way will do */
static sw bit_near(V b, V k, const char *who) {
  if (fpr_int_negative(k)) fpr_trap(who);
  return ISINT(b) && ISINT(k) && UNTAG(k) < SMALL_BITS ? UNTAG(k) : -1;
}

static V h_bittest(V b, V i) {
  sw k = bit_near(b, i, "BITTEST: bit index must not be negative");
  return BOOL((k >= 0 ? UNTAG(b) >> k : UNTAG(fpr_int_band(fpr_int_shr(b, i), TAG(1)))) & 1);
}
static V h_bitset(V b, V i) {
  sw k = bit_near(b, i, "BITSET: bit index must not be negative");
  if (k >= 0) return TAG(UNTAG(b) | ((sw)1 << k));
  if (h_bittest(b, i) == BOOL(1)) return b; /* as every bit past the top of a negative number is */
  return fpr_int_bor(b, fpr_int_shl(TAG(1), i));
}
static V h_bitclear(V b, V i) {
  sw k = bit_near(b, i, "BITCLEAR: bit index must not be negative");
  if (k >= 0) return TAG(UNTAG(b) & ~((sw)1 << k));
  if (h_bittest(b, i) == BOOL(0)) return b; /* as every bit past the top of any other number is */
  return fpr_int_bxor(b, fpr_int_shl(TAG(1), i));
}
/* w ones, o places up */
static V h_bitmask(V w, V o) {
  if (fpr_int_negative(w) || fpr_int_negative(o)) fpr_trap("BITMASK: width and offset must not be negative");
  if (ISINT(w) && ISINT(o) && UNTAG(w) <= SMALL_BITS && UNTAG(o) <= SMALL_BITS - UNTAG(w))
    return TAG((sw)((((uw)1 << UNTAG(w)) - 1) << UNTAG(o)));
  return fpr_int_shl(fpr_prim_fn__x2d(fpr_int_shl(TAG(1), w), TAG(1)), o);
}
static V h_shiftl(V v, V k) { return fpr_int_shl(v, k); }
static V h_shiftr(V v, V k) { return fpr_int_shr(v, k); }
static V h_band(V a, V b) { return fpr_int_band(a, b); }
static V h_bor(V a, V b) { return fpr_int_bor(a, b); }
static V h_bxor(V a, V b) { return fpr_int_bxor(a, b); }

FPR_FN(fpr_g_BITTEST, h_bittest, 2);
FPR_FN(fpr_g_BITSET, h_bitset, 2);
FPR_FN(fpr_g_BITCLEAR, h_bitclear, 2);
FPR_FN(fpr_g_BITMASK, h_bitmask, 2);
FPR_FN(fpr_g_BITSHIFTL, h_shiftl, 2);
FPR_FN(fpr_g_BITSHIFTR, h_shiftr, 2);
FPR_FN(fpr_g_band, h_band, 2);
FPR_FN(fpr_g_bor, h_bor, 2);
FPR_FN(fpr_g_bxor, h_bxor, 2);
