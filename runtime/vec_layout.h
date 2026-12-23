/* vec_layout.h -- THE Vector storage layout, single source.
 *
 * Shared by vec.c (the ops), runtime.c (deep-copy of vectors into
 * message slabs / retention pools), and qos/hal/unix/gfx.c (the host-side
 * scene walker reads app-side vectors raw).  Compiler.VectorABI mirrors the
 * field offsets (vLen/vNcols/vKindsP/vColsP and colBlk0 = base at word
 * offset 1) -- change nothing here without changing them there.
 *
 * A column is ONE contiguous span of machine words (docs/2026-08-25-VEC.md #1).
 *
 * DESCRIPTOR (docs/2026-10-03-VECTOR-DESCRIPTORS.md): the header holds the
 * length, the element identity, the column count, and two pointers --
 * `kinds`, one byte per column, and `cols`, the column directory.  There
 * is no fixed column count and no word-wide bitmap: a record of any
 * width is a vector of that many columns.  `kinds` is allocated to at
 * least VK_PAD bytes and zero padded, so a specialized loop can test the
 * first eight columns' kinds with byte loads off one pointer.
 *
 * kind byte: bit 0 RAW (an untagged machine word, not a V); bit 1 FLOAT
 * (the raw word is IEEE bits); bit 2 NARROW (32-bit float in the word).
 * bit 3 WIDE: an Int column that has taken an Int outside the small range
 * (see VK_WIDE below).
 * Physical width is the machine word for every column. On RV32 float
 * cells hold boxed V pointers, so VK_RAW below clears their raw property
 * for copying/ownership without changing the declared kind bytes.
 */
#ifndef FPR_VEC_LAYOUT_H
#define FPR_VEC_LAYOUT_H

/* VR_MAP: not a Vector at all but a MapLin (std/map.fpr Map 1, vec.c's hash
 * table) stored in the same descriptor, so the deep copier, the message
 * and region boundaries and the release path treat it like any vector:
 * three columns (hash raw, key, value), len = the slot capacity, eltid =
 * the entry count, elvar = the key kind (bits 0-1; a FixedMap, std/fixedmap,
 * also sets bit 2 and keeps its entry limit above).  The key column of an Int-keyed
 * one is VK_INT, or VK_WIDE from its first T_BIGINT key on.  No Vec.* operation can reach one:
 * the type checker keeps `MapLin k v` and `Vector a` apart. */
enum { VR_UNSET = 0, VR_INT = 1, VR_BOX = 2, VR_SOA = 3, VR_FLT = 4, VR_TREE = 5, VR_MAP = 6, VR_WIDE = 7 };

enum { VK_BOX = 0, VK_INT = 1, VK_F64 = 3, VK_F32 = 7, VK_WIDE = 8 };
/* Intent: a WIDE column (rep VR_WIDE when it is the only one) is an Int column
 * that a T_BIGINT was stored into. Its small Ints stay the raw words they were,
 * so a compiled loop that looked at the kind before that store still reads and
 * writes them rightly; a T_BIGINT is a word no small Int has (the top two bits
 * differ: 01, then the address without its two low zero bits), which such a
 * loop tests for at each read (Codegen.VectorRead). A loop that starts later
 * sees another kind and takes the C entries. RAW is clear, so whoever copies
 * vectors looks inside; it must use vcell_value and vcell_word, never the
 * word itself. */
#define VW_SMALL(w) (!((((uw)(w)) ^ ((uw)(w) << 1)) >> (sizeof(uw) * 8 - 1)))
#define VW_REF(v) (((uw)(v) >> 2) | ((uw)1 << (sizeof(uw) * 8 - 2)))
#define VW_DEREF(w) ((V)((uw)(w) << 2))
/* the value in a cell that is not RAW, and the word that holds a value there */
static inline V vcell_value(uint8_t kind, uw w) {
  return kind != VK_WIDE ? (V)w : VW_SMALL(w) ? TAG((sw)w) : VW_DEREF(w);
}
static inline uw vcell_word(uint8_t kind, V v) {
  return kind != VK_WIDE ? (uw)v : ISINT(v) ? (uw)UNTAG(v) : VW_REF(v);
}
#define VK_FLOAT(k) ((k) & 2u)
#if UINTPTR_MAX > 0xFFFFFFFFu
#define VK_RAW(k) ((k) & 1u)
#else
/* RV32 float columns hold one-word pointers to immutable numeric boxes.
 * Keep the descriptor kind bytes stable, but teach every generic copier
 * that their cells are values which must be followed and copied. */
#define VK_RAW(k) (((k) & 1u) && !VK_FLOAT(k))
#endif
#define VK_PAD 8 /* kinds is allocated to at least this many bytes, zero padded */

typedef struct {
  uw cap;   /* words allocated at base (0 for an empty column) */
  uw *base; /* the ONE contiguous span */
} col_t;

/* Preorder reconstruction recipe for finite nested products. Leaf nodes
 * name a physical column; product nodes carry their concrete value identity.
 * No V pointers or raw float values occur in this metadata. */
typedef struct { uw arity, tid, var, column; } vec_shape_t;
#define VS_PRODUCT ((uw)-1)

typedef struct {
  uint32_t tid, var; /* var = rep (VR_*) */
  uw len, eltid, elvar, ncols;
  uint8_t *kinds; /* ncols kind bytes (VK_*), >= VK_PAD bytes allocated; 0 until the layout is fixed */
  col_t **cols;   /* the column directory: ncols col_t*; 0 until the layout is fixed */
  vec_shape_t *shape;
  uw shape_len;
} vec_t;

#define VREP(x) ((x)->var & 0xffu)
/* a MapLin's var, above the rep: set when a store may have put in a key or
 * value the actor's base pool does not own (one in a region, a message, a
 * state copy); clear when every element is the base pool's, so a loop
 * region moves the map by its handle without looking inside (runtime.c,
 * map_inplace; docs/2026-11-18-OWNED-MAP-FOLDS.md) */
#define MM_EPH 0x100u
#define VKINDS_BYTES(n) ((n) > (uw)VK_PAD ? (n) : (uw)VK_PAD)

#endif /* FPR_VEC_LAYOUT_H */
