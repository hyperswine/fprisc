/* Exercise the compiler hooks directly so optimization and the back-edge
 * threshold cannot turn this into a test with no open regions. */
#include "fpr.h"
#include <string.h>

extern V fpr_g__x24regionSeq_call1(V);
extern V fpr_g__x24regionCycle_call2(V, V);
extern V fpr_g__x24regionOpen_call1(V);
extern V fpr_g__x24loopLeave_call2(V, V);

extern V fpr_g_Vector_x2eLin_x2enew_call1(V);
extern V fpr_g_Vector_x2eLin_x2epush_call2(V, V);
extern V fpr_g__x24vec_x2eget_call2(V, V);

static V enter(int mutating) {
  V seq = fpr_g__x24regionSeq_call1(V_UNIT);
  /* REGION_MUT_BIT, as emitted by Core.Region.Syntax on native hosts. */
  if (mutating) seq = TAG((uw)UNTAG(seq) | ((uw)1 << 58));
  fpr_g__x24regionCycle_call2(seq, V_UNIT);
  return seq;
}

static V cons(V head, V tail) {
  V v = fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
  *(hdr_t *)v = (hdr_t){T_LIST, 1};
  V *slots = (V *)((hdr_t *)v + 1);
  slots[0] = head;
  slots[1] = tail;
  return v;
}

static V field(V v, int index) { return ((V *)((hdr_t *)v + 1))[index]; }
static void scratch(void) {
  for (int i = 0; i < 512; ++i) (void)cons(TAG(i), V_NIL);
}

/* A close can see the same immutable node as a head and as a tail.
 * The arena contains plenty of dead data, so adoption cannot mask a copy. */
static void shared_result(void) {
  V seq = enter(0);
  scratch();
  V common = cons(TAG(19), V_NIL);
  V graph = cons(common, common);
  V out = fpr_g__x24loopLeave_call2(seq, graph);
  V head = field(out, 0);
  if (out == graph || head == common || head != field(out, 1) ||
      field(head, 0) != TAG(19)) fpr_cpanic("lost shared spine");
}

#if defined(FPR_POSIX) && __SIZEOF_POINTER__ == 8
/* Feed the same hints as the compiler. Two consecutive short adoptions
 * train site 913, but a different site and a long loop must still open. */
static void adaptive(void) {
  V hint = TAG(2 * 1024 + 913);
  uw opened = fpr_region_opens_count(), adopted = fpr_region_adoptions_count();
  for (int i = 0; i < 2; ++i) {
    V seq = fpr_g__x24regionSeq_call1(hint);
    fpr_g__x24regionCycle_call2(seq, V_UNIT);
    V list = cons(TAG(i), V_NIL);
    if (fpr_g__x24loopLeave_call2(seq, list) != list) fpr_cpanic("expected adoption");
  }
  if (fpr_region_adoptions_count() != adopted + 2) fpr_cpanic("early delay");
  V other = fpr_g__x24regionSeq_call1(TAG(2 * 1024 + 914));
  fpr_g__x24regionCycle_call2(other, V_UNIT);
  fpr_g__x24loopLeave_call2(other, V_UNIT);
  V seq = fpr_g__x24regionSeq_call1(hint);
  fpr_g__x24regionCycle_call2(seq, V_UNIT);
  if (fpr_region_opens_count() != opened + 3) fpr_cpanic("site feedback");
  fpr_g__x24regionCycle_call2(seq, V_UNIT);
  if (fpr_region_opens_count() != opened + 4) fpr_cpanic("delay persisted");
  fpr_g__x24loopLeave_call2(seq, V_UNIT);
  seq = fpr_g__x24regionSeq_call1(hint);
  fpr_g__x24regionCycle_call2(seq, V_UNIT);
  if (fpr_region_opens_count() != opened + 5) fpr_cpanic("missing retry");
  fpr_g__x24loopLeave_call2(seq, V_UNIT);
}
#endif

static V check(V unused) {
  shared_result();
#if defined(FPR_POSIX) && __SIZEOF_POINTER__ == 8
  adaptive();
#endif
  (void)unused;
  V old = V_NIL;
  for (int i = 0; i < 4096; ++i) old = cons(TAG(i), old);
  uw before = fpr_region_adoptions_count();
  V outer = enter(0);
  scratch();
  V prefix = cons(TAG(7), old);
  V inner = enter(0);
  scratch();
  V young = cons(TAG(8), prefix);
  V mid = fpr_g__x24loopLeave_call2(inner, young);
  if (mid == young || field(mid, 1) != prefix) fpr_cpanic("inner copy boundary");
  V out = fpr_g__x24loopLeave_call2(outer, mid);
  if (out == mid || field(out, 1) == prefix || field(field(out, 1), 1) != old ||
      fpr_region_adoptions_count() != before) fpr_cpanic("outer copy boundary");

  /* A consuming twin can patch an older cell to point at young data. */
  V holder = cons(TAG(0), V_NIL);
  V mut = enter(1);
  scratch();
  V text = (V)fpr_mkstr((const uint8_t *)"live", 4);
  ((V *)((hdr_t *)holder + 1))[0] = text;
  V promoted = fpr_g__x24loopLeave_call2(mut, holder);
  if (promoted == holder || field(promoted, 0) == text) fpr_cpanic("mutation escaped");
  V rx = fpr_g__x24regionOpen_call1(fpr_g__x24regionSeq_call1(V_UNIT));
  scratch();
  if (fpr_g__x24loopLeave_call2(rx, promoted) == promoted) fpr_cpanic("receive pruned");
  scratch();
  str_t *s = (str_t *)field(promoted, 0);
  if (s->len != 4 || memcmp(s->bytes, "live", 4)) fpr_cpanic("lost promoted payload");
  /* A base-pool vector may still contain a boxed, arena-owned string.
   * Its outer address alone is never grounds for pruning. */
  V vector = fpr_g_Vector_x2eLin_x2enew_call1(V_UNIT);
  V seq = enter(0);
  scratch();
  V elem = (V)fpr_mkstr((const uint8_t *)"boxed", 5);
  vector = fpr_g_Vector_x2eLin_x2epush_call2(elem, vector);
  V kept = fpr_g__x24loopLeave_call2(seq, vector);
  V got = fpr_g__x24vec_x2eget_call2(TAG(0), kept);
  if (got == elem || ((str_t *)got)->len != 5 || memcmp(((str_t *)got)->bytes, "boxed", 5))
    fpr_cpanic("lost boxed vector element");
  fpr_vec_release(kept);

  /* A real reset puts the next state in an ownerless transfer slab.
   * A small result and scratch allocations force the copy path. */
  V loop = enter(0);
  scratch();
  uw cycles = fpr_region_cycles_count();
  V state = fpr_g__x24regionCycle_call2(loop, cons(TAG(9), old));
  scratch();
  V result = fpr_g__x24loopLeave_call2(loop, state);
  if (cycles == fpr_region_cycles_count() || result == state ||
      field(result, 0) != TAG(9) || field(result, 1) != old)
    fpr_cpanic("transfer slab escape");
  return TAG(42);
}

FPR_FN(fpr_g_Close_x2echeck, check, 1);
