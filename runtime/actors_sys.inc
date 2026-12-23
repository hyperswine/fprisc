/* ---- the discoverable-symbol table ------------------------------------ */
FPR_FN(fpr_g_spawn, a_spawn, 1);
FPR_FN(fpr_g_spawnHeap, a_spawn_heap, 2);
FPR_FN(fpr_g_spawnCap, a_spawn_cap, 3);
FPR_FN(fpr_g_spawnCapOn, a_spawn_cap_on, 4);
FPR_FN(fpr_g_spawnOn, a_spawn_at, 2);
/* sendFrozen (formerly sendArc; the old name was a deprecated alias, now removed):
 * the sender's standing share is released at the sender's turn boundary
 * (fpr_rx_push below), so no holder ever writes a `drop`;
 * SHARE by explicit promotion (docs/2026-08-25-MEMORY.md v2) -- the
 * only path by which an object becomes cross-actor shared.  The
 * pointer itself crosses (no copy); the object is FROZEN BY CONTRACT
 * from this send onward (writes after sharing are races the runtime
 * cannot see -- which is why a Vector, linear bulk whose whole point
 * is mutation, is refused: move it or copy it; the compiler refuses a
 * linear value here, so this check only backstops untyped callers).
 * `drop` stays a hint that ends a hold early, never needed; the last
 * release reclaims.
 * Deep trees reclaim shallowly at zero (children are pool-scoped) --
 * share flat records/tuples, or accept pool lifetime for the rest. */
static V a_send_arc(V av, V m) {
  if (fpr_plane_actors) return fpr_plane_actors->send_arc(av, m);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendFrozen: target is not an actor");
  if (!ISINT(m) && fpr_in_heap(m) && TID(m) == T_VEC)
    fpr_cpanic("sendFrozen: a Vector is linear bulk -- sendLinear moves it, send copies it");
  acb_t *a = actor_lookup(av);
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD)
    return send_err("dead actor"); /* no promotion happened; sender keeps sole ownership */
  /* sharing across processes would let the receiver hold the sender's
   * image statics past its end: across processes, a share is a copy */
  if (a->pid != fpr_current_pid()) return fpr_send_as(actor_value(fpr_hart()->current), av, m);
  if (a->inbox_max_messages) {
    uw charge;
    const char *why = inbox_reserve(a, m, 1, &charge);
    if (why) return send_err(why);
    int standing = fpr_arc_promote_share(m);
    acb_t *sender = fpr_hart()->current;
    if (sender) sender->send_root = m;
    V r = bounded_publish(a, m, charge);
    if (standing && sender) fpr_rx_push(sender, m); /* released at the sender's turn boundary */
    return r;
  }
  /* Promotion can park, so resolve the channel afterward. */
  chan_t *c = 0;
  int standing = fpr_arc_promote_share(m);
  acb_t *sender = fpr_hart()->current;
  int pushed = -1;
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) {
    c = chan_for(a, actor_value(fpr_hart()->current), 1);
    pushed = ring_push(a, c, actor_value(fpr_hart()->current), m, 0);
  }
  if (pushed != 1) {
    fpr_arc_decref(m); /* the receiver's share, returned */
    if (standing && sender) fpr_rx_push(sender, m);
    return send_err(pushed < 0 ? "dead actor" : "mailbox full");
  }
  /* the sender's standing share ends with its turn: no user `drop`
   * (ARC amendment A1).  Pushed after the publish so the receiver cannot
   * race a release of a share not yet registered. */
  if (standing && sender) fpr_rx_push(sender, m);
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
  wake(a);
  return OK_UNIT;
}

FPR_FN(fpr_g_send, a_send, 2);
FPR_FN(fpr_g_sendLinear, a_send_linear, 2);
FPR_FN(fpr_g_sendFrozen, a_send_arc, 2);
FPR_FN(fpr_g_receive, a_receive, 1);
FPR_FN(fpr_g_receiveFrom, a_receive_from, 2);
FPR_FN(fpr_g_receiveRes, a_receive_res, 1);
FPR_FN(fpr_g_receiveNow, a_receive_now, 1);
FPR_FN(fpr_g_receiveFromRes, a_receive_from_res, 2);
FPR_FN(fpr_g_receiveFromNow, a_receive_from_now, 2);
FPR_FN(fpr_g_yield, a_yield, 1);
FPR_FN(fpr_g_kill, a_kill, 1);
FPR_FN(fpr_g_myself, a_myself, 1);
FPR_FN(fpr_g_hartId, g_hart_id, 1);
FPR_FN(fpr_g_schedTau, g_sched_tau, 1);
FPR_FN(fpr_g_schedSetTau, g_sched_set_tau, 1);
FPR_FN(fpr_g_schedMaxWait, g_sched_max_wait, 1);
FPR_FN(fpr_g_schedSteals, g_sched_steals, 1);
FPR_FN(fpr_g_schedSetWeight, g_sched_set_weight, 2);
FPR_FN(fpr_g_harts, g_harts, 1);
FPR_FN(fpr_g_fuelQuantum, g_fuel_quantum, 1);
FPR_FN(fpr_g_fuelPreempts, g_fuel_preempts, 1);

/* debug: which actor is panicking (called from fpr_cpanic) */
uw fpr_current_id(void) {
  fpr_hart_t *h = fpr_hart();
  return h && h->current ? h->current->id : 900 + (h ? h->id : 99);
}

V fpr_process_result_get(void) { return fpr_process_result; }


/* ---- introspection: the monitor's window ----------------------------
 * Sys.actLive ()      -> live (non-DEAD) actor count
 * Sys.actInfo i       -> the i-th live actor (ledger order = newest
 *                        first) as [id, status, parent, code]:
 *                        status 0 ready / 1 blocked; parent = the
 *                        spawner's id; code = the entry closure's
 *                        function address, which is ATTRIBUTION: an
 *                        address inside a plugin sub-slot names the
 *                        app that owns the actor.  Out of range -> [].
 * The ledger is append-only over immortal acbs, so walking it is
 * always safe; counts are a snapshot, racing spawns tolerated. */
static V mklist4(uw a, uw b, uw c, uw d) {
  V list = V_NIL;
  uw vals[4] = {d, c, b, a};
  for (int i = 0; i < 4; i++) {
    V *cell = (V *)fpr_alloc(sizeof(hdr_t) + 2 * sizeof(V));
    ((hdr_t *)cell)->tid = T_LIST;
    ((hdr_t *)cell)->var = 1;
    FPR_FLD(cell, 0) = TAG((sw)vals[i]);
    FPR_FLD(cell, 1) = list;
    list = (V)cell;
  }
  return list;
}

/* Sys.stkStats () -> [spawns, stackPushes, stackMisses, chbCarves]:
 * the pool ledger, PULL-based -- reading a counter is the only safe
 * telemetry an allocation path gets (see the growlog lesson above) */
static V g_stkStats(V u) {
  (void)u;
  return mklist4(fpr_spawns, fpr_stk_pushes, fpr_stk_misses, fpr_chb_carves);
}
FPR_FN(fpr_g_Sys_x2estkStats, g_stkStats, 1);

static V g_actLive(V u) {
  (void)u;
  uw n = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx)
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) n++;
  return TAG((sw)n);
}

static V g_actInfo(V iv) {
  sw want = UNTAG(iv);
  if (want < 0) return V_NIL;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx) {
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    if (st == ST_DEAD) continue;
    if (want-- == 0) {
      uw code = 0;
      if (a->entry && !ISINT(a->entry)) code = ((uw *)a->entry)[1];
      return mklist4(a->id, st == ST_BLOCKED ? 1 : 0, a->parent, code);
    }
  }
  return V_NIL;
}
FPR_FN(fpr_g_Sys_x2eactLive, g_actLive, 1);

/* the actors of process `pid` that may still run its code: not DEAD, or
 * DEAD but still switched in on a hart (the loader's quiescence rule:
 * a process image's slot is reusable only when this is 0) */
static uw count_pid_live(uw pid, int first_only) {
  uw n = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx) {
    if (a->pid != pid) continue;
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD ||
        __atomic_load_n(&a->running, __ATOMIC_ACQUIRE) != 0) {
      if (first_only) return 1;
      n++;
    }
  }
  return n;
}

uw fpr_pid_live(uw pid) { return count_pid_live(pid, 0); }
int fpr_pid_has_live(uw pid) { return count_pid_live(pid, 1) != 0; }

/* Sys.nextId () -> a fresh Int, never repeated in this image: the
 * correlation id a request/reply caller stamps on a request so a reply
 * can be matched to it (std/actor.fpr call) */
static uw next_request_id;
static V g_nextId(V u) {
  (void)u;
  return TAG((sw)__atomic_add_fetch(&next_request_id, 1, __ATOMIC_RELAXED));
}
FPR_FN(fpr_g_Sys_x2enextId, g_nextId, 1);

/* ---- what an actor accepts (std/typedactor register, check) ------------
 * A side table, so the acb stays as it is: a row per REGISTERED actor, its
 * text the compiler's witness for a message type (Frontend/Paths.hs). An acb
 * is permanent and never reused, so a row is never stale and never freed.
 * Rows and texts are carved from blocks of their own; actors that accept the
 * same type share one text. */
typedef struct accept_text { struct accept_text *nx; uw len; uint8_t bytes[]; } accept_text_t;
typedef struct accept_row { struct accept_row *nx; acb_t *who; accept_text_t *text; } accept_row_t;
#define ACCEPT_BUCKETS 64 /* chains: more rows only make them longer */
static accept_row_t *accept_rows[ACCEPT_BUCKETS];
static accept_text_t *accept_texts;
static char *accept_hp, *accept_end;
static fpr_lock_t accept_lock;

static accept_row_t **accept_bucket(acb_t *a) { return &accept_rows[a->id % ACCEPT_BUCKETS]; }
static accept_row_t *accept_find(acb_t *a) {
  for (accept_row_t *r = *accept_bucket(a); r; r = r->nx) if (r->who == a) return r;
  return 0;
}
static int accept_same(accept_text_t *t, str_t *s) {
  if (t->len != s->len) return 0;
  for (uw i = 0; i < s->len; i++) if (t->bytes[i] != s->bytes[i]) return 0;
  return 1;
}
/* room for a row and its text; the block may come from the memory actor (a
 * wait), so it is taken outside the lock */
static void accept_room(uw need) {
  for (;;) {
    fpr_lock(&accept_lock);
    if ((uw)(accept_end - accept_hp) >= need) return; /* locked */
    fpr_unlock(&accept_lock);
    char *p = (char *)big_block(need);
    if (!p) fpr_trap("Sys.actorAccept: no memory");
    uw got = big_block_size(p, need);
    fpr_lock(&accept_lock);
    if ((uw)(accept_end - accept_hp) >= need) { /* a racer refilled first */
      fpr_unlock(&accept_lock);
      if (fpr_mem_own) fpr_mem_give(p);
    } else {
      accept_hp = p;
      accept_end = p + got;
      fpr_unlock(&accept_lock);
    }
  }
}
static void *accept_carve(uw bytes) {
  void *p = accept_hp;
  accept_hp += (bytes + 15) & ~(uw)15;
  return p;
}
static acb_t *accept_actor(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("typed actor: not an actor handle");
  return actor_lookup(av);
}

/* Sys.actorAccept who text -> False if it was registered with another text */
static V g_actorAccept(V av, V sv) {
  acb_t *a = accept_actor(av);
#ifdef FPR_PROCESS_HANDLES
  if (a == &expired_actor) return V_FALSE;
#endif
  str_t *s = (str_t *)sv;
  accept_room(((sizeof(accept_row_t) + 15) & ~(uw)15) + ((sizeof(accept_text_t) + s->len + 15) & ~(uw)15));
  accept_row_t *r = accept_find(a);
  int same = 1;
  if (r) same = accept_same(r->text, s);
  else {
    accept_text_t *t = accept_texts;
    while (t && !accept_same(t, s)) t = t->nx;
    if (!t) {
      t = (accept_text_t *)accept_carve(sizeof(accept_text_t) + s->len);
      t->len = s->len;
      for (uw i = 0; i < s->len; i++) t->bytes[i] = s->bytes[i];
      t->nx = accept_texts;
      accept_texts = t;
    }
    r = (accept_row_t *)accept_carve(sizeof(accept_row_t));
    r->who = a;
    r->text = t;
    r->nx = *accept_bucket(a);
    *accept_bucket(a) = r;
  }
  fpr_unlock(&accept_lock);
  return BOOL(same);
}
FPR_FN(fpr_g_Sys_x2eactorAccept, g_actorAccept, 2);

/* Sys.actorAccepts who -> the text, or "" for an actor nobody registered */
static V g_actorAccepts(V av) {
  acb_t *a = accept_actor(av);
  fpr_lock(&accept_lock);
  accept_row_t *r = accept_find(a);
  accept_text_t *t = r ? r->text : 0;
  fpr_unlock(&accept_lock);
  return (V)(t ? fpr_mkstr(t->bytes, t->len) : fpr_mkstr((const uint8_t *)"", 0));
}
FPR_FN(fpr_g_Sys_x2eactorAccepts, g_actorAccepts, 1);
FPR_FN(fpr_g_Sys_x2eactInfo, g_actInfo, 1);

/* ---- the MEMORY ACTOR (fpr.h; docs/2026-08-25-MEMORY.md) -----------------------
 * One actor owns the buddy.  A request is an Int -- (bytes << 1) | 1
 * to take, ptr >> 1 to give (buddy pointers are 8-aligned, so the
 * low bit distinguishes) -- so the request path allocates nothing.
 * The answer to a take is a plain store into the requester's
 * mem_reply plus a wake: no mailbox on the reply path, so a full
 * mailbox can never lose an answer, and no receive on the requester's
 * side, so the borrows of the message it may be holding stay intact
 * (a_receive's drop_drain would release them).  Frees are one-way.
 *
 * The requester's channel key is its acb; contexts with no actor (the
 * hart loop's reaper, IRQ delivery, boot) free through one pinned key
 * per hart -- a hart loop only ever runs on its own hart, so each key
 * keeps the single-producer discipline of a dedicated channel -- and
 * take directly.  The memory actor itself, and any request that could
 * not be queued, go to the buddy directly as well; those direct calls
 * are the reason buddy_lock still exists. */
#define MEM_PENDING ((uw)-1)
#define MEM_CANCELLED ((uw)-2)
#define MEM_CAP 1024 /* its rings start here and grow (Dynamic) */
int fpr_mem_own;
uw fpr_mem_reqs, fpr_mem_waits, fpr_mem_direct, fpr_mem_frees, fpr_mem_denied, fpr_mem_inline;
static acb_t FPR_PER_HART(mem_hart_key); /* var pinned READY: never "dead" */

/* ---- THE HARTS' BLOCK CACHES (docs/2026-11-11-HART-BLOCK-CACHE.md) -------
 * A block that goes home is usually wanted again at once, by the same
 * hart, at the same size: a dead worker's stack and first slab, the next
 * worker's.  Through the buddy that is a free that coalesces and a take
 * that splits again, under the one lock -- and when the lock is held, a
 * queued request, a park and a wake.  So each hart keeps the last few
 * blocks it freed, by order, and hands them back first.
 *
 *   - Only plain blocks.  A block charged to a process's budget goes home,
 *     where the buddy un-charges it; a cached block is re-charged by its
 *     next taker exactly as a fresh one is (fpr_charge).
 *   - Only the small orders (CACHE_ORDERS, up to 512 KiB at the 64 KiB
 *     minimum) and CACHE_DEPTH of each: what one hart holds back is
 *     bounded, 3.75 MiB at most on the 64 KiB geometry.
 *   - Never at the allocator's expense.  A take the buddy cannot serve
 *     empties every hart's cache into it and tries again, so a block held
 *     here never turns a servable request into "no memory".  Each cache has
 *     a lock for that reason only; its own hart is the one user otherwise.
 *   - Cached bytes are free bytes: Sys.memInfo adds them back.
 *
 * FPR_NO_BLOCK_CACHE (a build flag) removes it; the admission tests, which
 * force requests onto the memory actor's queue, build without it. */
#if !defined(FPR_NO_BLOCK_CACHE) && !defined(FPR_ADMISSION_TEST)
#define CACHE_ORDERS 4
#define CACHE_DEPTH 4
typedef struct {
  fpr_lock_t mu;
  uint8_t n[CACHE_ORDERS], warm_n;
  void *blk[CACHE_ORDERS][CACHE_DEPTH];
  void *warm[CACHE_DEPTH]; uw warm_size[CACHE_DEPTH]; /* guarded stacks (stack_recycle) */
} blkcache_t;
static blkcache_t FPR_PER_HART(blk_cache);
uw fpr_mem_cache_hits, fpr_mem_cache_puts, fpr_mem_cache_flushes;
uw fpr_mem_cached_bytes(void) {
  uw bytes = 0;
  for (uw i = 0; i < FPR_HART_SLOTS; i++) {
    blkcache_t *c = &blk_cache[i];
    fpr_lock(&c->mu);
    for (int o = 0; o < CACHE_ORDERS; o++) bytes += c->n[o] * buddy_order_bytes(o);
    for (int j = 0; j < c->warm_n; j++) bytes += c->warm_size[j] + STACK_NOTE + FPR_BUDDY_HEADER;
    fpr_unlock(&c->mu);
  }
  return bytes;
}
static void *cache_take(fpr_hart_t *h, uw bytes) {
  int o = buddy_order_for(bytes);
  if (!h || o >= CACHE_ORDERS) return 0;
  blkcache_t *c = &blk_cache[h->id];
  if (!__atomic_load_n(&c->n[o], __ATOMIC_RELAXED)) return 0; /* its own hart is the only one that fills it */
  void *p = 0;
  fpr_lock(&c->mu);
  int count = c->n[o];
  if (count) {
    p = c->blk[o][count - 1];
    __atomic_store_n(&c->n[o], count - 1, __ATOMIC_RELAXED);
  }
  fpr_unlock(&c->mu);
  if (p) {
    __atomic_add_fetch(&fpr_mem_cache_hits, 1, __ATOMIC_RELAXED);
  }
  return p;
}
static int cache_put(fpr_hart_t *h, void *p) {
  if (!h || buddy_tag_of(p)) return 0;
  int o = buddy_block_order(p);
  if (o >= CACHE_ORDERS) return 0;
  blkcache_t *c = &blk_cache[h->id];
  if (__atomic_load_n(&c->n[o], __ATOMIC_RELAXED) >= CACHE_DEPTH) return 0;
  int kept = 0;
  fpr_lock(&c->mu);
  int count = c->n[o];
  if (count < CACHE_DEPTH) {
    c->blk[o][count] = p;
    __atomic_store_n(&c->n[o], count + 1, __ATOMIC_RELAXED);
    kept = 1;
  }
  fpr_unlock(&c->mu);
  if (kept) {
    __atomic_add_fetch(&fpr_mem_cache_puts, 1, __ATOMIC_RELAXED);
  }
  return kept;
}
static void *warm_take(uw *size) {
  fpr_hart_t *h = fpr_hart();
  if (!h) return 0;
  blkcache_t *c = &blk_cache[h->id];
  if (!__atomic_load_n(&c->warm_n, __ATOMIC_RELAXED)) return 0;
  void *p = 0;
  fpr_lock(&c->mu);
  int count = c->warm_n;
  if (count) {
    p = c->warm[count - 1];
    *size = c->warm_size[count - 1];
    __atomic_store_n(&c->warm_n, count - 1, __ATOMIC_RELAXED);
  }
  fpr_unlock(&c->mu);
  if (p) {
    __atomic_add_fetch(&fpr_mem_cache_hits, 1, __ATOMIC_RELAXED);
  }
  return p;
}
static int warm_put(void *p, uw size) {
  fpr_hart_t *h = fpr_hart();
  if (!h) return 0;
  blkcache_t *c = &blk_cache[h->id];
  if (__atomic_load_n(&c->warm_n, __ATOMIC_RELAXED) >= CACHE_DEPTH) return 0;
  int kept = 0;
  fpr_lock(&c->mu);
  int count = c->warm_n;
  if (count < CACHE_DEPTH) {
    c->warm[count] = p;
    c->warm_size[count] = size;
    __atomic_store_n(&c->warm_n, count + 1, __ATOMIC_RELAXED);
    kept = 1;
  }
  fpr_unlock(&c->mu);
  if (kept) {
    __atomic_add_fetch(&fpr_mem_cache_puts, 1, __ATOMIC_RELAXED);
  }
  return kept;
}
/* every hart's cache back to the buddy: 1 when anything went */
static int cache_flush(void) {
  int any = 0;
  for (uw i = 0; i < FPR_HART_SLOTS; i++) {
    blkcache_t *c = &blk_cache[i];
    void *out[CACHE_ORDERS * CACHE_DEPTH + CACHE_DEPTH];
    uw warm_sizes[CACHE_DEPTH];
    int n = 0;
    fpr_lock(&c->mu);
    for (int slot = c->warm_n; slot-- > 0;) {
      warm_sizes[n] = c->warm_size[slot];
      out[n++] = c->warm[slot];
    }
    if (n) __atomic_store_n(&c->warm_n, 0, __ATOMIC_RELAXED);
    int warm = n;
    for (int o = 0; o < CACHE_ORDERS; o++) {
      int count = c->n[o];
      if (!count) continue;
      while (count) out[n++] = c->blk[o][--count];
      __atomic_store_n(&c->n[o], 0, __ATOMIC_RELAXED);
    }
    fpr_unlock(&c->mu);
    for (int k = 0; k < warm; k++) hal_stack_unguard(out[k], warm_sizes[k]);
    buddy_free_cached(out, (uw)n);
    if (n) any = 1;
  }
  if (any) __atomic_add_fetch(&fpr_mem_cache_flushes, 1, __ATOMIC_RELAXED);
  return any;
}
#else
uw fpr_mem_cached_bytes(void) { return 0; }
static void *warm_take(uw *size) { (void)size; return 0; }
static int warm_put(void *p, uw size) { (void)p; (void)size; return 0; }
static void *cache_take(fpr_hart_t *h, uw bytes) { (void)h; (void)bytes; return 0; }
static int cache_put(fpr_hart_t *h, void *p) { (void)h; (void)p; return 0; }
static int cache_flush(void) { return 0; }
#endif

void *fpr_mem_take_direct(uw bytes) {
  __atomic_add_fetch(&fpr_mem_direct, 1, __ATOMIC_RELAXED);
  void *p = buddy_alloc(bytes);
  if (!p && cache_flush()) p = buddy_alloc(bytes); /* the harts were holding what it needed */
  return p;
}
/* The reply slot transfers ownership by CAS. A killed waiter leaves a
 * cancellation sentinel: a later grant goes home rather than becoming an
 * orphan. If the reply already arrived, the reaper returns it itself. */
static void mem_cancel(acb_t *a) {
  uw reply = __atomic_exchange_n(&a->mem_reply, MEM_CANCELLED, __ATOMIC_ACQ_REL);
  if (reply && reply != MEM_PENDING && reply != MEM_CANCELLED) buddy_free((void *)reply);
}
static int p_mem(acb_t *a, uw unused) {
  (void)unused;
  return __atomic_load_n(&a->mem_reply, __ATOMIC_ACQUIRE) != MEM_PENDING;
}
/* queue an Int request on the memory actor as `key`: 1 queued */
static int mem_post(uw key, V m) {
  chan_t *c = chan_for(mem_act, key, 1);
  if (ring_push(mem_act, c, key, m, 0) != 1) return 0;
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
  wake(mem_act);
  return 1;
}
void *fpr_mem_take(uw bytes) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  { void *p = cache_take(h, bytes); if (p) return p; } /* this hart freed one of this size */
  if (!mem_act || !a || a == mem_act) return fpr_mem_take_direct(bytes);
#ifdef FPR_ADMISSION_TEST
  extern int fpr_admission_test_queue(void);
  if (!fpr_admission_test_queue())
#endif
  { /* uncontended: served on the spot (buddy.c's essay); a miss with
     * the lock free is a real shortage, still queued behind the frees
     * ahead of it in case one of them makes room */
    int busy;
    void *p = buddy_alloc_try(bytes, &busy);
    if (!p && !busy && cache_flush()) p = buddy_alloc_try(bytes, &busy); /* a shortage the caches caused */
    if (p) { __atomic_add_fetch(&fpr_mem_inline, 1, __ATOMIC_RELAXED); return p; }
  }
  __atomic_store_n(&a->mem_reply, MEM_PENDING, __ATOMIC_RELEASE);
  if (!mem_post(actor_value(a), TAG((sw)((bytes << 1) | 1)))) {
    __atomic_store_n(&a->mem_reply, 0, __ATOMIC_RELEASE);
    return fpr_mem_take_direct(bytes);
  }
  __atomic_add_fetch(&fpr_mem_reqs, 1, __ATOMIC_RELAXED);
  while (!p_mem(a, 0)) {
    __atomic_add_fetch(&fpr_mem_waits, 1, __ATOMIC_RELAXED);
    block_unless(a, p_mem, 0, WAIT_ANY);
  }
  return (void *)__atomic_exchange_n(&a->mem_reply, 0, __ATOMIC_ACQ_REL);
}
void fpr_mem_give(void *p) {
  if (!p) return;
  __atomic_add_fetch(&fpr_mem_frees, 1, __ATOMIC_RELAXED);
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (cache_put(h, p)) return; /* kept for this hart's next take of the size */
  if (!mem_act || a == mem_act) { buddy_free(p); return; }
  if (buddy_free_try(p)) return; /* uncontended: done on the spot */
  uw key = a ? actor_value(a) : (uw)&mem_hart_key[h ? h->id : 0];
  if (!mem_post(key, TAG((sw)((uw)p >> 1)))) buddy_free(p); /* could not queue */
}
/* the body: the next request from any channel, with its sender */
static V mem_next(acb_t *a, uw *from) {
  for (;;) {
    chan_t *c = next_ready_channel(a);
    if (c) {
      if (c->sender == SHARED_KEY) {
        ringv_t *rv = __atomic_load_n(&c->rv, __ATOMIC_ACQUIRE);
        *from = TAGAT(rv, c->rh);
      } else
        *from = c->sender;
      return take_at(a, c, c->rh);
    }
    block_unless(a, p_any, 0, WAIT_ANY);
  }
}
static V mem_body(V me) {
  acb_t *a = (acb_t *)me;
  for (;;) {
    uw from;
    V m = mem_next(a, &from);
    if (ISINT(m) == 0) continue; /* not a request: ignored */
    uw x = (uw)UNTAG(m);
    if (x & 1) {
      acb_t *r = actor_lookup(from);
      /* Cancellation can reach the slot before the queued request is serviced.
       * The reply CAS below still handles cancellation during allocation. */
      if (__atomic_load_n(&r->mem_reply, __ATOMIC_ACQUIRE) != MEM_PENDING) continue;
      void *p = buddy_alloc(x >> 1);
      if (!p && cache_flush()) p = buddy_alloc(x >> 1);
      if (!p) fpr_mem_denied++;
#ifdef FPR_ADMISSION_TEST
      (void)fpr_admission_test_fail(7); /* cancellation after allocation, before reply */
#endif
      uw expected = MEM_PENDING;
      if (__atomic_compare_exchange_n(&r->mem_reply, &expected, (uw)p, 0,
                                      __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
#ifdef FPR_ADMISSION_TEST
        (void)fpr_admission_test_fail(8); /* reply arrived, waiter not yet woken */
#endif
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        wake(r);
      } else if (p) buddy_free(p); /* cancelled before the reply */
    } else
      buddy_free((void *)(x << 1));
  }
  return V_UNIT; /* not reached: the owner never exits */
}
FPR_FN(mem_entry, mem_body, 1);
void fpr_mem_spawn(void) {
  if (!fpr_mem_own || fpr_plane_memory || mem_act) return;
  for (uw i = 0; i < FPR_HART_SLOTS; i++) {
    mem_hart_key[i].tid = T_ACTOR;
    mem_hart_key[i].var = ST_READY;
  }
  /* pinned to hart 0 (the boot hart is always live), pid 0, Dynamic
   * rings: its mailbox is the whole runtime's allocation queue */
  mem_act = (acb_t *)spawn_on_pid_cap(0, (V)&mem_entry, 1, 0, MEM_CAP, 1);
  fpr_hart()->bl_ordered_ready = 0;
  mem_act->prio = 1; /* ahead of the backlog: nobody's allocation waits
                      * on a reservoir draw (read at selection time; the
                      * spawn above only queued it on this hart) */
}

/* ---- the exported plane (fpr.h: fpr_plane_actors_t, fpr_plane_memory_t) --- */
static V sched_spawn(V f) { return spawn_on(fpr_hart()->id, f, 0); }
static V sched_spawn_at(V hv, V f) {
  if (ISINT(hv) == 0) fpr_trap("spawnOn: hart must be an Int");
  return spawn_on((uw)UNTAG(hv), f, 1);
}
/* a process's spawnCap / spawnCapOn: the same rounding and the same pin
 * rule as the plane's own, the pid inherited from the spawner */
static V sched_spawn_cap(V hv, uw pinned, V modev, V nv, V f) {
  if (!ISINT(modev)) fpr_trap("spawnCap: mode must be an Int");
  if (pinned && !ISINT(hv)) fpr_trap("spawnCapOn: hart must be an Int");
  uw hart = pinned ? (uw)UNTAG(hv) : fpr_hart()->id;
  return spawn_on_pid_cap(hart, f, pinned ? 1 : 0, (uw)-1, cap_of(nv), UNTAG(modev) != 0);
}
static V sched_spawn_pid(V f, uw pid) {
  return spawn_on_pid(fpr_hart()->id, f, 0, pid);
}
static V sched_receive(V me) { return a_receive(me); }
static V sched_receive_from(V me, V from) { return a_receive_from(me, from); }
static V sched_receive_res(V me) { return a_receive_res(me); }
static V sched_receive_now(V me) { return a_receive_now(me); }
static V sched_receive_from_res(V me, V from) { return a_receive_from_res(me, from); }
V fpr_receive_res_c(V me) { return a_receive_res(me); } /* process.c's syscall wait */
V fpr_receive_from_res_c(V me, V from) { return a_receive_from_res(me, from); }
V fpr_receive_from_now_c(V me, V from) { return a_receive_from_now(me, from); }
static uw sched_arc_live(void) { return fpr_arc_live_count(); }
/* The shared plane invokes the kernel directly for process pool growth.
 * Charge here, before handing the slab to the process. Failure must run
 * on the kernel side, which owns the process ledger and its cleanup. */
static fpr_slab_t *plane_slab_new(uw want) {
  fpr_slab_t *sl = fpr_slab_new(want);
#ifdef FPR_PROCESS_HANDLES
  if (sl && !fpr_charge(sl)) fpr_exhausted("growing a process heap");
  if (!sl && fpr_actor_confined()) fpr_exhausted("no free process slab");
#endif
  return sl;
}
void fpr_plane_export(fpr_plane_actors_t *actors, fpr_plane_memory_t *memory) {
  actors->abi = FPR_PLANE_ACTORS_ABI;
#ifdef FPR_PROCESS_HANDLES
  actors->lookup_actor = actor_lookup;
  actors->numbered = FPR_NHARTS == 1;
#endif
  actors->send_as = fpr_send_as;
  actors->receive = sched_receive;
  actors->receive_now = sched_receive_now;
  actors->receive_from = sched_receive_from;
  actors->receive_from_res = sched_receive_from_res;
  actors->receive_res = sched_receive_res;
  actors->spawn = sched_spawn;
  actors->spawn_at = sched_spawn_at;
  actors->spawn_cap = sched_spawn_cap;
  actors->spawn_pid = sched_spawn_pid;
  actors->spawn_heap = a_spawn_heap;
  actors->fuel = fpr_fuel_exhausted;
  actors->sleep_us = fpr_actor_sleep_us;
  actors->cleanup_set = fpr_actor_cleanup_set;
  actors->cleanup_clear = fpr_actor_cleanup_clear;
  actors->fail = fpr_actor_fail;
  actors->receive_from_now = a_receive_from_now;
  actors->receive_until = a_receive_until;
  actors->receive_from_until = a_receive_from_until;
  actors->spawn_inbox = a_spawn_inbox;
  actors->send_linear = a_send_linear;
  actors->send_concat = a_send_concat;
  actors->send_int_pair = a_send_int_pair;
  actors->send_arc = a_send_arc;
  memory->abi = FPR_PLANE_MEMORY_ABI;
#ifdef FPR_COMPACT_CELLS
  memory->layout_register = fpr_layout_register;
  memory->layout_fields = fpr_layout_fields;
#endif
  memory->arc_incref = fpr_arc_incref;
  memory->arc_decref = fpr_arc_decref;
  memory->arc_live = sched_arc_live;
  memory->slab_new = plane_slab_new;
  memory->slab_release = fpr_slab_release;
  memory->pool_reset = fpr_pool_reset_c;
  memory->stack_grow = stack_grow_at;
  memory->stack_reserve = stack_reserve_at;
  memory->heap_lo = fpr_heap_lo;
  memory->heap_hi = fpr_heap_hi;
  fpr_memory_scopes_export(memory);
}

/* ---- confined processes ---------------------------------------------------------
 * (docs/2026-10-17-CONFINED-PROCESSES.md)  QOS's Run starts a program a user
 * has just typed as a process of its own (Sys.spawnApp) and CONFINES it
 * before it runs a line (Sys.confine pid budget):
 *
 *   - every heap slab, stack and message slab its actors take is charged to
 *     the process -- the block's buddy tag names its record (buddy.c) -- and
 *     handed back when the block goes home, by whoever frees it;
 *   - a take past the budget is refused, and the process ENDS WHOLE: every
 *     actor of it dies with one reason ("memory: ..."), which its launcher
 *     reads off the root, and the machine runs on.  On a host the arena is
 *     address space, not memory: without a budget a runaway program does not
 *     meet the buddy's end, it meets the host's OOM killer;
 *   - it may not start processes, install or bind the machine's singletons,
 *     or (the platform's word, fpr_actor_confined) use its devices: using one
 *     ends it whole, the capability named.
 *
 * Sys.killPid pid why ends any process whole, confined or not: every actor,
 * with that reason, and nothing spawned into it after (spawn_gate).  A stack
 * or heap exhaustion of any actor but the program (actor 0) now fails that
 * actor -- and a confined process whole -- instead of the machine.
 *
 * Records are immortal, like acbs: a block freed at any later time may name
 * one.  A record is reused once its process has no actor left (PID_DONE) and
 * every block charged to it is home. */
#define PID_CONFINED 1u
#define PID_ENDING 2u
#define PID_DONE 4u
typedef struct pidpol {
  struct pidpol *next;     /* every record, under pols_lock */
  uw pid;
  uw budget;               /* bytes; 0 = charges nothing (a record only to end it) */
  uw charged;              /* bytes of blocks charged and not yet home (atomic) */
  uw flags;                /* PID_* (atomic) */
  char why[FPR_WHY_BYTES]; /* why it ended (PID_ENDING); the first reason stands */
} pidpol_t;
static pidpol_t *g_pols;
static pidpol_t *pol_cursor; /* next candidate, protected by pols_lock */
static fpr_lock_t pols_lock;

static void why_copy(char *dst, const char *src) {
  uw n = 0;
  while (src[n] && n < FPR_WHY_BYTES - 1) { dst[n] = src[n]; n++; }
  dst[n] = 0;
}
static void put_str(char **p, char *end, const char *s) { while (*s && *p < end) *(*p)++ = *s++; }
static void put_dec(char **p, char *end, uw v) {
  char d[24];
  int n = 0;
  do { d[n++] = (char)('0' + v % 10); v /= 10; } while (v);
  while (n && *p < end) *(*p)++ = d[--n];
}

/* a record for a new confinement, or an ending: a spent one, else a block's
 * worth more, carved */
static pidpol_t *pol_new(uw pid) {
  for (;;) {
    fpr_lock(&pols_lock);
    pidpol_t *start = pol_cursor ? pol_cursor : g_pols;
    pidpol_t *p = start;
    while (p) {
      if ((__atomic_load_n(&p->flags, __ATOMIC_ACQUIRE) & PID_DONE) && __atomic_load_n(&p->charged, __ATOMIC_ACQUIRE) == 0) {
        p->pid = pid;
        p->budget = 0;
        p->why[0] = 0;
        __atomic_store_n(&p->flags, 0, __ATOMIC_RELEASE);
        pol_cursor = p->next;
        fpr_unlock(&pols_lock);
        return p;
      }
      p = p->next ? p->next : g_pols;
      if (p == start) break;
    }
    fpr_unlock(&pols_lock);
    uw want = 64 * sizeof(pidpol_t);
    char *blk = (char *)big_block_d(want, 1);
    if (!blk) return 0;
    uw got = big_block_size(blk, want);
    pidpol_t *head = 0;
    for (uw o = 0; o + sizeof(pidpol_t) <= got; o += sizeof(pidpol_t)) {
      pidpol_t *p = (pidpol_t *)(blk + o);
      p->pid = 0; p->budget = 0; p->charged = 0; p->why[0] = 0;
      p->flags = PID_DONE;
      p->next = head;
      head = p;
    }
    if (!head) continue;
    head->pid = pid;
    head->flags = 0;
    fpr_lock(&pols_lock);
    ((pidpol_t *)blk)->next = g_pols;
    g_pols = head;
    pol_cursor = head->next;
    fpr_unlock(&pols_lock);
    return head;
  }
}

/* a charged block went home (buddy.c, any context, any lock: atomics only) */
static void pol_uncharge(uw tag, uw bytes) {
  pidpol_t *p = (pidpol_t *)tag;
  uw c = __atomic_load_n(&p->charged, __ATOMIC_RELAXED);
  while (!__atomic_compare_exchange_n(&p->charged, &c, c >= bytes ? c - bytes : 0, 0,
                                      __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {}
}

/* would fpr_charge tag a block the running actor takes now? */
static int policy_fits_tag(pidpol_t *p) {
#ifdef FPR_PROCESS_HANDLES
  (void)p;
  return 1;
#else
  return !((uw)p >> (8 * (sizeof(uw) - 1)));
#endif
}
static int spawner_charged(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  pidpol_t *p = a ? a->pol : 0;
  return p && p->budget && policy_fits_tag(p);
}
void *fpr_charge_sized(void *blk, uw usable) {
  if (!blk || !fpr_mem_own) return blk; /* only this image's own buddy blocks carry tags */
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  pidpol_t *p = a ? a->pol : 0;
  if (!p || !p->budget || !policy_fits_tag(p)) return blk;
  if (!fpr_buddy_uncharge) fpr_buddy_uncharge = pol_uncharge;
  uw bytes = (usable ? usable : buddy_block_usable_size(blk)) + FPR_BUDDY_HEADER; /* the whole block, as it goes home */
  uw charged = __atomic_load_n(&p->charged, __ATOMIC_RELAXED);
  for (;;) {
    if (charged > p->budget || bytes > p->budget - charged) {
      a->budget_refused = 1;
      fpr_mem_give(blk); /* home untagged: it was never this process's */
      return 0;
    }
    if (__atomic_compare_exchange_n(&p->charged, &charged, charged + bytes, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) break;
  }
  buddy_tag(blk, (uw)p);
  return blk;
}

void *fpr_charge(void *blk) { return fpr_charge_sized(blk, 0); }

static int system_actor(acb_t *a) {
  return a == &main_acb || a == mem_act || a == __atomic_load_n(&irq_router, __ATOMIC_ACQUIRE) || a == tmr_act;
}
/* every live actor of `pid` but `self`, ended with `why` (a reason of its
 * own stands): how many */
static uw sweep(uw pid, const char *why, acb_t *self) {
  uw n = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx) {
    if (a->pid != pid || a == self || system_actor(a)) continue;
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) continue;
    if (!a->why[0]) why_set(a, why);
    (void)a_kill((V)a);
    n++;
  }
  return n;
}
static void pol_mark_ending(pidpol_t *p, const char *why) {
  fpr_lock(&pols_lock);
  if (!(__atomic_load_n(&p->flags, __ATOMIC_ACQUIRE) & PID_ENDING)) {
    why_copy(p->why, why);
    __atomic_or_fetch(&p->flags, PID_ENDING, __ATOMIC_ACQ_REL);
  }
  fpr_unlock(&pols_lock);
}
/* the current actor's process ends whole, and so does the current actor */
static void pol_end(pidpol_t *p, const char *why) __attribute__((noreturn));
static void pol_end(pidpol_t *p, const char *why) {
  pol_mark_ending(p, why);
  fpr_hart_t *h = fpr_hart();
  (void)sweep(p->pid, p->why, h ? h->current : 0);
  fpr_actor_fail(p->why);
}

void fpr_exhausted(const char *what) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  pidpol_t *p = a ? a->pol : 0;
  if (p && (__atomic_load_n(&p->flags, __ATOMIC_ACQUIRE) & PID_CONFINED)) {
    char why[FPR_WHY_BYTES];
    char *w = why, *end = why + sizeof why - 1;
    if (a->budget_refused) {
      a->budget_refused = 0;
      put_str(&w, end, "memory: this program's budget of ");
      if (p->budget < (1u << 20)) {
        put_dec(&w, end, p->budget);
        put_str(&w, end, " bytes is used up (");
      } else {
        put_dec(&w, end, p->budget >> 20);
        put_str(&w, end, " MiB is used up (");
      }
      put_str(&w, end, what);
      put_str(&w, end, ")");
    } else
      put_str(&w, end, what);
    *w = 0;
    pol_end(p, why);
  }
  if (!a || a->id == 0) fpr_cpanic(what); /* the program itself: as it always was */
  fpr_actor_fail(what);
}

int fpr_budget_refused(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  return a && a->budget_refused;
}
int fpr_actor_confined(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  return a && a->pol && (__atomic_load_n(&a->pol->flags, __ATOMIC_ACQUIRE) & PID_CONFINED);
}
void fpr_confined_refuse(const char *what) {
  if (!fpr_actor_confined()) return;
  char why[FPR_WHY_BYTES];
  char *w = why, *end = why + sizeof why - 1;
  put_str(&w, end, what);
  put_str(&w, end, " is not granted to a confined program");
  *w = 0;
  pol_end(fpr_hart()->current->pol, why);
}

/* an actor of a confined or ending process spawns nothing once it is ending,
 * and nothing its budget cannot hold -- checked BEFORE anything is taken: a
 * refusal half-way through a spawn would strand what it had */
static void spawn_gate(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *cur = h ? h->current : 0;
  pidpol_t *p = cur ? cur->pol : 0;
  if (!p) return;
  if (__atomic_load_n(&p->flags, __ATOMIC_ACQUIRE) & PID_ENDING) fpr_actor_fail(p->why);
  if (p->budget && __atomic_load_n(&p->charged, __ATOMIC_ACQUIRE) + 2 * (uw)STACK_SZ > p->budget) {
    cur->budget_refused = 1;
    fpr_exhausted("spawning an actor");
  }
}

/* a process with no actor left: its record may serve another, once every
 * block charged to it is home (reap, after the platform's own quiet hook) */
static void pol_quiet(acb_t *a) {
  pidpol_t *p = a->pol;
  if (p->pid != a->pid || fpr_pid_has_live(a->pid)) return;
  __atomic_or_fetch(&p->flags, PID_DONE, __ATOMIC_ACQ_REL);
}

/* the record of a live process, made (and given to its live actors) if it has none */
static pidpol_t *pol_of_pid(uw pid) {
  int found_live = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx) {
    if (a->pid != pid || __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) continue;
    if (a->pol) return a->pol;
    found_live = 1;
  }
  if (!found_live) return 0;
  pidpol_t *p = pol_new(pid);
  if (!p) return 0;
  uw n = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx)
    if (a->pid == pid && !a->pol && __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) { a->pol = p; n++; }
  if (!n) { __atomic_store_n(&p->flags, PID_DONE, __ATOMIC_RELEASE); return 0; } /* nothing left to end */
  return p;
}

static const char *str_arg(V v, char *buf, uw cap) {
  str_t *s = (str_t *)v;
  uw n = s->len < cap - 1 ? s->len : cap - 1;
  __builtin_memcpy(buf, s->bytes, n);
  buf[n] = 0;
  return buf;
}

/* Sys.killPid pid why -> Int: end process `pid` whole -- every actor of it,
 * each with `why` (a reason of its own stands), and nothing spawned into it
 * after; how many it ended.  pid 0 is the system: a trap.  Sweeps until one
 * finds nothing left, yielding between so an actor killed while it ran
 * reaches its safepoint; an actor of the caller's own process goes last
 * (the caller itself, after everything else). */
static V a_kill_pid(V pidv, V whyv) {
  if (!ISINT(pidv)) fpr_trap("Sys.killPid: pid must be an Int");
  if (ISINT(whyv) || TID(whyv) != T_STR) fpr_trap("Sys.killPid: the reason must be a String");
  fpr_confined_refuse("Sys.killPid (ending a program)");
  sw pid = UNTAG(pidv);
  if (pid <= 0) fpr_trap("Sys.killPid: pid 0 is the system, not a program");
  char why[FPR_WHY_BYTES];
  str_arg(whyv, why, sizeof why);
  if (!why[0]) why_copy(why, "killed");
  fpr_hart_t *h = fpr_hart();
  acb_t *self = h ? h->current : 0;
  pidpol_t *p = pol_of_pid((uw)pid);
  if (p) pol_mark_ending(p, why);
  const char *reason = p ? p->why : why;
  uw total = 0;
  for (;;) {
    uw n = sweep((uw)pid, reason, self);
    total += n;
    if (!n) break;
    if (self) { enq(h, self); to_sched(); h = fpr_hart(); } /* the killed reach their safepoints */
  }
  if (self && self->pid == (uw)pid) fpr_actor_fail(reason);
  return TAG((sw)total);
}
FPR_FN(fpr_g_Sys_x2ekillPid, a_kill_pid, 2);

/* Sys.confine pid budget -> Ok "" | Err why: confine a process the caller
 * started, before it runs (see above): its blocks charged to `budget` bytes,
 * its devices and the machine's singletons refused.  Its live actors take
 * the record; what they spawn inherits it. */
static V a_confine(V pidv, V budgetv) {
  if (!ISINT(pidv) || !ISINT(budgetv)) fpr_trap("Sys.confine: pid and budget must be Ints");
  fpr_confined_refuse("Sys.confine (confining a program)");
  sw pid = UNTAG(pidv), budget = UNTAG(budgetv);
  if (pid <= 0) return fpr_mkresult(1, "pid 0 is the system, not a program");
  if (budget <= 0) return fpr_mkresult(1, "a budget is a number of bytes above 0");
  if (!fpr_mem_own) return fpr_mkresult(1, "this image does not own its memory: it cannot charge a budget");
  pidpol_t *p = pol_new((uw)pid);
  if (!p) return fpr_mkresult(1, "no memory for a confinement record");
  p->budget = (uw)budget;
  __atomic_store_n(&p->flags, PID_CONFINED, __ATOMIC_RELEASE);
  uw n = 0, taken = 0;
  for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx) {
    if (a->pid != (uw)pid || __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) continue;
    if (a->pol) { taken++; continue; }
    a->pol = p;
    n++;
  }
  if (taken || !n) {
    if (n) {
      for (acb_t *a = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE); a; a = a->all_nx)
        if (a->pol == p) a->pol = 0;
    }
    __atomic_store_n(&p->flags, PID_DONE, __ATOMIC_RELEASE);
    return fpr_mkresult(1, taken ? "that process is already confined or ending" : "no such process");
  }
  if (!fpr_buddy_uncharge) fpr_buddy_uncharge = pol_uncharge;
  return fpr_mkresult(0, "");
}
FPR_FN(fpr_g_Sys_x2econfine, a_confine, 2);

#ifdef FPR_POSIX_EMBED
/* All harts and native wake sources have stopped. Drop references to the
 * retired heap, including blocks held in caches outside the buddy. */
void fpr_embed_reset_actors(void) {
  g_all = mem_act = irq_router = tmr_act = 0;
  __builtin_memset(&main_acb, 0, sizeof main_acb);
  __builtin_memset(&ended_acb, 0, sizeof ended_acb);
  __builtin_memset(&syscall_mb, 0, sizeof syscall_mb);
  __builtin_memset(&syscall_chb, 0, sizeof syscall_chb);
  __builtin_memset(main_bkts, 0, sizeof main_bkts);
  __builtin_memset(mem_hart_key, 0, sizeof mem_hart_key);
  __builtin_memset(io_slot, 0, sizeof io_slot);
  __builtin_memset(xr, 0, sizeof xr);
  __builtin_memset(xov, 0, sizeof xov);
  __builtin_memset(hart_loops_at_quiet, 0, sizeof hart_loops_at_quiet);
  __builtin_memset(sched_stats_by_hart, 0, sizeof sched_stats_by_hart);
  __builtin_memset(spin_windows, 0, sizeof spin_windows);
  __builtin_memset(&stack_fl, 0, sizeof stack_fl);
  __builtin_memset(&chb_fl, 0, sizeof chb_fl);
  __builtin_memset(&acb_unpublished, 0, sizeof acb_unpublished);
  __builtin_memset(&inbox_charges_fl, 0, sizeof inbox_charges_fl);
  __builtin_memset(&acb_lock, 0, sizeof acb_lock);
  __builtin_memset(accept_rows, 0, sizeof accept_rows);
  __builtin_memset(&accept_lock, 0, sizeof accept_lock);
  accept_texts = 0;
  accept_hp = accept_end = 0;
  __builtin_memset(&chb_lock, 0, sizeof chb_lock);
  __builtin_memset(&pols_lock, 0, sizeof pols_lock);
#if !defined(FPR_NO_BLOCK_CACHE) && !defined(FPR_ADMISSION_TEST)
  __builtin_memset(blk_cache, 0, sizeof blk_cache);
  fpr_mem_cache_hits = fpr_mem_cache_puts = fpr_mem_cache_flushes = 0;
#endif
  acb_hp = acb_end = 0;
  chb_limbo = chb_limbo_tail = 0;
  g_pols = pol_cursor = 0;
  fpr_plane_actors = 0;
  fpr_plane_memory = 0;
  fpr_buddy_uncharge = 0;
  fpr_is_process = fpr_process_done = 0;
  fpr_process_result = 0;
  fpr_mem_own = 0;
  next_id = next_pid = next_request_id = 0;
  fpr_stack_max = (uw)1 << 30;
  irq_bound = tmr_bound = 0;
  irq_src_key = tmr_src_key = tmr_deadline = 0;
  g_blocked = g_sleepers = g_irq_waiting = g_io_waiting = 0;
  g_tau = FPR_TAU;
  g_adm = code_generation = xov_pushes = 0;
  fpr_irq_hart = fpr_irq_unrouted = 0;
  fpr_stk_pushes = fpr_stk_misses = fpr_spawns = fpr_chb_carves = 0;
  fpr_ring_grows = fpr_send_full = 0;
  fpr_mem_reqs = fpr_mem_waits = fpr_mem_direct = 0;
  fpr_mem_frees = fpr_mem_denied = fpr_mem_inline = 0;
}
#endif

#ifdef FPR_PROCESS_HANDLES
/* The owner explicitly closes a process after its last image and grants
 * have gone. Only a one-hart kernel recycles; others keep every record. No waits or allocator calls during the ledger walk. Keep
 * failure reasons, watcher links and system registrations intact. */
uw fpr_retire_process(uw pid) {
  if (FPR_NHARTS != 1 || !pid || fpr_plane_actors || fpr_current_pid() || fpr_pid_has_live(pid))
    return 0;
  uw retired = 0;
  /* A parked sender can hold the direct target pointer across a memory
   * allocation. Defer recycling until it is safe to forget that pointer. */
  for (acb_t *s = g_all; s; s = s->all_nx) {
    if ((s->var != ST_DEAD && s->mem_reply) ||
        (s->send_to && s->send_to->pid == pid)) return 0;
#if FPR_SENDER_CREDITS
    if (s->credit_to && s->credit_to->pid == pid) return 0;
#endif
  }
  acb_t **link = &g_all;
  while (*link) {
    acb_t *a = *link;
    if (a->pid != pid || !ISIMM(actor_value(a)) || a->var != ST_DEAD ||
        !a->reaping || a->ch || a->stack || a->running || a->in_rq ||
        a->in_bl || a->slp_on || a->watchers || a->watch || a->why[0] ||
        a == par_owner || a == par_workers[0] || a->irq_target || a == tmr_act || a == irq_router || accept_find(a)) {
      link = &a->all_nx;
      continue;
    }
    *link = a->all_nx;
    __builtin_memset(a, 0, sizeof *a);
    fpr_fl_put(&acb_unpublished, a, sizeof *a);
    retired++;
  }
  return retired;
}
#endif
