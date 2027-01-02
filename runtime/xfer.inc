/* ==== DEEP-COPY MESSAGE TRANSFER (the "it just works" send) ==========
 *
 * The four blood-paid laws -- copy-on-retain, never-send-live-state,
 * flat-root contortion, drop-what-you-receive-or-leak-the-slab -- all
 * share one cause: send used to pin only the message ROOT while its
 * children stayed loose in the sender's pool.  Now send deep-copies the
 * whole message into ONE ownerless slab (owner = NULL from birth), and
 * every existing reclamation path just works: interior fpr_free is
 * already a no-op on ownerless slabs, and the root's final decref
 * already frees a !owner escape-free slab wholesale (grant recycler in
 * process mode, buddy on machine boot).  One message = one slab; drop
 * of the root frees EVERYTHING, and nothing the sender does afterward
 * (poolReset, death, mutation) can touch the receiver's copy.
 *
 * Field discovery uses the allocation extent: compact cells derive it
 * from constructor metadata; legacy cells retain it in the preheader.
 * The uniform-V span is (total-FPR_MANAGED_PREFIX-8)/W, including any
 * zeroed rounding pad. A zero word is copied verbatim, never recursed.
 * Special tids:
 *   T_STR/T_BITS/T_DEVICE/T_REGISTER  raw bytes, no V fields
 *   T_PAP                              nargs known in the struct
 *   T_VEC                              COPIED like everything else
 *                                      (v2: header, cols, and column
 *                                      data all land in the slab --
 *                                      vec_layout.h is the contract)
 *   T_ACTOR                            immortal acb: share pointer
 *   T_LIST var 1                       spine iterated, not recursed
 * Statics (out of heap) and ints copy by value.  Sharing inside one
 * message duplicates (values are immutable trees; DAGs cost bytes,
 * never correctness).  fpr_dcopy also serves `keep` (retention into
 * the caller's own pool) with fpr_alloc as the allocator. */

void fpr_vec_release(V v); /* vec.c: the universal vector free */

/* release what a dropped message root still owns OUTSIDE its slab:
 * slab-resident cells die with the slab wholesale, but a received
 * vector the receiver GREW reallocated its column bases into the
 * receiver's pool -- fpr_vec_release frees those (and no-ops on the
 * slab pieces).  Runs only on ownerless message slabs at final drop. */
/* Both physical spines are traversed iteratively. The private cell's
 * final field is its tail; every preceding slot is a tagged value. */
static inline unsigned spine_payloads(V value) {
  hdr_t *h = (hdr_t *)value;
  if (h->tid == T_STORED_LIST) return 1 + (h->var & 7);
  return h->tid == T_LIST && h->var == 1;
}
static inline V *spine_slots(V value) { return (V *)((char *)value + sizeof(hdr_t)); }

static void dc_release(V v) {
  if (ISINT(v) || !v || !fpr_in_heap(v)) return;
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_VEC: fpr_vec_release(v); return;
    case T_ACTOR: case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: return;
    case T_PAP: {
      pap_t *p = (pap_t *)v;
      for (uw i = 0; i < p->nargs; i++) dc_release((V)p->args[i]);
      return;
    }
    case T_STORED_LIST: case T_LIST: {
      V c = v;
      unsigned heads;
      while (!ISINT(c) && fpr_in_heap(c) && (heads = spine_payloads(c))) {
        for (unsigned i=0; i<heads; ++i) dc_release(spine_slots(c)[i]);
        c = spine_slots(c)[heads];
      }
      return;
    }
    default: {
      uw total = PREHEADER(v);
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V *f = (V *)((char *)v + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) if (CANDIDATE(f[i]) && !RAW_AT(v, i)) dc_release(f[i]);
      return;
    }
  }
}

typedef struct {
  char *hp;
  fpr_slab_t *sl;
  const char *novec; /* set: a Vector in the graph is refused by this name
                      * (a turn's state: its storage IS the arena) */
  int movevec;       /* a compiler-placed turn's state: a Vector this actor's
                      * base pool owns, raw columns only, crosses by handle
                      * (vec_movable_here); every other Vector is copied */
  int released;      /* a movevec copy copied some Vector (not moved): the old
                      * state's Vectors are released after the copy */
  fpr_slab_t *retain; /* state append: old nodes in this ONE slab stay by identity */
  char *end;         /* set: the copy may not write past here (a packing
                      * slab's end); a cell that would overflow sets the flag
                      * and is not written, so the caller can discard the
                      * uncommitted partial copy and take the sizing path */
  int overflow;
  struct fpr_pool *region; /* set: a pure loop region's copy-out; a cell another
                            * pool owns outlives the region and stays by identity */
  struct dc_share *share;  /* set: copy each shared cell once (source -> copy) */
  V mut_root;              /* set: the component a consuming twin writes in place;
                            * its subtree is copied whole (no outside rule) */
} dctx_t;
/* a Vector that may cross a turn boundary by handle: its header is in this
 * actor's base pool (so every piece is, vec.c allocates bulk there and a
 * turn's reset never touches it) and no column is boxed (a boxed element
 * could live in the turn's arena).  Anything else -- a message's Vector in
 * an ownerless slab, a boxed column -- is copied as before.  A MapLin with
 * its table in the base pool crosses in place instead (map_inplace). */
static fpr_slab_t *slab_of(V v);
static int vec_movable_here(V v) {
#ifdef FPR_BUILTIN
  /* the builtin heap: bulk pieces are untracked, outliving every region */
  if (!fpr_builtin_untracked(v)) return 0;
  vec_t *bx = (vec_t *)v;
  for (uw k = 0; k < bx->ncols; k++) if (!VK_RAW(bx->kinds[k])) return 0;
  return 1;
#else
  fpr_hart_t *h = fpr_hart();
  if (!h) return 0;
  fpr_pool_t *base = h->current ? fpr_acb_pool(h->current) : &h->pool;
  fpr_slab_t *sl = slab_of(v);
  if (!sl || sl->owner != base) return 0;
  vec_t *x = (vec_t *)v;
  for (uw k = 0; k < x->ncols; k++) if (!VK_RAW(x->kinds[k])) return 0;
  return 1;
#endif
}
/* A MapLin (vec.c, VR_MAP) whose table is in this actor's base pool: where a
 * Vector would move, its header and columns stay put and only its boxed keys
 * and values are copied -- by the region's own rules, so a key the base pool
 * already owns stays shared -- and written back into their slots.  The map
 * is linear: its one holder is the state being copied, so writing the slots
 * in place is the move.  Copying the table itself at every cycle cost the
 * whole table each time and, once it outgrew the region, stopped the region
 * reclaiming at all (docs/2026-11-18-OWNED-MAP-FOLDS.md).  A message's map
 * (an ownerless slab) is copied whole as before. */
static int map_inplace(V v) {
#ifdef FPR_BUILTIN
  (void)v;
  return 0;
#else
  vec_t *x = (vec_t *)v;
  if (VREP(x) != VR_MAP || !x->ncols) return 0;
  fpr_hart_t *h = fpr_hart();
  if (!h) return 0;
  fpr_pool_t *base = h->current ? fpr_acb_pool(h->current) : &h->pool;
  fpr_slab_t *sl = slab_of(v);
  return sl && sl->owner == base;
#endif
}
/* an element the base pool does not own: one a region reset or a slab's
 * release could free (statics, Ints and actor handles are never that) */
static int mm_ephemeral(V e, fpr_pool_t *base) {
  if (!CANDIDATE(e) || !fpr_in_heap(e) || TID(e) == T_ACTOR) return 0;
  return __atomic_load_n(&slab_of(e)->owner, __ATOMIC_RELAXED) != base;
}
void fpr_mapLin_note(void *map, V e) {
#ifdef FPR_BUILTIN
  (void)map; (void)e;
#else
  vec_t *x = (vec_t *)map;
  if ((x->var & MM_EPH) || !CANDIDATE(e) || !fpr_in_heap(e)) return; /* Ints and statics first: no hart lookup */
  fpr_hart_t *h = fpr_hart();
  fpr_pool_t *base = h ? (h->current ? fpr_acb_pool(h->current) : &h->pool) : 0;
  if (!base || mm_ephemeral(e, base)) x->var |= MM_EPH;
#endif
}
static fpr_pool_t *mm_base_pool(void) {
  fpr_hart_t *h = fpr_hart();
  return h ? (h->current ? fpr_acb_pool(h->current) : &h->pool) : 0;
}

/* a fresh cell's slab footprint: fpr_alloc's exact rounding + header */
static uw dc_cellsz(uw raw) { return (raw+FPR_MANAGED_PREFIX+15)&~(uw)15; }
static uw dc_rawsz(uw raw) { return (raw+FPR_RAW_PREFIX+15)&~(uw)15; }

/* A STATIC from another process's image may not travel by identity: the
 * image goes when its process ends.  Data is copied -- the code generator
 * and the runtime make only these shapes of static: a string, a header
 * alone (a nullary constructor, Unit, a Bool, Nil), a Result over one
 * value, a device handle.  A function is code in that image and cannot be
 * copied: the send is refused, and the sender ends (fail-stop, like any
 * other refused send).  Returns the cell's raw bytes. */
static uw img_static_raw(V v, uw pid) {
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_STR: return 16 + ((str_t *)v)->len;
    case T_RESULT: case T_DEVICE: return 16;
    case T_OPTION: return h->var ? 16 : 8;
    case T_PAP:
      (void)pid;
      fpr_actor_fail("send: a function of another process cannot leave it "
                     "(its code goes when that process ends)");
    case T_STORED_LIST: case T_BIGINT: case T_TUP2: case T_TUP3: case T_ATOM: case T_REGISTER: case T_BITS:
    case T_ACTOR: case T_VEC:
      fpr_actor_fail("send: a static of an unexpected kind in another process's image");
    default:
      if (h->tid >= T_TUP4 && h->tid <= T_TUP8)
        fpr_actor_fail("send: a static of an unexpected kind in another process's image");
      if (h->tid >= T_TUPN && h->tid < T_TUPN_END)
        fpr_actor_fail("send: a static of an unexpected kind in another process's image");
      return 8; /* a header alone */
  }
}

/* A retained transfer graph is self-contained in one slab. Comparing its
 * address range first avoids reading a preheader for immortal actor handles.
 * This context is explicit: ordinary message/admission copies never retain. */
/* A pure loop region's copy-out copies only what its reset frees: cells of
 * its arena, and of ownerless slabs (the previous transfer slab, messages,
 * orphans).  A cell another pool owns -- the caller's pool, an enclosing
 * region's arena, the base pool -- cannot be reset while the loop runs
 * (regions nest LIFO), so the new state may keep pointing at it.  Copying it
 * anyway made every full compaction re-copy, say, a fold's remaining input.
 * Vectors keep their own move-or-copy rule. */
/* Sharing.  The copier walks a tree: a cell reached twice is copied twice.
 * In a loop's state that can multiply (a list of versions of one tree), so a
 * region copy that finds more bytes than the region can hold -- a tree walk
 * of distinct cells never could -- copies again with a table that maps each
 * copied source cell to its copy.  The common unshared state pays only the
 * byte cap below.  The table lives in an ownerless slab for the one copy. */
/* A key is the cell's address with the pass in its low bits (cells are word
 * aligned): the sizing pass writes tag 1, the copy pass tag 2.  The copy
 * meets only cells the sizing counted, each at the end of the same probe
 * chain, so it takes over their slots and the table is never cleared between
 * the passes (that clear was a memset of the whole table at every cycle). */
typedef struct dc_share { uw mask, n, limit, tag, occupied; int full; uw *key; V *val; } dc_share_t;
static uw region_shared_copies, region_shared_full;
/* the sizing pass's context, passed down (a thread-local read was a call per
 * cell on macOS): the retained state slab, a region copy's arena, the byte
 * cap and whether it was passed, and the table that counts cells once */
typedef struct dc_sz { fpr_slab_t *retain; struct fpr_pool *region; dc_share_t *share; uw left; int over; V mut_root;
  int quick; /* a quick walk: it stops once more than `left` bytes are known to survive */
  int in_mut; /* a quick walk is under the written root, where the region's own rules are off */
} dc_sz_t;
static uw dc_share_slot(dc_share_t *t, V v) {
  uw i = (((uw)v >> 4) * (uw)0x9E3779B97F4A7C15ull) >> 20 & t->mask;
  while (t->key[i] && (t->key[i] & ~(uw)7) != (uw)v) i = (i + 1) & t->mask;
  return i;
}
static V dc_share_get(dc_share_t *t, V v) { uw i = dc_share_slot(t, v); return t->key[i] == ((uw)v | t->tag) ? t->val[i] : 0; }
static void dc_share_put(dc_share_t *t, V v, V n) {
  uw i = dc_share_slot(t, v);
  if (t->key[i] != ((uw)v | t->tag)) t->n++;
  if (!t->key[i] && ++t->occupied >= t->mask) fpr_cpanic("copy: the share table filled");
  t->key[i] = (uw)v | t->tag; t->val[i] = n;
}
/* the sizing pass meets a heap cell of a region copy: 0 = do not count it
 * (seen before, or the cap was passed and the walk is abandoned) */
static inline int dc_size_visit(dc_sz_t *z, V v) {
  if (z->share) {
    dc_share_t *t = z->share;
    if (t->full) return 1; /* abandoned: the caller falls back to the tree copy */
    uw i = dc_share_slot(t, v);
    if (t->key[i]) return 0;
    if (t->n >= t->limit) { t->full = 1; return 1; }
    t->key[i] = (uw)v | t->tag; t->n++; t->occupied++;
    return 1;
  }
  if (z->over) return 0;
  uw t = PREHEADER(v);
  if (t > z->left) { z->over = 1; return 0; }
  z->left -= t;
  return 1;
}
/* A quick walk under the written root.  The region's visit rule is off there
 * (the structure has one holder, so it is a tree and is copied whole), and
 * nothing else bounded that part of the walk: an owned map that would
 * survive was walked to its last cell, at every retry, to learn what its
 * first sixteenth of the arena's bytes already showed. */
static inline int dc_size_quick(dc_sz_t *z, V v) {
  if (z->over) return 0;
  uw t = PREHEADER(v);
  if (t > z->left) { z->over = 1; return 0; }
  z->left -= t;
  return 1;
}
static int dc_outside(V v, struct fpr_pool *region) {
  if (!region || ((hdr_t *)v)->tid == T_VEC) return 0;
  struct fpr_pool *o = __atomic_load_n(&slab_of(v)->owner, __ATOMIC_RELAXED);
  return o && o != region;
}
static int dc_retained(V v, fpr_slab_t *retain) {
  if (!retain || !ISPTR(v)) return 0;
  uw address = (uw)v;
  return address >= (uw)(retain + 1) && address < (uw)retain->hp && slab_of(v) == retain;
}
static uw dc_size_in(V v, dc_sz_t *z, int *immutable) {
  if (!ISPTR(v)) return 0;
  if (z && z->mut_root && v == z->mut_root) {
    struct fpr_pool *r = z->region;
    z->mut_root = 0; z->region = 0; z->in_mut = z->quick;
    uw n = dc_size_in(v, z, immutable);
    z->region = r; z->mut_root = v; z->in_mut = 0;
    return n;
  }
  fpr_slab_t *retain = z ? z->retain : 0;
  struct fpr_pool *region = z ? z->region : 0;
  if (!fpr_in_heap(v)) {
    uw pid = img_foreign((const void *)v);
    if (!pid) return 0; /* an immortal static, or the receiver's own image */
    uw n = dc_cellsz(img_static_raw(v, pid));
    if (TID(v) == T_RESULT || (TID(v) == T_OPTION && ((hdr_t *)v)->var == 1)) n += dc_size_in(*(V *)((char *)v + 8), z, immutable);
    return n;
  }
  if (dc_retained(v, retain) || dc_outside(v, region)) return 0;
  if (region && !dc_size_visit(z, v)) return 0;
  if (z && z->in_mut && !dc_size_quick(z, v)) return 0;
  uw total = PREHEADER(v);
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_ACTOR: return 0; /* immortal acb: shared, not copied */
    case T_VEC: {
      if (immutable) *immutable = 0;
      { fpr_hart_t *mh = fpr_hart(); if (mh && mh->copy_movevec && vec_movable_here(v)) return 0; } /* moved, not copied */
      vec_t *x = (vec_t *)v;
      { fpr_hart_t *mh = fpr_hart();
        if (mh && mh->copy_movevec && map_inplace(v)) { /* only its boxed elements are copied */
          if (!(x->var & MM_EPH)) return 0; /* every element is the base pool's: nothing to copy */
          uw m = 0;
          for (uw k = 0; k < x->ncols; k++)
            if (x->cols[k] && !VK_RAW(x->kinds[k]))
              for (uw i = 0; i < x->len; i++) m += dc_size_in(vcell_value(x->kinds[k], x->cols[k]->base[i]), z, immutable);
          return m;
        } }
      uw n = dc_cellsz(sizeof(vec_t));
      if (x->shape_len) n += dc_rawsz(x->shape_len * sizeof(vec_shape_t));
      if (x->ncols) n += dc_rawsz(x->ncols * sizeof(col_t *)) + dc_rawsz(VKINDS_BYTES(x->ncols));
      for (uw k = 0; k < x->ncols; k++) {
        if (!x->cols[k]) continue;
        n += dc_rawsz(sizeof(col_t));
        if (x->len) n += dc_rawsz(x->len * sizeof(uw));
        if (!VK_RAW(x->kinds[k])) /* boxed column: elements recurse */
          for (uw i = 0; i < x->len; i++)
            n += dc_size_in(vcell_value(x->kinds[k], x->cols[k]->base[i]), z, immutable);
      }
      return n;
    }
    case T_DEVICE: case T_REGISTER: if (immutable) *immutable = 0; return total;
    case T_STR: case T_BIGINT: case T_BITS: return total;
    case T_PAP: {
      pap_t *p = (pap_t *)v;
      if (img_foreign((const void *)p->fn))
        fpr_actor_fail("send: a function of another process cannot leave it "
                       "(its code goes when that process ends)");
      uw n = total;
      for (uw i = 0; i < p->nargs; i++) n += dc_size_in((V)p->args[i], z, immutable);
      return n;
    }
    case T_STORED_LIST: case T_LIST: {
      uw n = 0;
      V c = v;
      unsigned heads;
      while (!ISINT(c) && fpr_in_heap(c) && (heads = spine_payloads(c)) && !dc_retained(c, retain) && !dc_outside(c, region)) {
        if (c != v && region && !dc_size_visit(z, c)) return n; /* the rest of this spine is counted */
        if (c != v && z && z->in_mut && !dc_size_quick(z, c)) return n;
        n += PREHEADER(c);
        for (unsigned i=0; i<heads; ++i) n += dc_size_in(spine_slots(c)[i], z, immutable);
        c = spine_slots(c)[heads];
      }
      /* the tail: the static nil (not in the heap: 0); a nil a primitive built
       * on the heap (Sys.memInfo, growLog, actInfo...: its cell and nothing
       * more -- the default case below would derive a field count from the
       * allocation's padding and follow garbage, which hung a send forever);
       * or an improper tail */
      if (dc_retained(c, retain)) return n;
      if (!ISINT(c) && c && fpr_in_heap(c) && dc_outside(c, region)) return n;
      if (!ISINT(c) && c && fpr_in_heap(c) && TID(c) == T_LIST) return n + PREHEADER(c);
      return n + dc_size_in(c, z, immutable);
    }
    default: { /* uniform-V constructor: derive field count */
      if (h->tid == T_LIST) return total; /* a heap nil reached directly (var 0): no fields */
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      uw n = total;
      V *f = (V *)((char *)v + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) if (CANDIDATE(f[i]) && !RAW_AT(v, i)) n += dc_size_in(f[i], z, immutable);
      return n;
    }
  }
}

static uw dc_size(V v) { return dc_size_in(v, 0, 0); }

/* Admission walks only as much graph as the receiver can accept. A compact
 * source can share subtrees whose copied representation is exponential.
 * Saturating subtraction and a depth ceiling refuse it before any copy. */
static int budget_take(uw *left, uw bytes) {
  if (bytes > *left) return 0;
  *left -= bytes; return 1;
}
static int budget_cells(uw *left, uw count, uw width) {
  if (count > ((uw)-1 - 31) / width) return 0;
  return budget_take(left, dc_rawsz(count * width));
}
static int dc_budget(V v, uw *left, unsigned depth) {
  if (!ISPTR(v)) return 1;
  if (depth > 256) return 0;
  if (!fpr_in_heap(v)) {
    uw pid = img_foreign((const void *)v);
    if (!pid) return 1;
    uw raw = img_static_raw(v, pid);
    if (raw > (uw)-1 - 31 || !budget_take(left, dc_cellsz(raw))) return 0;
    return (TID(v) != T_RESULT && !(TID(v) == T_OPTION && ((hdr_t *)v)->var == 1)) || dc_budget(*(V *)((char *)v + 8), left, depth + 1);
  }
  uw total = PREHEADER(v);
  switch (TID(v)) {
    case T_ACTOR: return 1;
    case T_VEC: {
      vec_t *x = (vec_t *)v;
      if (!budget_take(left, dc_cellsz(sizeof(vec_t)))) return 0;
      if (x->shape_len && !budget_cells(left, x->shape_len, sizeof(vec_shape_t))) return 0;
      if (x->ncols && (!budget_cells(left, x->ncols, sizeof(col_t *)) ||
                       !budget_cells(left, VKINDS_BYTES(x->ncols), 1))) return 0;
      for (uw k = 0; k < x->ncols; k++) {
        if (!x->cols[k]) continue;
        if (!budget_take(left, dc_rawsz(sizeof(col_t)))) return 0;
        if (x->len && !budget_cells(left, x->len, sizeof(uw))) return 0;
        if (!VK_RAW(x->kinds[k]))
          for (uw i = 0; i < x->len; i++)
            if (!dc_budget(vcell_value(x->kinds[k], x->cols[k]->base[i]), left, depth + 1)) return 0;
      }
      return 1;
    }
    case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: return budget_take(left, total);
    case T_PAP: {
      pap_t *p = (pap_t *)v;
      if (img_foreign((const void *)p->fn))
        fpr_actor_fail("send: a function of another process cannot leave it (its code goes when that process ends)");
      if (!budget_take(left, total)) return 0;
      for (uw i = 0; i < p->nargs; i++) if (!dc_budget((V)p->args[i], left, depth + 1)) return 0;
      return 1;
    }
    case T_STORED_LIST: case T_LIST: {
      V c = v;
      unsigned heads;
      while (!ISINT(c) && fpr_in_heap(c) && (heads = spine_payloads(c))) {
        if (!budget_take(left, PREHEADER(c))) return 0;
        for (unsigned i=0; i<heads; ++i) if (!dc_budget(spine_slots(c)[i], left, depth + 1)) return 0;
        c = spine_slots(c)[heads];
      }
      if (!ISINT(c) && c && fpr_in_heap(c) && TID(c) == T_LIST)
        return budget_take(left, PREHEADER(c));
      return dc_budget(c, left, depth + 1);
    }
    default: {
      if (!budget_take(left, total)) return 0;
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V *fields = (V *)((char *)v + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) {
        V child = fields[i];
        if (child && !ISINT(child) && !RAW_AT(v, i) && !dc_budget(child, left, depth + 1)) return 0;
      }
      return 1;
    }
  }
}

static V dc_dup(V v, dctx_t *c); /* fwd */

static V dc_cell(V v, dctx_t *c, uw total) {
  char *p = c->hp;
  if (c->end && p + total > c->end) { c->overflow = 1; return 0; }
  c->hp += total;
  allocation_header(p,total,c->sl,FPR_MANAGED_PREFIX);
  __builtin_memcpy(p+FPR_MANAGED_PREFIX,(char *)v,total-FPR_MANAGED_PREFIX);
  return (V)(p+FPR_MANAGED_PREFIX);
}

/* a FRESH cell in the slab (no source memcpy): the vec copier builds
 * its header/cols/data cells directly */
static V dc_bump_size(dctx_t *c, uw raw,uw prefix) {
  uw total = (raw+prefix+15)&~(uw)15;
  char *p = c->hp;
  if (c->end && p + total > c->end) { c->overflow = 1; return 0; }
  c->hp += total;
  allocation_header(p,total,c->sl,prefix);
  /* Generic constructor walkers include alignment padding in their field
   * count. A foreign image's nullary constructor only supplies its header;
   * clear the remaining bytes just as fpr_alloc does before copying it. */
  if (total-prefix>raw) __builtin_memset(p+prefix+raw,0,total-prefix-raw);
  return (V)(p+prefix);
}

static V dc_bump(dctx_t *c,uw raw) { return dc_bump_size(c,raw,FPR_MANAGED_PREFIX); }
static V dc_buffer(dctx_t *c,uw raw) { return dc_bump_size(c,raw,FPR_RAW_PREFIX); }

static V dc_dup(V v, dctx_t *c) {
  if (!ISPTR(v)) return v;
  if (c && c->mut_root && v == c->mut_root) {
    struct fpr_pool *r = c->region;
    c->mut_root = 0; c->region = 0;
    V n = dc_dup(v, c);
    c->region = r; c->mut_root = v;
    return n;
  }
  if (!fpr_in_heap(v)) {
    uw pid = img_foreign((const void *)v);
    if (!pid) return v;
    uw raw = img_static_raw(v, pid);
    V n = dc_bump(c, raw);
    if (c->overflow) return 0;
    __builtin_memcpy((char *)n, (char *)v, raw);
    if (TID(v) == T_RESULT || (TID(v) == T_OPTION && ((hdr_t *)v)->var == 1)) {
      *(V *)((char *)n + 8) = dc_dup(*(V *)((char *)v + 8), c);
      if (c->overflow) return 0;
    }
    return n;
  }
  if (c && (dc_retained(v, c->retain) || dc_outside(v, c->region))) return v;
  if (c && c->share) { V f = dc_share_get(c->share, v); if (f) return f; }
  uw total = PREHEADER(v);
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_VEC: {
      if (c && c->movevec && vec_movable_here(v)) return v; /* the handle crosses; the storage stays put */
      if (c && c->movevec && map_inplace(v)) { /* the table stays; its boxed elements are copied into their slots */
        vec_t *x = (vec_t *)v;
        if (!(x->var & MM_EPH)) return v;
        fpr_pool_t *base = mm_base_pool();
        int eph = 0;
        for (uw k = 0; k < x->ncols; k++)
          if (x->cols[k] && !VK_RAW(x->kinds[k]))
            for (uw i = 0; i < x->len; i++) {
              V e = vcell_value(x->kinds[k], x->cols[k]->base[i]);
              if (!CANDIDATE(e)) continue;
              V n = dc_dup(e, c);
              if (c->overflow) return 0;
              x->cols[k]->base[i] = vcell_word(x->kinds[k], n);
              if (!eph && mm_ephemeral(n, base)) eph = 1;
            }
        if (!eph) x->var &= ~MM_EPH; /* all the base pool's now: the next boundaries move it by handle */
        return v;
      }
      if (c && c->movevec) c->released = 1; /* copied: the boundary releases the original after the copy */
      if (c->novec) fpr_cpanic(c->novec);
      /* the whole vector -- header, col_t's, column spans -- lands in
       * the message slab: one message = one slab, vectors included.
       * cap = len (tight): a later push on the receiver's side grows
       * through fpr_realloc into ITS pool; the slab cell is then
       * "freed" as a no-op and dies with the slab at root drop. */
      vec_t *x = (vec_t *)v;
      vec_t *n = (vec_t *)dc_bump(c, sizeof(vec_t));
      if (c->overflow) return 0;
      if (c->share) dc_share_put(c->share, v, (V)n);
      n->tid = T_VEC;
      n->var = x->var;
      n->len = x->len; n->eltid = x->eltid; n->elvar = x->elvar;
      n->ncols = x->ncols; n->kinds = 0; n->cols = 0;
      n->shape_len=x->shape_len; n->shape=0;
      if (x->shape_len) {
        n->shape=(vec_shape_t *)dc_buffer(c,x->shape_len*sizeof(vec_shape_t));
        if (c->overflow) return 0;
        __builtin_memcpy(n->shape,x->shape,x->shape_len*sizeof(vec_shape_t));
      }
      if (x->ncols) {
        n->cols = (col_t **)dc_buffer(c, x->ncols * sizeof(col_t *));
        if (c->overflow) return 0;
        n->kinds = (uint8_t *)dc_buffer(c, VKINDS_BYTES(x->ncols));
        if (c->overflow) return 0;
        for (uw k = 0; k < VKINDS_BYTES(x->ncols); k++) n->kinds[k] = k < x->ncols ? x->kinds[k] : 0;
        for (uw k = 0; k < x->ncols; k++) n->cols[k] = 0;
      }
      for (uw k = 0; k < x->ncols; k++) {
        if (!x->cols[k]) continue;
        col_t *nc = (col_t *)dc_buffer(c, sizeof(col_t));
        if (c->overflow) return 0;
        nc->cap = 0;
        nc->base = 0;
        if (x->len) {
          nc->base = (uw *)dc_buffer(c, x->len * sizeof(uw));
          if (c->overflow) return 0;
          nc->cap = x->len;
          if (VK_RAW(x->kinds[k]))
            __builtin_memcpy(nc->base, x->cols[k]->base,
                             x->len * sizeof(uw));
          else /* boxed column: elements are Vs, copy them too */
            for (uw i = 0; i < x->len; i++) {
              nc->base[i] = vcell_word(x->kinds[k], dc_dup(vcell_value(x->kinds[k], x->cols[k]->base[i]), c));
              if (c->overflow) return 0;
            }
        }
        n->cols[k] = nc;
      }
      return (V)n;
    }
    case T_ACTOR: return v;
    case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: {
      V n = dc_cell(v, c, total);
      if (n && c->share) dc_share_put(c->share, v, n);
      return n;
    }
    case T_PAP: {
      V n = dc_cell(v, c, total);
      if (c->overflow) return 0;
      if (c->share) dc_share_put(c->share, v, n);
      pap_t *p = (pap_t *)n;
      for (uw i = 0; i < p->nargs; i++) {
        p->args[i] = (uw)dc_dup((V)p->args[i], c);
        if (c->overflow) return 0;
      }
      return n;
    }
    case T_STORED_LIST: case T_LIST: {
      if (!spine_payloads(v)) { /* heap nil */
        V n = dc_cell(v, c, total);
        if (n && c->share) dc_share_put(c->share, v, n);
        return n;
      }
      V first = 0, *patch = &first;
      V cur = v;
      unsigned heads;
      while (!ISINT(cur) && fpr_in_heap(cur) && (heads = spine_payloads(cur)) && !(c && (dc_retained(cur, c->retain) || dc_outside(cur, c->region)))) {
        if (c && c->share) {
          V f = dc_share_get(c->share, cur);
          if (f) { *patch = f; return first; } /* a shared tail: already copied */
        }
        V n = dc_cell(cur, c, PREHEADER(cur));
        if (c->overflow) return 0;
        if (c->share) dc_share_put(c->share, cur, n);
        *patch = n;
        for (unsigned i=0; i<heads; ++i) {
          spine_slots(n)[i] = dc_dup(spine_slots(cur)[i], c);
          if (c->overflow) return 0;
        }
        patch = &spine_slots(n)[heads];
        cur = spine_slots(cur)[heads];
      }
      *patch = dc_dup(cur, c);
      return first;
    }
    default: {
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V n = dc_cell(v, c, total);
      if (c->overflow) return 0;
      if (c->share) dc_share_put(c->share, v, n);
      V *f = (V *)((char *)n + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) {
        /* dc_cell already copied immediate fields, including correlation
         * IDs in request tuples and raw float fields. Only references can
         * require rewriting. */
        V child = f[i];
        if (!child || ISINT(child) || RAW_AT(v, i)) continue;
        f[i] = dc_dup(child, c);
        if (c->overflow) return 0;
      }
      return n;
    }
  }
}

/* ---- message slabs: PACKED --------------------------------------------
 * A message used to get a slab of its own -- 256 KiB from the buddy for
 * a forty-byte tuple, three thousand in flight was 750 MiB, and with
 * the memory actor every send was a round trip.  Now each actor packs
 * its outgoing messages into ONE ownerless slab (MSG_SLAB_SZ, the
 * buddy's floor) until it is full, then starts another; a message too
 * big for a fresh one gets a slab of its own, as before.
 *
 * Lifetime is the two counts on the slab, both under arc_lock:
 * `escaped` (promoted roots still live, exactly as before) and
 * `holds` -- the sender's own hold while it is still packing into the
 * slab, plus one per DROPPER whose borrow window is open (fpr_drop_park:
 * a dropped root's children may be read until that actor's next
 * receive, so its hold lasts until then).  The slab goes home when both
 * are zero.  With one dropper per slab the old "park the slab on the
 * dropper" was the same rule; with many droppers it would have freed
 * the slab under a slower dropper's window, which is why the holds
 * exist. */
#ifndef FPR_MSG_SLAB_SZ
/* less the buddy's header, as FPR_SLAB_MIN is: a request for the whole
 * floor was served from the order above it, so every message slab, and
 * every loop's state slab, was a 128 KiB block that 64 KiB was used of */
#define FPR_MSG_SLAB_SZ ((uw)64 * 1024 - 2 * sizeof(uw))
#endif
#define MSG_SLAB_SZ FPR_MSG_SLAB_SZ
static unsigned clz64(uint64_t x);
uw fpr_msg_slab_charge(uw need) {
  if (!need) return 0;
  if (need > (uw)-1 - sizeof(fpr_slab_t) - FPR_SLAB_PAD - 32) return (uw)-1;
  uw want = need + sizeof(fpr_slab_t) + FPR_SLAB_PAD + 32;
  if (want < MSG_SLAB_SZ) want = MSG_SLAB_SZ;
  /* What the buddy hands out: the next power of two (the floor, less its
   * header, rounds up to the floor's own block). */
  if (!(want & (want - 1))) return want;
  if (want > ((uw)-1 >> 1)) return (uw)-1;
  return (uw)1 << (64 - clz64(want - 1));
}
/* Charge a whole potential message slab per queued graph. Packing can share
 * slabs, so this deliberately overcounts; it includes the slab floor and
 * buddy rounding. Allocator arenas and the sender's reusable hold are separate.
 * Size walking does not allocate or park, so the hart-local copy pid is safe. */
uw fpr_msg_charge_to(V v, uw pid, int shared, uw limit) {
  if (!ISPTR(v)) return 0;
  fpr_hart_t *h = fpr_hart();
  uw prior = h ? h->copy_pid : 0;
  if (h) h->copy_pid = pid;
  uw left = limit;
  int fits = dc_budget(v, &left, 0);
  uw need = limit - left;
  if (h) h->copy_pid = prior;
  if (!fits) return (uw)-1;
  if (shared && !ISINT(v) && fpr_in_heap(v) && TID(v) != T_ACTOR) {
    fpr_slab_t *sl = *(fpr_slab_t **)((char *)v - 8);
    if (sl && (uw)(sl->end - (char *)sl) > need) need = (uw)(sl->end - (char *)sl);
  }
  return fpr_msg_slab_charge(need);
}
#if FPR_INL_CELL
/* a slot-carried message is one cell of exactly its preheader total (its
 * fields add nothing: fpr_msg_inline_size admits only what dc_budget counts
 * as free), so its charge is fpr_msg_charge_to's without the walk */
uw fpr_msg_inline_charge(uw total) { return fpr_msg_slab_charge(total); }
#endif
static fpr_slab_t *msg_slab_new(uw need) {
  if (need>(uw)-1-sizeof(fpr_slab_t)-FPR_SLAB_PAD) fpr_cpanic("message allocation size overflow");
  fpr_slab_t *sl = 0;
  uw want = need + sizeof(fpr_slab_t) + FPR_SLAB_PAD;
  if (want < MSG_SLAB_SZ) want = MSG_SLAB_SZ;
  if (!fpr_mem_own && fpr_is_process && fpr_grow_memory) sl = grant_take(need);
  if (!sl) {
    fpr_grant_t g = fpr_grow_counted(want, 6); /* msg */
    if (!g.ptr || g.size < need + sizeof(fpr_slab_t) + FPR_SLAB_PAD)
      fpr_exhausted("send: no block for the message slab");
    sl = (fpr_slab_t *)g.ptr;
    sl->end = (char *)g.ptr + g.size;
  }
  sl->owner = 0; /* ownerless from birth: freed wholesale on last drop */
  sl->escaped = 0;
  sl->holds = 0;
  sl->promoted = 0;
  sl->pushed = 0;
  sl->hp = fpr_slab_start(sl);
  sl->next = 0;
  return sl;
}
/* Build a flat outgoing string without first allocating the joined bytes in
 * the sender's pool. The caller owns the slab hold until ARC promotion. */
uw fpr_msg_concat_size(V left, V right) {
  str_t *x = (str_t *)left, *y = (str_t *)right;
  if (!ISPTR(left) || !ISPTR(right) || x->tid != T_STR || y->tid != T_STR)
    fpr_trap("sendConcat: not strings");
  uw overhead = sizeof(str_t) + FPR_MANAGED_PREFIX + 15 + sizeof(fpr_slab_t) + FPR_SLAB_PAD;
  if (x->len > (uw)-1 - overhead || y->len > (uw)-1 - overhead - x->len)
    fpr_trap("sendConcat: string size overflow");
  return dc_cellsz(sizeof(str_t) + x->len + y->len);
}
/* Reserve a construction hold independently of the sender's packing hold.
 * Large dedicated cells leave the current packing slab intact. */
static V msg_build_cell(uw raw, uw size, fpr_slab_t **hold) {
  fpr_slab_t **slot = fpr_acb_msg_slot(fpr_hart()->current);
  int pack = size <= MSG_SLAB_SZ - sizeof(fpr_slab_t) - FPR_SLAB_PAD;
  fpr_slab_t *sl = pack ? *slot : 0;
  if (sl && size > (uw)(sl->end - sl->hp)) {
    *slot = 0;
    fpr_slab_unhold(sl, 0);
    sl = 0;
  }
  if (sl) {
    fpr_lock(&arc_lock);
    sl->holds++;
    fpr_unlock(&arc_lock);
  } else {
    sl = msg_slab_new(size);
    sl->holds = pack ? 2 : 1;
    if (pack) *slot = sl;
    FPR_COST_ADD(fpr_hart(), cost_msg_slabs, 1);
  }
  *hold = sl;
  dctx_t c = {.hp=sl->hp, .sl=sl, .end=sl->end};
  V root = dc_bump(&c, raw);
  sl->hp = c.hp;
  return root;
}
uw fpr_msg_pair_size(void) { return dc_cellsz(8 + 2 * sizeof(V)); }
V fpr_msg_int_pair(V a, V b, fpr_slab_t **hold) {
  hdr_t *t = (hdr_t *)msg_build_cell(8 + 2 * sizeof(V), fpr_msg_pair_size(), hold);
  t->tid = T_TUP2; t->var = 0;
  FPR_FLD(t, 0) = a; FPR_FLD(t, 1) = b;
  return (V)t;
}
uw fpr_msg_con_size(uw n) { return dc_cellsz(8 + n * sizeof(V)); }
V fpr_msg_con(uint32_t tid, uint32_t var, uw n, const V *fs, fpr_slab_t **hold) {
  uw raw = 8 + n * sizeof(V);
  hdr_t *t = (hdr_t *)msg_build_cell(raw, dc_cellsz(raw), hold);
  t->tid = tid; t->var = var;
  for (uw i = 0; i < n; i++) FPR_FLD(t, i) = fs[i];
  return (V)t;
}
int fpr_msg_con_flat(uint32_t tid, uint32_t var, uw n, const V *fs, uw pid) {
  uintptr_t rawm = fpr_layout_any_raw ? fpr_layout_raw_mask(tid, var, 0, 0) : 0;
  for (uw i = 0; i < n; i++) {
    if (rawm && i < sizeof(uintptr_t) * 8 && (rawm & ((uintptr_t)1 << i))) continue;
    V x = fs[i];
    if (!ISPTR(x)) continue;
    if (fpr_in_heap(x)) {
      if (TID(x) == T_ACTOR) continue;
      return 0;
    }
    uw owner = image_owner_pid((const void *)x);
    if (owner && owner != pid) return 0;
  }
  return 1;
}
V fpr_msg_concat(V left, V right, uw size, fpr_slab_t **hold) {
  str_t *x = (str_t *)left, *y = (str_t *)right;
  uw n = x->len + y->len;
  str_t *s = (str_t *)msg_build_cell(sizeof(str_t) + n, size, hold);
  s->tid = T_STR;
  s->var = 0;
  s->len = n;
  __builtin_memcpy(s->bytes, x->bytes, x->len);
  __builtin_memcpy(s->bytes + x->len, y->bytes, y->len);
  return (V)s;
}

/* holds--; the slab goes home once nothing keeps it (arc_lock) */
static void slab_unhold_locked(fpr_slab_t *sl, uw count) {
  sl->holds -= count;
  if (sl->holds == 0 && sl->escaped == 0 && !sl->owner) fpr_slab_release(sl);
}
void fpr_slab_unhold(fpr_slab_t *sl, int locked) {
  if (!locked) fpr_lock(&arc_lock);
  slab_unhold_locked(sl, 1);
  if (!locked) fpr_unlock(&arc_lock);
}
void fpr_slabs_unhold(fpr_slab_t **sls, uw n) {
  fpr_lock(&arc_lock);
  for (uw i = 0; i < n;) {
    uw first = i++;
    while (i < n && sls[i] == sls[first]) i++;
    slab_unhold_locked(sls[first], i - first);
  }
  fpr_unlock(&arc_lock);
}
static void slab_free_ownerless(fpr_slab_t *sl); /* fwd: defined by the state copies */
static V msg_copy_held_in(V v, int fresh, uw pid, fpr_slab_t **hold) {
  if (!ISPTR(v)) {
#ifdef FPR_COST_PROBE
    fpr_hart_t *probe_hart = fpr_hart();
    FPR_COST_ADD(probe_hart, cost_copies, 1);
#endif
    return v;
  }
  fpr_hart_t *h = fpr_hart();
  if (h) h->copy_pid = pid;
  if (!fpr_in_heap(v)) { /* statics and bare actor handles: an image lookup */
    uw need = dc_size(v);
    FPR_COST_ADD(h, cost_copies, 1);
    FPR_COST_ADD(h, cost_copy_bytes, need);
    if (!need) return dc_dup(v, 0);
    /* a foreign static, or a Result whose payload is on the heap: copy below */
  }
  fpr_slab_t **slot = (!fresh && h && h->current) ? fpr_acb_msg_slot(h->current) : 0;
  fpr_slab_t *sl = slot ? *slot : 0;
  /* One pass: copy straight into the packing slab with its end as the
   * limit, commit the bump pointer on success.  The exact size walk
   * (dc_size) remains only for the overflow fallbacks below.  The
   * uncommitted bytes of a failed copy are never published; the next
   * copy overwrites them. */
  if (sl) {
    dctx_t c = {.hp=sl->hp, .sl=sl, .end=sl->end};
    V r = dc_dup(v, &c);
    if (!c.overflow) {
      uw need = c.hp - sl->hp;
      FPR_COST_ADD(h, cost_copies, 1);
      FPR_COST_ADD(h, cost_copy_bytes, need);
      sl->hp = c.hp;
      if (need && hold) {
        fpr_lock(&arc_lock);
        sl->holds++;
        fpr_unlock(&arc_lock);
        *hold = sl;
      }
      return r;
    }
    /* full: the sender's hold ends */
    *slot = 0;
    fpr_slab_unhold(sl, 0);
    sl = 0;
  }
  /* A flat heap string carries its exact copy footprint. Request room for
   * it on the first allocation, even when it exceeds the packing floor. */
  uw first_need = MSG_SLAB_SZ - sizeof(fpr_slab_t);
  if (TID(v) == T_STR && fpr_in_heap(v) && PREHEADER(v) > first_need)
    first_need = PREHEADER(v);
  sl = msg_slab_new(first_need);
  FPR_COST_ADD(fpr_hart(), cost_msg_slabs, 1);
  /* Allocation above can park; another actor on this hart can change it. */
  h = fpr_hart(); /* the sender may also have migrated while parked */
  if (h) h->copy_pid = pid;
  {
    dctx_t c = {.hp=sl->hp, .sl=sl, .end=sl->end};
    V r = dc_dup(v, &c);
    if (!c.overflow) {
      uw need = c.hp - sl->hp;
      FPR_COST_ADD(h, cost_copies, 1);
      FPR_COST_ADD(h, cost_copy_bytes, need);
      sl->hp = c.hp;
      if (!need) { slab_free_ownerless(sl); return r; } /* unreachable today: heap graphs copy at least one cell */
      if (slot && need + sizeof(fpr_slab_t) + FPR_SLAB_PAD <= MSG_SLAB_SZ) {
        sl->holds = 1; /* the sender keeps packing into it */
        *slot = sl;
      }
      if (hold) {
        fpr_lock(&arc_lock);
        sl->holds++;
        fpr_unlock(&arc_lock);
        *hold = sl;
      }
      return r;
    }
  }
  /* Bigger than a floor slab: the exact two-pass path, a slab of its own. */
  slab_free_ownerless(sl);
  {
    uw need = dc_size(v);
    FPR_COST_ADD(fpr_hart(), cost_copies, 1);
    FPR_COST_ADD(fpr_hart(), cost_copy_bytes, need);
    sl = msg_slab_new(need);
    FPR_COST_ADD(fpr_hart(), cost_msg_slabs, 1);
    h = fpr_hart();
    if (h) h->copy_pid = pid;
    dctx_t c = {sl->hp, sl};
    V r = dc_dup(v, &c);
    sl->hp = c.hp;
    if (hold) {
      fpr_lock(&arc_lock);
      sl->holds++;
      fpr_unlock(&arc_lock);
      *hold = sl;
    }
    return r;
  }
}
static V msg_copy_in(V v, int fresh, uw pid) { return msg_copy_held_in(v, fresh, pid, 0); }
/* copy v into the sender's message slab; returns the new root (or v
 * itself when there is nothing to copy: ints, statics, bare handles) */
#ifndef FPR_MSG_PACK
#define FPR_MSG_PACK 1 /* 0: a slab per message (the bisecting switch) */
#endif
V fpr_msg_copy(V v) { return msg_copy_in(v, !FPR_MSG_PACK, fpr_current_pid()); }
/* ... for a receiver in process pid: what may leave a mortal image is
 * decided against it (img_foreign) */
V fpr_msg_copy_to(V v, uw pid) { return msg_copy_in(v, !FPR_MSG_PACK, pid); }
V fpr_msg_copy_held_to(V v, uw pid, fpr_slab_t **hold) { return msg_copy_held_in(v, !FPR_MSG_PACK, pid, hold); }

/* ---- small flat messages, carried in the ring (actors.c) -------------
 * QOS docs/2026-11-09-ACTOR-ROUND-TRIP.md, step 3.  A message that is ONE
 * heap cell whose every field passes by value -- ints, nil, actor handles,
 * statics of the receiver's own image: exactly the fields dc_dup returns
 * unchanged -- needs no message slab, no generic copy and no ARC entry.
 * The sender copies the cell into its channel slot's cell area; the
 * receiver copies it into its own memory before it frees the slot, so
 * what it holds is an ordinary local value.  A cell in a slot carries
 * &inl_mark as its slab word: never promoted, so a drop of one is the
 * lock-free no-op (arc_decref_in's pre-check). */
#if FPR_INL_CELL
static fpr_slab_t inl_mark;
uw fpr_msg_inline_size(V v, uw pid) {
  if (ISINT(v) || !v || !fpr_in_heap(v)) return 0;
  uw tid = TID(v);
  if (tid == T_LIST || (tid >= T_STR && tid <= T_BIGINT)) return 0;
  uw total = PREHEADER(v);
  if (total > FPR_INL_CELL) return 0;
  uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
  V *f = (V *)((char *)v + 8);
  uw ok = total;
  RAW_LAZY;
  for (uw i = 0; i < nf; i++) {
    V x = f[i];
    if (ISINT(x) || !x || RAW_AT(v, i)) continue;
    if (fpr_in_heap(x)) {
      if (TID(x) == T_ACTOR) continue;
      ok = 0;
      break;
    }
    uw owner = image_owner_pid((const void *)x);
    if (owner && owner != pid) { ok = 0; break; }
  }
  return ok;
}
V fpr_msg_inline_put(char *cell, V v, uw total) {
  allocation_header(cell, total, &inl_mark, FPR_MANAGED_PREFIX);
  __builtin_memcpy(cell + FPR_MANAGED_PREFIX, (char *)v, total - FPR_MANAGED_PREFIX);
  return (V)(cell + FPR_MANAGED_PREFIX);
}
uw fpr_msg_inline_total(V v) { return PREHEADER(v); }
/* the receiver's own copy, in its current pool or region */
V fpr_msg_inline_take(V v) {
  uw raw = PREHEADER(v) - FPR_MANAGED_PREFIX;
  V n = fpr_alloc(raw);
  __builtin_memcpy((char *)n, (char *)v, raw);
  return n;
}
#endif /* FPR_INL_CELL */
/* An unpublished actor's entry gets an independent ownerless slab.  Its
 * hold replaces an ARC root reservation: no table growth can panic after
 * admission.  Captures can still escape through the usual ARC rules; the
 * slab returns only after both that escape count and this hold reach zero. */
int fpr_entry_copy_try(V v, uw pid, V *out, fpr_slab_t **hold) {
  fpr_hart_t *h = fpr_hart();
  h->copy_pid = pid;
  uw need = dc_size(v);
  *hold = 0;
  if (!need) { *out = dc_dup(v, 0); return 1; }
  if (need > (uw)-1 - sizeof(fpr_slab_t) - FPR_SLAB_PAD) return 0;
  fpr_slab_t *sl = fpr_slab_new(need + sizeof(fpr_slab_t) + FPR_SLAB_PAD);
  if (!sl) return 0;
  sl->owner = 0; sl->escaped = 0; sl->holds = 1; sl->promoted = 0; sl->pushed = 0;
  sl->hp = fpr_slab_start(sl); sl->next = 0;
  /* The slab allocation can park this actor and resume it on another hart. */
  fpr_hart()->copy_pid = pid;
  dctx_t c = {sl->hp, sl};
  *out = dc_dup(v, &c);
  sl->hp = c.hp;
  *hold = sl;
  FPR_COST_ADD(h, cost_copies, 1);
  FPR_COST_ADD(h, cost_copy_bytes, need);
  FPR_COST_ADD(h, cost_msg_slabs, 1);
  return 1;
}
/* ... into a slab of its own: Sys.arena's transfer copy, freed by hand */
V fpr_msg_copy_fresh(V v) { return msg_copy_in(v, 1, fpr_current_pid()); }

/* keep: retain a received value past its message's drop -- a deep copy
 * into the CALLER'S OWN pool (fpr_alloc), vectors included (v2: a
 * kept vector is the keeper's own; nothing outlives its slab by
 * reference).  This is the one retention annotation the turn-scoped
 * model needs. */
/* Stack-local to one close, even if allocation parks and changes harts.
 * A null plan means unconditional deep keep (messages and explicit turns).
 * A null closing pool still permits measurement of a full copy. */
/* Bounded, invocation-local index. Exact addresses only, never structural
 * equality. A collision evicts an optimization, not a live reference.
 * A zero destination is a sizing visit, never a reusable copy. */
#define KP_SLOTS 32
typedef struct { V src, dst; } kp_entry_t;
typedef struct { kp_entry_t entries[KP_SLOTS]; } kp_memo_t;
typedef struct {
  fpr_pool_t *closing;
  kp_memo_t *memo;
  int copied_vector;
#ifdef FPR_REGION_PROFILE
  uw hits;
  unsigned long long bytes;
#endif
} kp_plan_t;

static inline kp_entry_t *kp_entry(kp_plan_t *plan, V v) {
  uw i = (((uw)v >> 3) * 2654435761u) >> 16;
  return &plan->memo->entries[i & (KP_SLOTS - 1)];
}
static inline V kp_previous(kp_plan_t *plan, V v) {
  kp_entry_t *e = kp_entry(plan, v);
  if (e->src != v || !e->dst) return 0;
#ifdef FPR_REGION_PROFILE
  plan->hits++;
#endif
  return e->dst;
}

static inline int kp_outer(kp_plan_t *plan, V v) {
  return plan && plan->closing && TID(v) != T_ACTOR && dc_outside(v, plan->closing);
}

static inline V kp_alloc(kp_plan_t *plan, uw bytes) {
#ifdef FPR_REGION_PROFILE
  if (plan) plan->bytes += bytes; /* requested managed bytes, excluding raw columns */
#else
  (void)plan;
#endif
  return fpr_alloc(bytes);
}

static V kp_copy(kp_plan_t *plan, V v);
/* Keep the ordinary one-head loop constant-width. For private cells the
 * encoded width determines how many payloads precede the tail. */
static inline __attribute__((always_inline)) V keep_spine(kp_plan_t *plan, V v, int packed) {
  V first = 0, *patch = &first;
  V cur = v;
  unsigned heads;
  while (!ISINT(cur) && fpr_in_heap(cur) && (heads = packed ? spine_payloads(cur) : (TID(cur) == T_LIST && ((hdr_t *)cur)->var == 1))) {
    if (kp_outer(plan, cur)) { *patch = cur; return first; }
    if (plan && plan->memo && cur != v) {
      V prev = kp_previous(plan, cur);
      if (prev) { *patch = prev; return first; }
    }
    uw t = PREHEADER(cur);
    V n = kp_alloc(plan, t - FPR_MANAGED_PREFIX);
    __builtin_memcpy((void *)n, (void *)cur, t - FPR_MANAGED_PREFIX);
    *patch = n;
    if (plan && plan->memo) *kp_entry(plan, cur) = (kp_entry_t){cur, n};
    for (unsigned i=0; i<heads; ++i) spine_slots(n)[i] = kp_copy(plan, spine_slots(cur)[i]);
    patch = &spine_slots(n)[heads];
    cur = spine_slots(cur)[heads];
  }
  *patch = kp_copy(plan, cur);
  return first;
}

static V kp_copy_cell(kp_plan_t *plan, V v);
static V kp_copy(kp_plan_t *plan, V v) {
  if (ISINT(v) || !v || !fpr_in_heap(v)) return v;
  if (kp_outer(plan, v)) return v;
  if (!plan || !plan->memo || TID(v) == T_VEC || TID(v) == T_ACTOR)
    return kp_copy_cell(plan, v);
  V prev = kp_previous(plan, v);
  if (prev) return prev;
  V out = kp_copy_cell(plan, v);
  *kp_entry(plan, v) = (kp_entry_t){v, out};
  return out;
}

static V kp_copy_cell(kp_plan_t *plan, V v) {
  uw total = PREHEADER(v);
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_VEC: {
      { fpr_hart_t *mh = fpr_hart(); if (mh && mh->copy_movevec && vec_movable_here(v)) return v; } /* a turn's final state */
      vec_t *x = (vec_t *)v;
      { fpr_hart_t *mh = fpr_hart();
        if (mh && mh->copy_movevec && map_inplace(v)) { /* the table stays; its boxed elements are copied */
          if (!(x->var & MM_EPH)) return v;
          fpr_pool_t *base = mm_base_pool();
          int eph = 0;
          for (uw k = 0; k < x->ncols; k++)
            if (x->cols[k] && !VK_RAW(x->kinds[k]))
              for (uw i = 0; i < x->len; i++) {
                V n = kp_copy(plan, vcell_value(x->kinds[k], x->cols[k]->base[i]));
                x->cols[k]->base[i] = vcell_word(x->kinds[k], n);
                if (!eph && mm_ephemeral(n, base)) eph = 1;
              }
          if (!eph) x->var &= ~MM_EPH;
          return v;
        } }
      if (plan) plan->copied_vector = 1;
      vec_t *n = (vec_t *)kp_alloc(plan, sizeof(vec_t));
      n->tid = T_VEC;
      n->var = x->var;
      n->len = x->len; n->eltid = x->eltid; n->elvar = x->elvar;
      n->ncols = x->ncols; n->kinds = 0; n->cols = 0;
      n->shape_len=x->shape_len; n->shape=0;
      if (x->shape_len) {
        n->shape=(vec_shape_t *)fpr_alloc_raw(x->shape_len*sizeof(vec_shape_t));
        __builtin_memcpy(n->shape,x->shape,x->shape_len*sizeof(vec_shape_t));
      }
      if (x->ncols) {
        n->cols = (col_t **)fpr_alloc_raw(x->ncols * sizeof(col_t *));
        n->kinds = (uint8_t *)fpr_alloc_raw(VKINDS_BYTES(x->ncols));
        for (uw k = 0; k < VKINDS_BYTES(x->ncols); k++) n->kinds[k] = k < x->ncols ? x->kinds[k] : 0;
        for (uw k = 0; k < x->ncols; k++) n->cols[k] = 0;
      }
      for (uw k = 0; k < x->ncols; k++) {
        if (!x->cols[k]) continue;
        col_t *nc = (col_t *)fpr_alloc_raw(sizeof(col_t));
        nc->cap = 0;
        nc->base = 0;
        if (x->len) {
          nc->base = (uw *)fpr_alloc_raw(x->len * sizeof(uw));
          nc->cap = x->len;
          if (VK_RAW(x->kinds[k]))
            __builtin_memcpy(nc->base, x->cols[k]->base,
                             x->len * sizeof(uw));
          else
            for (uw i = 0; i < x->len; i++)
              nc->base[i] = vcell_word(x->kinds[k], kp_copy(plan, vcell_value(x->kinds[k], x->cols[k]->base[i])));
        }
        n->cols[k] = nc;
      }
      return (V)n;
    }
    case T_ACTOR: return v;
    case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: {
      V n = kp_alloc(plan, total - FPR_MANAGED_PREFIX);
      __builtin_memcpy((void *)n, (void *)v, total - FPR_MANAGED_PREFIX);
      return n;
    }
    case T_PAP: {
      V n = kp_alloc(plan, total - FPR_MANAGED_PREFIX);
      __builtin_memcpy((void *)n, (void *)v, total - FPR_MANAGED_PREFIX);
      pap_t *p = (pap_t *)n;
      for (uw i = 0; i < p->nargs; i++) p->args[i] = (uw)kp_copy(plan, (V)p->args[i]);
      return n;
    }
    case T_LIST:
      if (h->var == 1) return keep_spine(plan, v, 0);
      /* Heap Nil has no fields. */
      {
        V n = kp_alloc(plan, total - FPR_MANAGED_PREFIX);
        __builtin_memcpy((void *)n, (void *)v, total - FPR_MANAGED_PREFIX);
        return n;
      }
    case T_STORED_LIST:
      return keep_spine(plan, v, 1);
    default: {
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V n = kp_alloc(plan, total - FPR_MANAGED_PREFIX);
      __builtin_memcpy((void *)n, (void *)v, total - FPR_MANAGED_PREFIX);
      V *f = (V *)((char *)n + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) if (CANDIDATE(f[i]) && !RAW_AT(v, i)) f[i] = kp_copy(plan, f[i]);
      return n;
    }
  }
}
static V kp_dup(V v) { return kp_copy(0, v); }

/* kp_copy's walk without the copy: does copying v cost at least *left bytes?
 * Counts what kp_copy would allocate (a cell each time it is reached, a moved
 * Vector nothing) and stops as soon as the answer is yes, so the walk never
 * goes further than the bytes it asks about. */
static int kp_reaches(kp_plan_t *plan, V v, uw *left) {
  for (;;) {
    if (ISINT(v) || !v || !fpr_in_heap(v)) return 0;
    hdr_t *h = (hdr_t *)v;
    if (h->tid == T_ACTOR || kp_outer(plan, v)) return 0; /* shared; refused by the copy */
    if (h->tid == T_VEC) {
      fpr_hart_t *mh = fpr_hart();
      if (mh && mh->copy_movevec && vec_movable_here(v)) return 0;
      vec_t *x = (vec_t *)v;
      if (mh && mh->copy_movevec && map_inplace(v)) { /* kp_copy copies only its boxed elements */
        if (!(x->var & MM_EPH)) return 0;
        for (uw k = 0; k < x->ncols; k++)
          if (x->cols[k] && !VK_RAW(x->kinds[k]))
            for (uw i = 0; i < x->len; i++) if (kp_reaches(plan, vcell_value(x->kinds[k], x->cols[k]->base[i]), left)) return 1;
        return 0;
      }
      uw n = dc_cellsz(sizeof(vec_t));
      for (uw k = 0; k < x->ncols; k++) if (x->cols[k]) n += dc_rawsz(sizeof(col_t)) + dc_rawsz(x->len * sizeof(uw));
      if (n >= *left) return 1;
      *left -= n;
      for (uw k = 0; k < x->ncols; k++)
        if (x->cols[k] && !VK_RAW(x->kinds[k]))
          for (uw i = 0; i < x->len; i++) if (kp_reaches(plan, vcell_value(x->kinds[k], x->cols[k]->base[i]), left)) return 1;
      return 0;
    }
    if (plan && plan->memo) {
      kp_entry_t *e = kp_entry(plan, v);
      if (e->src == v) return 0;
      *e = (kp_entry_t){v, 0};
    }
    uw total = PREHEADER(v);
    if (total >= *left) return 1;
    *left -= total;
    switch (h->tid) {
      case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: return 0;
      case T_PAP: {
        pap_t *pp = (pap_t *)v;
        for (uw i = 0; i < pp->nargs; i++) if (kp_reaches(plan, (V)pp->args[i], left)) return 1;
        return 0;
      }
      case T_STORED_LIST: case T_LIST: {
        unsigned heads = spine_payloads(v);
        if (!heads) return 0;
        for (unsigned i=0; i<heads; ++i) if (kp_reaches(plan, spine_slots(v)[i], left)) return 1;
        v = spine_slots(v)[heads];
        continue;
      }
      default: {
        uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
        V *f = (V *)((char *)v + 8);
        RAW_LAZY;
        for (uw i = 0; i < nf; i++) if (CANDIDATE(f[i]) && !RAW_AT(v, i) && kp_reaches(plan, f[i], left)) return 1;
        return 0;
      }
    }
  }
}
static V g_keep(V v) { return kp_dup(v); }

FPR_FN(fpr_g_keep, g_keep, 1);

