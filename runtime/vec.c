/* vec.c — the LINEAR SoA vector, CONTIGUOUS columns.
 *
 * Storage model (docs/2026-08-25-MEMORY.md v2)
 * ---------------------------------
 * A Vector is columns; a column is ONE contiguous span of machine
 * words, grown by realloc-by-doubling (fpr_realloc: the freed
 * predecessor recycles exactly through the pool's ladder, so the
 * doubling sequence reuses its own history).  Push is amortized O(1);
 * the copy a growth pays is attributed to the push that grew, which
 * keeps the WCET story compositional.  Indexing is base + i — no
 * block directory, no per-index log2 — and the compiler's
 * specialized/vectorized loops stride the whole column as one run.
 * (The old VList block directory is gone: it existed only because the
 * allocator had no realloc.)
 *
 * Layout is fixed by the FIRST push (the Sol PoC rule, verbatim):
 *   Int                    -> 1 unboxed column           (rep VR_INT;
 *                             VR_WIDE once a large Int is stored in it)
 *   tuple/record, any width -> one column per field, each unboxed
 *                             if that field was an Int   (rep VR_SOA)
 *   anything else          -> 1 boxed column             (rep VR_BOX)
 * Unboxed columns hold RAW (untagged) machine words — the layout the
 * generated column loops and the RVV lanes consume with zero
 * marshalling.  Boxed columns hold V values as-is.
 *
 * LINEARITY IS WHAT MAKES THIS SOUND: `Vector 1 = ...` in the prelude
 * makes the checker enforce single ownership, which licenses in-place
 * mutation (push/set/map return the same reference as the "new" vector)
 * and licenses the compiler's specialized loops to write columns
 * directly.  Record values carry their field count in `var`; tuple
 * arities come from their typeids. Nested float products carry a recipe.
 */
#include "fpr.h"
#include <limits.h>

#define VL_B0 16 /* words in a fresh column's first allocation */
/* The most words a column may hold: the largest power of two whose byte size
 * (words * sizeof(uw)) cannot wrap.  Growth and capacity requests check
 * against it BEFORE any size is multiplied, so an impossible capacity is a
 * visible "capacity out of range" panic, never a wrapped (tiny) allocation
 * written past its end (docs/2026-11-10-FAILURE-MODES.md: fail visibly). */
#define COL_CAP_MAX (((uw)-1 / sizeof(uw)) / 2 + 1)

/* The layout lives in vec_layout.h (single source, shared with the
 * runtime's deep copier and the host-side gfx walker; Codegen.hs
 * mirrors the offsets).  VR_FLT there is a DECLARED rep, never
 * inferred on RV64: a float V is its bit pattern, so the runtime cannot tell
 * one from a pointer -- fix_layout's first-push rule is undecidable
 * for floats (the documented v1 hazard, turned into an API instead of
 * a guess).  Vector.newAs declares the layout up front. */
#include "vec_layout.h"
/* every piece of a Vector -- header, directory, kinds, shape, columns -- is
 * bulk storage: fpr_alloc_bulk, the actor's base pool whatever region is open,
 * so an owned Vector survives a turn's reset and crosses its boundary by
 * handle (docs/2026-10-24-REGIONS-STAGE2.md).  The tuples and records Vec
 * operations RETURN are ordinary values and stay on fpr_alloc. */

/* ---- column access ---------------------------------------------------- */

static inline uw *vl_slot(col_t *c, uw i) { return &c->base[i]; }

/* A copied column (col_copy) carries its storage in the col_t's own block,
 * right behind the col_t: one allocation instead of two.  Such storage is
 * never freed or reallocated by itself; a separately allocated base can
 * never sit there (its own preheader comes first). */
static inline int col_inline(const col_t *c) { return c->base == (uw *)(c + 1); }

static void col_grow(col_t *c) {
  if (c->cap > COL_CAP_MAX / 2) fpr_cpanic("Vector: capacity out of range");
  uw ncap = c->cap ? c->cap * 2 : (uw)VL_B0;
  if (col_inline(c)) {
    uw *n = (uw *)fpr_alloc_bulk(ncap * sizeof(uw));
    __builtin_memcpy(n, c->base, c->cap * sizeof(uw));
    c->base = n;
  } else c->base = (uw *)fpr_realloc_bulk((V)c->base, ncap * sizeof(uw));
  c->cap = ncap;
}

static col_t *col_new(void) {
  col_t *c = (col_t *)fpr_alloc_bulk(sizeof(col_t));
  c->cap = 0;
  c->base = 0;
  return c;
}

static void col_free(col_t *c) {
  if (c->base && !col_inline(c)) fpr_free_raw((V)c->base); /* >8KiB: bigfree LIFO */
  fpr_free_raw((V)c);
}

/* ---- vector object ---------------------------------------------------- */

static vec_t *vchk(V v, const char *who) {
  if (!ISPTR(v) || TID(v) != T_VEC) fpr_cpanic(who);
  return (vec_t *)v;
}

/* ---- ownership: ONE owner, real copies (2026-08-25-MEMORY.md v2 phase 3) ------
 * The CoW rc that used to ride var's high bits is GONE.  `send` deep-
 * copies vectors into the message slab like every other value (no
 * exceptions), `Vector.dup` is an honest copy, and mutation needs no
 * ownership test anywhere -- which makes the compiler's specialized
 * column loops (which write storage directly) sound BY CONSTRUCTION
 * instead of "documented unsound on shared vectors".  It also closes
 * the lifetime hole CoW had: a shared handle's storage died with the
 * SENDER's pool (poolReset/death frees slabs regardless of rc); a
 * receiver's copy is its own. */
static void vfree(vec_t *x); /* fwd */
static col_t *col_new(void);
static col_t *col_copy(col_t *c, uw off, uw len) {
  if (!len) return col_new();
  uw cap = VL_B0;
  while (cap < len) cap *= 2;
  /* the storage rides in the col_t's block (col_inline) */
  col_t *n = (col_t *)fpr_alloc_bulk(sizeof(col_t) + cap * sizeof(uw));
  n->base = (uw *)(n + 1);
  n->cap = cap;
  __builtin_memcpy(n->base, c->base + off, len * sizeof(uw));
  return n;
}
/* the descriptor: a directory of ncols column pointers and ncols kind
 * bytes (zero padded to VK_PAD), allocated when the layout is fixed */
static void vdir_alloc(vec_t *x, uw ncols) {
  if (ncols == 0 || ncols > ((uw)1 << 30) || ncols > ~(uw)0 / sizeof(col_t *)) fpr_cpanic("Vector: column count out of range");
  x->ncols = ncols;
  /* one block: the directory, then the kind bytes right behind it (a
   * separately allocated kinds can never sit there: vdir_free tells) */
  x->cols = (col_t **)fpr_alloc_bulk(ncols * sizeof(col_t *) + VKINDS_BYTES(ncols));
  x->kinds = (uint8_t *)(x->cols + ncols);
  for (uw k = 0; k < VKINDS_BYTES(ncols); k++) x->kinds[k] = VK_BOX;
  for (uw k = 0; k < ncols; k++) x->cols[k] = 0;
}
static void vdir_free(vec_t *x) {
  if (x->kinds && x->kinds != (uint8_t *)(x->cols + x->ncols)) fpr_free_raw((V)x->kinds);
  if (x->cols) fpr_free_raw((V)x->cols);
  x->cols = 0;
  x->kinds = 0;
  x->ncols = 0;
  if (x->shape) fpr_free_raw((V)x->shape);
  x->shape = 0; x->shape_len = 0;
}
static int vhas_float(const vec_t *x) {
  for (uw k = 0; k < x->ncols; k++)
    if (VK_FLOAT(x->kinds[k])) return 1;
  return 0;
}
static void vshape_like(vec_t *x, const vec_t *src) {
  x->shape_len = src->shape_len; x->shape = 0;
  if (src->shape_len) {
    x->shape = (vec_shape_t *)fpr_alloc_bulk(src->shape_len * sizeof(vec_shape_t));
    __builtin_memcpy(x->shape, src->shape, src->shape_len * sizeof(vec_shape_t));
  }
}
/* copy the descriptor (kinds, element identity, rep) of src into a fresh empty x */
static void vdir_like(vec_t *x, const vec_t *src) {
  vshape_like(x, src);
  x->var = (uint32_t)VREP(src);
  x->eltid = src->eltid;
  x->elvar = src->elvar;
  if (src->ncols) {
    vdir_alloc(x, src->ncols);
    for (uw k = 0; k < src->ncols; k++) x->kinds[k] = src->kinds[k];
  }
}
static vec_t *vcopy_range(vec_t *x, uw off, uw len) {
  vec_t *n = (vec_t *)fpr_alloc_object_bulk(sizeof(vec_t));
  n->tid = T_VEC;
  n->var = (uint32_t)VREP(x); /* rc 0: sole owner */
  n->len = len; n->eltid = x->eltid; n->elvar = x->elvar;
  n->ncols = 0; n->kinds = 0; n->cols = 0;
  vshape_like(n, x);
  if (x->ncols) {
    vdir_alloc(n, x->ncols);
    for (uw k = 0; k < x->ncols; k++) {
      n->kinds[k] = x->kinds[k];
      n->cols[k] = x->cols[k] ? col_copy(x->cols[k], off, len) : 0;
    }
  }
  return n;
}
static vec_t *vcopy(vec_t *x) { return vcopy_range(x, 0, x->len); }

/* one owner: writes need no ownership test, release IS the free.
 * vfree no-ops on slab-resident pieces (fpr_free ignores ownerless
 * slabs) and really frees pool-resident ones, so it is the universal
 * release for local, message-copied, and post-receive-grown vectors
 * alike.  fpr_vec_release stays exported: the deep copier's root-drop
 * path (dc_release) uses it. */
void fpr_vec_release(V v) { vfree((vec_t *)v); }

static V h_new(V unit) {
  (void)unit;
  vec_t *x = (vec_t *)fpr_alloc_object_bulk(sizeof(vec_t));
  x->tid = T_VEC;
  x->var = VR_UNSET;
  x->len = 0;
  x->eltid = x->elvar = x->ncols = 0;
  x->kinds = 0;
  x->cols = 0;
  x->shape = 0; x->shape_len = 0;
  return (V)x;
}

/* Vector.range lo hi: bulk construction at native speed -- one Int column
 * filled by this loop instead of one interpreted/generic Vector.push per
 * element (the fill loop dominates ML-scale pipelines; range + a
 * specialized map is the fast spelling of "generate n samples").
 * Empty range (hi < lo) leaves the layout UNSET, exactly like Vector.new. */
static void fix_layout(vec_t *x, V v); /* fwd */
static V h_push(V v, V vec);           /* fwd */
static V h_range(V lov, V hiv) {
  if (!ISINT(lov) || !ISINT(hiv)) { /* a bound past the small range: exact steps, as many as the bounds are apart */
    V apart = fpr_prim_fn__x2d(hiv, lov);
    if (fpr_int_negative(apart)) return h_new(V_UNIT);
    if (!ISINT(apart) || (uw)UNTAG(apart) >= COL_CAP_MAX) fpr_trap("Vector.Lin.range: more elements than a vector holds");
    V out = h_push(lov, h_new(V_UNIT)), at = lov;
    for (sw i = 0; i < UNTAG(apart); i++) out = h_push(at = fpr_prim_fn__x2b(at, TAG(1)), out);
    return out;
  }
  sw lo = UNTAG(lov), hi = UNTAG(hiv);
  vec_t *x = (vec_t *)h_new(V_UNIT);
  if (hi < lo) return (V)x;
  fix_layout(x, lov); /* one raw Int column */
  col_t *c = x->cols[0];
  uw n = (uw)(hi - lo + 1);
  if (n > COL_CAP_MAX) fpr_trap("Vector.Lin.range: more elements than a vector holds");
  while (c->cap < n) col_grow(c);
  sw v = lo;
  uw *slot = c->base;
  for (uw i = 0; i < n; i++) *slot++ = (uw)v++;
  x->len = n;
  return (V)x;
}

static uw tuple_arity(uw tid) {
  if (tid == T_TUP2) return 2;
  if (tid == T_TUP3) return 3;
  if (tid >= T_TUP4 && tid <= T_TUP8) return 4 + (tid - T_TUP4);
  if (tid > T_TUPN && tid < T_TUPN_END) return tid - T_TUPN;
  return 0;
}

/* records: the compiler puts the FIELD COUNT in var (unused for shapes
 * -- one shape per tid), so a record VALUE is self-describing and a Vec
 * of records gets SoA columns by the same first-push rule as tuples.
 * Shape tids live in the content-addressed 0x00010000+ window
 * (FPRISC.hs shapeIdFor).  Any width: the descriptor is sized to it. */
static uw value_arity(V v) {
  if (!ISPTR(v)) return 0;
  uw tid = TID(v);
  uw t = tuple_arity(tid);
  if (t) return t;
  if (tid >= 0x00010000 && tid < 0x00010000 + 0x0FF00000) {
    uw ar = ((hdr_t *)v)->var;
    return ar >= 1 ? ar : 0;
  }
  return 0;
}

/* fix the layout from the first pushed value (the Sol rule) */
static void fix_layout(vec_t *x, V v) {
  if (ISINT(v)) {
    x->var = VR_INT;
    vdir_alloc(x, 1);
    x->kinds[0] = VK_INT;
  } else {
    uw ar = value_arity(v);
    if (ar) {
      x->var = VR_SOA;
      x->eltid = TID(v);
      x->elvar = ((hdr_t *)v)->var;
      vdir_alloc(x, ar);
      for (uw k = 0; k < ar; k++) {
        V f = *(V *)((char *)v + 8 + k * sizeof(uw));
        x->kinds[k] = ISINT(f) ? VK_INT : VK_BOX;
      }
    } else {
      x->var = VR_BOX;
      vdir_alloc(x, 1);
    }
  }
  for (uw k = 0; k < x->ncols; k++) x->cols[k] = col_new();
}

/* The kind was a guess from the first value, and an Int has no largest value:
 * the first T_BIGINT makes the column WIDE (vec_layout.h). It never goes back;
 * a map or a fromList builds a new column and guesses again. */
static void put_cell(vec_t *x, uw k, uw i, V f) {
  uint8_t kind = x->kinds[k];
  /* Float columns store the V verbatim: IEEE bits on RV64, a pointer to
   * a numeric leaf on RV32. Width comes from the declaration. */
  if (kind != VK_INT && kind != VK_WIDE) { *vl_slot(x->cols[k], i) = (uw)f; return; }
  if (!ISINT(f)) {
    if (!ISPTR(f) || TID(f) != T_BIGINT)
      fpr_cpanic("Vector: Int column got a non-Int (layout is fixed by the first push or by Vector.Lin.newAs)");
    x->kinds[k] = VK_WIDE;
    if (VREP(x) == VR_INT) x->var = VR_WIDE;
  }
  *vl_slot(x->cols[k], i) = vcell_word(VK_WIDE, f);
}

static V get_cell(vec_t *x, uw k, uw i) {
  uw w = *vl_slot(x->cols[k], i);
  return x->kinds[k] == VK_INT ? TAG((sw)w) : vcell_value(x->kinds[k], w);
}

/* A compiled column loop's result that is not a small Int (Codegen.Kernel): the
 * column goes WIDE under the loop, which carries on with the rows it has left. */
V fpr_vec_put_large(uw k, uw i, V f, V vec) { put_cell((vec_t *)vec, k, i, f); return vec; }

/* Vector.newAs spec -- DECLARE the column layout instead of inferring it.
 * One char per column: 'i' Int (raw, tagged on read), 'd' F64, 's' F32
 * (both raw float bits), 'b' boxed (any V).  One char = a flat vector;
 * multiple chars = an SoA vector; parentheses describe nested products.
 *
 *   Vector.newAs "d"    a Vector of F64        (raw contiguous doubles)
 *   Vector.newAs "iddd" SoA rows (Int, F64, F64, F64)
 *
 * This exists because floats are raw bits: the first-push rule that
 * classifies Int/tuple/boxed cannot see a float at all, and guessing
 * would dereference a double as an object header.  Declaring is the
 * honest fix, and it doubles as the hook the specialized column loops
 * read to pick float instructions. */
static uint8_t layout_kind(char c) {
  switch (c) {
    case 'i': return VK_INT; case 'd': return VK_F64;
    case 's': return VK_F32; case 'b': return VK_BOX;
    default: fpr_cpanic("Vector.Lin.newAs: invalid layout leaf");
  }
  return VK_BOX;
}
/* Parse bounded, finite products without C recursion. The descriptor
 * comes from checked types, but malformed internal/foreign evidence still
 * fails loudly before any element is inspected. */
static void tree_layout(vec_t *x, str_t *sp) {
  uw leaves = 0;
  for (uw i=0; i<sp->len; i++) if (sp->bytes[i] != '(' && sp->bytes[i] != ')') {
    (void)layout_kind(sp->bytes[i]); leaves++;
  }
  vdir_alloc(x, leaves);
  x->shape = (vec_shape_t *)fpr_alloc_bulk(sp->len * sizeof(vec_shape_t));
  uw *stack = (uw *)fpr_alloc_raw(sp->len * sizeof(uw));
  uw depth=0, col=0, nodes=0, roots=0;
  for (uw i=0; i<sp->len; i++) {
    char c=sp->bytes[i];
    if (c == ')') { if (!depth) fpr_cpanic("Vector.Lin.newAs: unmatched product close"); depth--; continue; }
    uw n=nodes++;
    if (depth) x->shape[stack[depth-1]].arity++; else roots++;
    x->shape[n] = (vec_shape_t){0,0,0,VS_PRODUCT};
    if (c == '(') stack[depth++]=n;
    else { x->shape[n].column=col; x->kinds[col++]=layout_kind(c); }
  }
  if (depth || roots != 1) fpr_cpanic("Vector.Lin.newAs: malformed product layout");
  for (uw n=0; n<nodes; n++) if (x->shape[n].column == VS_PRODUCT && !x->shape[n].arity)
    fpr_cpanic("Vector.Lin.newAs: empty product layout");
  fpr_free_raw((V)stack);
  x->shape_len=nodes; x->var=VR_TREE;
  for (uw k=0; k<x->ncols; k++) x->cols[k]=col_new();
}
static V h_newAs(V specv) {
  if (!ISPTR(specv) || TID(specv) != T_STR)
    fpr_cpanic("Vector.Lin.newAs: spec must be a String like \"d\" or \"iddd\"");
  str_t *sp = (str_t *)specv;
  if (sp->len == 0) return h_new(V_UNIT); /* inferred non-float evidence */
  if (sp->len >= (uw)(T_TUPN_END - T_TUPN))
    fpr_cpanic("Vector.Lin.newAs: spec must name at least one column");
  vec_t *x = (vec_t *)h_new(V_UNIT);
  if (sp->bytes[0] == '(') { tree_layout(x, sp); return (V)x; }
  vdir_alloc(x, sp->len);
  for (uw k = 0; k < sp->len; k++) {
    switch (sp->bytes[k]) {
      case 'i': x->kinds[k] = VK_INT; break;
      case 'd': x->kinds[k] = VK_F64; break;
      case 's': x->kinds[k] = VK_F32; break;
      case 'b': x->kinds[k] = VK_BOX; break;
      default: fpr_cpanic("Vector.Lin.newAs: spec chars are i (Int), d (F64), s (F32), b (boxed)");
    }
  }
  if (sp->len == 1) {
    x->var = VK_FLOAT(x->kinds[0]) ? VR_FLT : (VK_RAW(x->kinds[0]) ? VR_INT : VR_BOX);
  } else {
    /* the KINDS are declared; the element identity (a tuple or a record
     * shape of that many fields) is taken from the first value pushed,
     * so one declared layout serves tuples and records alike */
    x->var = VR_SOA;
    x->eltid = 0;
    x->elvar = 0;
  }
  for (uw k = 0; k < x->ncols; k++) x->cols[k] = col_new();
  return (V)x;
}

/* an EMPTY vector with the same declared layout -- what map/filter must
 * build for a declared (float-bearing) source, since h_new + first-push
 * inference cannot recover a float layout from a float value. */
static V h_new_like(vec_t *src) {
  vec_t *x = (vec_t *)h_new(V_UNIT);
  vdir_like(x, src);
  for (uw k = 0; k < x->ncols; k++) x->cols[k] = col_new();
  return (V)x;
}

static void tree_put(vec_t *x, uw *cursor, uw row, V value) {
  vec_shape_t *n=&x->shape[(*cursor)++];
  if (n->column != VS_PRODUCT) { put_cell(x,n->column,row,value); return; }
  if (!ISPTR(value) || value_arity(value) != n->arity)
    fpr_cpanic("Vector: nested product shape differs from declared layout");
  if (!n->tid) { n->tid=TID(value); n->var=((hdr_t *)value)->var; }
  if (n->tid != TID(value) || n->var != ((hdr_t *)value)->var)
    fpr_cpanic("Vector: nested product identity differs from first push");
  for (uw k=0; k<n->arity; k++) tree_put(x,cursor,row,*(V *)((char *)value+8+k*sizeof(uw)));
}
static V tree_get(vec_t *x, uw *cursor, uw row) {
  vec_shape_t *n=&x->shape[(*cursor)++];
  if (n->column != VS_PRODUCT) return get_cell(x,n->column,row);
  hdr_t *v=(hdr_t *)fpr_alloc(8+n->arity*sizeof(uw));
  v->tid=(uint32_t)n->tid; v->var=(uint32_t)n->var;
  for (uw k=0; k<n->arity; k++) *(V *)((char *)v+8+k*sizeof(uw))=tree_get(x,cursor,row);
  return (V)v;
}
static V h_push(V v, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.push: not a Vector");
  if (VREP(x) == VR_UNSET) fix_layout(x, v);
  for (uw k = 0; k < x->ncols; k++)
    if (x->len == x->cols[k]->cap) col_grow(x->cols[k]);
  switch (VREP(x)) {
    case VR_TREE: { uw cursor=0; tree_put(x,&cursor,x->len,v); break; }
    case VR_INT:
    case VR_WIDE:
      put_cell(x, 0, x->len, v);
      break;
    case VR_FLT: /* declared width; the value carries no evidence */
      put_cell(x, 0, x->len, v);
      break;
    case VR_BOX:
      put_cell(x, 0, x->len, v);
      break;
    case VR_SOA: {
      if (x->eltid == 0 && ISPTR(v) && value_arity(v) == x->ncols) {
        x->eltid = TID(v); /* a declared layout meets its first value */
        x->elvar = ((hdr_t *)v)->var;
      }
      if (!ISPTR(v) || TID(v) != x->eltid)
        fpr_cpanic("Vector.Lin.push: tuple shape differs from first push (or from the declared column count)");
      for (uw k = 0; k < x->ncols; k++)
        put_cell(x, k, x->len, *(V *)((char *)v + 8 + k * sizeof(uw)));
      break;
    }
  }
  x->len++;
  return (V)x;
}

/* reconstruct row i as a value — the deliberately slower escape hatch */
static V row_at(vec_t *x, uw i) {
  switch (VREP(x)) {
    case VR_TREE: { uw cursor=0; return tree_get(x,&cursor,i); }
    case VR_INT:
    case VR_WIDE:
    case VR_FLT:
    case VR_BOX:
      return get_cell(x, 0, i);
    default: {
      hdr_t *t = (hdr_t *)fpr_alloc(8 + x->ncols * sizeof(uw));
      t->tid = (uint32_t)x->eltid;
      t->var = (uint32_t)x->elvar;
      for (uw k = 0; k < x->ncols; k++)
        *(V *)((char *)t + 8 + k * sizeof(uw)) = get_cell(x, k, i);
      return (V)t;
    }
  }
}

static V mktup2(V a, V b) {
  hdr_t *t = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
  t->tid = T_TUP2;
  t->var = 0;
  *(V *)((char *)t + 8) = a;
  *(V *)((char *)t + 8 + sizeof(uw)) = b;
  return (V)t;
}

static V h_len(V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.len: not a Vector");
  return mktup2(TAG((sw)x->len), (V)x);
}

/* 0-based, like `!` and every position (docs/2026-10-02-ZERO-BASED.md).  An
 * index that is not below len, or not even a small Int, is the caller's own
 * mistake: a trap that names it, which ends the actor and not the program. */
static inline uw vindex(V iv, uw len, const char *who) {
  if (!ISINT(iv) || UNTAG(iv) < 0 || (uw)UNTAG(iv) >= len) fpr_trap_at(who, iv, len);
  return (uw)UNTAG(iv);
}
static V h_get(V iv, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.get: not a Vector");
  return mktup2(row_at(x, vindex(iv, x->len, "Vector.Lin.get")), (V)x);
}

static V h_set(V iv, V v, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.set: not a Vector");
  uw i = vindex(iv, x->len, "Vector.Lin.set");
  switch (VREP(x)) {
    case VR_TREE: { uw cursor=0; tree_put(x,&cursor,(uw)i,v); break; }
    case VR_INT:
    case VR_WIDE:
    case VR_FLT:
    case VR_BOX:
      put_cell(x, 0, (uw)i, v);
      break;
    default:
      if (x->eltid == 0 && ISPTR(v) && value_arity(v) == x->ncols) {
        x->eltid = TID(v);
        x->elvar = ((hdr_t *)v)->var;
      }
      if (!ISPTR(v) || TID(v) != x->eltid) fpr_cpanic("Vector.Lin.set: tuple shape differs");
      for (uw k = 0; k < x->ncols; k++)
        put_cell(x, k, (uw)i, *(V *)((char *)v + 8 + k * sizeof(uw)));
  }
  return (V)x;
}

static void vfree(vec_t *x) {
  for (uw k = 0; k < x->ncols; k++)
    if (x->cols[k]) col_free(x->cols[k]);
  vdir_free(x);
  fpr_free((V)x);
}

static V h_free(V vec) {
  vfree(vchk(vec, "Vector.Lin.free: not a Vector"));
  return V_UNIT;
}

/* ---- schemes: the generic (interpreted) tier -------------------------
 * These exist so EVERY well-typed program runs; the compiler's
 * specialized column loops (Codegen.hs) shadow them per call site when
 * the element function is statically known and arithmetic-only, and
 * TAIL-CALL BACK IN here when a runtime layout guard fails.  Exported
 * under stable direct names for exactly that fallback path. */

V fpr_vec_map(V f, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.map: not a Vector");
  /* This runtime entry implements the same-element map: checked source
   * calls preserve the element type and therefore its float layout.
   * Type-changing maps are lowered to mapAs with output layout evidence. */
  V out = vhas_float(x) ? h_new_like(x) : h_new(V_UNIT);
  for (uw i = 0; i < x->len; i++) out = h_push(fpr_apply(f, row_at(x, i)), out);
  vfree(x); /* consumed input */
  return out;
}

/* Type-changing maps: the compiler supplies the OUTPUT layout rather than
 * inheriting the input's float widths. Empty spec uses first-push layout
 * inference, admitted only for a statically known non-float output type. */
static V h_mapAs(V spec, V f, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.map: not a Vector");
  str_t *sp = (str_t *)spec;
  V out = sp->len ? h_newAs(spec) : h_new(V_UNIT);
  for (uw i = 0; i < x->len; i++) out = h_push(fpr_apply(f, row_at(x, i)), out);
  vfree(x);
  return out;
}

/* filter is EAGER COMPACTION today: the kept rows slide down in place
 * with two cursors and len shrinks -- zero allocation, later scans
 * stay dense.  2026-08-25-MEMORY.md v2 names the branch-light end-state (a mask
 * column that scans fuse, compaction deferred to Vector.compact or
 * Sys.poolReset); until that lands with the mask-fusing loops, eager
 * compaction is the correct simple thing.  Capacity beyond the new
 * length stays attached (it recycles with the column).  In-place is
 * sound unconditionally now: no CoW, one owner, real copies. */
V fpr_vec_filter(V f, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.filter: not a Vector");
  uw j = 0;
  for (uw i = 0; i < x->len; i++) {
    V row = row_at(x, i);
    V keep = fpr_apply(f, row);
    if (BOOL_VAL(keep)) {
      if (j != i)
        for (uw k = 0; k < x->ncols; k++)
          *vl_slot(x->cols[k], j) = *vl_slot(x->cols[k], i);
      j++;
    }
  }
  x->len = j;
  return (V)x;
}

V fpr_vec_fold(V f, V z, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.fold: not a Vector");
  V acc = z;
  for (uw i = 0; i < x->len; i++) {
    /* fpr_apply2 builds no intermediate PAP when f takes two more
     * arguments, and frees the one it builds otherwise: an immortal
     * actor's generic-tier fold must not bleed one per element */
    acc = fpr_apply2(f, acc, row_at(x, i));
  }
  return mktup2(acc, (V)x);
}

static V h_fromList(V xs) {
  V out = h_new(V_UNIT);
  while (ISPTR(xs) && TID(xs) == T_LIST && ((hdr_t *)xs)->var == 1) {
    out = h_push(*(V *)((char *)xs + 8), out);
    xs = *(V *)((char *)xs + 8 + sizeof(uw));
  }
  return out;
}

static V h_fromListAs(V spec, V xs) {
  V out = h_newAs(spec);
  while (ISPTR(xs) && TID(xs) == T_LIST && ((hdr_t *)xs)->var == 1) {
    out = h_push(*(V *)((char *)xs + 8), out);
    xs = *(V *)((char *)xs + 8 + sizeof(uw));
  }
  return out;
}

static V h_toList(V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.toList: not a Vector");
  V acc = V_NIL;
  for (uw i = x->len; i > 0; i--) {
    hdr_t *c = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
    c->tid = T_LIST;
    c->var = 1;
    *(V *)((char *)c + 8) = row_at(x, i - 1);
    *(V *)((char *)c + 8 + sizeof(uw)) = acc;
    acc = (V)c;
  }
  vfree(x); /* consumed input */
  return acc;
}

/* split after element n: (first n, rest).  Both halves are FRESH vectors
 * (each hart sorts its own — a shared block chain would put two writers
 * on one ring, which this design never allows); the original is consumed
 * (linearity: the caller no longer owns it). */
static V h_split(V nv, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.split: not a Vector");
  sw n = fpr_int_near(nv);
  n = n < 0 ? 0 : (uw)n > x->len ? (sw)x->len : n;
  V lo = vhas_float(x) ? h_new_like(x) : h_new(V_UNIT);
  V hi = vhas_float(x) ? h_new_like(x) : h_new(V_UNIT);
  for (uw i = 0; i < (uw)n; i++) lo = h_push(row_at(x, i), lo);
  for (uw i = (uw)n; i < x->len; i++) hi = h_push(row_at(x, i), hi);
  vfree(x); /* consumed input */
  return mktup2(lo, hi);
}

/* ---- the discoverable-symbol table ------------------------------------ */
FPR_FN(fpr_g_Vector_x2eLin_x2enew, h_new, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2epush, h_push, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2elen, h_len, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2eget, h_get, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eset, h_set, 3);
/* get/set had second names, at/put: the 0-based pair while get/set were
 * 1-based.  Since the whole system went 0-based (docs/2026-10-02-ZERO-BASED.md)
 * the two pairs were one, and the second names were removed before the 1.0
 * freeze (pre-1.0 audit N5): the compiler refuses them with the name to write. */
/* The same two reads WITHOUT the (value, handle) pair.  The compiler
 * (Core.Typed.VectorRead) calls these where the pair is taken apart at once,
 * `(x, v2) = Vector.Lin.get i v`: the handle returned is always the one passed
 * in, so v2 is v and the 48-byte tuple was all that was allocated --
 * per element read, in every vector loop.  Same checks, same messages. */
static V h_peek_get(V iv, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.get: not a Vector");
  return row_at(x, vindex(iv, x->len, "Vector.Lin.get"));
}
static V h_peek_len(V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.len: not a Vector");
  return TAG((sw)x->len);
}
FPR_FN(fpr_g__x24vec_x2eget, h_peek_get, 2);
/* the same reads under the names the compiler uses where the element's type
 * is Int or a float (Core.VectorRead): one entry, the type only tells the
 * inline path which column kind to expect */
FPR_FN(fpr_g__x24vec_x2eget_x2eint, h_peek_get, 2);
FPR_FN(fpr_g__x24vec_x2eget_x2efloat, h_peek_get, 2);
FPR_FN(fpr_g__x24vec_x2elen, h_peek_len, 1);
// a store named for its vector's element type (Core.VectorRead.storeNameAs): the same entries
FPR_FN(fpr_g__x24vec_x2eset_x2eint, h_set, 3);
FPR_FN(fpr_g__x24vec_x2eset_x2efloat, h_set, 3);
/* Vector.pack from n vec: the n Ints at [from, from+n) as the bytes of one
 * String, and the handle back.  This is what makes a Vector Int a byte
 * buffer: written in place by Vector.set, packed once, where a String built a
 * character at a time allocates a cell per character.  Every element packed
 * must be a byte; nothing is truncated. A vector that has held a large Int is
 * not one raw column any more and is read a cell at a time. */
static V h_pack(V fromv, V nv, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.pack: not a Vector");
  if (!ISINT(fromv) || !ISINT(nv)) fpr_trap_index("Vector.Lin.pack: range outside the vector", ISINT(fromv) ? nv : fromv, x->len);
  sw from = UNTAG(fromv), n = UNTAG(nv);
  if (from < 0 || n < 0 || (uw)from > x->len || (uw)n > x->len - (uw)from)
    fpr_trap_range("Vector.Lin.pack: range outside the vector", from < 0 || n < 0 ? (from < 0 ? from : n) : from + n, x->len);
  int raw = VREP(x) == VR_INT;
  if (n && !raw && VREP(x) != VR_WIDE && VREP(x) != VR_BOX) fpr_cpanic("Vector.Lin.pack: not a Vector of Int");
  str_t *s = (str_t *)fpr_alloc(sizeof(str_t) + (uw)n);
  s->tid = T_STR;
  s->var = 0;
  s->len = (uw)n;
  if (!raw) {
    for (uw i = 0; i < (uw)n; i++) {
      V b = get_cell(x, 0, (uw)from + i);
      if (!ISINT(b)) {
        if (!ISPTR(b) || TID(b) != T_BIGINT) fpr_cpanic("Vector.Lin.pack: not a Vector of Int");
        fpr_trap("Vector.Lin.pack: an Int outside the small range is not a byte (0..255)");
      }
      if ((uw)UNTAG(b) > 255) fpr_trap_num("Vector.Lin.pack: ", UNTAG(b), " is not a byte (0..255)");
      s->bytes[i] = (uint8_t)UNTAG(b);
    }
  } else if (n) {
    const uw *src = vl_slot(x->cols[0], (uw)from);
    uw seen = 0;
    for (uw i = 0; i < (uw)n; i++) { seen |= src[i]; s->bytes[i] = (uint8_t)src[i]; }
    if (seen > 255)
      for (uw i = 0; i < (uw)n; i++)
        if (src[i] > 255) fpr_trap_num("Vector.Lin.pack: ", (sw)src[i], " is not a byte (0..255)");
  }
  return mktup2((V)s, (V)x);
}
FPR_FN(fpr_g_Vector_x2eLin_x2epack, h_pack, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2emap, fpr_vec_map, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2emapAs, h_mapAs, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2efilter, fpr_vec_filter, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2efold, fpr_vec_fold, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2enewAs, h_newAs, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2erange, h_range, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2efromList, h_fromList, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2efromListAs, h_fromListAs, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2etoList, h_toList, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2efree, h_free, 1);

/* ---- the persistent Vector -------------------------------------------- */
/* `Vector a`: an immutable contiguous array, var = length, the elements as
 * V fields.  It is an ordinary value -- fpr_alloc, shared freely, copied out
 * of regions by the generic walkers -- and nothing writes it after it is
 * built: set and push copy.  `Vector 1 a` (above) is the in-place one. */
#define PVEC_MAX ((uw)0xffffffffu)
static V pvec_alloc(uw n, const char *who) {
  if (n > PVEC_MAX || n > (~(uw)0 - 8) / sizeof(V)) fpr_cpanic(who);
  hdr_t *h = (hdr_t *)fpr_alloc(8 + n * sizeof(V));
  h->tid = T_PVEC;
  h->var = (uint32_t)n;
  return (V)h;
}
static inline V *pvec_items(V v) { return (V *)((char *)v + 8); }
static inline uw pvec_chk(V v, const char *who) {
  if (!ISPTR(v) || TID(v) != T_PVEC) fpr_cpanic(who);
  return ((hdr_t *)v)->var;
}
static V p_fromList(V xs) {
  uw n = 0;
  for (V c = xs; ISPTR(c) && TID(c) == T_LIST && ((hdr_t *)c)->var == 1; c = *(V *)((char *)c + 8 + sizeof(uw))) n++;
  V out = pvec_alloc(n, "Vector.fromList: length out of range");
  V *it = pvec_items(out);
  uw i = 0;
  for (V c = xs; i < n; c = *(V *)((char *)c + 8 + sizeof(uw))) it[i++] = *(V *)((char *)c + 8);
  return out;
}
static V p_toList(V v) {
  uw n = pvec_chk(v, "Vector.toList: not a Vector");
  V acc = V_NIL;
  for (uw i = n; i > 0; i--) {
    hdr_t *c = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
    c->tid = T_LIST;
    c->var = 1;
    *(V *)((char *)c + 8) = pvec_items(v)[i - 1];
    *(V *)((char *)c + 8 + sizeof(uw)) = acc;
    acc = (V)c;
  }
  return acc;
}
static V p_len(V v) { return TAG((sw)pvec_chk(v, "Vector.len: not a Vector")); }
static V p_get(V iv, V v) {
  uw n = pvec_chk(v, "Vector.get: not a Vector");
  return pvec_items(v)[vindex(iv, n, "Vector.get")];
}
/* a copy with element i replaced; the original is unchanged */
static V p_set(V iv, V x, V v) {
  uw n = pvec_chk(v, "Vector.set: not a Vector");
  uw i = vindex(iv, n, "Vector.set");
  V out = pvec_alloc(n, "Vector.set: length out of range");
  if (n) __builtin_memcpy(pvec_items(out), pvec_items(v), n * sizeof(V));
  pvec_items(out)[i] = x;
  return out;
}
/* a copy one longer, x at the end */
static V p_push(V x, V v) {
  uw n = pvec_chk(v, "Vector.push: not a Vector");
  V out = pvec_alloc(n + 1, "Vector.push: length out of range");
  if (n) __builtin_memcpy(pvec_items(out), pvec_items(v), n * sizeof(V));
  pvec_items(out)[n] = x;
  return out;
}
/* Vector.Lin.freeze: the elements of a Vector 1, copied into a persistent
 * Vector; the linear one is consumed (released). */
static V p_freeze(V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.freeze: not a Vector 1");
  V out = pvec_alloc(x->len, "Vector.Lin.freeze: length out of range");
  for (uw i = 0; i < x->len; i++) pvec_items(out)[i] = row_at(x, i);
  vfree(x);
  return out;
}
static V p_map(V f, V v) {
  uw n = pvec_chk(v, "Vector.map: not a Vector");
  V out = pvec_alloc(n, "Vector.map: length out of range");
  for (uw i = 0; i < n; i++) pvec_items(out)[i] = fpr_apply(f, pvec_items(v)[i]);
  return out;
}
static V p_fold(V f, V acc, V v) {
  uw n = pvec_chk(v, "Vector.fold: not a Vector");
  for (uw i = 0; i < n; i++) acc = fpr_apply2(f, acc, pvec_items(v)[i]);
  return acc;
}
/* the kept elements, in order.  The cell is sized for all n; the slots past
 * the kept count stay zero, which no walker follows and == does not read. */
static V p_filter(V f, V v) {
  uw n = pvec_chk(v, "Vector.filter: not a Vector");
  V out = pvec_alloc(n, "Vector.filter: length out of range");
  uw k = 0;
  for (uw i = 0; i < n; i++) {
    V x = pvec_items(v)[i];
    if (BOOL_VAL(fpr_apply(f, x))) pvec_items(out)[k++] = x;
  }
  ((hdr_t *)out)->var = (uint32_t)k;
  return out;
}
FPR_FN(fpr_g_Vector_x2emap, p_map, 2);
FPR_FN(fpr_g_Vector_x2efold, p_fold, 3);
FPR_FN(fpr_g_Vector_x2efilter, p_filter, 2);
FPR_FN(fpr_g_Vector_x2efromList, p_fromList, 1);
FPR_FN(fpr_g_Vector_x2etoList, p_toList, 1);
FPR_FN(fpr_g_Vector_x2elen, p_len, 1);
FPR_FN(fpr_g_Vector_x2eget, p_get, 2);
FPR_FN(fpr_g_Vector_x2eset, p_set, 3);
FPR_FN(fpr_g_Vector_x2epush, p_push, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2efreeze, p_freeze, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2esplit, h_split, 2);
static V h_sortWith(V cmp, V vec); /* below, beside h_dup */
FPR_FN(fpr_g_sortVecWith, h_sortWith, 2);

/* ==== the numeric SIMD tier ============================================
 * Element-wise ops over ONE unboxed Int column, striding the raw block
 * words contiguously -- the loops below are exactly the shapes RVV/NEON
 * name (vadd.vx, vmul.vv, vmerge.vvm, vluxei, vmslt), written so the C
 * compiler's autovectorizer takes them on hosted targets.  Two vectors
 * of equal length share an IDENTICAL block partition (the directory is
 * index-structured), so zips pair blocks and stay contiguous.
 *
 * Linearity discipline: unary ops mutate in place and return the same
 * vector; zips mutate dst in place and CONSUME src (freed) -- dup first
 * if you need it again; gather/slice thread the read-only operand back
 * in a tuple; blend consumes mask and src.  Int column only: anything
 * else panics (this is the numeric tier, not the generic one).      */

/* the whole tier compiles under the full vectorizer regardless of the
 * build's baseline -O level: these loops ARE the SIMD, so the pragma is
 * part of the contract, not an optimization hint.
 *
 * What actually vectorizes today: adds, min/max, compares, ges, blend
 * and burst take SSE2/NEON lanes (paddq / cmgt / vmerge shapes).  The
 * 64-bit MULTIPLIES (axpb, zipMul) stay scalar on hosted baselines --
 * SSE has no 64-lane multiply below AVX-512, NEON none at all -- and
 * become vmul.vx/.vv at SEW=64 on the RVV target this tier is shaped
 * for.  Element width is the machine word by design (16.16 products
 * need the headroom); narrowing lanes to buy host multipliers would
 * trade away correctness for a benchmark. */
#pragma GCC push_options
#pragma GCC optimize("O3,tree-vectorize")

static vec_t *vnum(V v, const char *who) {
  vec_t *x = vchk(v, who);
  /* the integer SIMD tier (axpb/sar/minS/zipAdd/...) is Int-only: a
   * float vector is REFUSED here rather than reinterpreted, since its
   * words are IEEE bits and `a * p[i] + b` on them is nonsense.  Float
   * lanes are the compiler's specialized column loops (Codegen.hs) and
   * Vector.map over F64 -- not these fixed-function ops (v1). */
  if (x->len && VREP(x) != VR_INT)
    fpr_cpanic("SIMD tier: not a vector of small Ints (others: use Vector.Lin.map / the specialized loops)");
  return x;
}

/* Optional hosted GPU tier.  A strong backend definition may replace
 * this default.  It must leave the column untouched when returning
 * zero.  Contiguous columns: the hook takes the raw span directly. */
__attribute__((weak)) int fpr_gpu_vec_axpb(uw *col, uw len, sw a, sw b) {
  (void)col; (void)len; (void)a; (void)b;
  return 0;
}

__attribute__((weak)) int fpr_gpu_vec_fold_pair_sum(void *col0, void *col1,
                                                     uw len, sw seed, sw *out) {
  (void)col0; (void)col1; (void)len; (void)seed; (void)out;
  return 0;
}

/* The typed fold kernel's form of the hook: the tagged Int sum when the
   hook took the fold, 0 (not an Int) when it declined. */
V fpr_gpu_vec_fold_pair_sum_tagged(void *col0, void *col1, uw len, sw seed) {
  sw out;
  if (!fpr_gpu_vec_fold_pair_sum(col0, col1, len, seed, &out)) return 0;
  return (V)(((uw)out << 1) | 1);
}

static int gpu_axpb_exact(vec_t *x, sw a, sw b) {
  if (x->len < 65536 || a < INT32_MIN || a > INT32_MAX ||
      b < INT32_MIN || b > INT32_MAX)
    return 0;
  sw *p = (sw *)x->cols[0]->base;
  for (uw i = 0; i < x->len; i++) {
    if (p[i] < INT32_MIN || p[i] > INT32_MAX) return 0;
    int64_t product = (int64_t)(int32_t)a * (int64_t)(int32_t)p[i];
    if (product < INT32_MIN || product > INT32_MAX) return 0;
    int64_t result = product + (int64_t)(int32_t)b;
    if (result < INT32_MIN || result > INT32_MAX) return 0;
  }
  return fpr_gpu_vec_axpb(x->cols[0]->base, x->len, a, b);
}

/* one column, one contiguous run: sw *p over all n words */
#define VS_BLOCKS(x, BODY)                                           \
  do {                                                               \
    uw n = (x)->len;                                                 \
    sw *p = (sw *)(x)->cols[0]->base;                                \
    (void)p;                                                         \
    if (n) { BODY; }                                                 \
  } while (0)

/* The Int-only kernels below (iota .. burst) are registered as
 * Vector.Lin.Experimental.<name>, not Vector.Lin.<name>: they are outside the
 * 1.0 API (audit N5, 15 Dec 2026). The symbol is the mangled source name, so
 * renaming the source name renames it here and in the builtin table together;
 * a C-only alias would let the old spelling link without the compiler knowing. */
static V h_iota(V nv) {
  if (!ISINT(nv) && !fpr_int_negative(nv)) fpr_trap("Vector.Lin.Experimental.iota: more elements than a vector holds");
  sw n = ISINT(nv) ? UNTAG(nv) : 0;
  V v = h_new(V_UNIT);
  for (sw i = 0; i < n; i++) v = h_push(TAG(i), v);
  return v;
}

/* sortVecWith (std/vector.fpr sortWith): a STABLE sort in place, by the same merge as List.sortWith
 * (runtime.c fpr_sort_perm; the same comparator protocol: `cmp b a`, b from
 * the later run, b first only when Less).  Each row is rebuilt ONCE as the
 * comparator's argument (a record row is one cell; scalars build nothing),
 * the merge sorts a permutation, and then every column is moved by it:
 * at most n * ceil(log2 n) comparisons, n + ncols * n word moves, and 3n
 * words of raw scratch returned before it answers.  Consumes and returns the
 * vector (linear: the handle comes back sorted). */
static V h_sortWith(V cmp, V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.sortWith: not a Vector");
  uw n = x->len;
  if (n < 2) return (V)x;
  if (n > (uw)-1 / (3 * sizeof(V))) fpr_cpanic("Vector.Lin.sortWith: length out of range");
  V *keys = (V *)fpr_alloc_raw((V)(3 * n * sizeof(V)));
  uw *idx = (uw *)(keys + n), *tmp = idx + n;
  for (uw i = 0; i < n; i++) keys[i] = row_at(x, i);
  uw *perm = fpr_sort_perm(cmp, keys, idx, tmp, n);
  uw *spare = perm == idx ? tmp : idx; /* the other n words */
  for (uw k = 0; k < x->ncols; k++) {
    uw *base = x->cols[k]->base;
    for (uw i = 0; i < n; i++) spare[i] = base[perm[i]];
    __builtin_memcpy(base, spare, n * sizeof(uw));
  }
  fpr_free_raw((V)keys);
  return (V)x;
}

static V h_dup(V vec) {
  vec_t *x = vchk(vec, "Vector.Lin.dup: not a Vector");
  /* an HONEST copy (v2): two independent owners from this point --
   * the cost is visible at the dup, not smuggled into the next write */
  return mktup2((V)vcopy(x), (V)x);
}

/* Vector.copyInto src dst: overwrite dst in place with src's elements, reusing
 * dst's descriptor and column storage when the layout matches and capacity
 * suffices (zero bulk allocation on hot scratch-vector loops). */
static V h_copyInto(V srcv, V dstv) {
  vec_t *s = vchk(srcv, "Vector.Lin.copyInto: source is not a Vector");
  vec_t *d = vchk(dstv, "Vector.Lin.copyInto: destination is not a Vector");
  if (s == d) return mktup2(srcv, dstv);
  if (VREP(s) == VR_UNSET) {
    d->len = 0;
    return mktup2(srcv, dstv);
  }
  /* Fast path: matching rep, column count, element identity, and column kinds */
  int same = (VREP(d) == VREP(s) && d->ncols == s->ncols && d->eltid == s->eltid
              && d->elvar == s->elvar && d->shape_len == s->shape_len);
  if (same) {
    for (uw k = 0; k < s->ncols; k++) {
      if (d->kinds[k] != s->kinds[k]) { same = 0; break; }
    }
  }
  if (!same) {
    for (uw k = 0; k < d->ncols; k++)
      if (d->cols[k]) col_free(d->cols[k]);
    vdir_free(d);
    vdir_like(d, s);
    for (uw k = 0; k < d->ncols; k++) d->cols[k] = col_new();
  }
  uw n = s->len;
  for (uw k = 0; k < s->ncols; k++) {
    col_t *dc = d->cols[k];
    if (dc->cap < n) {
      if (n > COL_CAP_MAX) fpr_cpanic("Vector: capacity out of range");
      while (dc->cap < n) col_grow(dc);
    }
    if (n) __builtin_memcpy(dc->base, s->cols[k]->base, n * sizeof(uw));
  }
  d->len = n;
  return mktup2(srcv, dstv);
}

static V h_axpb(V av, V bv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.axpb: not a Vector");
  sw a = UNTAG(av), b = UNTAG(bv);
  if (gpu_axpb_exact(x, a, b)) return (V)x;
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = a * p[i] + b; });
  return (V)x;
}

static V h_sar(V kv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.shr: not a Vector");
  sw k = UNTAG(kv);
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] >>= k; });
  return (V)x;
}

static V h_minS(V kv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.minS: not a Vector");
  sw k = UNTAG(kv);
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = p[i] < k ? p[i] : k; });
  return (V)x;
}

static V h_maxS(V kv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.maxS: not a Vector");
  sw k = UNTAG(kv);
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = p[i] > k ? p[i] : k; });
  return (V)x;
}

static V h_ges(V kv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.ges: not a Vector");
  sw k = UNTAG(kv);
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = p[i] >= k; });
  return (V)x;
}

/* zips: dst op= src, one contiguous run each */
static vec_t *vzip2(V dv, V sv, const char *who) {
  vec_t *d = vnum(dv, who), *s = vnum(sv, who);
  if (d->len != s->len) fpr_trap("SIMD tier: zip length mismatch");
  return s;
}
#define VS_ZIP(dv, sv, WHO, EXPR)                                            \
  do {                                                                       \
    vec_t *_d = vnum(dv, WHO), *_s = vzip2(dv, sv, WHO);             \
    uw _n = _d->len;                                                         \
    sw *p = (sw *)_d->cols[0]->base, *q = (sw *)_s->cols[0]->base;           \
    for (uw _i = 0; _i < _n; _i++) { sw A = p[_i], B = q[_i]; p[_i] = (EXPR); } \
    vfree(_s);                                                               \
    return (V)_d;                                                            \
  } while (0)

static V h_zipAdd(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipAdd", A + B); }
static V h_zipMul(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipMul", A * B); }
static V h_zipMin(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipMin", A < B ? A : B); }
static V h_zipLt(V dv, V sv)  { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipLt", A < B); }
/* A divisor of 0 stops the actor, as `/` does: it answered 0 until 2026-12-25,
 * which hid the mistake (v1.0 semantics §7). */
static sw zip_div(sw a, sw b) {
  if (b == 0) fpr_trap("precondition violated: Vector.Lin.Experimental.zipDiv requires (divisor != 0)");
  return a / b;
}
static V h_zipDiv(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipDiv", zip_div(A, B)); }

/* gather: idx[i] := src[idx[i]]; src threads back. An index outside src stops
 * the actor, as every other index does: it answered 0 until 2026-12-25. */
static V h_gather(V iv, V sv) {
  vec_t *x = vnum(iv, "Vector.Lin.Experimental.gather: not a Vector");
  vec_t *s = vnum(sv, "Vector.Lin.Experimental.gather: not a Vector");
  VS_BLOCKS(x, {
    for (uw i = 0; i < n; i++) {
      sw ix = p[i];
      if (ix < 0 || (uw)ix >= s->len) fpr_trap_at_n("Vector.Lin.Experimental.gather", ix, s->len);
      p[i] = *(sw *)vl_slot(s->cols[0], (uw)ix);
    }
  });
  return mktup2((V)x, (V)s);
}

/* blend: dst[i] := mask[i] ? src[i] : dst[i]; mask and src consumed */
static V h_blend(V mv, V sv, V dv) {
  vec_t *m = vnum(mv, "Vector.Lin.Experimental.blend: not a Vector");
  vec_t *s = vnum(sv, "Vector.Lin.Experimental.blend: not a Vector");
  vec_t *d = vnum(dv, "Vector.Lin.Experimental.blend: not a Vector");
  if (m->len != d->len || s->len != d->len) fpr_trap("Vector.Lin.Experimental.blend: length mismatch");
  {
    uw n = d->len;
    sw *pd = (sw *)d->cols[0]->base, *pm = (sw *)m->cols[0]->base,
       *ps = (sw *)s->cols[0]->base;
    for (uw i = 0; i < n; i++) pd[i] = pm[i] ? ps[i] : pd[i];
  }
  vfree(m); vfree(s);
  return (V)d;
}

/* Copy an independently owned range, preserving nested layouts and boxed
 * element descriptors. Actor message transport handles transitive ownership. */
static V par_split_tail(V nv, V vec) {
  vec_t *x = vchk(vec, "parMap: expected vector");
  uw n = (uw)UNTAG(nv);
  if (n > x->len) fpr_trap("parMap: invalid chunk length");
  vec_t *tail = vcopy_range(x, x->len - n, n);
  x->len -= n;
  return mktup2((V)tail, vec);
}
FPR_FN(fpr_g_Par_x2esplitTail, par_split_tail, 2);

/* slice: fresh copy of [off, off+n) (0-based); original threads back */
static V h_slice(V ov, V nv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.slice: not a Vector");
  if (!ISINT(ov) || !ISINT(nv)) fpr_cpanic("Vector.Lin.Experimental.slice: bounds not Ints");
  sw off = UNTAG(ov), n = UNTAG(nv);
  if (off < 0 || n < 0 || (uw)(off + n) > x->len) fpr_cpanic("Vector.Lin.Experimental.slice: out of range");
  V c = h_new(V_UNIT);
  for (sw i = 0; i < n; i++) c = h_push(TAG(*(sw *)vl_slot(x->cols[0], (uw)(off + i))), c);
  return mktup2(c, (V)x);
}

/* burst: dst[off..] := src, contiguously; src consumed */
static V h_burst(V ov, V sv, V dv) {
  vec_t *s = vnum(sv, "Vector.Lin.Experimental.burst: not a Vector");
  vec_t *d = vnum(dv, "Vector.Lin.Experimental.burst: not a Vector");
  if (!ISINT(ov)) fpr_cpanic("Vector.Lin.Experimental.burst: offset not an Int");
  sw off = UNTAG(ov);
  if (off < 0 || (uw)off + s->len > d->len) fpr_cpanic("Vector.Lin.Experimental.burst: out of range");
  VS_BLOCKS(s, {
    sw *pd = (sw *)d->cols[0]->base + off;
    for (uw i = 0; i < n; i++) pd[i] = p[i];
  });
  vfree(s);
  return (V)d;
}

/* ---- the DDA lanes: subtract, compare-equal, max, abs, scalar-eq ----
 * Voxel traversal needs per-lane axis selection (which tMax is smallest),
 * per-lane sign handling, and per-lane block-id tests; these are the
 * remaining shapes for that (vsub.vv, vmseq.vv/.vx, vmax.vv). */

static V h_zipSub(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipSub", A - B); }
static V h_zipEq(V dv, V sv)  { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipEq", A == B); }
static V h_zipMax(V dv, V sv) { VS_ZIP(dv, sv, "Vector.Lin.Experimental.zipMax", A > B ? A : B); }

static V h_absv(V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.absv: not a Vector");
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = p[i] < 0 ? -p[i] : p[i]; });
  return (V)x;
}

static V h_eqS(V kv, V vec) {
  vec_t *x = vnum(vec, "Vector.Lin.Experimental.eqS: not a Vector");
  sw k = UNTAG(kv);
  VS_BLOCKS(x, { for (uw i = 0; i < n; i++) p[i] = p[i] == k; });
  return (V)x;
}

#pragma GCC pop_options

FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eiota, h_iota, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2edup, h_dup, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2ecopyInto, h_copyInto, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eaxpb, h_axpb, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eshr, h_sar, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eminS, h_minS, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2emaxS, h_maxS, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eges, h_ges, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipAdd, h_zipAdd, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipMul, h_zipMul, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipMin, h_zipMin, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipLt, h_zipLt, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipDiv, h_zipDiv, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2egather, h_gather, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eblend, h_blend, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eslice, h_slice, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eburst, h_burst, 3);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipSub, h_zipSub, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipEq, h_zipEq, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2ezipMax, h_zipMax, 2);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eabsv, h_absv, 1);
FPR_FN(fpr_g_Vector_x2eLin_x2eExperimental_x2eeqS, h_eqS, 2);

/* ==== MapLin: the LINEAR hash table (std/map.fpr: Map 1) ====================
 * docs/2026-11-10-MUTMAP.md.  A MapLin is a vec_t with rep VR_MAP and three
 * columns -- 0: the stored hash (raw; 0 = an empty slot, otherwise the key's
 * hash with the top bit set), 1: the key (raw Int, or a boxed String),
 * 2: the value (boxed) -- open addressing with LINEAR probing over a
 * power-of-two number of slots (`len`), at most 3/4 full, removal by
 * backward shift (no tombstones, so a probe never passes more than the
 * cluster it is in).  eltid counts the entries, elvar is the key kind.
 *
 * It is a vec_t so that everything that already moves, copies, bounds and
 * releases a Vector does the same to a MapLin with no new case: the deep
 * copier (send, keep, Sys.loop's boundary refusal), the region/bulk storage
 * rule, and the release path.  Empty slots hold TAG(0) in the boxed columns,
 * which every walker reads as an Int.
 *
 * LINEARITY is what makes the in-place writes sound (`MapLin 1 k v` in the
 * prelude): nothing else can hold the old version.  Every operation consumes
 * the map and hands the same handle back.
 *
 * Costs (compiler/Cost.hs, the mapLin* rules): with C = the capacity before
 * the call and |k| the key's length, one probe sequence visits at most C
 * slots and compares a key only where the stored hash is equal; growth
 * (a doubling) re-places every entry by its STORED hash, never rehashing a
 * key, and is charged to the insert that triggers it, as Vector's push. *
 * A loop region moves a MapLin whose table is in the base pool by its handle
 * and copies only the boxed keys and values it would free, back into their
 * slots (runtime.c, map_inplace). */
#define MM_KINT 1u
#define MM_KSTR 2u
#define MM_TOP ((uw)1 << (sizeof(uw) * 8 - 1))
#define MM_MIN 8u
/* elvar: bits 0-1 the key kind; bit 2 set on a FIXED map (std/fixedmap),
 * whose entry limit n sits in the bits above.  A fixed map never grows: its
 * slot count is fixed at creation (n entries at load <= 3/4), and an insert
 * of a new key into a map already holding n entries is refused (the caller
 * gets None and the map back; docs/2026-11-10-MUTMAP.md, Fixed capacity). */
#define MM_FIXED 4u
#define MM_KIND(x) ((x)->elvar & 3u)
#define MM_ISFIXED(x) (((x)->elvar & MM_FIXED) != 0)
#define MM_LIMIT(x) ((x)->elvar >> 3)

/* ---- the hashes: deterministic, unseeded, not cryptographic -------------
 * 64-bit words: Int keys go through splitmix64's finalizer (a bijection, so
 * distinct small Ints never collide before the slot mask; a T_BIGINT is hashed
 * by its low word, as in Sol, and may); String bytes through
 * XXH64's single-lane round and avalanche (8-byte words, then 4, then
 * bytes), with seed 0 and the length mixed in first.  Only 64x64->64
 * multiplies: no 128-bit product, so no libgcc call on bare metal.
 * 32-bit words (RV32): murmur3's fmix32 for Ints and murmur3_32 for bytes,
 * 32-bit multiplies only.  The hash is part of nothing observable except
 * slot order and strHash/intHash themselves; a fixed hash can be flooded by
 * chosen keys (see the doc), which costs probes, never correctness. */
#if UINTPTR_MAX > 0xFFFFFFFFu
static inline uw mm_rotl(uw x, unsigned r) { return (x << r) | (x >> (64 - r)); }
static uw mm_int_hash(sw k) {
  uw z = (uw)k + 0x9E3779B97F4A7C15ull;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
  return z ^ (z >> 31);
}
#define XP1 0x9E3779B185EBCA87ull
#define XP2 0xC2B2AE3D27D4EB4Full
#define XP3 0x165667B19E3779F9ull
#define XP4 0x85EBCA77C2B2AE63ull
#define XP5 0x27D4EB2F165667C5ull
/* the little-endian word at p: one load where the target is little-endian
 * (the shifts are what the hash means; gcc did not fuse them into a load) */
static inline uw mm_le64(const uint8_t *p) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
  uint64_t w; __builtin_memcpy(&w, p, 8); return (uw)w;
#else
  uw w = 0;
  for (unsigned b = 0; b < 8; b++) w |= (uw)p[b] << (8 * b);
  return w;
#endif
}
static inline uw mm_le32(const uint8_t *p) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
  uint32_t w; __builtin_memcpy(&w, p, 4); return (uw)w;
#else
  uw w = 0;
  for (unsigned b = 0; b < 4; b++) w |= (uw)p[b] << (8 * b);
  return w;
#endif
}
static uw mm_bytes_hash(const uint8_t *p, uw n) {
  uw h = XP5 + n, i = 0;
  for (; i + 8 <= n; i += 8) {
    uw w = mm_le64(p + i);
    w *= XP2; w = mm_rotl(w, 31); w *= XP1;
    h ^= w; h = mm_rotl(h, 27) * XP1 + XP4;
  }
  if (i + 4 <= n) {
    uw w = mm_le32(p + i);
    h ^= w * XP1; h = mm_rotl(h, 23) * XP2 + XP3;
    i += 4;
  }
  for (; i < n; i++) { h ^= (uw)p[i] * XP5; h = mm_rotl(h, 11) * XP1; }
  h ^= h >> 33; h *= XP2; h ^= h >> 29; h *= XP3; h ^= h >> 32;
  return h;
}
#else
static inline uw mm_rotl(uw x, unsigned r) { return (x << r) | (x >> (32 - r)); }
static uw mm_fmix(uw h) {
  h ^= h >> 16; h *= 0x85EBCA6Bu; h ^= h >> 13; h *= 0xC2B2AE35u; h ^= h >> 16;
  return h;
}
static uw mm_int_hash(sw k) { return mm_fmix((uw)k + 0x9E3779B9u); }
static uw mm_bytes_hash(const uint8_t *p, uw n) {
  uw h = 0, i = 0;
  for (; i + 4 <= n; i += 4) {
    uw w = (uw)p[i] | (uw)p[i + 1] << 8 | (uw)p[i + 2] << 16 | (uw)p[i + 3] << 24;
    w *= 0xCC9E2D51u; w = mm_rotl(w, 15); w *= 0x1B873593u;
    h ^= w; h = mm_rotl(h, 13) * 5u + 0xE6546B64u;
  }
  uw w = 0;
  switch (n & 3) {
    case 3: w ^= (uw)p[i + 2] << 16; /* fallthrough */
    case 2: w ^= (uw)p[i + 1] << 8;  /* fallthrough */
    case 1: w ^= (uw)p[i]; w *= 0xCC9E2D51u; w = mm_rotl(w, 15); w *= 0x1B873593u; h ^= w;
  }
  return mm_fmix(h ^ n);
}
#endif

static uw mm_str_hash(V s) {
  if (!ISPTR(s) || TID(s) != T_STR) fpr_cpanic("strHash: not a String");
  str_t *t = (str_t *)s;
  return mm_bytes_hash(t->bytes, t->len);
}
/* strHash / intHash: the table's hashes as Ints, nonnegative (the top two
 * bits dropped so the result is a tagged Int on every word size) */
static V g_strHash(V s) { return TAG((sw)(mm_str_hash(s) >> 2)); }
/* the low word of an Int, in two's complement: what it is hashed by */
static inline sw mm_int_word(V k, const char *who) {
  if (ISINT(k)) return UNTAG(k);
  if (!ISPTR(k) || TID(k) != T_BIGINT) fpr_cpanic(who);
  const bigint_t *b = (const bigint_t *)k;
  uw lo = (uw)b->limbs[0];
  return (sw)(b->var ? (uw)0 - lo : lo);
}
static V g_intHash(V k) { return TAG((sw)(mm_int_hash(mm_int_word(k, "intHash: not an Int")) >> 2)); }

static vec_t *mchk(V m, const char *who) {
  vec_t *x = vchk(m, who);
  if (VREP(x) != VR_MAP) fpr_cpanic(who);
  return x;
}
/* a growing operation: never on a FixedMap.  The types keep the two apart;
 * this is the backstop for the rebinding type-check gap (the same role as
 * the key-kind check), so a fixed map is never grown silently. */
static vec_t *gchk(V m, const char *who) {
  vec_t *x = mchk(m, who);
  if (x->elvar & 4u) fpr_cpanic("Map 1: a growing operation got a FixedMap (a type error the checker missed)");
  return x;
}
static inline uw *mm_h(vec_t *x) { return x->cols[0]->base; }
static inline uw *mm_k(vec_t *x) { return x->cols[1]->base; }
static inline uw *mm_v(vec_t *x) { return x->cols[2]->base; }

/* the key's stored hash (top bit set), checking it is the map's key kind */
static uw mm_key_hash(vec_t *x, V k) {
  if (MM_KIND(x) == MM_KINT) {
    return mm_int_hash(mm_int_word(k, "Map 1: an Int-keyed map got a non-Int key")) | MM_TOP;
  }
  if (!ISPTR(k) || TID(k) != T_STR) fpr_cpanic("Map 1: a String-keyed map got a non-String key");
  return mm_str_hash(k) | MM_TOP;
}
/* The key column of an Int-keyed map holds words as a WIDE column does
 * (vec_layout.h): small Ints raw, a T_BIGINT by a marked address. Its kind says
 * VK_INT until the first T_BIGINT, so that a map of small keys is copied
 * without looking inside; these functions read it the same way under either. */
static inline uw mm_key_raw(vec_t *x, V k) { return MM_KIND(x) == MM_KINT ? vcell_word(VK_WIDE, k) : (uw)k; }
static int mm_big_eq(V a, V b) {
  const bigint_t *s = (const bigint_t *)a, *t = (const bigint_t *)b;
  if (s->var != t->var || s->len != t->len) return 0;
  for (uw i = 0; i < s->len; i++)
    if (s->limbs[i] != t->limbs[i]) return 0;
  return 1;
}
static int mm_key_eq(vec_t *x, uw slot, V k) {
  uw s = mm_k(x)[slot];
  if (MM_KIND(x) == MM_KINT) {
    if (ISINT(k)) return s == (uw)UNTAG(k);
    return !VW_SMALL(s) && mm_big_eq(VW_DEREF(s), k);
  }
  if (s == (uw)k) return 1;
  str_t *a = (str_t *)s, *b = (str_t *)k;
  if (a->len != b->len) return 0;
  uw i = 0, n = a->len;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && UINTPTR_MAX > UINT32_MAX
  /* whole words, the last cut to the bytes that count (runtime.c
   * g_strCompare says why reading that word whole is safe) */
  if (!(((uw)a | (uw)b) & 7)) {
    for (; i < n; i += 8) {
      uint64_t p, q;
      __builtin_memcpy(&p, a->bytes + i, 8);
      __builtin_memcpy(&q, b->bytes + i, 8);
      if (p == q) continue;
      uw rest = n - i;
      return rest < 8 && !((p ^ q) & (~(uint64_t)0 >> (64 - 8 * rest)));
    }
    return 1;
  }
#endif
  for (; i < n; i++)
    if (a->bytes[i] != b->bytes[i]) return 0;
  return 1;
}
static inline V mm_key_val(vec_t *x, uw slot) {
  uw s = mm_k(x)[slot];
  return MM_KIND(x) == MM_KINT ? vcell_value(VK_WIDE, s) : (V)s;
}
static void mm_clear(vec_t *x, uw slot) {
  mm_h(x)[slot] = 0;
  mm_k(x)[slot] = MM_KIND(x) == MM_KINT ? 0 : (uw)TAG(0);
  mm_v(x)[slot] = (uw)TAG(0);
}

/* fresh, empty columns of ncap slots (a power of two) */
static void mm_cols(vec_t *x, uw ncap) {
  if (ncap > COL_CAP_MAX) fpr_cpanic("Map 1: capacity out of range");
  for (uw k = 0; k < 3; k++) {
    col_t *c = col_new();
    if (ncap) {
      c->base = (uw *)fpr_alloc_bulk(ncap * sizeof(uw));
      c->cap = ncap;
    }
    x->cols[k] = c;
  }
  x->len = ncap;
  for (uw i = 0; i < ncap; i++) mm_clear(x, i);
}

/* the slot holding k (>= 0), or -1; *empty gets the first empty slot of the
 * probe (where k would go).  At most `len` slots are visited. */
static sw mm_find(vec_t *x, V k, uw h, uw *empty) {
  uw cap = x->len;
  *empty = (uw)-1;
  if (!cap) return -1;
  uw mask = cap - 1, i = h & mask, *hs = mm_h(x);
  for (uw n = 0; n < cap; n++, i = (i + 1) & mask) {
    if (hs[i] == 0) { *empty = i; return -1; }
    if (hs[i] == h && mm_key_eq(x, i, k)) return (sw)i;
  }
  return -1; /* full: cannot happen at load <= 3/4, kept as the bound */
}

/* the slot capacity that holds n entries at load <= 3/4 */
static uw mm_cap_for(uw n) {
  uw cap = MM_MIN;
  while (cap - cap / 4 < n) {
    /* checked before doubling against the bound on the DOUBLED value: the
     * old `cap > (uw)-1 >> 3` let cap reach 2^61, whose column size
     * 2^61 * 8 wraps to 0 (withCapacity 2^60 was OOM-killed, not refused) */
    if (cap > COL_CAP_MAX / 2) fpr_trap("Map 1: capacity out of range");
    cap *= 2;
  }
  return cap;
}

/* re-place every entry into ncap slots by its stored hash (keys are distinct,
 * so no key is compared), then free the old columns */
static void mm_rehash(vec_t *x, uw ncap) {
  col_t *oh = x->cols[0], *ok = x->cols[1], *ov = x->cols[2];
  uw ocap = x->len;
  mm_cols(x, ncap);
  uw mask = ncap - 1, *hs = mm_h(x), *ks = mm_k(x), *vs = mm_v(x);
  for (uw j = 0; j < ocap; j++) {
    uw h = oh->base[j];
    if (!h) continue;
    uw i = h & mask;
    while (hs[i]) i = (i + 1) & mask;
    hs[i] = h; ks[i] = ok->base[j]; vs[i] = ov->base[j];
  }
  col_free(oh); col_free(ok); col_free(ov);
}

/* room asked for: none below 1, and an Int past the small range is refused as
 * any other number of entries no memory holds */
static sw mm_asked(V capv, const char *who) {
  if (!ISINT(capv) && !fpr_int_negative(capv)) fpr_trap(who);
  return ISINT(capv) && UNTAG(capv) > 0 ? UNTAG(capv) : 0;
}
static V mm_new(uw kind, V capv) {
  sw n = mm_asked(capv, "Map 1: capacity out of range");
  vec_t *x = (vec_t *)fpr_alloc_object_bulk(sizeof(vec_t));
  x->tid = T_VEC;
  x->var = VR_MAP;
  x->len = 0;
  x->eltid = 0;
  x->elvar = kind;
  x->ncols = 0; x->kinds = 0; x->cols = 0;
  x->shape = 0; x->shape_len = 0;
  vdir_alloc(x, 3);
  x->kinds[0] = VK_INT;
  x->kinds[1] = kind == MM_KINT ? VK_INT : VK_BOX;
  x->kinds[2] = VK_BOX;
  mm_cols(x, n > 0 ? mm_cap_for((uw)n) : 0);
  return (V)x;
}
static V g_mapLinStrings(V capv) { return mm_new(MM_KSTR, capv); }
static V g_mapLinInts(V capv) { return mm_new(MM_KINT, capv); }

/* withCapacity: room for n entries with no further growth (never shrinks) */
static V g_mapLinReserve(V nv, V m) {
  vec_t *x = gchk(m, "Map.Lin.withCapacity: not a Map 1");
  sw n = mm_asked(nv, "Map 1: capacity out of range");
  if (n > 0) {
    uw cap = mm_cap_for((uw)n);
    if (cap > x->len) mm_rehash(x, cap);
  }
  return m;
}

/* place a key known to be absent: grows first when the entry would pass 3/4 */
static void mm_place_new(vec_t *x, V k, uw h, V v, uw empty) {
  uw cap = x->len;
  if (cap == 0 || (x->eltid + 1) > cap - cap / 4 || empty == (uw)-1) {
    mm_rehash(x, cap ? cap * 2 : MM_MIN);
    uw mask = x->len - 1, *hs = mm_h(x);
    empty = h & mask;
    while (hs[empty]) empty = (empty + 1) & mask;
  }
  mm_h(x)[empty] = h;
  mm_k(x)[empty] = mm_key_raw(x, k);
  mm_v(x)[empty] = (uw)v;
  if (MM_KIND(x) == MM_KINT && !ISINT(k)) x->kinds[1] = VK_WIDE;
  if (!ISINT(k)) fpr_mapLin_note(x, k);
  fpr_mapLin_note(x, v);
  x->eltid++;
}

static V g_mapLinInsert(V k, V v, V m) {
  vec_t *x = gchk(m, "Map.Lin.insert: not a Map 1");
  uw h = mm_key_hash(x, k), empty;
  sw at = mm_find(x, k, h, &empty);
  if (at >= 0) { mm_v(x)[at] = (uw)v; fpr_mapLin_note(x, v); }
  else mm_place_new(x, k, h, v, empty);
  return m;
}

static V mm_apply2(V f, V a, V b) { return fpr_apply2(f, a, b); }

/* insertWith f k v: where k is there store `f old v`, else v (std/map's
 * argument order).  f is called at most once. */
static V g_mapLinInsertWith(V f, V k, V v, V m) {
  vec_t *x = gchk(m, "Map.Lin.insertWith: not a Map 1");
  uw h = mm_key_hash(x, k), empty;
  sw at = mm_find(x, k, h, &empty);
  if (at >= 0) {
    V nv = mm_apply2(f, (V)mm_v(x)[at], v);
    mm_v(x)[at] = (uw)nv; /* f cannot reach the map (it is linear): `at` still holds */
    fpr_mapLin_note(x, nv);
  } else mm_place_new(x, k, h, v, empty);
  return m;
}

/* (the slot holding k, or -1; the map) */
static V g_mapLinSlot(V k, V m) {
  vec_t *x = mchk(m, "Map.Lin.get: not a Map 1");
  uw h = mm_key_hash(x, k), empty;
  return mktup2(TAG(mm_find(x, k, h, &empty)), m);
}
static uw mm_occupied(vec_t *x, V iv, const char *who) {
  if (!ISINT(iv)) fpr_cpanic(who);
  sw i = UNTAG(iv);
  if (i < 0 || (uw)i >= x->len) fpr_trap_range(who, i, x->len);
  if (!mm_h(x)[i]) fpr_cpanic(who);
  return (uw)i;
}
static V g_mapLinValueAt(V iv, V m) {
  vec_t *x = mchk(m, "Map 1: not a Map 1");
  uw i = mm_occupied(x, iv, "Map 1: not an occupied slot");
  return mktup2((V)mm_v(x)[i], m);
}
static V g_mapLinSetAt(V iv, V v, V m) {
  vec_t *x = mchk(m, "Map 1: not a Map 1");
  uw i = mm_occupied(x, iv, "Map 1: not an occupied slot");
  mm_v(x)[i] = (uw)v;
  fpr_mapLin_note(x, v);
  return m;
}
/* empty slot i, then pull later entries of its cluster back over the gap
 * (backward shift): every remaining key stays reachable from its home slot */
static void mm_delete(vec_t *x, uw i) {
  uw mask = x->len - 1, *hs = mm_h(x), *ks = mm_k(x), *vs = mm_v(x);
  uw j = i;
  for (;;) {
    j = (j + 1) & mask;
    if (!hs[j]) break;
    uw home = hs[j] & mask;
    /* j may move to i when its home is not cyclically inside (i, j] */
    int inside = i <= j ? (home > i && home <= j) : (home > i || home <= j);
    if (!inside) {
      hs[i] = hs[j]; ks[i] = ks[j]; vs[i] = vs[j];
      i = j;
    }
  }
  mm_clear(x, i);
  x->eltid--;
}
static V g_mapLinRemoveAt(V iv, V m) {
  vec_t *x = mchk(m, "Map 1: not a Map 1");
  mm_delete(x, mm_occupied(x, iv, "Map 1: not an occupied slot"));
  return m;
}
static V g_mapLinRemove(V k, V m) {
  vec_t *x = mchk(m, "Map.Lin.remove: not a Map 1");
  uw h = mm_key_hash(x, k), empty;
  sw at = mm_find(x, k, h, &empty);
  if (at >= 0) mm_delete(x, (uw)at);
  return m;
}
static V g_mapLinSize(V m) {
  vec_t *x = mchk(m, "Map.Lin.size: not a Map 1");
  return mktup2(TAG((sw)x->eltid), m);
}
static V g_mapLinCapacity(V m) {
  vec_t *x = mchk(m, "Map.Lin.capacity: not a Map 1");
  return mktup2(TAG((sw)(x->len - x->len / 4)), m);
}
/* fold f z m: f acc k v over the entries in SLOT order (deterministic for a
 * given word size and sequence of operations; not key order) */
static V g_mapLinFold(V f, V z, V m) {
  vec_t *x = mchk(m, "Map.Lin.fold: not a Map 1");
  V acc = z;
  for (uw i = 0; i < x->len; i++) {
    if (!mm_h(x)[i]) continue;
    acc = fpr_apply3(f, acc, mm_key_val(x, i), (V)mm_v(x)[i]);
  }
  return mktup2(acc, m);
}
/* (the (key, value) pairs in slot order, the map) */
static V g_mapLinToList(V m) {
  vec_t *x = mchk(m, "Map.Lin.toList: not a Map 1");
  V acc = V_NIL;
  for (uw i = x->len; i > 0; i--) {
    if (!mm_h(x)[i - 1]) continue;
    V pair = mktup2(mm_key_val(x, i - 1), (V)mm_v(x)[i - 1]);
    hdr_t *c = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
    c->tid = T_LIST;
    c->var = 1;
    *(V *)((char *)c + 8) = pair;
    *(V *)((char *)c + 8 + sizeof(uw)) = acc;
    acc = (V)c;
  }
  return mktup2(acc, m);
}
static V g_mapLinFree(V m) {
  vfree(mchk(m, "Map.Lin.free: not a Map 1"));
  return V_UNIT;
}


/* ---- FixedMap (std/fixedmap): the same table, never growing ---------------
 * fixedmap{Strings,Ints} n: slots for n entries at load <= 3/4 (n <= 0: no
 * slots, every new key refused).  At most n slots are ever occupied and at
 * least a quarter are empty, so a probe passes at most n occupied slots
 * before it meets the key or an empty slot: n + 1 slots, and never C. */
static V mm_new_fixed(uw kind, V capv) {
  sw n = mm_asked(capv, "FixedMap: capacity out of range");
  if ((uw)n > ((uw)-1 >> 4)) fpr_trap("FixedMap: capacity out of range");
  V m = mm_new(kind, TAG(n));
  ((vec_t *)m)->elvar = kind | MM_FIXED | ((uw)n << 3);
  return m;
}
static V g_fixedmapStrings(V capv) { return mm_new_fixed(MM_KSTR, capv); }
static V g_fixedmapInts(V capv) { return mm_new_fixed(MM_KINT, capv); }

static vec_t *fchk(V m, const char *who) {
  vec_t *x = mchk(m, who);
  if (!MM_ISFIXED(x)) fpr_cpanic(who);
  return x;
}
/* (1 stored / 0 refused, the map): an existing key is always replaced; a
 * new key is placed only while fewer than n entries are held */
static V g_fixedmapInsert(V k, V v, V m) {
  vec_t *x = fchk(m, "FixedMap.insert: not a FixedMap");
  uw h = mm_key_hash(x, k), empty;
  sw at = mm_find(x, k, h, &empty);
  if (at >= 0) { mm_v(x)[at] = (uw)v; fpr_mapLin_note(x, v); return mktup2(TAG(1), m); }
  if (x->eltid >= MM_LIMIT(x) || empty == (uw)-1) return mktup2(TAG(0), m);
  mm_place_new(x, k, h, v, empty); /* eltid + 1 <= n <= 3/4 C: no growth */
  return mktup2(TAG(1), m);
}
static V g_fixedmapInsertWith(V f, V k, V v, V m) {
  vec_t *x = fchk(m, "FixedMap.insertWith: not a FixedMap");
  uw h = mm_key_hash(x, k), empty;
  sw at = mm_find(x, k, h, &empty);
  if (at >= 0) {
    V nv = mm_apply2(f, (V)mm_v(x)[at], v);
    mm_v(x)[at] = (uw)nv;
    fpr_mapLin_note(x, nv);
    return mktup2(TAG(1), m);
  }
  if (x->eltid >= MM_LIMIT(x) || empty == (uw)-1) return mktup2(TAG(0), m);
  mm_place_new(x, k, h, v, empty);
  return mktup2(TAG(1), m);
}
/* the entry limit n, and the map */
static V g_fixedmapCapacity(V m) {
  vec_t *x = fchk(m, "FixedMap.capacity: not a FixedMap");
  return mktup2(TAG((sw)MM_LIMIT(x)), m);
}
/* the same table as a growable MapLin (nothing moves) */
static V g_fixedmapGrowable(V m) {
  vec_t *x = fchk(m, "FixedMap.toMapLin: not a FixedMap");
  x->elvar = MM_KIND(x);
  return m;
}

FPR_FN(fpr_g_strHash, g_strHash, 1);
FPR_FN(fpr_g_intHash, g_intHash, 1);
FPR_FN(fpr_g_mapLinStrings, g_mapLinStrings, 1);
FPR_FN(fpr_g_mapLinInts, g_mapLinInts, 1);
FPR_FN(fpr_g_mapLinReserve, g_mapLinReserve, 2);
FPR_FN(fpr_g_mapLinInsert, g_mapLinInsert, 3);
FPR_FN(fpr_g_mapLinInsertWith, g_mapLinInsertWith, 4);
FPR_FN(fpr_g_mapLinSlot, g_mapLinSlot, 2);
FPR_FN(fpr_g_mapLinValueAt, g_mapLinValueAt, 2);
FPR_FN(fpr_g_mapLinSetAt, g_mapLinSetAt, 3);
FPR_FN(fpr_g_mapLinRemoveAt, g_mapLinRemoveAt, 2);
FPR_FN(fpr_g_mapLinRemove, g_mapLinRemove, 2);
FPR_FN(fpr_g_mapLinSize, g_mapLinSize, 1);
FPR_FN(fpr_g_mapLinCapacity, g_mapLinCapacity, 1);
FPR_FN(fpr_g_mapLinFold, g_mapLinFold, 3);
FPR_FN(fpr_g_mapLinToList, g_mapLinToList, 1);
FPR_FN(fpr_g_mapLinFree, g_mapLinFree, 1);
FPR_FN(fpr_g_fixedmapStrings, g_fixedmapStrings, 1);
FPR_FN(fpr_g_fixedmapInts, g_fixedmapInts, 1);
FPR_FN(fpr_g_fixedmapInsert, g_fixedmapInsert, 3);
FPR_FN(fpr_g_fixedmapInsertWith, g_fixedmapInsertWith, 4);
FPR_FN(fpr_g_fixedmapCapacity, g_fixedmapCapacity, 1);
FPR_FN(fpr_g_fixedmapGrowable, g_fixedmapGrowable, 1);
/* the reads, writes-in-place and removals are MapLin's own: they never grow */
FPR_FN(fpr_g_fixedmapSlot, g_mapLinSlot, 2);
FPR_FN(fpr_g_fixedmapValueAt, g_mapLinValueAt, 2);
FPR_FN(fpr_g_fixedmapSetAt, g_mapLinSetAt, 3);
FPR_FN(fpr_g_fixedmapRemoveAt, g_mapLinRemoveAt, 2);
FPR_FN(fpr_g_fixedmapRemove, g_mapLinRemove, 2);
FPR_FN(fpr_g_fixedmapSize, g_mapLinSize, 1);
FPR_FN(fpr_g_fixedmapFold, g_mapLinFold, 3);
FPR_FN(fpr_g_fixedmapToList, g_mapLinToList, 1);
FPR_FN(fpr_g_fixedmapFree, g_mapLinFree, 1);
