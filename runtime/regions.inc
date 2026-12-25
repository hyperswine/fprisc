/* ---- Sys.arena: the structured arena --------------------------------
 * poolReset's "no live locals" contract was a footgun by construction:
 * the reset nukes the CALLER's pool, so every local had to be proven
 * dead by hand.  Sys.arena inverts it: run the thunk under a FRESH
 * pool (pool_override in cur_pool), deep-copy the RESULT out through a
 * message slab, tear the arena pool down wholesale, then copy the
 * result into the caller's own pool.  Escapes are impossible by
 * construction -- not because an analysis proved them absent, but
 * because the result is the only thing that leaves and it leaves BY
 * COPY.  Caller locals are untouched (different pool).  The sacrifice
 * is one deep copy of the result: the theme of this whole patch set.
 *
 * HONEST REFUSAL: a Vector result cannot escape -- its storage lives
 * in the arena slabs being torn down, and CoW sharing would dangle.
 * Detected by walk, refused with a message.  Return scalars, strings,
 * or trees; build pool-owned vectors OUTSIDE arenas (their whole point
 * is stable identity, which is the opposite of arena scoping).
 * Nested arenas work (the previous override is saved/restored). */
static int has_vec(V v) {
  if (ISINT(v) || !v || !fpr_in_heap(v)) return 0;
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
    case T_VEC: return 1;
    case T_ACTOR: case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: return 0;
    case T_PAP: {
      pap_t *p = (pap_t *)v;
      for (uw i = 0; i < p->nargs; i++)
        if (has_vec((V)p->args[i])) return 1;
      return 0;
    }
    case T_STORED_LIST: case T_LIST: {
      V c = v;
      unsigned heads;
      while (!ISINT(c) && fpr_in_heap(c) && (heads = spine_payloads(c))) {
        for (unsigned i=0; i<heads; ++i) if (has_vec(spine_slots(c)[i])) return 1;
        c = spine_slots(c)[heads];
      }
      /* the tail: the static nil (not in the heap), a nil ON the heap -- a
       * primitive's, or another process's nil, copied with the message it
       * ended (its image's statics are foreign there) -- whose cell holds
       * nothing, or an improper tail.  The heap nil used to be followed as
       * a list again, onto itself: a Sys.loop whose state held a list a
       * program had sent spun for ever (dc_size had the same fix). */
      if (!ISINT(c) && c && fpr_in_heap(c) && TID(c) == T_LIST) return 0;
      return has_vec(c);
    }
    default: {
      uw total = PREHEADER(v);
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V *f = (V *)((char *)v + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++)
        if (CANDIDATE(f[i]) && !RAW_AT(v, i) && has_vec(f[i])) return 1;
      return 0;
    }
  }
}

/* a boundary's old state dies: every Vector in it that the copy COPIED (one
 * not movable here) is released, the moved ones live on in the new state.
 * Vectors are linear: the dying state is their one owner. */
static int vec_movable_here(V v);
static void vec_release_walk(kp_plan_t *plan, V v) {
  if (ISINT(v) || !v || !fpr_in_heap(v)) return;
  if (kp_outer(plan, v)) return;
  hdr_t *h = (hdr_t *)v;
  switch (h->tid) {
#ifdef FPR_BUILTIN
    case T_VEC: return; /* vec.c is not in a builtin image: no Vector reaches here */
#else
    case T_VEC: if (!vec_movable_here(v) && !map_inplace(v)) fpr_vec_release(v); return; /* moved, or kept in place */
#endif
    case T_ACTOR: case T_STR: case T_BIGINT: case T_BITS: case T_DEVICE: case T_REGISTER: return;
    case T_PAP: {
      pap_t *p = (pap_t *)v;
      for (uw i = 0; i < p->nargs; i++) vec_release_walk(plan, (V)p->args[i]);
      return;
    }
    case T_STORED_LIST: case T_LIST: {
      V c = v;
      unsigned heads;
      while (!ISINT(c) && fpr_in_heap(c) && (heads = spine_payloads(c))) {
        if (kp_outer(plan, c)) return;
        for (unsigned i=0; i<heads; ++i) vec_release_walk(plan, spine_slots(c)[i]);
        c = spine_slots(c)[heads];
      }
      if (!ISINT(c) && c && fpr_in_heap(c) && TID(c) == T_LIST) return;
      vec_release_walk(plan, c);
      return;
    }
    default: {
      uw total = PREHEADER(v);
      uw nf = (total - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
      V *f = (V *)((char *)v + 8);
      RAW_LAZY;
      for (uw i = 0; i < nf; i++) if (CANDIDATE(f[i]) && !RAW_AT(v, i)) vec_release_walk(plan, f[i]);
      return;
    }
  }
}

static void vec_release_in(V v) { vec_release_walk(0, v); }

static void arena_open(struct fpr_pool **slot, fpr_pool_t *ap) {
  if (cur_pool(fpr_hart())->fixed_heap)
    fpr_actor_fail("fixed heap: scratch arenas require separate admission");
  fpr_pool_init(ap, fpr_bkt_take()); /* bigfree=0 matters: a stack pool
                                      * with garbage there walked it as
                                      * a freelist on any >ceiling alloc */
  if (!ap->buckets) fpr_exhausted("Sys.arena: no memory for a bucket array");
  fpr_bump_close(fpr_hart());
  *slot = (struct fpr_pool *)ap;
}
/* teardown, poolReset-style, under arc_lock (owner/escaped race) */
static void arena_close(struct fpr_pool **slot, fpr_pool_t *ap, struct fpr_pool *prev) {
  fpr_bump_close(fpr_hart());
  fpr_lock(&arc_lock);
  fpr_slab_t *sl = ap->cur;
  while (sl) {
    fpr_slab_t *nx = sl->next;
    if (sl->escaped == 0) slab_home(sl);
    else sl->owner = 0; /* something was sent from inside: orphan it */
    sl = nx;
  }
  fpr_unlock(&arc_lock);
  if (ap->buckets) fpr_bkt_put(ap->buckets); /* a compiler region has none */
  *slot = prev;
}
/* TURN END, the arena staying open for the next turn: everything
 * allocated this turn is dead.  The chain head -- the newest and largest
 * slab, the size the turn's doubling settled on -- stays with its bump
 * pointer rewound; the slabs behind it go home; a slab something escaped
 * from (sent by reference from inside the turn) is orphaned and returns
 * when its last promoted object drops.  The bucket array is cleared, not
 * returned: every recorded free cell was in a slab this walk just rewound,
 * recycled or orphaned (poolReset says the same).  Closing and reopening
 * the arena every turn -- a slab and a bucket array taken and returned,
 * the array zeroed on the way -- was most of a small turn
 * (docs/2026-10-19-RECEIVE-TURN-ARENA.md). */
static void arena_reset(fpr_pool_t *ap) {
  uw pushed = 0; /* did any cell of any slab reach the buckets this turn */
  fpr_bump_close(fpr_hart());
  fpr_lock(&arc_lock);
  fpr_slab_t *sl = ap->cur, *keep = 0;
  while (sl) {
    fpr_slab_t *nx = sl->next;
    pushed |= sl->pushed;
    if (sl->escaped) sl->owner = 0;
    else if (!keep) keep = sl;
    else slab_home(sl);
    sl = nx;
  }
  if (keep) {
    keep->hp = fpr_slab_start(keep);
    keep->next = 0;
    keep->promoted = 0; /* reissued: nothing in it is referenced (fpr_arc_decref) */
    keep->pushed = 0;
  }
  ap->cur = keep;
  ap->bigfree = 0; /* big free blocks were in the slabs just rewound or recycled */
  fpr_unlock(&arc_lock);
  /* nothing pushes after the unlock: a clean slab had no promoted object
   * to drop, an orphaned one is owned by no pool.  A turn that freed
   * nothing leaves the heads as the last zeroing left them. */
  if (pushed && ap->buckets) __builtin_memset(ap->buckets, 0, FPR_NBUCKETS * sizeof(void *));
}
static void no_vec_out(V r, const char *who) {
  if (has_vec(r))
    fpr_cpanic(who);
}

/* ---- transfer slabs ---------------------------------------------------
 * The state that crosses a turn boundary is copied into an ownerless slab
 * of its own (a message slab in all but name).  A scope keeps two: `held`,
 * the state the next turn reads, and `spare`, the slab the previous state
 * was in, kept once nothing else references it, for the next copy -- so a
 * loop in its steady state takes no slab from the buddy at all.  A state
 * that does not fit the spare takes a fresh, bigger slab and the spare goes
 * home; a state slab retired into an occupied spare keeps the larger of the
 * two.  Loop exit and death free both.  A slab a promoted object still
 * pins is never reused: it returns when that object drops, as before. */
/* These frames live on the actor's stack. The reaper visits them before
 * recycling that stack, including when a region is parked in receive or
 * allocation. Keep this separate from the one pending external request:
 * a scoped callback may itself wait for heap admission or a syscall. */
struct fpr_scope {
  struct fpr_scope *previous;
  fpr_pool_t *arena;
  V held;
  fpr_slab_t *spare;
  fpr_slab_t *state_slab, *next_slab; /* each carries one scope hold */
  uw generations;
  int immutable_state, preserve_state;
  uw rx_mark; /* the actor's received-root count at entry: the roots above it
               * were taken inside this region and die at its boundary */
  /* a compiler-placed region (fpr.h): heap-allocated in the base pool, its
   * arena inside it; 0 seq for the stack scopes of Sys.arena/loop/loopWith */
  uw seq;
  struct fpr_pool *prev_override;
  /* the message slab the last received root was charged for (fpr_rx_push):
   * a receive loop's turns are charged a slab once per slab they pin */
  fpr_slab_t *msg_slab;
  /* a pure loop region's copy-out schedule (g_region_cycle): the bytes its
   * last copy produced, and the arena's bump gauge when it was taken */
  uw live_bytes, alloc_mark;
  unsigned hint; /* learning threshold and site, zero for ordinary placement */
  int receive; /* opened at a receive loop's entry (g_region_open) */
  int mutating; /* its loop runs a consuming twin (REGION_MUT_BIT): see transfer_copy_in */
  uw mut_comp;  /* which component of the packed state the twin writes: 0 unknown
                 * (the whole state), k > 0 the (k-1)th, REGION_MUT_ALL the state */
  int declined; uw declined_bytes; /* transfer_copy_in found too much would survive */
  uw retry_at; /* after a declined copy: the arena gauge to reach before the next try */
  uw decline_run; /* declines since the last copy: each waits twice as long */
  fpr_pool_t ap;
};
static struct fpr_scope *FPR_PER_HART(bootstrap_scopes);
static struct fpr_scope **scope_push(struct fpr_scope *scope) {
  fpr_hart_t *h = fpr_hart();
  struct fpr_scope **head = h->current ? fpr_acb_scope_slot(h->current)
                                     : &bootstrap_scopes[h->id];
  scope->previous = *head;
  scope->arena = 0;
  scope->held = 0;
  scope->spare = 0;
  scope->state_slab = scope->next_slab = 0;
  scope->generations = 0; scope->immutable_state = scope->preserve_state = 0;
  scope->live_bytes = scope->alloc_mark = 0; scope->receive = 0; scope->mutating = 0; scope->mut_comp = 0; scope->declined = 0; scope->declined_bytes = 0; scope->retry_at = 0; scope->decline_run = 0;
  scope->rx_mark = h->current ? fpr_acb_rx(h->current)->n : 0;
  scope->seq = 0;
  scope->prev_override = 0;
  scope->msg_slab = 0;
  *head = scope;
  return head;
}
/* a scope leaves the chain from wherever it is: the copy out of a closing
 * region allocates in the enclosing pool, and that allocation can open a
 * pending call region (region_trip), whose scope then sits ABOVE the one
 * closing.  It belongs to the enclosing call and stays; only `scope` goes. */
static void scope_unlink(struct fpr_scope **head, struct fpr_scope *scope) {
  for (struct fpr_scope **at = head; *at; at = &(*at)->previous)
    if (*at == scope) { *at = scope->previous; return; }
}
/* a turn boundary: the next state (or the arena's result) has just been copied
 * out, so the message roots this region's turn took have no reader left */
static void scope_roots_die(struct fpr_scope *scope) {
  fpr_hart_t *h = fpr_hart(); /* re-read: the actor may have migrated */
  if (h && h->current) fpr_rx_release(h->current, scope->rx_mark);
}
static uw slab_room(fpr_slab_t *sl) { return (uw)(sl->end - fpr_slab_start(sl)); }
/* an ownerless slab nothing references any more goes home (arc_lock: the
 * owner/escaped protocol slab_home's callers keep) */
static void slab_free_ownerless(fpr_slab_t *sl) {
  fpr_lock(&arc_lock);
  slab_home(sl);
  fpr_unlock(&arc_lock);
}
/* Generations stay INSIDE one transfer slab, so even an exported ARC root
 * still pins its whole graph. At most eight turns append before a deep
 * compaction; lack of capacity or any mutable state forces a full copy.
 * Borrowed state is immutable: native constructor reuse requires a fresh,
 * nonescaping root and cannot cross a region reset (Reuse.hs). Foreign code
 * must honor that same value contract; arbitrary writes into tuples are not
 * a supported state API. Vectors/device/register storage never appends.
 * Zero/one restores full copying. Builtin heaps retain their existing path. */
#ifndef FPR_STATE_GENERATIONS
#define FPR_STATE_GENERATIONS 8
#endif
static V transfer_copy_in(V v, struct fpr_scope *scope, const char *novec, int movevec, struct fpr_pool *region, uw survive_limit, V mut_root) {
  fpr_hart_t *h = fpr_hart();
  uw pid = fpr_current_pid();
  fpr_slab_t *retain = scope->state_slab;
  if (FPR_STATE_GENERATIONS <= 1 || !scope->immutable_state || scope->mutating ||
      scope->generations >= FPR_STATE_GENERATIONS ||
      (retain && __atomic_load_n(&retain->promoted, __ATOMIC_ACQUIRE))) retain = 0;
  if (h) { h->copy_pid = pid; h->copy_movevec = (uw)movevec; }
  int immutable = 1;
  /* a region copy: the bytes a tree walk of distinct cells could find -- what
   * the arena bumped since its reset, the state slab, and a slab of slack for
   * the ownerless slabs the state may still reach */
  uw cap = 0;
  if (region) {
    cap = scope->ap.allocated - scope->alloc_mark + (uw)FPR_REGION_SLAB;
    if (scope->state_slab) cap += (uw)(scope->state_slab->hp - fpr_slab_start(scope->state_slab));
  }
  /* in a run of declines (a builder), the walk need only learn that more than
   * the limit survives: it stops there.  The first walk after a copy goes to
   * the cap, where passing it proves sharing rather than survival. */
  int quick = region && survive_limit && scope->decline_run && survive_limit < cap;
  dc_sz_t z = {.retain = retain, .region = region, .left = quick ? survive_limit : cap, .mut_root = mut_root, .quick = quick};
  uw need = dc_size_in(v, &z, &immutable);
  if (quick && z.over) {
    if (h) h->copy_movevec = 0;
    scope->declined = 1;
    scope->declined_bytes = survive_limit + 1;
    return v;
  }
  z.quick = 0; /* it finished under the limit: the walks below count every cell */
  if (retain && !z.over && (!immutable || need > (uw)(retain->end - retain->hp))) {
    retain = 0;
    immutable = 1;
    z.retain = 0; z.left = cap;
    need = dc_size_in(v, &z, &immutable);
  }
  fpr_slab_t *table = 0;
  dc_share_t share;
  /* shared: size again counting each cell once, then copy once.  Either the
   * walk passed the cap, which only sharing can do, or it would decline the
   * copy: a state of versions sharing their tails looks, walked as a tree,
   * like one that survives -- counted once, it may be mostly garbage. */
  if (z.over || (region && survive_limit && need > survive_limit)) {
    retain = 0;
    immutable = 1;
    /* every distinct cell is at least 16 bytes and the tree walk counted
     * each at least once: a walk that finished under the cap bounds them
     * by its count, which is often far below the arena's (the table's
     * clear was a memset, and fresh pages, the size of the whole arena) */
    uw bound = z.over || need > cap ? cap : need;
    uw slots = 64;
    while (slots < 2 * (bound / 16)) slots *= 2;
    /* msg_slab_new may park: the actor can migrate */
    table = msg_slab_new(slots * 2 * sizeof(uw));
    h = fpr_hart();
    if (h) { h->copy_pid = pid; h->copy_movevec = (uw)movevec; }
    share.mask = slots - 1; share.n = 0; share.limit = slots / 4 * 3; share.full = 0;
    share.tag = 1; share.occupied = 0;
    share.key = (uw *)fpr_slab_start(table);
    share.val = (V *)(share.key + slots);
    __builtin_memset(share.key, 0, slots * sizeof(uw));
    z.retain = 0; z.share = &share;
    need = dc_size_in(v, &z, &immutable);
    if (share.full) { /* more distinct cells than the region could hold: a tree copy, as before */
      z.share = 0;
      slab_free_ownerless(table);
      table = 0;
      immutable = 1;
      z.left = ~(uw)0; z.over = 0;
      need = dc_size_in(v, &z, &immutable);
      __atomic_fetch_add(&region_shared_full, 1, __ATOMIC_RELAXED);
    } else {
      share.n = 0;
      share.tag = 2; /* the copy's map starts empty: its entries carry the new tag */
      __atomic_fetch_add(&region_shared_copies, 1, __ATOMIC_RELAXED);
    }
  }
  if (h) h->copy_movevec = 0;
  /* a copy that would keep more than the limit frees too little to pay for
   * itself (a builder: all it allocates is its result); the caller keeps the
   * arena and asks again once it has grown past this size */
  if (survive_limit && need > survive_limit) {
    if (table) slab_free_ownerless(table);
    scope->declined = 1;
    scope->declined_bytes = need;
    return v;
  }
  FPR_COST_ADD(h, cost_copies, 1);
  FPR_COST_ADD(h, cost_copy_bytes, need);
  FPR_COST_ADD(h, cost_state_copies, 1);
  FPR_COST_ADD(h, cost_state_bytes, need);
  scope->immutable_state = immutable;
  if (retain && (need || dc_retained(v, retain))) {
    scope->preserve_state = 1; /* cancellation also owns the slab mid-copy */
    scope->generations++;
    dctx_t c = {.hp=retain->hp, .sl=retain, .novec=novec, .movevec=movevec, .retain=retain, .region=region, .mut_root=mut_root};
    V r = dc_dup(v, &c);
    retain->hp = c.hp;
    return r;
  }
  scope->generations = 0;
  if (table && !need) { slab_free_ownerless(table); table = 0; }
  /* a region copy that finds nothing to copy: everything it reaches lies
   * outside the region (or is an int, static, handle or moved Vector) */
  if (!need && region) return v;
  if (!need) { /* ints, statics, handles, or a moved Vector */
    if (movevec && !ISINT(v) && v && fpr_in_heap(v) && TID(v) == T_VEC && (vec_movable_here(v) || map_inplace(v))) return v;
    return dc_dup(v, 0);
  }
  fpr_slab_t *sl = scope->spare;
  if (!sl || slab_room(sl) < need) {
    if (sl) { scope->spare = 0; slab_free_ownerless(sl); }
    sl = msg_slab_new(need); /* may park: the actor can migrate meanwhile */
    FPR_COST_ADD(fpr_hart(), cost_msg_slabs, 1);
  }
  sl->hp = fpr_slab_start(sl);
  sl->promoted = 0; sl->pushed = 0;
  sl->holds = 1; /* the scope owns this unseen/reusable slab before publication */
  scope->spare = 0;
  scope->next_slab = sl; /* cancellation can find it before the boundary commits */
  scope->generations = 1;
  h = fpr_hart();
  if (h) h->copy_pid = pid;
  dctx_t c = {.hp=sl->hp, .sl=sl, .novec=novec, .movevec=movevec, .region=region, .share=table ? &share : 0, .mut_root=mut_root};
  V r = dc_dup(v, &c);
  sl->hp = c.hp;
  if (table) slab_free_ownerless(table);
  if (c.released) vec_release_in(v);
  return r;
}
static V transfer_copy(V v, struct fpr_scope *scope, const char *novec) { return transfer_copy_in(v, scope, novec, 0, 0, 0, 0); }
/* Commit the next state after arena/root teardown. A retained graph keeps its
 * existing hold; otherwise the previous slab loses exactly this scope's hold.
 * Exported roots/borrow windows can still pin it. Only an unreferenced slab
 * becomes the warm spare. No root walk is needed, including during reaping. */
static void transfer_retire(struct fpr_scope *scope) {
  scope->held = 0;
  if (scope->preserve_state) { scope->preserve_state = 0; return; }
  fpr_slab_t *ts = scope->state_slab;
  scope->state_slab = scope->next_slab;
  scope->next_slab = 0;
  if (!ts) return;
  fpr_lock(&arc_lock);
  if (!ts->holds) fpr_cpanic("state copy: missing scope hold");
  ts->holds--;
  int reusable = !ts->owner && !ts->escaped && !ts->holds;
  fpr_unlock(&arc_lock);
  if (!reusable) return;
  if (!scope->spare) { scope->spare = ts; return; }
  fpr_slab_t *lesser = ts;
  if (slab_room(ts) > slab_room(scope->spare)) { lesser = scope->spare; scope->spare = ts; }
  slab_free_ownerless(lesser);
}
static void scope_release(struct fpr_scope *scope) {
  /* An actor may die between copy and commit: release current AND pending. */
  scope->preserve_state = 0;
  transfer_retire(scope);
  transfer_retire(scope);
  if (scope->spare) { slab_free_ownerless(scope->spare); scope->spare = 0; }
}

#ifndef FPR_BUILTIN
/* ---- compiler-placed regions (fpr.h; docs/2026-10-25-REGIONS-LOOPS-CALLS.md)
 * The scope of a compiler region lives in the base pool (it outlives the C
 * frame that opens it: a back edge or the allocator); its arena has no bucket
 * array (a freed cell waits for the reset, which is a region's nature) and
 * takes its first slab on its first allocation.  Regions nest LIFO with the
 * stack scopes of Sys.arena/loop/loopWith: the compiler closes each before
 * its opener returns.  In a loaded process image (fpr_plane_memory) these
 * are no regions at all: the plane predates them, and the program runs as it
 * did before stage 2 -- correct, without the reclamation. */
#define REGION_MASK (((uw)1 << (sizeof(uw) * 8 - 3)) - 1) /* fits a tagged Int */
/* A consuming twin (Reuse.hs regionEntry) adds this bit to its region's
 * sequence number. Its loop overwrites state cells in place, which can make a
 * cell outside the region, or one retained in the state slab, point into the
 * arena; immutable data only points at older data. So a mutating region's
 * copy-out descends everything it reaches: no outside rule, no retained
 * generations. Sequence numbers never reach this bit. */
#define REGION_MUT_BIT ((uw)1 << 58)
/* bits 52..57: which component of the packed state the twin writes (0 = not
 * said: copy the whole state with no outside rule; 63 = the packed state is
 * that one value). The other components keep the outside rule: the written
 * structure is unique, so no other component reaches its cells. */
#define REGION_MUT_SHIFT 52
#define REGION_MUT_ALL ((uw)63)
#define REGION_SEQ_BITS (~(REGION_MUT_BIT | ((uw)63 << REGION_MUT_SHIFT)))
static uw region_opens, region_cycles, region_call_opens, pend_grows, region_deferrals, region_declines;
#ifndef FPR_REGION_SURVIVAL
#define FPR_REGION_SURVIVAL 16 /* copy only when at most 1/this of the arena survives: a steady state copies at about 16x live (at most ~9% more work on the app suite), a builder (all of it survives) never */
#endif
uw fpr_region_declines_count(void) { return __atomic_load_n(&region_declines, __ATOMIC_RELAXED); }
uw fpr_region_shared_copies_count(void) { return __atomic_load_n(&region_shared_copies, __ATOMIC_RELAXED); }
#ifndef FPR_REGION_GROWTH
#define FPR_REGION_GROWTH 2
#endif
/* ...but never sooner than a floor of bytes: a small state (a counting map's
 * thousand entries, 70 KB) copied at every 2x was a quarter of csv's time,
 * a sizing walk and a copy of the same keys every 140 KB.  The floor bounds
 * the copy work at live/FLOOR of the allocation and adds at most FLOOR of
 * garbage to an open region; a state past FLOOR/2 keeps the 2x rule. */
#ifndef FPR_REGION_FLOOR
#define FPR_REGION_FLOOR ((uw)1024 * 1024)
#endif
uw fpr_region_deferrals_count(void) { return __atomic_load_n(&region_deferrals, __ATOMIC_RELAXED); }
uw fpr_region_opens_count(void) { return __atomic_load_n(&region_opens, __ATOMIC_RELAXED); }
uw fpr_region_cycles_count(void) { return __atomic_load_n(&region_cycles, __ATOMIC_RELAXED); }
uw fpr_region_call_opens_count(void) { return __atomic_load_n(&region_call_opens, __ATOMIC_RELAXED); }
uw fpr_pend_grows_count(void) { return __atomic_load_n(&pend_grows, __ATOMIC_RELAXED); }
static uw FPR_PER_HART(region_seq_next);
static fpr_pends_t FPR_PER_HART(boot_pends);
static fpr_pends_t *pends_of(fpr_hart_t *h) { return h->current ? fpr_acb_pends(h->current) : &boot_pends[h->id]; }
static struct fpr_scope **scope_head(fpr_hart_t *h) {
  return h->current ? fpr_acb_scope_slot(h->current) : &bootstrap_scopes[h->id];
}
/* open a compiler region now: its scope at the chain's head, its arena the
 * actor's current pool from here on */
static struct fpr_scope *region_open(fpr_hart_t *h, uw seq) {
  struct fpr_scope *sc = (struct fpr_scope *)fpr_alloc_bulk(sizeof(struct fpr_scope));
  h = fpr_hart(); /* allocation can park; the actor can migrate */
  struct fpr_scope **head = scope_head(h);
  sc->previous = *head;
  sc->held = 0; sc->spare = 0;
  sc->state_slab = sc->next_slab = 0;
  sc->generations = 0; sc->immutable_state = sc->preserve_state = 0;
  sc->live_bytes = sc->alloc_mark = 0; sc->receive = 0; sc->mutating = 0; sc->mut_comp = 0; sc->declined = 0; sc->declined_bytes = 0; sc->retry_at = 0; sc->decline_run = 0;
  sc->rx_mark = h->current ? fpr_acb_rx(h->current)->n : 0;
  sc->seq = seq;
  sc->hint = 0;
  struct fpr_pool **slot = override_slot(h);
  sc->prev_override = *slot;
  sc->msg_slab = 0;
  fpr_pool_init(&sc->ap, 0);
  sc->arena = &sc->ap;
  *head = sc;
  fpr_bump_close(h);
  *slot = (struct fpr_pool *)&sc->ap;
  return sc;
}
/* close the region at the head: the result is copied into the pool that was
 * current when it opened (an owned Vector moves), the arena and the transfer
 * slabs go home, the scope is freed */
/* a closing region whose result is at least as large as what it leaves
 * behind: copying the result would cost as much as the memory the copy frees,
 * so its slabs join the pool it closes into instead, the garbage with them
 * (at most the result's size, and that pool's own to reclaim).  A builder
 * called under a pending region, its whole allocation the list it returns,
 * paid a copy of the list for nothing (tests/bench/strbuild.fpr, +15%).  A
 * fixed-heap pool keeps its cap: never adopted into. */
static uw region_adoptions, region_adopted_bytes;
uw fpr_region_adoptions_count(void) { return __atomic_load_n(&region_adoptions, __ATOMIC_RELAXED); }
uw fpr_region_adopted_bytes_count(void) { return __atomic_load_n(&region_adopted_bytes, __ATOMIC_RELAXED); }
#ifdef FPR_REGION_PROFILE
#include <stdio.h>
/* One atomic flush per close, never per cell. Report loop and call regions
 * separately so a placement change cannot hide work in the other kind. */
typedef struct { unsigned long long closes, adopted, selective, bytes; } region_stats_t;
static region_stats_t region_stats[2];
static uw region_delayed, region_memo_hits;
static void region_record(struct fpr_scope *sc, kp_plan_t *plan, int adopted) {
  region_stats_t *s = &region_stats[sc->seq != 0];
  __atomic_fetch_add(&region_memo_hits, plan->hits, __ATOMIC_RELAXED);
  __atomic_fetch_add(&s->closes, 1, __ATOMIC_RELAXED);
  __atomic_fetch_add(&s->adopted, adopted, __ATOMIC_RELAXED);
  __atomic_fetch_add(&s->selective, plan->closing != 0, __ATOMIC_RELAXED);
  __atomic_fetch_add(&s->bytes, plan->bytes, __ATOMIC_RELAXED);
}
static void __attribute__((destructor)) region_report(void) {
  fprintf(stderr, "region delayed=%lu shared_hits=%lu\n",
          (unsigned long)__atomic_load_n(&region_delayed, __ATOMIC_RELAXED),
          (unsigned long)__atomic_load_n(&region_memo_hits, __ATOMIC_RELAXED));
  for (int i = 0; i < 2; ++i) {
    region_stats_t *s = &region_stats[i];
    fprintf(stderr, "region %s closes=%llu adopted=%llu selective=%llu managed_copy_bytes=%llu\n",
            i ? "loop" : "call", __atomic_load_n(&s->closes, __ATOMIC_RELAXED),
            __atomic_load_n(&s->adopted, __ATOMIC_RELAXED),
            __atomic_load_n(&s->selective, __ATOMIC_RELAXED),
            __atomic_load_n(&s->bytes, __ATOMIC_RELAXED));
  }
}
#else
#define region_record(sc, plan, adopted) ((void)0)
#endif

static int region_adopt(kp_plan_t *plan, fpr_hart_t *h, fpr_pool_t *ap, fpr_pool_t *into, V r) {
  uw used = ap->allocated;
  if (into->fixed_heap || !ap->cur || !used) return 0;
  uw left = used - used / 2; /* the result is at least half of what was bumped */
  h->copy_movevec = 1;
  int big = kp_reaches(plan, r, &left);
  h->copy_movevec = 0;
  if (!big) return 0;
  fpr_lock(&arc_lock);
  fpr_slab_t *last = 0;
  for (fpr_slab_t *sl = ap->cur; sl; sl = sl->next) { sl->owner = into; last = sl; }
  if (into->cur) { last->next = into->cur->next; into->cur->next = ap->cur; } /* behind its bump slab */
  else into->cur = ap->cur;
  into->allocated += used; /* an outer pending region counts it as its call's */
  ap->cur = 0; ap->bigfree = 0; /* freed big blocks stay where they lie, as garbage */
  fpr_unlock(&arc_lock);
  __atomic_fetch_add(&region_adoptions, 1, __ATOMIC_RELAXED);
  __atomic_fetch_add(&region_adopted_bytes, used, __ATOMIC_RELAXED);
  return 1;
}
/* a pure loop region that cycled, closing with a result at least half of
 * what it holds (its arena since the last reset, and the state slab): the
 * state slab and the arena's slabs join the pool it closes into, as
 * region_adopt does for a region that never cycled.  Copying the result out
 * instead re-copied a builder's whole list -- every line of a file -- after a
 * single early copy had made the region "cycled". */
static int region_adopt_state(kp_plan_t *plan, fpr_hart_t *h, struct fpr_scope *sc, fpr_pool_t *into, V r) {
  fpr_slab_t *ts = sc->state_slab;
  if (into->fixed_heap || sc->receive || sc->next_slab || sc->preserve_state || !ts) return 0;
  uw used = sc->ap.allocated - sc->alloc_mark + (uw)(ts->hp - fpr_slab_start(ts));
  if (!used) return 0;
  uw left = used - used / 2;
  h->copy_movevec = 1;
  int big = kp_reaches(plan, r, &left);
  h->copy_movevec = 0;
  if (!big) return 0;
  fpr_lock(&arc_lock);
  if (ts->owner || ts->holds != 1) { fpr_unlock(&arc_lock); return 0; } /* another keeper: copy */
  ts->holds = 0;
  ts->owner = into;
  ts->pushed = 0;
  fpr_slab_t *tail = ts;
  ts->next = sc->ap.cur;
  for (fpr_slab_t *sl = sc->ap.cur; sl; sl = sl->next) { sl->owner = into; tail = sl; }
  if (into->cur) { tail->next = into->cur->next; into->cur->next = ts; } /* behind its bump slab */
  else { tail->next = 0; into->cur = ts; }
  into->allocated += used;
  sc->ap.cur = 0; sc->ap.bigfree = 0;
  fpr_unlock(&arc_lock);
  sc->state_slab = 0; sc->held = 0;
  __atomic_fetch_add(&region_adoptions, 1, __ATOMIC_RELAXED);
  __atomic_fetch_add(&region_adopted_bytes, used, __ATOMIC_RELAXED);
  return 1;
}
/* A hint changes the first opening only, never a reset. The loop entry
 * carries a 10-bit site and a 2-bit learning threshold. Associate that
 * hint with this invocation until its first trip, without stealing any
 * sequence bits or changing the hooks. Collisions lose feedback only.
 * The next checkpoint MUST open, even if the actor changes harts. */
#if defined(FPR_POSIX) && __SIZEOF_POINTER__ == 8
#define REGION_TICKETS 4096
static uw region_tickets[REGION_TICKETS];
static unsigned char region_heat[1024];
static uw *region_ticket(uw seq) {
  return &region_tickets[((seq >> 6) ^ (seq * 131)) & (REGION_TICKETS - 1)];
}
static void region_register(uw seq, V arg) {
  if (!ISINT(arg)) return;
  uw hint = (uw)UNTAG(arg);
  if (hint < 1024 || hint >= 4096 || !(hint & 1023) || seq >> 52) return;
  __atomic_store_n(region_ticket(seq), (seq << 12) | hint, __ATOMIC_RELAXED);
}
static uw region_claim(uw seq) {
  uw *slot = region_ticket(seq);
  uw t = __atomic_load_n(slot, __ATOMIC_RELAXED);
  if (!t || t >> 12 != seq) return 0;
  return __atomic_compare_exchange_n(slot, &t, 0, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)
    ? t & 4095 : 0;
}
static int region_delay(uw hint) {
  unsigned char *heat = &region_heat[hint & 1023];
  unsigned char score = __atomic_load_n(heat, __ATOMIC_RELAXED);
  if (score < (hint >> 10)) return 0;
  return __atomic_compare_exchange_n(heat, &score, 0, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
}
static void region_learn(struct fpr_scope *sc, int adopted) {
  if (!sc->hint) return;
  unsigned char *heat = &region_heat[sc->hint & 1023];
  /* Repeated short loops that adopt everything reclaimed no storage.
   * A reset, a second trip or a useful copy cancels this evidence. */
  if (!adopted || sc->mutating || sc->held || sc->decline_run ||
      sc->ap.allocated > FPR_REGION_SLAB) {
    __atomic_store_n(heat, 0, __ATOMIC_RELAXED);
  } else {
    unsigned char score = __atomic_load_n(heat, __ATOMIC_RELAXED);
    if (score < 3)
      __atomic_compare_exchange_n(heat, &score, score + 1, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
  }
}
#else
#define region_register(seq, arg) ((void)(arg))
#define region_claim(seq) 0
#define region_delay(hint) 0
#define region_learn(sc, adopted) ((void)0)
#endif
static V region_close(fpr_hart_t *h, struct fpr_scope *sc, V r) {
  struct fpr_pool **slot = override_slot(h);
  fpr_bump_close(h);
  *slot = sc->prev_override;
  /* Newly received messages die here. Their contents must be copied
   * before the roots are released, even when the arena could be adopted. */
  int received = h->current && fpr_acb_rx(h->current)->n > sc->rx_mark;
  /* Only pure loops have the same outside invariant as transfer_copy_in.
   * Older immutable subtrees survive the pop. A consuming twin can write
   * younger pointers into older cells. Never prune those, call/receive
   * regions or fixed heaps. Ownerless slabs and vectors still descend.
   * Sizing, copy and release must agree on exactly which subtrees stay. */
  kp_plan_t plan = {0};
  if (sc->seq && !received && !sc->receive && !sc->mutating && !cur_pool(h)->fixed_heap)
    plan.closing = &sc->ap;
  kp_memo_t memo;
  if (plan.closing) {
    __builtin_memset(&memo, 0, sizeof memo);
    plan.memo = &memo;
  }
  if (!received && ((!sc->held && !sc->spare && region_adopt(&plan, h, &sc->ap, cur_pool(h), r)) ||
                    (sc->held && region_adopt_state(&plan, h, sc, cur_pool(h), r)))) {
    region_learn(sc, 1);
    region_record(sc, &plan, 1);
    scope_release(sc);
    scope_unlink(scope_head(h), sc);
    fpr_free_raw((V)sc);
    return r;
  }
  h->copy_movevec = 1;
  V out = kp_copy(&plan, r);
  region_learn(sc, 0);
  region_record(sc, &plan, 0);
  h = fpr_hart();
  h->copy_movevec = 0;
  if (plan.copied_vector) vec_release_walk(&plan, r);
  struct fpr_pool *dummy = 0;
  arena_close(&dummy, &sc->ap, 0);
  if (received) scope_roots_die(sc); /* the deep copy retained no message references: nothing kept points into them */
  scope_release(sc);
  scope_unlink(scope_head(h), sc);
  fpr_free_raw((V)sc);
  return out;
}
static V g_region_seq(V u) {
  fpr_hart_t *h = fpr_hart();
  uw n = ++region_seq_next[h->id];
  uw seq = ((n << 6) | h->id) & REGION_SEQ_BITS & REGION_MASK;
  region_register(seq, u);
  return TAG((sw)seq); /* unique across harts: the actor may migrate */
}
static V g_region_mark(V u) {
  (void)u;
  return TAG((sw)(fpr_hart()->region_bytes & REGION_MASK));
}
/* the back edge, every iteration: is there room left, has this hart bumped
 * less than a slab since the mark?  The typed IR inlines it (ORegionRoom);
 * this is its out-of-line form.  A plane-routed process never bumps here:
 * its pool grows in the kernel, so its loops always have room, as they never
 * had regions. */
static V g_region_room(V mark) {
  uw now = fpr_hart()->region_bytes & REGION_MASK;
  return ((now - (uw)UNTAG(mark)) & REGION_MASK) < (uw)FPR_REGION_SLAB ? V_TRUE : V_FALSE;
}
/* A checked receive boundary has evaluated its next state but has not entered
 * the next activation. Copy that state and release the preceding roots before
 * an empty/selective receive can park. After cycling, no roots remain above
 * rx_mark, so the boundary proceeds rather than repeatedly cycling. */
static V g_receive_ready(V kind, V peer) {
  if (fpr_plane_memory) return V_TRUE;
  fpr_hart_t *h = fpr_hart();
  if (!h || !h->current) return V_TRUE;
  struct fpr_scope *sc = *scope_head(h);
  if (!sc || fpr_acb_rx(h->current)->n <= sc->rx_mark) return V_TRUE;
  return BOOL(fpr_actor_receive_ready((uw)UNTAG(kind), peer));
}
/* a receive loop's entry: its region opens now, so every message its turns
 * take is above the region's mark and dies at a cycle or at the close; the
 * loop is passed the returned sequence number, which keeps the call
 * (docs/2026-10-26-RECEIVE-TURNS-PER-SLAB.md) */
static V g_region_open(V seqv) {
  if (fpr_plane_memory) return seqv;
  region_open(fpr_hart(), (uw)UNTAG(seqv))->receive = 1;
  __atomic_fetch_add(&region_opens, 1, __ATOMIC_RELAXED);
  return seqv;
}
/* the back edge tripped: the first time, the region opens (the state was
 * built in the caller's pool, which outlives the loop: nothing to copy);
 * after that the changing arguments are copied out and the region reset */
static V g_region_cycle(V seqv, V packed) {
  if (fpr_plane_memory) return packed;
  fpr_hart_t *h = fpr_hart();
  struct fpr_scope *sc = *scope_head(h);
  uw seq = (uw)UNTAG(seqv) & REGION_SEQ_BITS;
  int mutating = ((uw)UNTAG(seqv) & REGION_MUT_BIT) != 0;
  uw comp = ((uw)UNTAG(seqv) >> REGION_MUT_SHIFT) & 63;
  if (sc && sc->seq == seq && mutating) { sc->mutating = 1; if (comp) sc->mut_comp = comp; } /* a twin now writes this region's state */
  if (!sc || sc->seq != seq) {
    uw hint = mutating || cur_pool(h)->fixed_heap ? 0 : region_claim(seq);
    if (hint && region_delay(hint)) {
#ifdef FPR_REGION_PROFILE
      __atomic_fetch_add(&region_delayed, 1, __ATOMIC_RELAXED);
#endif
      return packed;
    }
    struct fpr_scope *o = region_open(h, seq);
    o->hint = (unsigned)hint;
    o->mutating = mutating; o->mut_comp = comp;
    __atomic_fetch_add(&region_opens, 1, __ATOMIC_RELAXED);
    return packed;
  }
  if (sc->hint) { region_learn(sc, 0); sc->hint = 0; }
  /* A pure loop copies its live state out only once the arena has grown by
   * FPR_REGION_GROWTH times what the last copy produced: the copy work is
   * then at most 1/FPR_REGION_GROWTH of the allocation, and the region holds
   * at most about FPR_REGION_GROWTH + 1 times the live state.  Copying at
   * every slab, a state of 1.3 MB was copied twenty times per byte freed.
   * Declining keeps the arena; the back edge re-marks and asks again a slab
   * later.  A receive loop cycles every slab: its cycle also releases the
   * messages its turns took. */
  if (!sc->receive && (sc->ap.allocated - sc->alloc_mark < (uw)FPR_REGION_GROWTH * sc->live_bytes ||
                       (sc->live_bytes && sc->ap.allocated - sc->alloc_mark < (uw)FPR_REGION_FLOOR) ||
                       sc->ap.allocated < sc->retry_at)) {
    __atomic_fetch_add(&region_deferrals, 1, __ATOMIC_RELAXED);
    return packed;
  }
  /* ...and only when the copy frees at least half of what the arena holds:
   * a loop whose state is everything it allocates (a list builder admitted
   * with persistent copy-out) pays a sizing walk, never a copy */
  uw bumped = sc->ap.allocated - sc->alloc_mark;
  sc->declined = 0;
  /* a mutating region whose twin said which component it writes copies that
   * component whole and keeps the outside rule for the rest */
  V mut_root = 0;
  int whole = sc->mutating && !sc->mut_comp;
  if (sc->mutating && sc->mut_comp == REGION_MUT_ALL) mut_root = packed;
  else if (sc->mutating && sc->mut_comp && !ISINT(packed) && packed && fpr_in_heap(packed)) {
    hdr_t *ph = (hdr_t *)packed;
    uw nf = (PREHEADER(packed) - FPR_MANAGED_PREFIX - 8) / sizeof(uw);
    if (ph->tid < T_STR && sc->mut_comp - 1 < nf) mut_root = ((V *)((char *)packed + 8))[sc->mut_comp - 1];
    else whole = 1;
  } else if (sc->mutating && sc->mut_comp) whole = 1;
  V t = transfer_copy_in(packed, sc, 0, 1, sc->receive || whole ? 0 : &sc->ap, sc->receive ? 0 : bumped / FPR_REGION_SURVIVAL + 1, mut_root);
  if (sc->declined) {
    /* try again once the arena has doubled from here: the sizing walks then
     * cost at most twice the allocation, whatever fraction survives (a loop
     * keeping just over half re-walked its state at every slab) */
    sc->live_bytes = sc->declined_bytes;
    sc->retry_at = sc->ap.allocated + (bumped << (sc->decline_run < 3 ? sc->decline_run : 3));
    sc->decline_run++;
    __atomic_fetch_add(&region_declines, 1, __ATOMIC_RELAXED);
    return packed;
  }
  fpr_slab_t *ns = sc->preserve_state ? sc->state_slab : sc->next_slab;
  sc->live_bytes = ns ? (uw)(ns->hp - fpr_slab_start(ns)) : 0;
  scope_roots_die(sc);
  arena_reset(&sc->ap);
  sc->alloc_mark = sc->ap.allocated;
  sc->retry_at = 0; sc->decline_run = 0;
  transfer_retire(sc);
  sc->held = t;
  __atomic_fetch_add(&region_cycles, 1, __ATOMIC_RELAXED);
  return t;
}
/* the loop returned: its region, if one opened, closes with the result */
static V g_loop_leave(V seqv, V r) {
  if (fpr_plane_memory) return r;
  fpr_hart_t *h = fpr_hart();
  struct fpr_scope *sc = *scope_head(h);
  if (!sc || sc->seq != ((uw)UNTAG(seqv) & REGION_SEQ_BITS)) return r;
  return region_close(h, sc, r);
}
/* a costly call begins: a pending region, opened only if the call uses a
 * slab of this pool (region_trip); the token is its depth, for the leave */
static V g_call_pend(V u) {
  (void)u;
  if (fpr_plane_memory) return TAG(0);
  fpr_hart_t *h = fpr_hart();
  fpr_pends_t *ps = pends_of(h);
  if (!ps->v) { ps->v = ps->v0; ps->cap = FPR_PEND_INLINE; ps->n = 0; ps->block = 0; }
  if (ps->n == ps->cap) {
    /* doubling, counted, into a buddy block (fpr.h says why not the pool) */
    uw ncap = ps->cap * 2;
    fpr_slab_t *sl = fpr_slab_new(ncap * sizeof(fpr_pend_t) + sizeof(fpr_slab_t)); /* may park */
    if (!sl) fpr_exhausted("call region: no block for the pending regions");
    h = fpr_hart();
    ps = pends_of(h);
    fpr_pend_t *nv = (fpr_pend_t *)(sl + 1);
    __builtin_memcpy(nv, ps->v, ps->n * sizeof(fpr_pend_t));
    if (ps->block) fpr_slab_release(ps->block);
    ps->block = sl; ps->v = nv;
    ps->cap = (uw)(sl->end - (char *)nv) / sizeof(fpr_pend_t);
    __atomic_fetch_add(&pend_grows, 1, __ATOMIC_RELAXED);
  }
  fpr_pool_t *pool = cur_pool(h);
  fpr_pend_t *e = &ps->v[ps->n++];
  e->seq = 0; e->pool = (struct fpr_pool *)pool; e->mark = pool->allocated; e->scope = 0;
  h->pend_stack = ps; /* generated code pushes the next ones itself (fpr.h) */
  return TAG((sw)(ps->n - 1));
}
/* A private multiword result is already in registers. Materialize a
 * copy root only when this pending call actually opened a region. */
static V g_call_active(V tok) {
  if (fpr_plane_memory) return V_FALSE;
  fpr_pends_t *ps = pends_of(fpr_hart());
  if (!ps->n || ps->n - 1 != (uw)UNTAG(tok)) fpr_cpanic("call region: left out of order");
  return ps->v[ps->n - 1].scope ? V_TRUE : V_FALSE;
}
FPR_FN(fpr_g__x24callActive, g_call_active, 1);
static V g_call_leave(V tok, V r) {
  if (fpr_plane_memory) return r;
  fpr_hart_t *h = fpr_hart();
  fpr_pends_t *ps = pends_of(h);
  if (!ps->n || ps->n - 1 != (uw)UNTAG(tok)) fpr_cpanic("call region: left out of order");
  fpr_pend_t e = ps->v[--ps->n];
  h->pend_stack = ps;
  if (!e.scope) return r;
  if (*scope_head(h) != e.scope) fpr_cpanic("call region: a nested region is still open");
  return region_close(h, e.scope, r);
}
/* the allocator needs a new slab for `pool`: if the innermost pending call
 * region started in this pool and has used a slab of it, open it now */
static int region_trip(fpr_hart_t *h, fpr_pool_t *pool) {
  if (fpr_plane_memory) return 0;
  fpr_pends_t *ps = pends_of(h);
  if (!ps->n) return 0;
  fpr_pend_t *e = &ps->v[ps->n - 1];
  if (e->scope || e->pool != (struct fpr_pool *)pool) return 0;
  /* a Sys.poolReset since the pend restarted the gauge: count from there */
  uw used = pool->allocated >= e->mark ? pool->allocated - e->mark : pool->allocated;
  if (used < (uw)FPR_REGION_SLAB) return 0;
  struct fpr_scope *sc = region_open(h, 0);
  ps = pends_of(fpr_hart()); /* region_open may park */
  ps->v[ps->n - 1].scope = sc;
  __atomic_fetch_add(&region_call_opens, 1, __ATOMIC_RELAXED);
  return 1;
}
#else /* FPR_BUILTIN: the builtin heap's regions (machine/builtin/heap.c) */
#define REGION_MASK (((uw)1 << (sizeof(uw) * 8 - 3)) - 1)
static uw region_seq_next;
uw fpr_region_opens_count(void) { uw o, r; fpr_builtin_region_counts(&o, &r); return o; }
uw fpr_region_cycles_count(void) { return 0; }
uw fpr_region_call_opens_count(void) { return 0; }
uw fpr_pend_grows_count(void) { return 0; }
static uw region_adoptions, region_adopted_bytes;
uw fpr_region_adopted_bytes_count(void) { return region_adopted_bytes; }
uw fpr_region_adoptions_count(void) { return region_adoptions; }
/* adopt: a compiler-placed region whose result is at least as large as what
 * it allocated since its last reset hands its blocks to the enclosing region
 * instead of copying the result (region_adopt on the host says why); an
 * explicit Sys.arena or Sys.loop always copies, as its programmer asked */
static V region_close_builtin(V r, int adopt) {
  void *tok = fpr_builtin_region_close_begin(); /* allocations go to the enclosing region */
  fpr_hart_t *h = fpr_hart();
  if (adopt) {
    uw used = fpr_builtin_region_scratch(tok), left = used - used / 2;
    h->copy_movevec = 1;
    int big = used && kp_reaches(0, r, &left);
    h->copy_movevec = 0;
    if (big) { fpr_builtin_region_adopt(tok); region_adoptions++; region_adopted_bytes += used; return r; }
  }
  h->copy_movevec = 1;
  V out = kp_dup(r);
  h->copy_movevec = 0;
  vec_release_in(r); /* before the lists go: a released Vector's boxed cells are in them */
  fpr_builtin_region_close_end(tok);
  return out;
}
static V g_region_seq(V u) { (void)u; return TAG((sw)((++region_seq_next) & REGION_MASK)); }
static V g_region_mark(V u) { (void)u; return TAG((sw)(fpr_hart()->region_bytes & REGION_MASK)); }
static V g_region_room(V mark) {
  uw now = fpr_hart()->region_bytes & REGION_MASK;
  return ((now - (uw)UNTAG(mark)) & REGION_MASK) < (uw)FPR_REGION_SLAB ? V_TRUE : V_FALSE;
}
static V g_region_open(V seqv) { fpr_builtin_region_open((uw)UNTAG(seqv)); return seqv; }
static V g_receive_ready(V kind, V peer) { (void)kind; (void)peer; return V_TRUE; }
static V g_region_cycle(V seqv, V packed) {
  uw seq = (uw)UNTAG(seqv);
  if (fpr_builtin_region_seq() != seq) { fpr_builtin_region_open(seq); return packed; }
  fpr_builtin_region_cycle_begin();
  fpr_hart_t *h = fpr_hart();
  h->copy_movevec = 1;
  V t = kp_dup(packed);
  h->copy_movevec = 0;
  vec_release_in(packed);
  fpr_builtin_region_cycle_end();
  return t;
}
static V g_loop_leave(V seqv, V r) {
  if (fpr_builtin_region_seq() != (uw)UNTAG(seqv) || !seqv) return r;
  return region_close_builtin(r, 1);
}
static V g_call_pend(V u) { (void)u; return TAG((sw)fpr_builtin_pend()); }
static V g_call_leave(V tok, V r) {
  if (!fpr_builtin_pend_pop((uw)UNTAG(tok))) return r;
  return region_close_builtin(r, 1);
}
#endif
FPR_FN(fpr_g__x24regionSeq, g_region_seq, 1);
FPR_FN(fpr_g__x24regionMark, g_region_mark, 1);
FPR_FN(fpr_g__x24regionRoom, g_region_room, 1);
FPR_FN(fpr_g__x24receiveReady, g_receive_ready, 2);
FPR_FN(fpr_g__x24regionCycle, g_region_cycle, 2);
FPR_FN(fpr_g__x24regionOpen, g_region_open, 1);

FPR_FN(fpr_g__x24loopLeave, g_loop_leave, 2);
FPR_FN(fpr_g__x24callPend, g_call_pend, 1);
FPR_FN(fpr_g__x24callLeave, g_call_leave, 2);

static V g_arena(V f) {
#ifdef FPR_BUILTIN
  /* no memory plane and no actors here: actors.c is not in a builtin image */
  /* the builtin heap's region: the call's allocations die at its end, the
   * result copied out first (machine/builtin/heap.c) */
  if (!fpr_builtin_region_open(0)) return fpr_apply(f, V_UNIT); /* ARC builds: no regions */
  return region_close_builtin(fpr_apply(f, V_UNIT), 0);
#else
  if (fpr_plane_memory) return fpr_plane_memory->arena(f);
  /* Capture actor-owned storage, not its current hart: allocation and the
   * thunk may park, and a resumed actor can migrate before teardown. */
  struct fpr_pool **slot = override_slot(fpr_hart());
  struct fpr_pool *prev = *slot;
  struct fpr_scope scope;
  struct fpr_scope **head = scope_push(&scope);
  fpr_pool_t ap;
  arena_open(slot, &ap);
  scope.arena = &ap;
  V r = fpr_apply(f, V_UNIT);
  /* its own slab: survives the teardown, freed below */
  V t = transfer_copy(r, &scope, "Sys.arena: Vector results cannot escape an arena "
                                 "(their storage IS the arena) -- return scalars/trees, "
                                 "or build pool-owned vectors outside");
  scope.held = t;
  scope_roots_die(&scope);
  arena_close(slot, &ap, prev);
  scope.arena = 0;
  /* copy the result into the CALLER's pool; free the transfer slab */
  V out = kp_dup(t);
  scope_release(&scope);
  scope_unlink(head, &scope);
  return out;
#endif
}

/* ---- Sys.loopWith: a loop whose every step is an arena --------------
 * A long-lived loop in one actor allocates a little per turn (a key, a
 * closure, a tuple); its pool is reclaimed only at death, so it grows
 * forever.  loopWith runs each step `f state vec` under a fresh arena,
 * copies the NEXT state out into a transfer slab of its own, tears the
 * arena down and frees the previous state's slab: memory is the live
 * state, twice at most, however long it runs.  Nothing is allocated in
 * the caller's pool until the loop ends.
 *
 * The one linear Vector is threaded BY IDENTITY: the caller sizes it
 * (two frame buffers are two halves of one), each step reads and
 * writes it in place, and it must come back with the same storage --
 * Vector.set/put/get/at never allocate; a push past capacity, a fresh
 * vector or a free would leave it in the torn-down arena, and is
 * refused rather than copied.  The state may hold no Vector.
 *
 *   Sys.loopWith vec s0 (fn s v -> (continue, s', v))  ->  (sFinal, vec) */
/* the snapshot is sized to the vector's own column count: the directory
 * pointer, the kinds pointer, and each column's col_t and base */
typedef struct { vec_t *x; uw ncols; col_t **dir; uint8_t *kinds; vec_shape_t *shape; col_t **cols; uw **base; } vec_snap_t;
static void vec_snap(vec_snap_t *sn, V v) {
  sn->x = (vec_t *)v;
  sn->ncols = sn->x->ncols;
  sn->dir = sn->x->cols;
  sn->kinds = sn->x->kinds;
  sn->shape = sn->x->shape;
  sn->cols = sn->ncols ? (col_t **)fpr_alloc_raw(sn->ncols * sizeof(col_t *)) : 0;
  sn->base = sn->ncols ? (uw **)fpr_alloc_raw(sn->ncols * sizeof(uw *)) : 0;
  for (uw i = 0; i < sn->ncols; i++) {
    sn->cols[i] = sn->x->cols[i];
    sn->base[i] = sn->cols[i] ? sn->cols[i]->base : 0;
  }
}
static int vec_same(const vec_snap_t *sn, V v) {
  if ((vec_t *)v != sn->x) return 0;
  if (sn->x->ncols != sn->ncols || sn->x->cols != sn->dir || sn->x->kinds != sn->kinds || sn->x->shape != sn->shape) return 0;
  for (uw i = 0; i < sn->ncols; i++) {
    if (sn->x->cols[i] != sn->cols[i]) return 0;
    if (sn->cols[i] && sn->cols[i]->base != sn->base[i]) return 0;
  }
  return 1;
}
/* The buffer of a Sys.loopWith stays where it is while each step's arena, and
 * the state the step was given, go. What a step stored in it by reference (a
 * String, a record, a large Int) is copied into the pool the loop runs in. Only
 * the top cell is asked: a value that pool owns is older than the step, or a
 * whole copy made here, and points at nothing the step made. A value the step
 * replaced stays allocated until that pool goes: another cell may hold it too. */
static void vec_settle(V vec, struct fpr_pool **slot, struct fpr_pool *prev) {
  vec_t *x = (vec_t *)vec;
  struct fpr_pool *arena = *slot;
  int outside = 0; /* allocating from the loop's own pool */
  for (uw k = 0; k < x->ncols; k++) {
    if (!x->cols[k] || VK_RAW(x->kinds[k])) continue;
    if (!outside) { fpr_bump_close(fpr_hart()); *slot = prev; outside = 1; }
    struct fpr_pool *own = (struct fpr_pool *)cur_pool(fpr_hart());
    uw *cell = x->cols[k]->base;
    for (uw i = 0; i < x->len; i++) {
      V e = vcell_value(x->kinds[k], cell[i]);
      if (!CANDIDATE(e) || !fpr_in_heap(e) || TID(e) == T_ACTOR) continue;
      fpr_slab_t *sl = slab_of(e);
      if (!sl || __atomic_load_n(&sl->owner, __ATOMIC_RELAXED) != own) cell[i] = vcell_word(x->kinds[k], kp_dup(e));
    }
  }
  if (outside) { fpr_bump_close(fpr_hart()); *slot = arena; }
}
/* Sys.loop state step -> finalState. The value-only form of loopWith is
 * the default engine for library receive/frame loops. A callback cannot
 * smuggle mutable storage around the state check through a capture. */
/* movevec: the compiler-placed turn ($receiveLoop): an owned Vector in the
 * state crosses by handle (vec_movable_here) instead of being refused; the
 * Sys.loop primitive keeps its contract (loopWith threads a buffer). */
static V g_loop_in(V s, V f, int movevec) {
#ifndef FPR_BUILTIN
  if (fpr_plane_memory) {
    if (!movevec) return fpr_plane_memory->loop(s, f);
    if (fpr_plane_memory->abi < 4 || !fpr_plane_memory->loop_turn)
      fpr_cpanic("receive loop: the memory plane predates turn regions with Vectors (rebuild the kernel)");
    return fpr_plane_memory->loop_turn(s, f);
  }
#endif
#ifdef FPR_BUILTIN
  /* each turn in the builtin heap's region: the next state copied out, the
   * turn's garbage freed (machine/builtin/heap.c) */
  (void)movevec;
  { V state = s;
  int regions = fpr_builtin_region_open(0);
  for (;;) {
    V r = fpr_apply(f, state);
    if (ISINT(r) || !fpr_in_heap(r) || TID(r) != T_TUP2)
      fpr_cpanic("Sys.loop: a step must return (continue, state)");
    V go = FPR_FLD(r, 0);
    V nx = FPR_FLD(r, 1);
    if (!ISBOOL(go))
      fpr_cpanic("Sys.loop: continue must be a Bool");
    if (!BOOL_VAL(go)) return regions ? region_close_builtin(nx, 0) : nx;
    if (regions) {
      fpr_builtin_region_cycle_begin();
      state = kp_dup(nx);
      fpr_builtin_region_cycle_end();
    } else state = nx;
  } }
#else
  if (!movevec) {
    no_vec_out(s, "Sys.loop: the state may not hold a Vector (use Sys.loopWith)");
    no_vec_out(f, "Sys.loop: the callback may not capture a Vector (use Sys.loopWith)");
  }
  struct fpr_pool **slot = override_slot(fpr_hart());
  struct fpr_pool *prev = *slot;
  struct fpr_scope scope;
  struct fpr_scope **head = scope_push(&scope);
  /* ONE arena for the whole loop, rewound at every turn boundary (arena_reset) */
  fpr_pool_t ap;
  arena_open(slot, &ap);
  scope.arena = &ap;
  V state = s;
  for (;;) {
    FPR_COST_ADD(fpr_hart(), cost_turns, 1);
    V r = fpr_apply(f, state);
    if (!ISPTR(r) || !fpr_in_heap(r) || TID(r) != T_TUP2)
      fpr_cpanic("Sys.loop: a step must return (continue, state)");
    V go = FPR_FLD(r, 0), nx = FPR_FLD(r, 1);
    if (!ISBOOL(go))
      fpr_cpanic("Sys.loop: continue must be a Bool");
    int more = BOOL_VAL(go);
    V t = transfer_copy_in(nx, &scope, movevec ? 0 : "Sys.loop: the state may not hold a Vector (use Sys.loopWith)", movevec, 0, 0, 0);
    scope_roots_die(&scope);
    arena_reset(&ap);
    transfer_retire(&scope);
    state = scope.held = t;
    if (!more) break;
  }
  arena_close(slot, &ap, prev);
  scope.arena = 0;
  { fpr_hart_t *fh = fpr_hart(); if (fh) fh->copy_movevec = (uw)movevec; }
  V out = kp_dup(state); /* into the caller's pool; an owned Vector stays where it is */
  { fpr_hart_t *fh = fpr_hart(); if (fh) fh->copy_movevec = 0; }
  scope_release(&scope);
  scope_unlink(head, &scope);
  return out;
#endif
}
static V g_loop(V s, V f) { return g_loop_in(s, f, 0); }
static V g_loop_turn(V s, V f) { return g_loop_in(s, f, 1); }
FPR_FN(fpr_g_Sys_x2eloop, g_loop, 2);

/* Compiler-private tail-call trampoline. A checked receive SCC returns
 * (True, next partially-applied step) or (False, its original result).
 * Only closed value-state SCCs are lowered; g_loop also checks the actual
 * graphs so unsafe/foreign code cannot smuggle mutable storage through.
 * Reusing g_loop retains migration, nested scopes and cancellation cleanup. */
static V receive_step(V thunk) {
  if (ISINT(thunk) || !thunk || TID(thunk) != T_PAP)
    fpr_cpanic("receive loop: expected a next-turn closure");
  return fpr_apply(thunk, V_UNIT);
}
static const pap0_t receive_step_fn = {T_PAP, 0, (uw)(uintptr_t)receive_step, 1, 0};
/* `packed` is the stub's word on the thunk's one argument: the number of
 * live parameters it bundled.  Two or more means the argument is a tuple
 * the stub made for this call alone; one means the parameter itself,
 * which may be the caller's own value and is not ours to free.
 *
 * The thunk and that tuple are allocated by the entry stub in the caller's
 * pool (there is no arena yet).  The first turn unpacks them into locals
 * and every later turn's state is a fresh copy in transfer storage, so once
 * the loop has returned both cells are dead.  Hand them back to the pool's
 * buckets: otherwise every activation of a receive loop -- each
 * `Clock.receiveWithin`, each `Poller` wait -- bumps them anew and leaks
 * them until the actor dies (112 bytes on a 64-bit host: tests/std/poller.fpr,
 * docs/2026-10-19-STD-SUITE-REPAIRS.md). */
static V g_receive_loop(V thunk, V packed) {
  V out = g_loop_in(thunk, (V)&receive_step_fn, 1); /* the compiler's turn: owned Vectors move */
  if (!ISINT(thunk) && thunk && fpr_in_heap(thunk) && TID(thunk) == T_PAP) {
    pap_t *p = (pap_t *)thunk;
    if (p->nargs == 1 && ISINT(packed) && UNTAG(packed) > 1) {
      V state = (V)p->args[0];
      if (!ISINT(state) && state && fpr_in_heap(state)) fpr_free(state);
    }
    fpr_free(thunk);
  }
  return out;
}
FPR_FN(fpr_g__x24receiveLoop, g_receive_loop, 2);

static V g_loop_with(V vec, V s, V f) {
#ifndef FPR_BUILTIN
  if (fpr_plane_memory) return fpr_plane_memory->loop_with(vec, s, f);
#endif
#ifdef FPR_BUILTIN
  { V state = s, v = vec;
  for (;;) {
    V r = fpr_apply2(f, state, v);
    if (ISINT(r) || !fpr_in_heap(r) || TID(r) != T_TUP3)
      fpr_cpanic("Sys.loopWith: a step must return (continue, state, vector)");
    V go = FPR_FLD(r, 0);
    state = FPR_FLD(r, 1); v = FPR_FLD(r, 2);
    if (!ISBOOL(go))
      fpr_cpanic("Sys.loopWith: continue must be a Bool");
    if (!BOOL_VAL(go)) break;
  }
  hdr_t *tup = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
  tup->tid = T_TUP2; tup->var = 0;
  *(V *)((char *)tup + 8) = state;
  *(V *)((char *)tup + 8 + sizeof(uw)) = v;
  return (V)tup; }
#else
  if (!ISPTR(vec) || !fpr_in_heap(vec) || TID(vec) != T_VEC)
    fpr_cpanic("Sys.loopWith: not a Vector");
  no_vec_out(s, "Sys.loopWith: the state may not hold a Vector "
                "(thread the one buffer, keep the rest in it)");
  vec_snap_t sn;
  vec_snap(&sn, vec);
  struct fpr_pool **slot = override_slot(fpr_hart());
  struct fpr_pool *prev = *slot;
  struct fpr_scope scope;
  struct fpr_scope **head = scope_push(&scope);
  fpr_pool_t ap;
  arena_open(slot, &ap);
  scope.arena = &ap;
  V state = s;
  for (;;) {
    FPR_COST_ADD(fpr_hart(), cost_turns, 1);
    V r = fpr_apply2(f, state, vec);
    if (!ISPTR(r) || !fpr_in_heap(r) || TID(r) != T_TUP3)
      fpr_cpanic("Sys.loopWith: a step must return (continue, state, vector)");
    V go = *(V *)((char *)r + 8);
    V nx = *(V *)((char *)r + 8 + sizeof(uw));
    V v2 = *(V *)((char *)r + 8 + 2 * sizeof(uw));
    if (!vec_same(&sn, v2))
      fpr_cpanic("Sys.loopWith: the vector must come back as it went in "
                 "-- same storage: size it before the loop, only read "
                 "and write it in a step (no push past capacity, no "
                 "new vector)");
    V t = transfer_copy(nx, &scope, "Sys.loopWith: the state may not hold a Vector "
                                    "(thread the one buffer, keep the rest in it)");
    vec_settle(vec, slot, prev);
    scope_roots_die(&scope);
    int more = BOOL_VAL(go);
    arena_reset(&ap);
    transfer_retire(&scope);
    state = scope.held = t;
    if (!more) break;
  }
  arena_close(slot, &ap, prev);
  scope.arena = 0;
  V out = kp_dup(state);
  scope_release(&scope);
  hdr_t *tup = (hdr_t *)fpr_alloc(8 + 2 * sizeof(uw));
  tup->tid = T_TUP2;
  tup->var = 0;
  *(V *)((char *)tup + 8) = out;
  *(V *)((char *)tup + 8 + sizeof(uw)) = vec;
  scope_unlink(head, &scope);
  return (V)tup;
#endif
}
FPR_FN(fpr_g_Sys_x2eloopWith, g_loop_with, 3);
FPR_FN(fpr_g_Sys_x2earena, g_arena, 1);
/* Region bookkeeping must live with the plane's ARC lock and recycler,
 * including callbacks executing code in a loaded process. Export the whole
 * operation rather than mixing process-local teardown with shared slabs. */
void fpr_memory_scopes_export(fpr_plane_memory_t *memory) {
  memory->arena = g_arena;
  memory->loop = g_loop;
  memory->loop_turn = g_loop_turn;
  memory->loop_with = g_loop_with;
}

/* death teardown (hart loop, after the switch OFF the actor's stack):
 * slabs with no escaped objects return to buddy now; the rest are
 * orphaned and return when their last promoted object is dropped.
 * The stack never escapes: always reclaimed. */
void fpr_arc_teardown_pool(fpr_pool_t *pool); /* below, with the ARC state */
void fpr_pool_reclaim(struct fpr_acb *a) {
  struct fpr_scope **head = fpr_acb_scope_slot(a);
  for (struct fpr_scope *s = *head; s; s = s->previous) {
    if (s->arena) fpr_arc_teardown_pool(s->arena);
    scope_release(s); /* the state's slab and the spare */
  }
  *head = 0;
  *fpr_acb_override_slot(a) = 0;
  fpr_arc_teardown_pool(fpr_acb_pool(a));
}

/* ---- ARC: cross-actor sharing accounts ------------------------------
 * The rule from the design discussion: basic values (tagged ints) cross
 * actor boundaries by value; anything heap-allocated gets PROMOTED on
 * send -- an entry in the ARC table, count = number of cross-actor
 * shares. Static objects (rodata strings, prim PAPs, devices) are
 * immortal and skip the table via the heap-range check. `drop` decrefs;
 * at zero the object is returned to the free list. Reclamation is
 * SHALLOW: fields are not traversed (objects don't carry field counts
 * -- an ABI v2 with a 16-byte header would fix that, same change deep
 * equality wants). In the real compiler the RC-insertion pass emits
 * these drops; here the demo program does it by hand to show the
 * protocol working. */
/* THE TABLE GROWS.  It starts as a static 1024-slot array and rehashes
 * into a buddy block of twice the size whenever live + tombstone slots
 * pass 70% and at least a quarter of the slots are live -- so a
 * long-running hub with ten thousand shared values in flight costs a
 * bigger table, not a panic (the old fixed table died at 1024) -- and
 * rehashes at the SAME size when they are not (arc_grow: tombstones
 * alone never double it).  Growth happens under arc_lock on the insert path, before
 * the probe, so a probe never runs on a table it could overrun; the
 * panic below is unreachable and kept as the last word if allocation
 * itself fails.  arc_hwm is the most live entries ever held. */
#define ARC_CAP0 1024
#define ARC_TOMB ((V)1)
typedef struct { V ptr; uw cnt; } arcent_t;
static arcent_t arct0[ARC_CAP0];
static arcent_t *arct = arct0;
static uw arc_cap = ARC_CAP0;
static uw arc_live, arc_used, arc_hwm, arc_grows; /* used = live + tombstones */

/* probe for v; on miss, the returned slot is the best insertion point
 * (first tombstone seen, else the empty that ended the probe) --
 * without tombstone reuse, heavy promote/drop cycling fills the table
 * with tombstones and kills it (found the hard way: a 100k-hop token
 * ring paniced "ARC table full" at ~1k cycles). */
static uw arc_probe(V v, int *found) {
  uw i = ((v >> 4) * (uw)2654435761UL) & (arc_cap - 1);
  uw first_tomb = arc_cap;
  for (uw n = 0; n < arc_cap; n++) {
    V p = arct[i].ptr;
    if (p == v) { *found = 1; return i; }
    if (p == 0) { *found = 0; return first_tomb != arc_cap ? first_tomb : i; }
    if (p == ARC_TOMB && first_tomb == arc_cap) first_tomb = i;
    i = (i + 1) & (arc_cap - 1);
  }
  *found = 0;
  if (first_tomb != arc_cap) return first_tomb;
  fpr_cpanic("ARC table full");
}
/* a block for the table: the counted gateway (the memory actor, or a
 * loader grant); `direct` for the never-waiting path under arc_lock */
static void *arc_block(uw bytes, int direct) {
  if (fpr_mem_own && direct) return fpr_mem_take_direct(bytes);
  fpr_grant_t g = fpr_grow_counted(bytes, 5); /* site 5: the ARC table */
  return (g.ptr && g.size >= bytes) ? g.ptr : 0;
}
/* the next table, taken BEFORE arc_lock by whoever is about to insert
 * (a memory-actor request parks the caller; no spinlock is held across
 * a wait) and installed by arc_grow under the lock.  A spare that
 * turns out unneeded (a racer grew first) goes back. */
static arcent_t *arc_spare;
static uw arc_spare_cap;
/* the next table's size (docs/2026-10-18-ARC-TABLE-CHURN.md): the 70%
 * rule counts tombstones, so a table can fill with the remains of
 * dropped messages while almost nothing is live.  Doubling then buys
 * nothing -- the rehash drops the tombstones anyway -- so when fewer
 * than a quarter of the slots are LIVE the rehash keeps the size
 * (compaction); the table doubles only when live entries need the
 * room.  Live below a quarter leaves at least 45% of the slots free
 * after a compaction, so the next rehash is at least that many new
 * keys away; 25% live after a doubling leaves the same. */
static uw arc_next_cap(uw cap, uw live) { return live * 4 < cap ? cap : cap * 2; }
/* a table block goes back where arc_block got it */
static void arc_block_free(arcent_t *t) {
  if (t == arct0) return; /* the static first table is never freed */
  if (fpr_mem_own) fpr_mem_give(t); else if (!fpr_is_process) buddy_free(t);
}
static void arc_reserve(void) {
  uw cap = __atomic_load_n(&arc_cap, __ATOMIC_RELAXED);
  if ((__atomic_load_n(&arc_used, __ATOMIC_RELAXED) + 1) * 10 <= cap * 7) return;
  uw ncap = arc_next_cap(cap, __atomic_load_n(&arc_live, __ATOMIC_RELAXED));
  arcent_t *sp = __atomic_load_n(&arc_spare, __ATOMIC_ACQUIRE);
  if (sp) {
    if (__atomic_load_n(&arc_spare_cap, __ATOMIC_RELAXED) == ncap) return;
    /* a spare of the wrong size (the last compaction's old table, and
     * now live wants a doubling, or the reverse): retire it here, off
     * the lock, so the right one can be taken below */
    fpr_lock(&arc_lock);
    if (arc_spare == sp && arc_spare_cap != ncap) arc_spare = 0; else sp = 0;
    fpr_unlock(&arc_lock);
    if (sp) arc_block_free(sp);
  }
  arcent_t *nt = (arcent_t *)arc_block(ncap * sizeof(arcent_t), 0);
  if (!nt) return; /* the direct fallback under the lock has the last word */
  fpr_lock(&arc_lock);
  if (!arc_spare && arc_cap == cap) { arc_spare = nt; arc_spare_cap = ncap; nt = 0; }
  fpr_unlock(&arc_lock);
  if (nt) arc_block_free(nt);
}
/* under arc_lock: rehash the live entries into a table of arc_next_cap
 * slots -- the same size when little is live (a compaction, counted in
 * arc_compactions), twice the size otherwise (counted in arc_grows).
 * Tombstones are left behind either way.  A spare of the right size
 * (arc_reserve, taken before the lock) is used; one of the wrong size
 * -- live moved between the reservation and now -- goes back (the
 * reservation retires a wrong-sized spare too).  After a compaction the OLD
 * table becomes the spare for the next one: same-size rehashing in
 * steady churn then allocates nothing. */
static uw arc_compactions;
static void arc_grow(void) {
  uw ncap = arc_next_cap(arc_cap, arc_live);
  arcent_t *nt = 0;
  if (arc_spare) {
    if (arc_spare_cap == ncap) nt = arc_spare;
    else arc_block_free(arc_spare);
    arc_spare = 0;
  }
  if (!nt) nt = (arcent_t *)arc_block(ncap * sizeof(arcent_t), 1);
  if (!nt) return; /* out of memory: the probe's panic stays the last word */
  __builtin_memset(nt, 0, ncap * sizeof(arcent_t));
  arcent_t *ot = arct;
  uw ocap = arc_cap;
  arct = nt;
  arc_cap = ncap;
  arc_used = 0;
  for (uw k = 0; k < ocap; k++) {
    if (ot[k].ptr && ot[k].ptr != ARC_TOMB) {
      int f;
      uw j = arc_probe(ot[k].ptr, &f);
      arct[j] = ot[k];
      arc_used++;
    }
  }
  if (ncap == ocap) { arc_spare = ot; arc_spare_cap = ocap; arc_compactions++; }
  else { arc_block_free(ot); arc_grows++; }
}
/* an insert is coming: make room first (the 70% rule) and account for it */
static uw arc_slot_for(V v, int *found) {
  if ((arc_used + 1) * 10 > arc_cap * 7) arc_grow();
  uw i = arc_probe(v, found);
  if (!*found) {
    if (arct[i].ptr == 0) arc_used++; /* a tombstone reused keeps the count */
    if (arc_live + 1 > arc_hwm) arc_hwm = arc_live + 1;
  }
  return i;
}
uw fpr_arc_cap(void) { return arc_cap; }
uw fpr_arc_hwm(void) { return arc_hwm; }
uw fpr_arc_grows_count(void) { return arc_grows; }
uw fpr_arc_compactions_count(void) { return arc_compactions; }
uw fpr_arc_used(void) { return arc_used; }

/* one lock for the whole table: promotion happens on SEND, which is
 * rare next to computation -- contention is negligible and the SPSC
 * story stays clean (the table is the ONLY shared-mutable structure
 * in the runtime that is not a single-producer ring). */


static fpr_slab_t *slab_of(V v) { return *(fpr_slab_t **)((char *)v - 8); }

/* an actor handle is the acb itself: immortal, no allocation preheader,
 * shared raw -- a bare handle as a message (spawn's result passed on)
 * must not be counted, or the slab lookup reads the word before it */
static int arc_by_value(V v) {
  return !fpr_in_heap(v) || TID(v) == T_ACTOR;
}
/* under arc_lock, at an insertion: the slab now has (had) a promoted
 * object -- fpr_arc_decref's pre-check reads this before the lock */
static void arc_mark_promoted(fpr_slab_t *sl) {
  if (!sl->promoted) __atomic_store_n(&sl->promoted, 1, __ATOMIC_RELEASE);
}
void fpr_arc_incref(V v) {
  if (fpr_plane_memory) { fpr_plane_memory->arc_incref(v); return; }
  if (arc_by_value(v)) return; /* ints, immortal statics, handles: by value */
  arc_reserve(); /* the next table, if one is due, before the lock */
  fpr_lock(&arc_lock);
  int found;
  uw i = arc_slot_for(v, &found);
  if (!found) {
    arct[i].ptr = v;
    arct[i].cnt = 0;
    arc_live++;
    /* first promotion: this object now pins its slab (escape count) */
    fpr_slab_t *sl = slab_of(v);
    if (sl) { sl->escaped++; arc_mark_promoted(sl); }
  }
  arct[i].cnt++;
  fpr_unlock(&arc_lock);
}

static void arc_decref_in(V v);
void fpr_arc_decref(V v) {
  if (fpr_plane_memory) { fpr_plane_memory->arc_decref(v); return; }
  if (arc_by_value(v)) return;
  /* a holder letting go of a root it received this turn: the turn's list
   * forgets it, or the boundary would release it a second time */
  fpr_hart_t *fh = fpr_hart();
  if (fh && fh->current) fpr_rx_forget(fh->current, v);
  arc_decref_in(v);
}
static void arc_decref_in(V v) {
  /* THE LOCK-FREE PRE-CHECK.  A value whose slab has never held a
   * promoted object has no entry: the lock would be taken only to find
   * nothing.  Sound because (1) only a holder of v drops it; (2) a
   * second holder exists only after a send or share, which inserts the
   * handed-over pointer under arc_lock -- setting the flag -- before the
   * mailbox push that publishes it (a release), and the receiver's pop
   * acquires: the flag's store happens-before every decref that has an
   * entry to find; (3) the flag is set for every insertion (the two
   * `arc_live++` sites) and cleared only when the slab is reissued, when
   * nothing in it is referenced.  A flag seen set takes the old path. */
  fpr_slab_t *psl = slab_of(v);
  if (psl && !__atomic_load_n(&psl->promoted, __ATOMIC_ACQUIRE)) {
    FPR_COST_ADD(fpr_hart(), xr_drop_miss_n, 1);
    return;
  }
  fpr_lock(&arc_lock);
  int found;
  uw i = arc_probe(v, &found);
  if (!found) { fpr_unlock(&arc_lock); FPR_COST_ADD(fpr_hart(), xr_drop_miss_n, 1); return; } /* never shared: no-op */
  FPR_COST_ADD(fpr_hart(), xr_drop_hit_n, 1);
  /* Every holder's post-drop borrow counts, including a non-final drop.
   * Otherwise the final holder could reset a fixed grant underneath an
   * earlier reader whose borrow window has not closed. */
  fpr_slab_t *fixed_sl = slab_of(v);
  if (fixed_sl && fixed_sl->owner && fixed_sl->owner->fixed_heap)
    fpr_drop_park(fixed_sl);
  int dead = (--arct[i].cnt == 0);
  if (dead) {
    arct[i].ptr = ARC_TOMB; /* tombstone keeps probe chains intact */
    arc_live--;
    fpr_slab_t *sl = slab_of(v);
    if (sl) {
      sl->escaped--;
      if (!sl->owner) {
        /* an ownerless slab (a message slab, or a dead actor's
         * orphaned one): release the root's vecs and take THIS
         * DROPPER's hold on the slab -- every drop, not only the last
         * escapee's, because the slab is shared by many messages now
         * and each dropper's borrow window (the compiler's `drop m`
         * right after the destructure, the arm still reading the
         * children) must keep the slab until its own next receive.
         * The slab goes home once escaped and holds are both zero. */
        dc_release(v);
        fpr_drop_park(sl);
      } else if (sl->owner->fixed_heap) {
        /* A retained fixed grant may reset while another actor is still
         * reading after drop. Keep that borrow visible to reset/death. */
        /* Retain locally until reset; the hold was recorded above. */
      } else {
        fpr_free(v); /* under arc_lock: owner read is death-race-free */
      }
    }
  }
  fpr_unlock(&arc_lock);
}

/* death teardown, under the same lock that guards owner/escaped:
 * escape-free slabs return to buddy; the rest are orphaned. */
void fpr_arc_teardown_pool(fpr_pool_t *pool) {
  fpr_bump_close(fpr_hart()); /* the window can only be over a pool of this hart's */
  fpr_lock(&arc_lock);
  fpr_slab_t *sl = pool->cur;
  while (sl) {
    fpr_slab_t *nx = sl->next;
    if (sl->escaped == 0 && sl->holds == 0) slab_home(sl); /* home: the memory actor, or the
                                          * grant recycler (see grant_take) */
    else sl->owner = 0; /* orphan: freed at last drop above */
    sl = nx;
  }
  pool->cur = 0;
  pool->bigfree = 0; /* big free blocks die with their slabs */
  if (pool->buckets) {
    fpr_bkt_put(pool->buckets); /* type-stable reuse; see fpr.h */
    pool->buckets = 0;
  }
  fpr_unlock(&arc_lock);
}

/* SOFT DEATH: reclaim the CURRENT actor's pool in place -- the same
 * walk as death teardown (clean slabs to the recycler, escaped slabs
 * orphaned so the last drop frees them), but the actor lives on with
 * an empty pool.  This is what makes a PERSISTENT frame worker have
 * frame-per-actor memory semantics without paying an acb + stack +
 * chblk per frame: the pool is the frame arena, and this is the end
 * of the frame.  CONTRACT: call only when the actor holds no live
 * local values -- everything it still needs must be owned elsewhere
 * (the spawner's pool, C-owned rings, or the message it will receive
 * next).  The bucket index is CLEARED, not returned: every recorded
 * free cell lives in a slab this walk just recycled or orphaned. */
static V g_poolReset(V u) {
  (void)u;
  if (fpr_plane_memory) { fpr_plane_memory->pool_reset(); return V_UNIT; }
  fpr_hart_t *h = fpr_hart();
  fpr_pool_t *pool = cur_pool(h);
  fpr_bump_close(h);
  if (h->current) fpr_rx_release_outer(h->current); /* the turn's received roots die with it */
  fpr_drop_drain_current(); /* soft death = end of frame: borrows are done */
  fpr_lock(&arc_lock);
  fpr_slab_t *sl = pool->cur;
  if (pool->fixed_heap) {
    if (!sl || sl->escaped || sl->holds) {
      fpr_unlock(&arc_lock);
      fpr_actor_fail("fixed heap: reset blocked by escaped data");
    }
    sl->hp = fpr_slab_start(sl);
    pool->allocated = 0; pool->bigfree = 0;
    if (pool->buckets)
      for (int i = 0; i < FPR_NBUCKETS; i++) pool->buckets[i] = 0;
    fpr_unlock(&arc_lock);
    return V_UNIT;
  }
  while (sl) {
    fpr_slab_t *nx = sl->next;
    if (sl->escaped == 0) slab_home(sl);
    else sl->owner = 0;
    sl = nx;
  }
  pool->cur = 0;
  pool->allocated = 0;
  pool->bigfree = 0; /* big free blocks die with their slabs */
  if (pool->buckets)
    for (int i = 0; i < FPR_NBUCKETS; i++) pool->buckets[i] = 0;
  fpr_unlock(&arc_lock);
  return V_UNIT;
}
FPR_FN(fpr_g_Sys_x2epoolReset, g_poolReset, 1);
void fpr_pool_reset_c(void) { g_poolReset(V_UNIT); }
uw fpr_arc_live_count(void) { return arc_live; }

/* sendFrozen's promotion (actors.c): count = HOLDERS.  A value with no
 * entry yet gains one at count 1 -- the SENDER's standing share, since
 * the sender keeps using what it shared -- and every send adds the
 * receiver's share on top.  A message root (already counted once for
 * its current holder) just gains the receiver's.  Every holder
 * releases with `drop`; the last drop reclaims exactly as today.  The
 * return value says whether this call made the standing share: the sender
 * never writes a `drop` (ARC amendment A1, open point 1), so the caller
 * registers that share as one of the sender's turn roots and it is released
 * at the sender's turn boundary like a received message.
 * First promotion of a pool value pins its slab (escaped++), so the
 * shared object outlives the sender's poolReset/death by the existing
 * orphan machinery.  This is the v1 mechanism; the mailbox-serialized
 * ARC.qa (docs/2026-08-29-MEMORY-V2-PLAN.md phase 4) replaces the table+lock
 * underneath without changing this contract. */
int fpr_arc_promote_share(V v) {
  if (fpr_plane_memory) { fpr_plane_memory->arc_incref(v); return 0; }
  if (arc_by_value(v)) return 0; /* ints, immortal statics, handles: by value */
  arc_reserve(); /* the next table, if one is due, before the lock */
  fpr_lock(&arc_lock);
  int found;
  uw i = arc_slot_for(v, &found);
  if (!found) {
    arct[i].ptr = v;
    arct[i].cnt = 1; /* the sender's standing share */
    arc_live++;
    fpr_slab_t *sl = slab_of(v);
    if (sl) { sl->escaped++; arc_mark_promoted(sl); }
  }
  arct[i].cnt++; /* the receiver's share */
  fpr_unlock(&arc_lock);
  return !found;
}

/* is v a TRACKED message root living in an ownerless slab?  The exact
 * precondition for sendLinear's zero-copy transfer (actors.c): such a
 * root carries the ONE standing ARC count for its slab, so handing the
 * pointer to another actor hands the count with it -- no copy, no
 * incref, and the receiver's ordinary drop parks the slab as ever.
 * Anything else (a local value, a CHILD of a still-held message)
 * fails here and takes the copy path -- a child's slab lifetime
 * belongs to its parent root, never to a forwarded pointer. */
int fpr_arc_movable_root(V v) {
  if (fpr_plane_memory) return 0; /* shared plane: conservative copy path */
  if (!fpr_in_heap(v) || ISINT(v)) return 0;
  if (TID(v) == T_ACTOR) return 0; /* handles: no preheader, share raw */
  fpr_slab_t *sl = slab_of(v);
  if (!sl || sl->owner) return 0;
  fpr_lock(&arc_lock);
  int found;
  arc_probe(v, &found);
  fpr_unlock(&arc_lock);
  return found;
}

/* ---- Sys.sleepUs lives in actors.c now: a PARKED sleep.  This hook is
 * its fallback where there is no actor to park (a hart-loop context)
 * or no clock: the host sleeps the thread (qosp's syscall 6); the weak
 * default returns 0, a no-op. */
__attribute__((weak)) int fpr_hal_sleep_us(uw us) { (void)us; return 0; }

uw fpr_arc_live(void) { return arc_live; }

/* ---- the received roots of a turn (fpr.h fpr_rx_t) -------------------
 * Owner-only: the actor itself pushes, forgets and releases; the reaper
 * reclaims once the actor can no longer run.  No lock. */
static uw rx_grows, rx_hwm;
uw fpr_rx_grows_count(void) { return __atomic_load_n(&rx_grows, __ATOMIC_RELAXED); }
uw fpr_rx_hwm(void) { return __atomic_load_n(&rx_hwm, __ATOMIC_RELAXED); }
static void rx_inline(fpr_rx_t *r) { r->roots = r->rx0; r->cap = FPR_RX_INLINE; r->n = 0; r->block = 0; }
#ifndef FPR_RX_CHARGE
#define FPR_RX_CHARGE ((uw)64) /* a root: at least a message header and its slot; 1,024 to a slab */
#endif
void fpr_rx_push(struct fpr_acb *a, V m) {
  if (!a || arc_by_value(m)) return; /* ints, statics, actor handles: nothing to release */
  /* A received root holds its message, and the message holds the sender's
   * message slab, until the root is released at a region boundary.  A
   * receive loop cycles its region when the hart's allocation clock has
   * moved a slab since its mark (docs/2026-10-26-RECEIVE-TURNS-PER-SLAB.md),
   * so the clock counts what the roots pin: FPR_RX_CHARGE per root (which
   * also bounds the roots a cycle holds) and a whole slab the first time a
   * root pins one the open region has not been charged for. */
#ifndef FPR_BUILTIN /* the builtin profile places no compiler regions */
  if (!fpr_plane_memory) {
    fpr_hart_t *h = fpr_hart();
    if (h && h->current == a) {
      uw charge = FPR_RX_CHARGE;
      struct fpr_scope *sc = *scope_head(h);
      fpr_slab_t *sl = slab_of(m);
      if (sc && sc->msg_slab != sl) { sc->msg_slab = sl; charge += FPR_REGION_SLAB; }
      h->region_bytes += charge;
    }
  }
#endif
  fpr_rx_t *r = fpr_acb_rx(a);
  if (!r->roots) rx_inline(r);
  if (r->n == r->cap) {
    /* doubling, counted: a turn that receives more than the inline eight
     * (a batch drain, or a receive loop the compiler did not recognise) */
    uw ncap = r->cap * 2;
    fpr_slab_t *sl = fpr_slab_new(ncap * sizeof(V) + sizeof(fpr_slab_t)); /* may park */
    if (!sl) fpr_exhausted("receive: no block for the turn's received roots");
    V *nb = (V *)(sl + 1);
    __builtin_memcpy(nb, r->roots, r->n * sizeof(V));
    if (r->block) fpr_slab_release(r->block);
    r->block = sl;
    r->roots = nb;
    r->cap = (uw)(sl->end - (char *)nb) / sizeof(V);
    __atomic_fetch_add(&rx_grows, 1, __ATOMIC_RELAXED);
  }
  r->roots[r->n++] = m;
  uw hwm = __atomic_load_n(&rx_hwm, __ATOMIC_RELAXED);
  while (r->n > hwm && !__atomic_compare_exchange_n(&rx_hwm, &hwm, r->n, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}
void fpr_rx_release(struct fpr_acb *a, uw mark) {
  fpr_rx_t *r = fpr_acb_rx(a);
  while (r->n > mark) {
    V m = r->roots[--r->n]; /* popped first: the decref must not forget it again */
    if (fpr_plane_memory) fpr_plane_memory->arc_decref(m); else arc_decref_in(m);
  }
}
void fpr_rx_forget(struct fpr_acb *a, V m) {
  fpr_rx_t *r = fpr_acb_rx(a);
  for (uw i = r->n; i-- > 0;) {
    if (r->roots[i] != m) continue;
    for (uw j = i + 1; j < r->n; j++) r->roots[j - 1] = r->roots[j]; /* order kept: the marks index it */
    r->n--;
    for (struct fpr_scope *sc = *fpr_acb_scope_slot(a); sc; sc = sc->previous)
      if (sc->rx_mark > i) sc->rx_mark--;
    return;
  }
}
/* Sys.poolReset: the actor's own turn boundary.  The roots no open region
 * owns -- those received outside every Sys.loop / arena scope, the ones a
 * hand-written loop with an explicit reset holds -- die here; a region
 * still open keeps the roots its current turn took (its state has not
 * been copied out yet).  The marks move down with the list. */
void fpr_rx_release_outer(struct fpr_acb *a) {
  fpr_rx_t *r = fpr_acb_rx(a);
  if (!r->roots || !r->n) return;
  uw k = r->n;
  for (struct fpr_scope *sc = *fpr_acb_scope_slot(a); sc; sc = sc->previous) k = sc->rx_mark; /* the oldest's */
  if (!k) return;
  for (uw i = k; i-- > 0;) {
    V m = r->roots[i];
    if (fpr_plane_memory) fpr_plane_memory->arc_decref(m); else arc_decref_in(m);
  }
  for (uw j = k; j < r->n; j++) r->roots[j - k] = r->roots[j];
  r->n -= k;
  for (struct fpr_scope *sc = *fpr_acb_scope_slot(a); sc; sc = sc->previous) sc->rx_mark -= k;
}
void fpr_pends_reclaim(struct fpr_acb *a) {
  fpr_pends_t *ps = fpr_acb_pends(a);
  if (ps->block) { fpr_slab_release(ps->block); ps->block = 0; }
  ps->v = 0; ps->n = 0; ps->cap = 0;
}
void fpr_rx_reclaim(struct fpr_acb *a) {
  fpr_rx_t *r = fpr_acb_rx(a);
  if (!r->roots) return;
  fpr_rx_release(a, 0);
  if (r->block) { fpr_slab_release(r->block); r->block = 0; }
  rx_inline(r);
}

/* the CURRENT ACTOR's allocation gauge: bytes it has ever bumped from
 * its slabs (recycled-bucket hits do not re-count).  The per-hart
 * high-water mark died with the arenas; "what has THIS actor cost"
 * is the question the slab model can actually answer. */
static V g_heapUsed(V d) {
  (void)d;
  fpr_hart_t *h = fpr_hart();
  fpr_pool_t *pool = h->current ? fpr_acb_pool(h->current) : &h->pool;
  return TAG((sw)pool->allocated);
}

static V g_drop(V v) {
#ifdef FPR_COST_PROBE
  uint64_t d0 = FPR_PROBE_NOW();
  fpr_arc_decref(v);
  FPR_COST_ADD(fpr_hart(), xr_drop_ns, FPR_PROBE_NOW() - d0);
#else
  fpr_arc_decref(v);
#endif
  return V_UNIT;
}

/* There are exactly 256 one-byte Strings. Like a string literal, each is an
 * immutable static: chr needs no actor allocation, even inside a tight text
 * encoder. A table in a mortal process image follows the existing static-data
 * copy rule when sent outside that image; it is not a global heap cache. */
typedef struct {
  uint32_t tid, var;
  uw len;
  uint8_t bytes[1];
} __attribute__((aligned(8))) byte_str_t;
_Static_assert(__builtin_offsetof(byte_str_t, bytes) == __builtin_offsetof(str_t, bytes),
               "byte String layout");
#define BYTE_STR(n) { T_STR, 0, 1, { (n) } }
#define BYTE_STR_16(n) \
  BYTE_STR((n)+0), BYTE_STR((n)+1), BYTE_STR((n)+2), BYTE_STR((n)+3), \
  BYTE_STR((n)+4), BYTE_STR((n)+5), BYTE_STR((n)+6), BYTE_STR((n)+7), \
  BYTE_STR((n)+8), BYTE_STR((n)+9), BYTE_STR((n)+10), BYTE_STR((n)+11), \
  BYTE_STR((n)+12), BYTE_STR((n)+13), BYTE_STR((n)+14), BYTE_STR((n)+15)
static const byte_str_t byte_strings[256] = {
  BYTE_STR_16(0), BYTE_STR_16(16), BYTE_STR_16(32), BYTE_STR_16(48),
  BYTE_STR_16(64), BYTE_STR_16(80), BYTE_STR_16(96), BYTE_STR_16(112),
  BYTE_STR_16(128), BYTE_STR_16(144), BYTE_STR_16(160), BYTE_STR_16(176),
  BYTE_STR_16(192), BYTE_STR_16(208), BYTE_STR_16(224), BYTE_STR_16(240)
};
#undef BYTE_STR_16
#undef BYTE_STR
static const byte_str_t empty_string = { T_STR, 0, 0, { 0 } };

/* str_copy: n bytes into a fresh String (nothing overlaps).  Most Strings
 * made here are a field or a word cut from a line, or an interpolation's
 * short literal pieces: a few bytes, where a call to memcpy (or the loop the
 * compiler turns into one) costs more than the copy.  Up to 32 bytes go as
 * words, the last one overlapping the one before; nothing is read past
 * src + n or written past d + n. */
static inline __attribute__((always_inline)) void str_copy(uint8_t *d, const uint8_t *src, uw n) {
  if (n > 32) __builtin_memcpy(d, src, n);
  else if (n >= 8) {
    uint64_t w;
    for (uw i = 0; i + 8 < n; i += 8) { __builtin_memcpy(&w, src + i, 8); __builtin_memcpy(d + i, &w, 8); }
    __builtin_memcpy(&w, src + n - 8, 8); __builtin_memcpy(d + n - 8, &w, 8);
  } else if (n >= 4) {
    uint32_t w, x;
    __builtin_memcpy(&w, src, 4); __builtin_memcpy(&x, src + n - 4, 4);
    __builtin_memcpy(d, &w, 4); __builtin_memcpy(d + n - 4, &x, 4);
  } else if (n) {
    d[0] = src[0]; d[n >> 1] = src[n >> 1]; d[n - 1] = src[n - 1];
  }
}
/* substr s off len -- the bytes [off, off + len), 0-based, clamped. Mechanism, not
 * policy: diskfs chunks payloads into pages (write) and takes the used
 * prefix of a page (read) with this; doing it via chr+strcat would be
 * one allocation PER BYTE of every page moved. */
static V g_substr(V sv, V off, V len) {
  if (ISINT(sv) || TID(sv) != T_STR) fpr_trap("String.sub: not a String");
  str_t *s = (str_t *)sv;
  sw o, l;
  if (ISINT(off) && ISINT(len)) {
    o = UNTAG(off); l = UNTAG(len);
    if (o < 0) { l += o; o = 0; } /* [off, off+len) cut to the string, both ends */
  } else { /* the same cut, of Ints past the small range */
    if (fpr_int_negative(off)) { len = fpr_prim_fn__x2b(len, off); off = TAG(0); }
    o = fpr_int_near(off); l = fpr_int_near(len);
  }
  if (l < 0) l = 0;
  if ((uw)o >= s->len) { o = 0; l = 0; }
  if ((uw)l > s->len - (uw)o) l = (sw)(s->len - (uw)o);
  if (!l) return (V)&empty_string;
  if (l == 1) return (V)&byte_strings[s->bytes[o]];
  /* A borrowed input can die at the next receive or explicit drop. Keep
   * heap-backed slices independently owned, even for a whole-string cut. */
  if (!o && (uw)l == s->len && !fpr_in_heap(sv)) return sv;
  return (V)fpr_mkstr(s->bytes + o, (uw)l);
}
