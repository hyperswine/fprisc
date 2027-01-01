/* ---- FPRISC-facing API ------------------------------------------------ */

static V spawn_on(uw hart, V f, uw pin) {
  return spawn_on_pid(hart, f, pin, (uw)-1);
}
/* pid (uw)-1 = inherit from the spawner (the transparent default);
 * the loader passes a fresh pid for a process's root actor */
static V spawn_on_pid_cap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn);
static V spawn_on_pid(uw hart, V f, uw pin, uw pid) {
  return spawn_on_pid_cap(hart, f, pin, pid, RING_CAP, 0);
}
typedef struct {
  acb_t *acb;
  char *stack;
  uw stack_size;
  void **buckets;
  chan_t *channels;
  uw *inbox_charges;
  fpr_slab_t *entry_hold;
  fpr_slab_t *grant;
  uw inbox_max_messages, inbox_max_bytes;
} admission_t;
static V spawn_on_pid_cap_heap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn,
                              fpr_slab_t *grant, uw heap_bytes, admission_t *admitted, int image_root);
static V spawn_on_pid_cap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn) {
  return spawn_on_pid_cap_heap(hart, f, pin, pid, cap, dyn, 0, 0, 0, 0);
}
static V spawn_on_pid_cap_heap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn,
                              fpr_slab_t *grant, uw heap_bytes, admission_t *admitted, int image_root) {
  fpr_spawns++;
  if (hart >= fpr_live_harts) fpr_trap("spawnOn: no such hart (Sys.harts is the live count)");
  if (ISINT(f) || TID(f) != T_PAP) fpr_trap("spawn: argument must be a function");
  if (!pin) hart = FPR_SCHED_HOME(hart);
  if (!admitted && pid == (uw)-1) spawn_gate();
  acb_t *a = admitted ? admitted->acb : (acb_t *)acb_block();
  uw stk_sz = admitted ? admitted->stack_size : 0;
  char *stk = admitted ? admitted->stack : (char *)stack_block(&stk_sz);
  if (!a || !stk) fpr_exhausted("spawn: no memory for the actor's stack");
  fpr_pool_init(&a->pool, admitted ? admitted->buckets : fpr_bkt_take()); /* zeroed; teardown returns it */
  if (grant) {
    grant->next = 0; grant->owner = &a->pool;
    grant->escaped = grant->holds = 0;
    grant->hp = fpr_slab_start(grant);
    grant->end = grant->hp + heap_bytes;
    a->pool.cur = grant;
    a->pool.fixed_heap = heap_bytes;
  }
  __builtin_memset(&a->inbox_lock, 0, sizeof a->inbox_lock);
  a->inbox_max_messages = admitted ? admitted->inbox_max_messages : 0;
  a->inbox_max_bytes = admitted ? admitted->inbox_max_bytes : 0;
  a->inbox_messages = a->inbox_bytes = 0;
  a->inbox_charges = admitted ? admitted->inbox_charges : 0;
#if FPR_SENDER_CREDITS
  a->credit_to = 0;
#endif
  a->send_to = 0; a->send_charge = 0; a->send_root = 0; a->send_hold = 0;
  a->mem_reply = 0;
  a->pool_override = 0;
  a->scopes = 0;
  a->rx.roots = 0; a->rx.n = 0; a->rx.cap = 0; a->rx.block = 0;
  a->reaping = 0;
  a->dp_n = a->dp_oldest = 0;
  a->msg_slab = 0;
  a->running = 0; /* the block may be reused: no hart has this context yet */
  a->gone = 0;
  /* nobody is parked on a new actor and it is parked on nobody.  The acb
   * arena is carved from recycled buddy blocks, not zeroed memory: left
   * unset, a stale word here read as a watcher count and every death
   * walked the whole ledger (wake_watchers) */
  a->watch = 0; a->watchers = 0; a->watch_head = 0; a->watch_nx = 0;
  __builtin_memset(&a->watch_lock, 0, sizeof a->watch_lock);
  a->irq_target = 0;
  a->io_slot1 = 0; /* parked on no descriptor (fpr_io_wait): a stale word here made reap cancel a slot it never took */
  if (!a->pool.buckets) fpr_cpanic("spawn: no memory for a bucket array");
  a->entry_hold = admitted ? admitted->entry_hold : 0;
  if (!admitted) f = fpr_msg_copy_to(f, pid != (uw)-1 ? pid : fpr_current_pid());
                       /* the entry closure crosses like any message:
                        * deep-copied, so captures never dangle into
                        * the spawner's pool */
  if (!admitted) fpr_arc_incref(f); /* admitted copies have their own slab hold */
  a->tid = T_ACTOR;
  a->var = ST_READY;
  a->ch = admitted ? admitted->channels : chb_take(); /* cleared by chb_take */
  if (!a->ch) fpr_cpanic("spawn: no memory for a channel block");
  a->mbdyn = dyn;
  a->mbcap = cap;
  a->prio = 0;
  a->weight = 1; /* the lottery's (select_backlog): a stale word here was a share of its own */
  a->in_rq = 0;
  for (int i = 0; i < MAXSND; i++) {
    a->ch[i].dyn = dyn;
    if (a->inbox_max_messages) {
      a->ch[i].budget_owner = a;
      a->ch[i].rv0.charge = a->inbox_charges + (uw)i * RING_CAP;
    }
    if (cap > RING_CAP && !(FPR_LAZY_DYNAMIC_RINGS && dyn && !admitted)) {
      ringv_t *rv = ring_block(cap, i == SHIDX, a->ch[i].rv);
      if (!rv) fpr_cpanic("spawn: no memory for the mailbox rings (spawnCap)");
      a->ch[i].rv = rv;
    } else if (cap <= RING_CAP)
      a->ch[i].rv0.cap = cap; /* a smaller ring in the inline slots (masked) */
  }
  a->scan = 0;
  __builtin_memset(&a->shlock, 0, sizeof a->shlock);
  a->in_bl = 0;
  a->migrating_ready = 0;
  a->tr_i = 0;
  a->entry = f;
  /* Every FP-RISC spawn, including Sys.spawnApp, supplies a typed Self.
   * Only the loader enters a new image at main without one. */
  a->mailbox_claimed = !image_root;
  a->next = 0;
  a->stack = stk;
  a->stack_sz = stk_sz;
  a->external_cleanup = 0; a->external_arg = 0;
  a->why[0] = 0;
  a->ending = 0;
  a->resources = 0;
  a->wait_kind = a->wait_arg = 0;
  a->slp_on = 0;
  a->segs = a->spare = 0;
  a->stk_total = 0;
  stk_window(a, 0, stk, stk_sz);
  a->id = __atomic_add_fetch(&next_id, 1, __ATOMIC_RELAXED);
#ifdef FPR_PROCESS_HANDLES
  if (!a->id) fpr_cpanic("actor identity space exhausted");
#endif
  a->hart = hart;
  a->pin = pin;
  {
    acb_t *cur = fpr_hart()->current;
    a->parent = cur ? cur->id : 0;
    a->pid = pid != (uw)-1 ? pid : (cur ? cur->pid : 0);
    a->pol = pid != (uw)-1 ? 0 : (cur ? cur->pol : 0); /* a new process starts unconfined */
    a->budget_refused = 0;
  }
  ledger_push(a);
  for (int i = 0; i < FPR_CTX_WORDS; i++) live_block(a)->ctx[i] = 0;
  /* first-activation state is machine-specific (x86 needs a stack-
   * alignment bias; rv needs tp) -- the ctx layer owns fabrication */
  fpr_ctx_fabricate(live_block(a)->ctx, (void (*)(void))trampoline,
                    ((uw)stk + stk_sz) & ~(uw)15, &fpr_harts[hart]);
  /* everything above happens-before the ship (ring release / same-hart
   * program order), so the owner hart sees a fully built acb */
  ship(a);
  return actor_value(a);
}

static V a_spawn(V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn(f);
  return spawn_on(fpr_hart()->id, f, 0);
}
/* spawnCap mode n f / spawnCapOn hart mode n f: the mailbox policy --
 * mode 0 Static n (rings of n, never grow: a WCET bound), 1 Dynamic n
 * (rings start at n and double when full).  n rounds up to a power of
 * two, 8..RING_MAX.  On the shared plane the policy goes through the
 * actors table (spawn_cap), so a process's Static ring refuses and says
 * so exactly as the plane's own would. */
static uint32_t cap_of(V nv) {
  sw n = fpr_int_near(nv);
  /* rounded UP to a power of two of at least 8 (the inline ring); a size
   * below 1 or above RING_MAX is refused by name, not clamped */
  if (n < 1) fpr_trap("spawnCap: a ring holds at least 1 message (n < 1)");
  if (n > (sw)RING_MAX) fpr_trap("spawnCap: n exceeds the ring maximum of 1048576 messages");
  uint32_t c = 8;
  while ((sw)c < n) c <<= 1;
  return c;
}
static V a_spawn_cap(V modev, V nv, V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn_cap(TAG(0), 0, modev, nv, f);
  if (!ISINT(modev)) fpr_trap("spawnCap: mode must be an Int");
  return spawn_on_pid_cap(fpr_hart()->id, f, 0, (uw)-1, cap_of(nv), UNTAG(modev) != 0);
}
/* First admission slice: one pre-granted local HEAP, not a total actor
 * budget. Infrastructure and messaging retain their existing allocation. */
#define HEAP_ERR(name, text) \
  static const struct { hdr_t h; uw len; char bytes[sizeof(text)]; } name##_s = \
    {{T_STR, 0}, sizeof(text) - 1, text}; \
  static const struct { hdr_t h; V value; } name = {{T_RESULT, 1}, (V)&name##_s}
HEAP_ERR(heap_size, "fixed heap: bytes must be positive");
HEAP_ERR(heap_entry, "fixed heap: entry must be a function");
HEAP_ERR(heap_large, "fixed heap: grant too large");
HEAP_ERR(heap_denied, "fixed heap: admission denied");
#undef HEAP_ERR
/* This record lives on the spawner's stack. A parked spawner may be
 * killed; the reaper runs cleanup before freeing that stack. No reserved
 * child pointer has been published, so its control blocks are reusable. */
static void admission_rollback(void *arg) {
  admission_t *ad = (admission_t *)arg;
  if (ad->acb) fpr_fl_put(&acb_unpublished, ad->acb, sizeof(acb_t));
  if (ad->entry_hold) fpr_slab_unhold(ad->entry_hold, 0);
  inbox_charges_put(ad->inbox_charges);
  if (ad->channels) fpr_fl_put(&chb_fl, ad->channels, channel_block_size());
  if (ad->buckets) fpr_bkt_put(ad->buckets);
  if (ad->stack) stack_recycle(ad->stack, ad->stack_size);
  if (ad->grant) fpr_slab_release(ad->grant);
  /* response belongs to the spawner's pool: ordinary refusal frees it
   * below; cancellation's pool teardown owns it, never the reaper's pool. */
}
/* Test faults are linked only into explicit admission-test builds.  Each
 * phase is after a reservation, so every partial prefix is exercised. */
#ifdef FPR_ADMISSION_TEST
extern int fpr_admission_test_fail(uw phase);
#define ADMISSION_FAIL(phase) fpr_admission_test_fail(phase)
#else
#define ADMISSION_FAIL(phase) 0
#endif
static V a_spawn_heap(V bytesv, V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn_heap(bytesv, f);
  if (!ISINT(bytesv) || UNTAG(bytesv) <= 0) return (V)&heap_size;
  if (ISINT(f) || TID(f) != T_PAP) return (V)&heap_entry;
  uw bytes = (uw)UNTAG(bytesv);
  if (bytes > ((uw)-1 >> 2)) return (V)&heap_large;
  /* Allocating the response belongs to the spawner, before any reservation.
   * It is freed on refusal. No child is registered or scheduled until commit. */
  spawn_gate();
  hdr_t *r = (hdr_t *)fpr_alloc(8 + sizeof(V));
  r->tid = T_RESULT; r->var = 0;
  *(V *)((char *)r + 8) = 0;
  admission_t ad = {0};
  if (!fpr_actor_cleanup_set(admission_rollback, &ad)) { fpr_free((V)r); return (V)&heap_denied; }
  ad.grant = fpr_slab_new(bytes + sizeof(fpr_slab_t) + FPR_SLAB_PAD);
  if (!ad.grant || ADMISSION_FAIL(1)) goto denied;
  ad.stack = (char *)stack_block(&ad.stack_size);
  if (!ad.stack || ADMISSION_FAIL(2)) goto denied;
  ad.buckets = fpr_bkt_take();
  if (!ad.buckets || ADMISSION_FAIL(3)) goto denied;
  ad.channels = chb_take();
  if (!ad.channels || ADMISSION_FAIL(4)) goto denied;
  V entry;
  if (!fpr_entry_copy_try(f, fpr_current_pid(), &entry, &ad.entry_hold) || ADMISSION_FAIL(5)) goto denied;
  ad.acb = acb_block();
  if (!ad.acb || ADMISSION_FAIL(6)) goto denied;
  /* From here initialization and shipping do not park or allocate. */
  fpr_actor_cleanup_clear(&ad);
  V actor = spawn_on_pid_cap_heap(fpr_hart()->id, entry, 0, (uw)-1, RING_CAP, 0, ad.grant, bytes, &ad, 0);
  r->tid = T_RESULT; r->var = 0;
  *(V *)((char *)r + 8) = actor;
  return (V)r;
denied:
  fpr_actor_cleanup_clear(&ad);
  admission_rollback(&ad);
  fpr_free((V)r);
  return (V)&heap_denied;
}
/* Opt-in inbox admission: -1 is unpinned, otherwise pinned to a live hart.
 * No child is visible until every infrastructure reservation succeeded. */
static const struct { hdr_t h; uw len; char bytes[sizeof("inbox: invalid quota or entry")]; } inbox_bad_s =
  {{T_STR, 0}, sizeof("inbox: invalid quota or entry") - 1, "inbox: invalid quota or entry"};
static const struct { hdr_t h; V value; } inbox_bad = {{T_RESULT, 1}, (V)&inbox_bad_s};
static V a_spawn_inbox(V hv, V countv, V bytesv, V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn_inbox(hv, countv, bytesv, f);
  if (!ISINT(hv) || !ISINT(countv) || !ISINT(bytesv) || UNTAG(hv) < -1 ||
      UNTAG(hv) >= (sw)fpr_live_harts || UNTAG(countv) < 1 || UNTAG(countv) > RING_MAX ||
      UNTAG(bytesv) < 1 || ISINT(f) || TID(f) != T_PAP) return (V)&inbox_bad;
  spawn_gate();
  hdr_t *r = (hdr_t *)fpr_alloc(8 + sizeof(V));
  r->tid = T_RESULT; r->var = 0;
  *(V *)((char *)r + 8) = 0;
  admission_t ad = {0};
  ad.inbox_max_messages = (uw)UNTAG(countv);
  ad.inbox_max_bytes = (uw)UNTAG(bytesv);
  if (!fpr_actor_cleanup_set(admission_rollback, &ad)) { fpr_free((V)r); return (V)&heap_denied; }
  ad.stack = (char *)stack_block(&ad.stack_size);
  if (!ad.stack || ADMISSION_FAIL(2)) goto denied;
  ad.buckets = fpr_bkt_take();
  if (!ad.buckets || ADMISSION_FAIL(3)) goto denied;
  ad.channels = chb_take();
  if (!ad.channels || ADMISSION_FAIL(4)) goto denied;
  ad.inbox_charges = inbox_charges_take();
  if (!ad.inbox_charges || ADMISSION_FAIL(7)) goto denied;
  V entry;
  if (!fpr_entry_copy_try(f, fpr_current_pid(), &entry, &ad.entry_hold) || ADMISSION_FAIL(5)) goto denied;
  ad.acb = acb_block();
  if (!ad.acb || ADMISSION_FAIL(6)) goto denied;
  fpr_actor_cleanup_clear(&ad);
  uw pin = UNTAG(hv) >= 0;
  uw hart = pin ? (uw)UNTAG(hv) : fpr_hart()->id;
  V actor = spawn_on_pid_cap_heap(hart, entry, pin, (uw)-1, RING_CAP, 0, 0, 0, &ad, 0);
  r->tid = T_RESULT; r->var = 0; *(V *)((char *)r + 8) = actor;
  return (V)r;
denied:
  fpr_actor_cleanup_clear(&ad);
  admission_rollback(&ad);
  fpr_free((V)r);
  return (V)&heap_denied;
}
FPR_FN(fpr_g_Sys_x2espawnInbox, a_spawn_inbox, 4);
#undef ADMISSION_FAIL
static V a_spawn_cap_on(V hv, V modev, V nv, V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn_cap(hv, 1, modev, nv, f);
  if (!ISINT(hv) || !ISINT(modev)) fpr_trap("spawnCapOn: hart and mode must be Ints");
  return spawn_on_pid_cap((uw)UNTAG(hv), f, 1, (uw)-1, cap_of(nv), UNTAG(modev) != 0);
}
static V a_spawn_at(V hv, V f) {
  if (fpr_plane_actors) return fpr_plane_actors->spawn_at(hv, f);
  if (ISINT(hv) == 0) fpr_trap("spawnOn: hart must be an Int");
  return spawn_on((uw)UNTAG(hv), f, 1); /* explicit placement pins */
}

/* Sys.spawnApp f -> actor: run `f me` under a FRESH pid -- the app-
 * image launch (std/loader.fpr `launch`): the shell's actors stay pid
 * 0, the app's root gets the next pid and everything it spawns
 * inherits it, so Sys.actInfo / myPid tell the images apart.  Not
 * routed: an image on the shared plane is itself a process already. */
static uw next_pid; /* 0 = the boot image; apps count up from 1 */
static V a_spawn_app(V f) {
  if (fpr_plane_actors) fpr_cpanic("Sys.spawnApp: only the plane's own image launches apps");
  fpr_confined_refuse("Sys.spawnApp (starting a program)");
  if (ISINT(f) || TID(f) != T_PAP) fpr_trap("Sys.spawnApp: argument must be a function");
  uw pid = __atomic_add_fetch(&next_pid, 1, __ATOMIC_RELAXED);
  /* the image the root's code lives in (an attached, not yet launched
   * image is pid 0) becomes this process's: it is freed with the pid
   * (runtime.c fpr_image_adopt; the loader's fpr_pid_quiet hook) */
  (void)fpr_image_adopt((const void *)((pap0_t *)f)->fn, pid);
  return spawn_on_pid(fpr_hart()->id, f, 0, pid);
}
FPR_FN(fpr_g_Sys_x2espawnApp, a_spawn_app, 1);

/* Sys.pidOf a -> Int: the process an actor belongs to (0 = the boot
 * image).  The namespace (qos mods/ep.fpr) authorizes an open by the
 * CALLER's pid: the grants a process was launched with, looked up by
 * the sender of the request, never by anything the request says. */
static V a_pid_of(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("Sys.pidOf: argument is not an actor");
  return TAG((sw)(actor_lookup(av))->pid);
}
FPR_FN(fpr_g_Sys_x2epidOf, a_pid_of, 1);

/* Sys.alive a -> Bool: has the actor not ended?  A service that holds a
 * client's session (the graphics service's focus) asks before keeping it;
 * a reply's refusal is the other way a dead client is learned of. */
static V a_alive(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("Sys.alive: argument is not an actor");
  return BOOL(__atomic_load_n(&(actor_lookup(av))->var, __ATOMIC_ACQUIRE) != ST_DEAD);
}
FPR_FN(fpr_g_Sys_x2ealive, a_alive, 1);

uw fpr_current_pid(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *cur = h ? h->current : 0;
  return cur ? cur->pid : 0;
}

/* myPid u -> Int: the ACB's owning process (0 = the boot image) */
static V a_mypid(V u) {
  (void)u;
  acb_t *cur = fpr_hart()->current;
  return TAG((sw)(cur ? cur->pid : 0));
}
FPR_FN(fpr_g_myPid, a_mypid, 1);



/* the send core, sender key EXPLICIT: a_send passes the current acb;
 * the SYSCALL TRAMPOLINE (process.c) passes its dormant reply mailbox
 * so a loaded process -- which lives in its own scheduler world -- can
 * still publish into System.qa's storage actor. */
/* A FULL RING IS AN ANSWER, not a wait: send returns Result Unit
 * String -- Ok when the message is queued, Err "mailbox full" when a
 * Static ring has no room (or a Dynamic one cannot grow), Err "dead
 * actor" for a target that has exited.  Nothing in the runtime ever
 * spins or yields for mailbox space any more (the old backpressure
 * could deadlock two actors waiting on each other's full rings, and
 * hid every burst that outran a consumer).  The sender decides: retry,
 * back off, drop, or die -- std wraps the common policies, and
 * services spawn Dynamic so a burst costs memory, not messages. */
static const struct { hdr_t h; V f; } ok_unit_s = {{T_RESULT, 0}, V_UNIT};
#define OK_UNIT ((V)&ok_unit_s)
static V send_err(const char *why) { fpr_send_full++; return fpr_mkresult(1, why); }
int fpr_sent(V r) { return !ISINT(r) && TID(r) == T_RESULT && ((hdr_t *)r)->var == 0; }

static acb_t *mem_act; /* the memory actor (below); 0 before it exists */

/* install nv as c's ring, under a->shlock: [rh, rt) copied by logical
 * index, the pointer published (before any rt that lands in it). */
static void ring_install(chan_t *c, ringv_t *nv) {
  ringv_t *ov = c->rv;
  uint32_t rh = __atomic_load_n(&c->rh, __ATOMIC_ACQUIRE), rt = c->rt;
  /* Without embedded cells the values are position independent. Split
   * only at physical ring boundaries, including across cursor rollover. */
  if (!ov->inl) {
    while (rh != rt) {
      uint32_t src = rh & (ov->cap - 1), dst = rh & (nv->cap - 1);
      uint32_t count = rt - rh;
      if (count > ov->cap - src) count = ov->cap - src;
      if (count > nv->cap - dst) count = nv->cap - dst;
      __builtin_memcpy(nv->slots + dst, ov->slots + src, count * sizeof(V));
      if (nv->from) __builtin_memcpy(nv->from + dst, ov->from + src, count * sizeof(uw));
      if (nv->charge) __builtin_memcpy(nv->charge + dst, ov->charge + src, count * sizeof(uw));
      rh += count;
    }
  }
  for (uint32_t k = rh; k != rt; k++) {
    V m = SLOT(ov, k);
    if (FPR_INL_CELL && INL_HERE(ov, k, m)) {
      /* the consumer may be copying the old cell out right now (a head take
       * holds no lock); the old ring stays readable on the chain, and the
       * new slot points at a copy in the new ring */
      if (!nv->inl) fpr_cpanic("ring growth: a slot-carried message and no cell area");
      __builtin_memcpy(INLAT(nv, k), INLAT(ov, k), fpr_msg_inline_total(m));
      m = (V)(INLAT(nv, k) + FPR_MANAGED_PREFIX);
    }
    SLOT(nv, k) = m;
    if (nv->from) TAGAT(nv, k) = TAGAT(ov, k);
    if (nv->charge) CHARGEAT(nv, k) = CHARGEAT(ov, k);
  }
  nv->old = ov;
  __atomic_store_n(&c->rv, nv, __ATOMIC_RELEASE);
  if (nv->cap > ov->cap) fpr_ring_grows++; /* a cell-area upgrade is not a growth */
}
/* place m (already copied and pinned) on channel c of a: 1 queued, 0
 * full.  A Dynamic ring that is full doubles -- and the new block is
 * taken OUTSIDE a->shlock (it may come from the memory actor, which is
 * a wait; a spinlock is never held across one), then installed under
 * the lock after a re-check: on the shared ring another producer may
 * have grown it meanwhile, and ours goes back.  The memory actor's own
 * rings grow through the direct path: a request to it cannot be what
 * makes room for that request. */
static int ring_push(acb_t *a, chan_t *c, uw key, V m, uw charge) {
  /* Bounded sends resolve the channel under the same lock as the death
   * check. Reap can clear a->ch after an earlier unlocked alive check. */
  int shared = c && c->sender == SHARED_KEY; /* many producers: the lock orders them */
  int locked = shared || a->inbox_max_messages;
  for (;;) {
    if (locked) fpr_lock(&a->shlock);
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
      if (locked) fpr_unlock(&a->shlock);
      return -1;
    }
    if (!c) {
      c = chan_for(a, key, locked ? CH_CLAIM_LOCKED : CH_CLAIM);
      if (!c) { if (locked) fpr_unlock(&a->shlock); return -1; }
      shared = c->sender == SHARED_KEY;
    }
    ringv_t *rv = c->rv; /* dedicated: single producer, private rt */
    uint32_t rt = c->rt;
    /* the cached head first: rh is the consumer's line, read only when
     * the ring looks full (a stale view is never ahead of rh, so the
     * check can only err towards re-reading) */
    if (rt - c->rh_seen >= rv->cap) c->rh_seen = __atomic_load_n(&c->rh, __ATOMIC_ACQUIRE);
    if (rt - c->rh_seen < rv->cap) {
      if (shared) TAGAT(rv, rt) = key;
      SLOT(rv, rt) = m;
      if (rv->charge) CHARGEAT(rv, rt) = charge;
      __atomic_store_n(&c->rt, rt + 1, __ATOMIC_RELEASE); /* publish */
      if (locked) fpr_unlock(&a->shlock);
      return 1;
    }
    uint32_t ncap = rv->cap * 2;
    if (FPR_LAZY_DYNAMIC_RINGS && ncap < a->mbcap) ncap = a->mbcap;
    int can = c->dyn && rv->cap < FPR_DYNAMIC_RING_MAX;
    if (locked) fpr_unlock(&a->shlock);
    if (!can) return 0;
#ifdef FPR_ADMISSION_TEST
    if (fpr_admission_test_fail(9)) return 0; /* ring backing unavailable */
#endif
    ringv_t *nv = ring_block_di(ncap, shared, 0, a == mem_act, a->inbox_max_messages != 0, rv->inl != 0);
    if (!nv) return 0;
    fpr_lock(&a->shlock);
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
      fpr_unlock(&a->shlock);
      if (fpr_mem_own) fpr_mem_give(nv);
      return -1;
    }
    /* take_at's shifting and the copy exclude each other */
    if (c->rv->cap >= ncap) { /* a racer grew it first */
      fpr_unlock(&a->shlock);
      if (fpr_mem_own) fpr_mem_give(nv);
      continue;
    }
    ring_install(c, nv);
    fpr_unlock(&a->shlock);
  }
}
/* the same for an actor without a bounded inbox, whose channel is looked up
 * outside the lock: 1 queued, 0 full, -1 dead */
static int chan_send(acb_t *a, uw key, V m) {
  chan_t *c = chan_for(a, key, CH_CLAIM);
  return c ? ring_push(a, c, key, m, 0) : -1;
}
static acb_t syscall_mb; /* below: the syscall trampoline's reply mailbox */

/* the small-message path (fpr_msg_inline_size): the cell goes into the
 * slot's cell area of a dedicated channel.  1 sent; 0 not this path (the
 * ordinary send follows: it grows a full ring and answers a dead actor or
 * a full mailbox).  A bounded inbox is charged exactly what the ordinary
 * path charges (inbox_reserve), so a limit admits the same messages
 * whichever path carries them; the charge rides in the slot's charge word
 * and the receiver releases it as it does any other. */
/* out of line: an ordinary send pays only SEND_INLINE_MAY's tests */
#define SEND_INLINE_MAY(a, m) (FPR_INL_CELL && !ISINT(m) && (m))
__attribute__((noinline)) static int send_inline(acb_t *a, uw key, V m) {
  if (a == mem_act || a == &syscall_mb || !a->ch) return 0;
  acb_t *cur = fpr_hart()->current;
  if (!cur || cur->pid != a->pid) return 0;
  uw total = fpr_msg_inline_size(m, a->pid);
  if (!total) return 0;
  int bounded = a->inbox_max_messages != 0;
  chan_t *c;
  if (bounded) {
    /* bounded channels resolve under the lock that orders the death check
     * (reap clears a->ch); the block stays type-stable after the unlock,
     * and every later step re-checks death under the same lock */
    fpr_lock(&a->shlock);
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) { fpr_unlock(&a->shlock); return 0; }
    c = chan_for(a, key, CH_CLAIM_LOCKED);
    fpr_unlock(&a->shlock);
  } else c = chan_for(a, key, CH_CLAIM);
  if (!c || c->sender == SHARED_KEY) return 0;
  ringv_t *rv = c->rv; /* dedicated: single producer */
  if (!rv->inl) {
    /* the first small message on this channel: a ring of the same size
     * with a cell area (and the charge words a bounded ring carries),
     * installed like a growth (the old ring stays on the chain until the
     * channel block is reused) */
    ringv_t *nv = ring_block_di(rv->cap, 0, 0, 0, rv->charge != 0 || bounded, 1);
    if (!nv) return 0;
    fpr_lock(&a->shlock);
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD || c->rv != rv) {
      fpr_unlock(&a->shlock);
      if (fpr_mem_own) fpr_mem_give(nv);
      return 0;
    }
    ring_install(c, nv);
    fpr_unlock(&a->shlock);
    rv = nv;
  }
  if (!bounded) {
    if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) return 0;
    uint32_t rt = c->rt;
    if (rt - c->rh_seen >= rv->cap) c->rh_seen = __atomic_load_n(&c->rh, __ATOMIC_ACQUIRE);
    if (rt - c->rh_seen >= rv->cap) return 0;
    SLOT(rv, rt) = fpr_msg_inline_put(INLAT(rv, rt), m, total);
    __atomic_store_n(&c->rt, rt + 1, __ATOMIC_RELEASE); /* publish */
    return 1;
  }
  /* bounded: reserve, then publish under the lock reap waits on.  Nothing
   * between the two allocates or parks, so the reservation is cancelled
   * here or committed here (send_cancel / send_committed) */
  uw charge;
#ifdef FPR_INBOX_TEST
  if (fpr_msg_inline_charge(total) != fpr_msg_charge_to(m, a->pid, 0, a->inbox_max_bytes) &&
      fpr_msg_charge_to(m, a->pid, 0, a->inbox_max_bytes) <= a->inbox_max_bytes)
    fpr_cpanic("inbox: a slot-carried message charged unlike the ordinary path");
#endif
  if (inbox_reserve_bytes(a, fpr_msg_inline_charge(total), &charge)) return 0; /* refused: the ordinary path answers */
  fpr_lock(&a->shlock);
  rv = c->rv;
  uint32_t rt = c->rt;
  if (rt - c->rh_seen >= rv->cap) c->rh_seen = __atomic_load_n(&c->rh, __ATOMIC_ACQUIRE);
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD || !rv->inl || !rv->charge ||
      rt - c->rh_seen >= rv->cap) {
    fpr_unlock(&a->shlock);
    send_cancel(cur);
    return 0;
  }
  SLOT(rv, rt) = fpr_msg_inline_put(INLAT(rv, rt), m, total);
  CHARGEAT(rv, rt) = charge;
  __atomic_store_n(&c->rt, rt + 1, __ATOMIC_RELEASE); /* publish */
  fpr_unlock(&a->shlock);
  send_committed(a);
  return 1;
}

V fpr_send_as(uw sender_key, V av, V m) {
  if (fpr_plane_actors) return fpr_plane_actors->send_as(sender_key, av, m);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("send: target is not an actor");
  acb_t *a = actor_lookup(av);
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD)
    return send_err("dead actor");
  if (SEND_INLINE_MAY(a, m) && send_inline(a, sender_key, m)) {
    __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
    wake(a);
    return OK_UNIT;
  }
#ifdef FPR_COST_PROBE
  fpr_hart_t *ph = fpr_hart();
  uint64_t q0 = FPR_PROBE_NOW();
#endif
  uw charge;
  const char *admission = inbox_reserve(a, m, 0, &charge);
  if (admission) return send_err(admission);
  acb_t *sender = fpr_hart()->current;
  /* Tagged integers travel in the slot itself and own no heap object. */
  int immediate = ISINT(m);
  if (!immediate)
    m = a->inbox_max_messages && sender
        ? fpr_msg_copy_held_to(m, a->pid, &sender->send_hold)
        : fpr_msg_copy_to(m, a->pid);
  if (a->inbox_max_messages) INBOX_TEST(2, a);
#ifdef FPR_COST_PROBE
  uint64_t q1 = FPR_PROBE_NOW();
#endif
  if (!immediate) fpr_arc_incref(m);
  if (a->inbox_max_messages && sender) {
    sender->send_root = m;
    if (sender->send_hold) { fpr_slab_t *hold = sender->send_hold; sender->send_hold = 0; fpr_slab_unhold(hold, 0); }
  }
  if (a->inbox_max_messages) INBOX_TEST(3, a);
#ifdef FPR_COST_PROBE
  uint64_t q2 = FPR_PROBE_NOW();
#endif
  int pushed;
  if (a->inbox_max_messages) {
    INBOX_TEST(4, a);
    pushed = ring_push(a, 0, sender_key, m, charge);
  } else pushed = chan_send(a, sender_key, m);
  if (pushed != 1) {
    if (a->inbox_max_messages && sender) send_cancel(sender);
    else { fpr_arc_decref(m); if (a->inbox_max_messages) inbox_release(a, charge); }
    return send_err(pushed < 0 ? "dead actor" : "mailbox full");
  }
  send_committed(a);
#ifdef FPR_COST_PROBE
  uint64_t q3 = FPR_PROBE_NOW();
#endif
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
  wake(a);
#ifdef FPR_COST_PROBE
  uint64_t q4 = FPR_PROBE_NOW();
  FPR_COST_ADD(ph, xs_send_n, 1);
  FPR_COST_ADD(ph, xs_send_ns, q4 - q0);
  FPR_COST_ADD(ph, xs_copy_ns, q1 - q0);
  FPR_COST_ADD(ph, xs_arc_ns, q2 - q1);
  FPR_COST_ADD(ph, xs_push_ns, q3 - q2);
  FPR_COST_ADD(ph, xs_wake_ns, q4 - q3);
#endif
  return OK_UNIT;
}

static V bounded_publish(acb_t *a, V m, uw charge) {
  acb_t *sender = fpr_hart()->current;
  uw key = actor_value(sender);
  INBOX_TEST(4, a);
  int pushed = ring_push(a, 0, key, m, charge);
  if (pushed != 1) {
    if (sender) send_cancel(sender);
    else { fpr_arc_decref(m); inbox_release(a, charge); }
    return send_err(pushed < 0 ? "dead actor" : "mailbox full");
  }
  send_committed(a);
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  wake(a);
  return OK_UNIT;
}
static V a_send(V av, V m) {
  return fpr_send_as(actor_value(fpr_hart()->current), av, m);
}

/* sendLinear: MOVE the message (docs/2026-08-25-MEMORY.md v2, the send triad).
 * The compiler's linearity checker consumes the payload argument, so
 * the sender's binding is unusable afterward -- send_linear IS the
 * value's release.  Mechanism, two cases:
 *
 *   TRANSFER -- the value is a received message root (ownerless slab,
 *   tracked in the ARC table, fpr_arc_movable_root): enqueue the SAME
 *   pointer.  No copy, no incref -- the one standing count changes
 *   hands, and the receiver's ordinary drop parks the slab exactly as
 *   if it had been sent fresh.  A relay chain (the frames ping-pong)
 *   is zero-copy end to end.
 *
 *   COPY+CONSUME -- anything else (a locally built value, a child of
 *   a still-held message): deep-copy like send, then release what the
 *   sender owned.  A Vector root is freed on the spot (its columns
 *   are the bulk); other locals stay pool-scoped, consumed in the
 *   checker's eyes and reclaimed with the pool as ever.
 *
 * A dead target still consumes: the contract is "this value left me",
 * so it is released exactly as a received-then-dropped message would
 * be, never silently retained. */
static V a_send_linear(V av, V m) {
  if (fpr_plane_actors) return fpr_plane_actors->send_linear(av, m);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendLinear: target is not an actor");
  acb_t *a = actor_lookup(av);
  /* a move shares the value's statics too: across processes it copies,
   * so nothing it holds can outlive a process image (runtime.c) */
  int movable = fpr_arc_movable_root(m) && a->pid == fpr_current_pid();
  if (movable && fpr_hart()->current) fpr_rx_forget(fpr_hart()->current, m); /* it leaves this turn */
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
    if (movable) fpr_arc_decref(m); /* the drop the receiver would have done */
    else if (!ISINT(m) && fpr_in_heap(m) && TID(m) == T_VEC)
      fpr_vec_release(m);
    return send_err("dead actor");
  }
  /* a built flat value: nothing of the sender's to release (not a Vector) */
  if (!movable && SEND_INLINE_MAY(a, m) && send_inline(a, actor_value(fpr_hart()->current), m)) {
    __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
    wake(a);
    return OK_UNIT;
  }
  if (a->inbox_max_messages) {
    uw charge;
    const char *why = inbox_reserve(a, m, movable, &charge);
    if (why) {
      if (movable) fpr_arc_decref(m);
      else if (!ISINT(m) && fpr_in_heap(m) && TID(m) == T_VEC) fpr_vec_release(m);
      return send_err(why);
    }
    acb_t *sender = fpr_hart()->current;
    if (!movable) {
      V original = m;
      m = sender ? fpr_msg_copy_held_to(m, a->pid, &sender->send_hold) : fpr_msg_copy_to(m, a->pid);
      fpr_arc_incref(m);
      if (sender) {
        sender->send_root = m;
        if (sender->send_hold) { fpr_slab_t *hold = sender->send_hold; sender->send_hold = 0; fpr_slab_unhold(hold, 0); }
      }
      if (!ISINT(original) && fpr_in_heap(original) && TID(original) == T_VEC) fpr_vec_release(original);
    } else if (sender) sender->send_root = m;
    return bounded_publish(a, m, charge);
  }
  if (!movable) {
    V orig = m;
    m = fpr_msg_copy_to(m, a->pid);
    fpr_arc_incref(m);
    if (!ISINT(orig) && fpr_in_heap(orig) && TID(orig) == T_VEC)
      fpr_vec_release(orig); /* the bulk case: consume frees it now */
  }
  int pushed = chan_send(a, actor_value(fpr_hart()->current), m);
  if (pushed != 1) {
    fpr_arc_decref(m); /* consumed either way: the value left the sender */
    return send_err(pushed < 0 ? "dead actor" : "mailbox full");
  }
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
  wake(a);
  return OK_UNIT;
}

/* Experimental fused construction for a local mailbox. */
static V send_built(acb_t *target, acb_t *sender, V left, V right, int pair) {
  if (__atomic_load_n(&target->var, __ATOMIC_ACQUIRE) == ST_DEAD)
    return send_err("dead actor");
  uw size = pair ? fpr_msg_pair_size() : fpr_msg_concat_size(left, right);
  uw charge = 0;
  if (target->inbox_max_messages) {
    const char *why = inbox_reserve_bytes(target, fpr_msg_slab_charge(size), &charge);
    if (why) return send_err(why);
  }
  V root = pair ? fpr_msg_int_pair(left, right, &sender->send_hold) : fpr_msg_concat(left, right, size, &sender->send_hold);
  if (target->inbox_max_messages) INBOX_TEST(2, target);
  fpr_arc_incref(root);
  if (target->inbox_max_messages) sender->send_root = root;
  fpr_slab_t *hold = sender->send_hold;
  sender->send_hold = 0;
  fpr_slab_unhold(hold, 0);
  if (target->inbox_max_messages) {
    INBOX_TEST(3, target);
    return bounded_publish(target, root, charge);
  }
  return a_send_linear((V)target, root);
}
static V a_send_concat(V av, V left, V right) {
  if (fpr_plane_actors) return fpr_plane_actors->send_concat(av, left, right);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendConcat: target is not an actor");
  acb_t *target = actor_lookup(av);
  acb_t *sender = fpr_hart()->current;
  if (fpr_plane_memory || !sender ||
      target->pid != fpr_current_pid())
    return a_send(av, fpr_prim_fn_strcat(left, right));
  return send_built(target, sender, left, right, 0);
}
static V a_send_int_pair(V av, V left, V right) {
  if (fpr_plane_actors) return fpr_plane_actors->send_int_pair(av, left, right);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendIntPair: target is not an actor");
  acb_t *target = actor_lookup(av);
  if (!fpr_plane_memory && ISINT(left) && ISINT(right) &&
      fpr_hart()->current && target->pid == fpr_current_pid())
    return send_built(target, fpr_hart()->current, left, right, 1);
  hdr_t *t = (hdr_t *)fpr_alloc(8 + 2 * sizeof(V));
  t->tid = T_TUP2; t->var = 0;
  FPR_FLD(t, 0) = left; FPR_FLD(t, 1) = right;
  return a_send(av, (V)t);
}
FPR_FN(fpr_g_Sys_x2esendIntPair, a_send_int_pair, 3);
FPR_FN(fpr_g_Sys_x2esendConcat, a_send_concat, 3);

/* Intent: Fused single-use constructor send (1..4 fields). Flat payloads are
 * built directly into the outgoing message slab without sender-pool allocation
 * or deep copy; payloads with heap children or cross-plane targets fall back to
 * ordinary pool allocation + a_send. */
static V send_built_con(acb_t *target, acb_t *sender, uint32_t tid, uint32_t var, uw n, const V *fs) {
  if (__atomic_load_n(&target->var, __ATOMIC_ACQUIRE) == ST_DEAD)
    return send_err("dead actor");
  uw size = fpr_msg_con_size(n);
  uw charge = 0;
  if (target->inbox_max_messages) {
    const char *why = inbox_reserve_bytes(target, fpr_msg_slab_charge(size), &charge);
    if (why) return send_err(why);
  }
  V root = fpr_msg_con(tid, var, n, fs, &sender->send_hold);
  if (target->inbox_max_messages) INBOX_TEST(2, target);
  fpr_arc_incref(root);
  if (target->inbox_max_messages) sender->send_root = root;
  fpr_slab_t *hold = sender->send_hold;
  sender->send_hold = 0;
  fpr_slab_unhold(hold, 0);
  if (target->inbox_max_messages) {
    INBOX_TEST(3, target);
    return bounded_publish(target, root, charge);
  }
  return a_send_linear((V)target, root);
}
static V send_con(V av, uint32_t tid, uint32_t var, uw n, const V *fs) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("send: target is not an actor");
  if (!fpr_plane_actors && !fpr_plane_memory) {
    acb_t *target = actor_lookup(av);
    acb_t *sender = fpr_hart()->current;
    if (sender && target->pid == fpr_current_pid() &&
        fpr_msg_con_flat(tid, var, n, fs, target->pid))
      return send_built_con(target, sender, tid, var, n, fs);
  }
  hdr_t *t = (hdr_t *)fpr_alloc(8 + n * sizeof(V));
  t->tid = tid; t->var = var;
  for (uw i = 0; i < n; i++) FPR_FLD(t, i) = fs[i];
  return a_send(av, (V)t);
}
static V a_send_con_n(V av, V hdrv, uw n, const V *fs) {
  uint64_t hv = (uint64_t)UNTAG(hdrv);
  return send_con(av, (uint32_t)(hv & 0xffffffffu), (uint32_t)(hv >> 32), n, fs);
}
static V a_send_con1(V av, V hdr, V f0) { V fs[1] = {f0}; return a_send_con_n(av, hdr, 1, fs); }
static V a_send_con2(V av, V hdr, V f0, V f1) { V fs[2] = {f0, f1}; return a_send_con_n(av, hdr, 2, fs); }
static V a_send_con3(V av, V hdr, V f0, V f1, V f2) { V fs[3] = {f0, f1, f2}; return a_send_con_n(av, hdr, 3, fs); }
static V a_send_con4(V av, V hdr, V f0, V f1, V f2, V f3) { V fs[4] = {f0, f1, f2, f3}; return a_send_con_n(av, hdr, 4, fs); }
FPR_FN(fpr_g_Sys_x2esendCon1, a_send_con1, 3);
FPR_FN(fpr_g_Sys_x2esendCon2, a_send_con2, 4);
FPR_FN(fpr_g_Sys_x2esendCon3, a_send_con3, 5);
FPR_FN(fpr_g_Sys_x2esendCon4, a_send_con4, 6);

/* ---- the SYSCALL MAILBOX (process.c's trampoline) -------------------
 * A dormant acb that is never scheduled: var is pinned ST_READY so a
 * sender's wake CAS(BLOCKED->READY) always fails -- replies are
 * PUBLISHED but nothing ever ships this acb to a run queue.  The
 * trampoline (not an actor; it runs on the process's stack) spin-scans
 * its channels for the next T_RESULT.  Single caller by construction:
 * one process slot, one synchronous syscall at a time. */
static acb_t syscall_mb;
static chblk_t syscall_chb;
void *fpr_syscall_mailbox(void) {
  if (syscall_mb.tid != T_ACTOR) {
    syscall_mb.tid = T_ACTOR;
    syscall_mb.var = ST_READY; /* pinned: wake CAS never matches */
    syscall_mb.hart = 0;
    for (int i = 0; i < MAXSND; i++) chan_init(&syscall_chb.ch[i], i == SHIDX ? syscall_chb.shfrom : 0, 1);
    syscall_chb.ch[SHIDX].sender = SHARED_KEY;
    syscall_mb.ch = syscall_chb.ch;
  }
  return &syscall_mb;
}

V fpr_syscall_wait_result(void) {
  acb_t *a = &syscall_mb;
  for (;;) {
    for (int i = 0; i < MAXSND; i++) {
      chan_t *c = &a->ch[i];
      if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) continue;
      uint32_t at;
      if (channel_result(c, &at)) return take_at(a, c, at);
    }
    __asm__ volatile("" ::: "memory"); /* spin; hart 1 serves storage */
  }
}

/* Dedicated slots fill in order. Skip the unused suffix but always visit
 * the shared slot and wrap to older senders in round-robin order. */
static chan_t *next_ready_channel(acb_t *a) {
  for (int n = 0; n < MAXSND; n++) {
    int slot = (a->scan + n) % MAXSND;
    chan_t *c = &a->ch[slot];
    if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) {
      if (slot < SHIDX) n += SHIDX - slot - 1;
    } else if (ch_avail(c)) {
      a->scan = (slot + 1) % MAXSND;
      return c;
    }
  }
  return 0;
}

/* An answer to a request, or the note that the request moved on (fpr.h FPR_ANSWER,
 * FPR_MOVED). Only Handle.await gives one to a program. */
static inline int is_marked(V m) {
  return ISPTR(m) && ((hdr_t *)m)->tid == T_TUP2 && ((hdr_t *)m)->var != 0;
}
/* The ordinary receives take a message through these two. An actor that receives
 * waits for no answer, so one that they meet is late: its request is over. It is
 * dropped here, or the program would read it as a message of its own type. */
static int take_any(acb_t *a, V *m) {
  chan_t *c;
  while ((c = next_ready_channel(a))) {
    *m = take_at(a, c, c->rh);
    if (!is_marked(*m)) return 1;
    fpr_arc_decref(*m);
  }
  return 0;
}
static int take_from(acb_t *a, uw sender, V *m) {
  for (;;) {
    chan_t *c = ready_from(a, sender);
    uint32_t k;
    if (c) k = c->rh;
    else if (sh_has_from(a, sender, &k)) c = sh_chan(a);
    else return 0;
    *m = take_at(a, c, k);
    if (!is_marked(*m)) return 1;
    fpr_arc_decref(*m);
  }
}

/* fair receive: round-robin over channels, FIFO within a channel */
static V a_receive(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receive: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
#ifdef FPR_COST_PROBE
  uint64_t r0 = FPR_PROBE_NOW();
#endif
  for (;;) {
    V got;
    if (take_any(a, &got)) {
#ifdef FPR_COST_PROBE
      FPR_COST_ADD(fpr_hart(), xr_recv_n, 1);
      FPR_COST_ADD(fpr_hart(), xr_scan_ns, FPR_PROBE_NOW() - r0);
#endif
      return got;
    }
#ifdef FPR_COST_PROBE
    FPR_COST_ADD(fpr_hart(), xr_scan_ns, FPR_PROBE_NOW() - r0);
    FPR_COST_ADD(fpr_hart(), xr_block_n, 1);
#endif
    block_unless(a, p_any, 0, WAIT_ANY);
#ifdef FPR_COST_PROBE
    r0 = FPR_PROBE_NOW();
#endif
  }
}

/* receive WITHOUT WAITING: `Ok message` when one is there, and otherwise the
 * one static `Err "empty"` -- asking an empty mailbox allocates nothing, so an
 * actor may ask as often as it likes.  This is what lets ONE actor watch two
 * things: its mailbox and something it has to poll (std/poller.fpr: every
 * socket of a server), and it is the whole of a timed receive
 * (std/actor.fpr receiveWithin). */
static const struct { uint32_t tid, var; uw len; uint8_t bytes[8]; } __attribute__((aligned(8))) recv_empty_s = {T_STR, 0, 5, "empty"};
static const struct { uint32_t tid, var; V f; } __attribute__((aligned(8))) recv_empty = {T_RESULT, 1, (V)&recv_empty_s};
static V ok_of(V m) {
  V *ok = (V *)fpr_alloc(8 + sizeof(uw));
  ((hdr_t *)ok)->tid = T_RESULT;
  ((hdr_t *)ok)->var = 0;
  FPR_FLD(ok, 0) = m;
  return (V)ok;
}
static V a_receive_now(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_now(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveNow: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  V m;
  return take_any(a, &m) ? ok_of(m) : (V)&recv_empty;
}

/* selective receive by SENDER: only that sender's channel, FIFO */
static V a_receive_from(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from(me, fromv);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveFrom: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFrom: sender is not an actor");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  uw sid = (uw)fromv; /* the key is the published sender identity */
#ifdef FPR_COST_PROBE
  uint64_t r0 = FPR_PROBE_NOW();
#define RECV_DONE(x) do { V got_ = (x); FPR_COST_ADD(fpr_hart(), xr_recv_n, 1); FPR_COST_ADD(fpr_hart(), xr_scan_ns, FPR_PROBE_NOW() - r0); return got_; } while (0)
#else
#define RECV_DONE(x) return (x)
#endif
  for (;;) {
    V m;
    if (take_from(a, sid, &m)) RECV_DONE(m);
#ifdef FPR_COST_PROBE
    FPR_COST_ADD(fpr_hart(), xr_scan_ns, FPR_PROBE_NOW() - r0);
    FPR_COST_ADD(fpr_hart(), xr_block_n, 1);
#endif
    block_unless(a, p_from, sid, WAIT_FROM);
#ifdef FPR_COST_PROBE
    r0 = FPR_PROBE_NOW();
#endif
  }
#undef RECV_DONE
}

/* selective receive by sender that ANSWERS: `Ok message`, or the static
 * `Err "dead actor"` once the sender has exited with nothing from it left
 * queued.  A plain receiveFrom on a sender that dies waits forever; this is
 * what a request/reply caller uses so a service that ends (its body
 * returned, or it was killed) is an answer rather than a stranded caller.
 *
 * Wake-up without a lost race: the waiter publishes `watch` and bumps the
 * sender's `watchers` BEFORE block_unless flips it BLOCKED and re-checks
 * p_from_dead; the dying actor stores DEAD (seq_cst) and then reads
 * `watchers`.  Either the waiter's re-check sees DEAD, or the dier sees
 * the count and finds `watch` pointing at it on the ledger walk. */
static const struct { uint32_t tid, var; uw len; uint8_t bytes[16]; } __attribute__((aligned(8))) recv_dead_s = {T_STR, 0, 10, "dead actor"};
static const struct { uint32_t tid, var; V f; } __attribute__((aligned(8))) recv_dead = {T_RESULT, 1, (V)&recv_dead_s};

/* the answer for a dead sender: the static Err "dead actor" when it returned,
 * Err "dead actor: <why>" (built on the caller) when it failed or was killed */
static V dead_of(acb_t *s) {
  if (!s->why[0]) return (V)&recv_dead;
  char buf[FPR_WHY_BYTES + 16];
  uw n = 0;
  const char *pre = "dead actor: ";
  for (const char *c = pre; *c; c++) buf[n++] = *c;
  for (const char *c = s->why; *c && n < sizeof buf - 1; c++) buf[n++] = *c;
  return fpr_mkresultn(1, buf, n);
}

/* The watchers of `s` are a list on s (watch_head, through each watcher's
 * watch_nx) under s->watch_lock.  A watcher links itself before it counts
 * itself in `watchers`, and counts itself before block_unless re-checks
 * DEAD, so the pairing above is unchanged: the dier that reads a count
 * finds every counted watcher on the list.
 *
 * The dier wakes outside the lock (a wake ships across harts): under the
 * lock it picks up to WATCH_BATCH watchers it has not picked yet, marks
 * each (the low bit of its `watch`), unlocks, wakes them, and repeats.
 * A watcher only leaves the list or joins another through watch_del, under
 * the same lock, so the walk is never of a list that moved. */
#define WATCH_BATCH 32
static void watch_add(acb_t *a, acb_t *s) {
  fpr_lock(&s->watch_lock);
  a->watch_nx = s->watch_head;
  s->watch_head = a;
  __atomic_store_n(&a->watch, s, __ATOMIC_SEQ_CST);
  __atomic_fetch_add(&s->watchers, 1, __ATOMIC_SEQ_CST);
  fpr_unlock(&s->watch_lock);
}
static void watch_del(acb_t *a) {
  /* Sender death can concurrently mark the low bit before we take its lock. */
  uw watched = (uw)__atomic_load_n(&a->watch, __ATOMIC_ACQUIRE);
  acb_t *s = (acb_t *)(watched & ~(uw)1);
  if (!s) return;
  fpr_lock(&s->watch_lock);
  for (acb_t **pp = &s->watch_head; *pp; pp = &(*pp)->watch_nx)
    if (*pp == a) { *pp = a->watch_nx; break; }
  a->watch_nx = 0;
  __atomic_fetch_sub(&s->watchers, 1, __ATOMIC_SEQ_CST);
  __atomic_store_n(&a->watch, 0, __ATOMIC_SEQ_CST);
  fpr_unlock(&s->watch_lock);
}
static void wake_watchers(acb_t *s) {
  if (__atomic_load_n(&s->watchers, __ATOMIC_SEQ_CST) == 0) return;
  for (;;) {
    acb_t *batch[WATCH_BATCH];
    int n = 0;
    fpr_lock(&s->watch_lock);
    for (acb_t *w = s->watch_head; w && n < WATCH_BATCH; w = w->watch_nx)
      if (((uw)w->watch & 1) == 0) {
        __atomic_store_n(&w->watch, (acb_t *)((uw)s | 1), __ATOMIC_SEQ_CST);
        batch[n++] = w;
      }
    fpr_unlock(&s->watch_lock);
    for (int i = 0; i < n; i++) wake(batch[i]);
    if (n < WATCH_BATCH) return;
  }
}
/* The end of an actor, once it can say no more.  A kill makes an actor DEAD at once,
 * but a hart that is running it goes on until it lets go: to the end of a slice, or
 * of a call into C.  Until then it may still send, so its watchers wait, and its
 * slots in others' mailboxes stay its own (chan_for). */
static void actor_gone(acb_t *a) {
  __atomic_store_n(&a->gone, 1, __ATOMIC_SEQ_CST);
  wake_watchers(a);
}

/* Selective poll, including the shared overflow channel. Empty/dead are
 * static Results: a deadline loop allocates only when it receives a message.
 * Read death before the queues, as receiveFromRes does, so a final queued
 * reply wins over the sender's exit. Unrelated messages remain untouched. */
static int receive_from_native(V me, V fromv, V *message) {
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveFromNow: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFromNow: sender is not an actor");
  acb_t *a = h->current;
  drop_drain(a);
  int dead = is_gone(actor_lookup(fromv));
  return take_from(a, (uw)fromv, message) ? 1 : dead ? -1 : 0;
}

static V a_receive_from_now(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from_now(me, fromv);
  V message;
  int status = receive_from_native(me, fromv, &message);
  if (status > 0) return ok_of(message);
  return status < 0 ? dead_of(actor_lookup(fromv)) : (V)&recv_empty;
}

/* Native clients consume the message immediately, without a Result box. */
int fpr_receive_from_status_c(V me, V from, V *message) {
  if (!fpr_plane_actors) return receive_from_native(me, from, message);
  V result = fpr_plane_actors->receive_from_now(me, from);
  if (((hdr_t *)result)->var == 0) { *message = FPR_FLD(result, 0); return 1; }
  str_t *why = (str_t *)FPR_FLD(result, 0);
  return why->len == 5 && why->bytes[0] == 'e' && why->bytes[1] == 'm' &&
         why->bytes[2] == 'p' && why->bytes[3] == 't' && why->bytes[4] == 'y' ? 0 : -1;
}

static int from_dead_or_due(acb_t *a, uw sender) {
  return p_from_dead(a, sender) || hal_mtime() >= a->wake_at;
}

/* Native owner runtime only. Register both wake sources before the
 * block/recheck handshake. The caller owns correlation and deadline policy. */
static int any_or_due(acb_t *a, uw unused) {
  return p_any(a, unused) || hal_mtime() >= a->wake_at;
}

/* What to wait for: `ready` alone, and `or_due`, the same or the deadline. The
 * watched sender's end wakes the actor too, when there is one. */
static int park_until(acb_t *a, pred_t ready, pred_t or_due, uw arg, enum wait_kind kind, acb_t *sender, uint64_t deadline) {
  if (ready(a, arg) || hal_mtime() >= deadline) return 1;
  /* An earlier ordinary sleep can still be linked, here or on a remote hart
   * (it migrated mid-sleep): leave that list first, never link twice. */
  sleeper_settle(a);
  fpr_hart_t *h = fpr_hart(); /* settling may have parked us onto another hart */
  if (ready(a, arg) || hal_mtime() >= deadline) return 1;
  /* Only the running actor changes its pin after spawn. Thieves read it
   * under bl_lock, so synchronize transitions only for migratable actors. */
  int temporary_pin = FPR_NHARTS > 1 && !a->pin;
  if (temporary_pin) {
    backlog_lock(h);
    a->pin = 1;
    backlog_unlock(h);
  }
  sleeper_link(h, a, deadline);
  if (sender) watch_add(a, sender);
  int parked = 0;
  while (!or_due(a, arg)) parked |= block_unless(a, or_due, arg, kind);
  if (sender) watch_del(a);
  sleeper_unlink_local(a);
  if (temporary_pin) {
    backlog_lock(h);
    a->pin = 0;
    backlog_unlock(h);
  }
  return 1 + parked;
}

static int wait_mailbox_until(V me, V from, uint64_t deadline) {
  if (fpr_plane_actors) return 0;
  acb_t *a = fpr_hart()->current;
  if (!a || actor_value(a) != me || (from && (ISINT(from) || TID(from) != T_ACTOR)))
    fpr_cpanic("waitFromUntil: invalid actor");
  return from ? park_until(a, p_from_dead, from_dead_or_due, (uw)from, WAIT_FROM, actor_lookup(from), deadline)
              : park_until(a, p_any, any_or_due, 0, WAIT_ANY, 0, deadline);
}

int fpr_wait_from_until_c(V me, V from, uint64_t deadline) {
  if (!from) fpr_cpanic("waitFromUntil: missing sender");
  return wait_mailbox_until(me, from, deadline);
}

int fpr_wait_any_until_c(V me, uint64_t deadline) {
  return wait_mailbox_until(me, 0, deadline);
}

/* ---- receiveUntil / receiveFromUntil: the DEADLINE-AWARE blocking receive ----
 * (2026-11-24.)  std/actor's deadline calls used to wait by polling
 * receiveFromNow and napping 100 us between looks: 154 us per call where a
 * blocking receive answers in under 1 us (QOS overhead review).  These park
 * the actor on BOTH wake sources at once -- its mailbox (a send from any
 * hart wakes it, as any blocked receiver) and its hart's sleeper list (the
 * hart loop wakes it once mtime passes the deadline) -- through
 * wait_mailbox_until's block/recheck handshake, so neither wake is lost.
 *
 *   receiveUntil me deadline          : Option a
 *       Some message (any sender), or None once the deadline has passed
 *   receiveFromUntil me from deadline : Result a String
 *       Ok message from `from` (others stay queued), Err "deadline" once
 *       the deadline has passed, or the dead-sender Err of receiveFromRes
 *       once `from` has exited with nothing from it queued
 *
 * The deadline is ABSOLUTE MILLISECONDS on the Sys.uptimeMs clock, as
 * std/actor's deadlines are.  The mailbox is looked at FIRST, so a message
 * already queued is taken even when the deadline has passed (an expired
 * deadline is one non-blocking poll, never a park).  A wake that finds
 * nothing (a spurious wake, a message from another sender) re-checks the
 * clock and parks again for the time that is left: no polling interval,
 * no busy wait.  The Err/None answers are static: a timeout allocates
 * nothing.  Bounded: the wait ends by the deadline (plus the hart's timer
 * latency -- immediate on bare metal's CLINT, the hart loop's poll on a
 * hosted plane), so a deadline receive is the blocking form fit for
 * code with a time budget. */
static const struct { uint32_t tid, var; uw len; uint8_t bytes[16]; } __attribute__((aligned(8))) recv_deadline_s = {T_STR, 0, 8, "deadline"};
static const struct { uint32_t tid, var; V f; } __attribute__((aligned(8))) recv_deadline = {T_RESULT, 1, (V)&recv_deadline_s};

/* ms on the uptimeMs clock -> absolute mtime ticks (10 MHz).  At or before
 * 0: already due.  A deadline past the 64-bit tick range never comes due:
 * the wait then ends only by a message. */
static uint64_t deadline_ticks(V dlv, const char *who) {
  if (!ISINT(dlv) && !(dlv && TID(dlv) == T_BIGINT)) fpr_cpanic(who);
  uint64_t ms = fpr_count_of_int(dlv);
  return ms > UINT64_MAX / 10000 ? UINT64_MAX : ms * 10000;
}

/* the any-sender poll of receiveNow, consuming the message without a box */
static int receive_any_native(V me, V *message) {
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveUntil: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a);
  return take_any(a, message);
}

static V some_of(V m) {
  V *some = (V *)fpr_alloc(8 + sizeof(uw));
  ((hdr_t *)some)->tid = T_OPTION;
  ((hdr_t *)some)->var = 1;
  FPR_FLD(some, 0) = m;
  return (V)some;
}

/* A plane built before ABI v7 has no deadline receive: wait on its own
 * receive_now/sleep_us in slices no longer than the time left.  Only an
 * older kernel serving a newer process takes this path. */
static uint64_t plane_poll_slice_us(uint64_t deadline) {
  uint64_t now = hal_mtime();
  uint64_t left = deadline > now ? (deadline - now) / 10 : 0;
  return left < 100 ? (left ? left : 1) : 100;
}

static V a_receive_until(V me, V dlv) {
  uint64_t deadline = deadline_ticks(dlv, "receiveUntil: deadline must be an Int (ms)");
  if (fpr_plane_actors) {
    if (fpr_plane_actors->abi >= 7 && fpr_plane_actors->receive_until)
      return fpr_plane_actors->receive_until(me, dlv);
    for (;;) {
      V r = fpr_plane_actors->receive_now(me);
      if (((hdr_t *)r)->var == 0) return some_of(FPR_FLD(r, 0));
      if (hal_mtime() >= deadline) return V_NONE;
      fpr_plane_actors->sleep_us((uw)plane_poll_slice_us(deadline));
    }
  }
  for (;;) {
    V message;
    if (receive_any_native(me, &message)) return some_of(message);
    if (hal_mtime() >= deadline) return V_NONE;
    wait_mailbox_until(me, 0, deadline);
  }
}

static V a_receive_from_until(V me, V fromv, V dlv) {
  uint64_t deadline = deadline_ticks(dlv, "receiveFromUntil: deadline must be an Int (ms)");
  if (fpr_plane_actors) {
    if (fpr_plane_actors->abi >= 7 && fpr_plane_actors->receive_from_until)
      return fpr_plane_actors->receive_from_until(me, fromv, dlv);
    for (;;) {
      V r = fpr_plane_actors->receive_from_now(me, fromv);
      if (((hdr_t *)r)->var == 0) return r;
      str_t *why = (str_t *)FPR_FLD(r, 0);
      if (!(why->len == 5 && why->bytes[0] == 'e' && why->bytes[4] == 'y')) return r; /* dead sender */
      if (hal_mtime() >= deadline) return (V)&recv_deadline;
      fpr_plane_actors->sleep_us((uw)plane_poll_slice_us(deadline));
    }
  }
  for (;;) {
    V message;
    int status = receive_from_native(me, fromv, &message);
    if (status > 0) return ok_of(message);
    if (status < 0) return dead_of(actor_lookup(fromv));
    if (hal_mtime() >= deadline) return (V)&recv_deadline;
    wait_mailbox_until(me, fromv, deadline);
  }
}
FPR_FN(fpr_g_receiveUntil, a_receive_until, 2);
FPR_FN(fpr_g_receiveFromUntil, a_receive_from_until, 3);

static V a_receive_from_res(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from_res(me, fromv);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveFromRes: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFromRes: sender is not an actor");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  uw sid = (uw)fromv;
  for (;;) {
    acb_t *s = actor_lookup(fromv); /* resolve again after any suspension */
    /* read DEAD first: its seq_cst load orders every send the sender
     * made before dying ahead of the queue check below */
    int dead = is_gone(s);
    V m;
    if (take_from(a, sid, &m)) return ok_of(m);
    if (dead) return dead_of(s);
    watch_add(a, s);
    block_unless(a, p_from_dead, sid, WAIT_FROM);
    watch_del(a);
  }
}

/* ---- answers: Handle.answer, Handle.moved, Handle.await, Handle.dropLate ------
 * std/typedactor's calls and the prelude's `ask` send and read an answer through
 * these. A request says who is waiting and under which id (std/typedactor Reply);
 * its answer travels as an ordinary message does, with the same room and the same
 * refusals, but marked, so the service may send the caller any other message
 * before it, and the caller still reads the answer as the answer. */
static V send_marked(V to, uint32_t mark, V id, V what) {
  V pair[2] = {id, what};
  return send_con(to, T_TUP2, mark, 2, pair);
}
static V a_answer(V to, V id, V value) { return send_marked(to, FPR_ANSWER, id, value); }
static V a_moved(V to, V id, V holder) { return send_marked(to, FPR_MOVED, id, holder); }

/* A wait for a marked message from `holder`: [0] its own channel, [1] the shared
 * one, and how far each has been looked through. Ordinary messages from it stay
 * queued, and each is looked at once however often the waiter is woken. */
typedef struct { uw holder; chan_t *ch[2]; uint32_t at[2]; } answer_wait_t;
static answer_wait_t answer_wait(acb_t *a, V holder) {
  if (ISINT(holder) || TID(holder) != T_ACTOR) fpr_trap("await: the request's holder is not an actor");
  return (answer_wait_t){(uw)holder, {0, sh_chan(a)}, {0, sh_chan(a)->rh}};
}
/* which of the two has one, at `at`; -1: neither, yet */
static int answer_in(acb_t *a, answer_wait_t *w) {
  chan_t *own = chan_for(a, w->holder, CH_FIND);
  if (own != w->ch[0]) { w->ch[0] = own; w->at[0] = own ? own->rh : 0; }
  for (int i = 0; i < 2; i++) {
    if (!w->ch[i]) continue;
    uint32_t rt = __atomic_load_n(&w->ch[i]->rt, __ATOMIC_ACQUIRE);
    /* Like ready_from, establish ownership after observing the tail. */
    if (i == 0 && __atomic_load_n(&own->sender, __ATOMIC_ACQUIRE) != w->holder) continue;
    ringv_t *rv = __atomic_load_n(&w->ch[i]->rv, __ATOMIC_ACQUIRE); /* after rt */
    for (; w->at[i] != rt; w->at[i]++)
      if ((!i || TAGAT(rv, w->at[i]) == w->holder) && is_marked(SLOT(rv, w->at[i]))) return i;
  }
  return -1;
}
static int p_answer(acb_t *a, uw arg) {
  answer_wait_t *w = (answer_wait_t *)arg;
  return answer_in(a, w) >= 0 || is_gone(actor_lookup((V)w->holder));
}
static int answer_or_due(acb_t *a, uw arg) { return p_answer(a, arg) || hal_mtime() >= a->wake_at; }

/* The answer to request `id`, which `holder` has: Ok (id, answer), still marked, so
 * that a helper can send it on (sendLinear) as the answer it is; Err "deadline";
 * or receiveFromRes's Err for a holder that has ended. A holder that passed the
 * request on says to whom, and that actor is awaited from then on. An answer with
 * another id is to a request that is over, and is dropped. No request has id 0
 * (Sys.nextId): it asks for the next answer from the holder whatever its id, which
 * is how a caller reads the helper that waits in its place. Only for a holder that
 * runs nothing but the library's own code: any other can have a late answer queued. */
static V a_await(V me, V holder, V id, V dlv) {
  if (fpr_plane_actors) return fpr_plane_actors->await_answer(me, holder, id, dlv);
  acb_t *a = fpr_hart()->current;
  if (!a || actor_value(a) != me) fpr_cpanic("await: not the current actor's handle");
  drop_drain(a); /* as every receive */
  int timed = VAR(dlv) != 0; /* Some deadline */
  uint64_t deadline = timed ? deadline_ticks(FPR_FLD(dlv, 0), "await: deadline must be an Int (ms)") : 0;
  answer_wait_t w = answer_wait(a, holder);
  for (;;) {
    acb_t *s = actor_lookup((V)w.holder);
    int dead = is_gone(s); /* before the queues: receiveFromRes */
    int i = answer_in(a, &w);
    if (i >= 0) {
      V m = take_at(a, w.ch[i], w.at[i]++);
      int answer = ((hdr_t *)m)->var == FPR_ANSWER, ours = FPR_FLD(m, 0) == id;
      if (answer && (ours || id == TAG(0))) return ok_of(m);
      if (!answer && ours) w = answer_wait(a, FPR_FLD(m, 1));
      fpr_arc_decref(m);
    } else if (dead) return dead_of(s);
    else if (!timed) {
      watch_add(a, s);
      block_unless(a, p_answer, (uw)&w, WAIT_ANSWER);
      watch_del(a);
    } else {
      if (hal_mtime() >= deadline) return (V)&recv_deadline;
      park_until(a, p_answer, answer_or_due, (uw)&w, WAIT_ANSWER, s, deadline);
    }
  }
}
/* The answers to requests before `id`, at the front of the queues, are late. Every
 * call drops them before it sends, or a caller that takes no other message would
 * fill its mailbox with them. (An id is a tagged Int: Sys.nextId, in order.) */
static V a_drop_late(V id) {
  if (fpr_plane_actors) return fpr_plane_actors->drop_late(id);
  acb_t *a = fpr_hart()->current;
  for (int i = 0; i < MAXSND; i++) {
    chan_t *c = &a->ch[i];
    if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) { /* slots are claimed in order: only the shared one is left */
      if (i < SHIDX) i = SHIDX - 1;
      continue;
    }
    while (ch_avail(c)) {
      V m = SLOT(__atomic_load_n(&c->rv, __ATOMIC_ACQUIRE), c->rh);
      if (!is_marked(m) || (ISINT(FPR_FLD(m, 0)) && (sw)FPR_FLD(m, 0) >= (sw)id)) break;
      fpr_arc_decref(take_at(a, c, c->rh));
    }
  }
  return V_UNIT;
}
FPR_FN(fpr_g_Handle_x2eanswer, a_answer, 3);
FPR_FN(fpr_g_Handle_x2emoved, a_moved, 3);
FPR_FN(fpr_g_Handle_x2eawait, a_await, 4);
FPR_FN(fpr_g_Handle_x2edropLate, a_drop_late, 1);

/* selective receive by TYPE: next T_RESULT from any channel */
static V a_receive_res(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_res(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("receiveRes: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  for (;;) {
    for (int n = 0; n < MAXSND; n++) {
      int slot = (a->scan + n) % MAXSND;
      chan_t *c = &a->ch[slot];
      if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) {
        if (slot < SHIDX) n += SHIDX - slot - 1;
        continue;
      }
      uint32_t at;
      if (channel_result(c, &at)) return take_at(a, c, at);
    }
    block_unless(a, p_res, 0, WAIT_RESULT);
  }
}

static V a_yield(V me) {
  if (fpr_plane_actors) {
    /* routed: requeue-and-reschedule THROUGH THE PLANE.  Running the
     * local enq here would push the acb through this image's private
     * copy of the backlog/donation machinery -- and a donation would
     * strand it in a steal ring no kernel hart ever reads. */
    fpr_hart_t *h = fpr_hart();
    if (ISINT(me) || actor_lookup(me) != h->current)
      fpr_cpanic("yield: not the current actor's handle");
    fpr_plane_actors->fuel();
    return V_UNIT;
  }
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || actor_lookup(me) != h->current)
    fpr_cpanic("yield: not the current actor's handle");
  TR(h->current, 9);
  enq(h, h->current);
  to_sched();
  return V_UNIT;
}

static V kill_native_actor(acb_t *a);
static V a_kill(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("kill: target is not an actor");
  acb_t *a = actor_lookup(av);
  /* the machine's own actors are not anyone's to kill (SUPERVISION S7):
   * killing actor 0 used to end in the deadlock detector two seconds
   * later.  The log actor is NOT on this list: it is one the program
   * installed, and a dead logger is a case the log path handles
   * (tests/base/logdead.fpr). */
  if (a == &main_acb) fpr_cpanic("kill: actor 0 is the program; it cannot be killed (Sys.exit ends it)");
  if (a == mem_act) fpr_cpanic("kill: the memory actor cannot be killed");
  if (a == __atomic_load_n(&irq_router, __ATOMIC_ACQUIRE)) fpr_cpanic("kill: the interrupt router cannot be killed");
  if (a == tmr_act) fpr_cpanic("kill: the timer actor cannot be killed");
  /* a confined program ends only its own actors (its launcher's, the
   * system's, another program's are not its to end) */
  if (fpr_hart()->current && a->pid != fpr_hart()->current->pid)
    fpr_confined_refuse("kill (an actor outside the program)");
  return kill_native_actor(a);
}

static V kill_native_actor(acb_t *a) {
  FPR_SCHED_EVENT(FPR_SCHED_RACE, fpr_hart()->id, a->id);
  stopped_for(a, "killed"); /* also by itself; one that failed has its reason already */
  if (single_scheduler()) fpr_hart()->bl_ordered_ready = 0;
  uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
  while (st != ST_DEAD &&
         !__atomic_compare_exchange_n(&a->var, &st, ST_DEAD, 0, __ATOMIC_SEQ_CST, __ATOMIC_ACQUIRE)) {}
  FPR_SCHED_EVENT(FPR_SCHED_RACE, fpr_hart()->id, a->id);
  if (a == fpr_hart()->current) {
    /* its own stop does not return, not even when another hart has just stopped it */
    to_sched(); /* never resumed: deq skips DEAD */
    fpr_cpanic("actors: dead actor resumed");
  }
  if (st == ST_DEAD) return V_UNIT; /* already ended */
  /* From here on nobody sends to it, and no hart starts to run it (hart_loop asks
   * again once it has set `running`). One that is running it now goes on until it
   * lets go, and reap tells the watchers then. */
  if (!__atomic_load_n(&a->running, __ATOMIC_SEQ_CST)) actor_gone(a);
  /* A READY actor is on a queue and a RUNNING one returns to its hart loop:
   * both are reaped there.  A BLOCKED one is on no queue, and nothing would
   * ever reap it -- its stack, pool and channel block leaked.  Hand it to
   * its owner hart, as a wake does: only that hart dequeues it, so it has
   * switched out before deq or the backlog scan reaps it (reap is idempotent,
   * and a sleeper's list entry is unlinked by slp_drain). */
  if (st == ST_BLOCKED) ship(a);
  return V_UNIT;
}

/* Only the running actor claims its own mailbox. A second claim could
 * assign another message type even after the first callback returned. */
static V a_claim_mailbox(V dummy) {
  (void)dummy;
  acb_t *a = fpr_hart()->current;
  if (!a || a->mailbox_claimed) return V_FALSE;
  a->mailbox_claimed = 1;
  return V_TRUE;
}
FPR_FN(fpr_g_Handle_x2eclaimMailbox, a_claim_mailbox, 1);

static V a_myself(V dummy) {
  (void)dummy;
  return actor_value(fpr_hart()->current);
}

/* Per-actor layout bytes: the live receiver owns the inline block. Growth
 * publishes under shlock; replaced blocks remain committed until recycle.
 * Deferred bytes describe capacity requested at spawn but not backed yet. */
static V mailbox_bytes(int deferred) {
  acb_t *a = fpr_hart()->current;
  if (!a || !a->ch) return TAG(0);
  uw bytes = deferred ? 0 : sizeof(((chblk_t *)0)->ch) + sizeof(((chblk_t *)0)->shfrom);
  if (!deferred && a->inbox_charges) bytes += INBOX_CHARGES_SIZE;
  fpr_lock(&a->shlock);
  for (int i = 0; i < MAXSND; i++) {
    chan_t *c = &a->ch[i];
    ringv_t *rv = c->rv;
    if (deferred) {
      if (rv->cap < a->mbcap)
        bytes += ring_block_bytes(a->mbcap, i == SHIDX, c->budget_owner != 0, 0);
    } else {
      for (; rv != &c->rv0; rv = rv->old)
        bytes += ring_block_bytes(rv->cap, rv->from != 0, rv->charge != 0, rv->inl != 0);
    }
  }
  fpr_unlock(&a->shlock);
  return TAG((sw)bytes);
}
static V mailbox_committed(V ignored) { (void)ignored; return mailbox_bytes(0); }
static V mailbox_deferred(V ignored) { (void)ignored; return mailbox_bytes(1); }
FPR_FN(fpr_g_Sys_x2emailboxCommittedBytes, mailbox_committed, 1);
FPR_FN(fpr_g_Sys_x2emailboxDeferredBytes, mailbox_deferred, 1);

static V g_hart_id(V d) { (void)d; return TAG((sw)fpr_hart()->id); }
static V g_harts(V d) { (void)d; return TAG((sw)fpr_live_harts); }

static V par_claim_lanes(V requested) {
  /* A local lease is meaningful only when this runtime owns the actors. */
  if (fpr_plane_actors || fpr_current_pid() != 0 || fpr_live_harts < 2 || !ISINT(requested) || UNTAG(requested) < 2) return TAG(1);
  acb_t *none = 0;
  if (!__atomic_compare_exchange_n(&par_owner, &none, fpr_hart()->current, 0,
                                   __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return TAG(1);
  if (par_retired >= PAR_RETIRED_PER_HART * fpr_live_harts) {
    par_release(fpr_hart()->current);
    return TAG(1);
  }
  uw chunks = (uw)UNTAG(requested);
  return TAG((sw)(chunks < fpr_live_harts ? chunks : fpr_live_harts));
}
static V par_claim(V size) {
  return ISINT(size) ? par_claim_lanes(TAG(UNTAG(size) / 128)) : TAG(1);
}
static V par_worker(V slot, V entry) {
  uw hart = (uw)UNTAG(slot);
  if (hart >= fpr_live_harts || fpr_hart()->current != __atomic_load_n(&par_owner, __ATOMIC_ACQUIRE))
    fpr_trap("parMap: invalid worker lease");
  if (par_used[hart]) fpr_trap("parMap: repeated worker slot");
  acb_t *w = par_workers[hart];
  if (!w || __atomic_load_n(&w->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
    if (w) ++par_retired;
    par_workers[hart] = w = actor_lookup(spawn_on(hart, entry, 1));
  }
  par_used[hart] = 1;
  return actor_value(w);
}
static void par_abort_workers(void) {
  for (uw i = 0; i < fpr_live_harts; ++i) {
    if (par_used[i]) {
      acb_t *w = par_workers[i];
      ++par_retired;
      par_workers[i] = 0;
      par_used[i] = 0;
      (void)kill_native_actor(w);
    }
  }
}
static V par_abort(V ignored) {
  (void)ignored;
  if (fpr_hart()->current == __atomic_load_n(&par_owner, __ATOMIC_ACQUIRE)) {
    par_abort_workers();
    par_release(fpr_hart()->current);
  }
  return V_UNIT;
}
static V par_health(V ignored) {
  (void)ignored;
  if (fpr_hart()->current != __atomic_load_n(&par_owner, __ATOMIC_ACQUIRE)) return OK_UNIT;
  for (uw i = 0; i < fpr_live_harts; ++i)
    if (par_used[i] && __atomic_load_n(&par_workers[i]->var, __ATOMIC_ACQUIRE) == ST_DEAD)
      return dead_of(par_workers[i]);
  return OK_UNIT;
}
FPR_FN(fpr_g_Par_x2eworker, par_worker, 2);
FPR_FN(fpr_g_Par_x2eabort, par_abort, 1);
FPR_FN(fpr_g_Par_x2ehealth, par_health, 1);
static V par_finish(V ignored) {
  (void)ignored;
  if (fpr_hart()->current == __atomic_load_n(&par_owner, __ATOMIC_ACQUIRE)) {
    __builtin_memset(par_used, 0, sizeof *par_used * FPR_HART_SLOTS);
    par_release(fpr_hart()->current);
  }
  return V_UNIT;
}
FPR_FN(fpr_g_Par_x2eclaimLanes, par_claim_lanes, 1);
FPR_FN(fpr_g_Par_x2eclaim, par_claim, 1);
FPR_FN(fpr_g_Par_x2efinish, par_finish, 1);

/* scheduler introspection + tuning (docs/2026-10-02-SCHED-MODEL.md) */
static V g_sched_tau(V d) { (void)d; return TAG((sw)__atomic_load_n(&g_tau, __ATOMIC_RELAXED)); }
static V g_sched_set_tau(V n) { __atomic_store_n(&g_tau, (uw)UNTAG(n), __ATOMIC_RELAXED); return V_UNIT; }
static V g_sched_max_wait(V d) {
  (void)d;
  uw maximum = 0;
  for (uw i = 0; i < FPR_HART_SLOTS; i++) {
    uw value = __atomic_load_n(&sched_stats_by_hart[i].max_wait, __ATOMIC_RELAXED);
    if (value > maximum) maximum = value;
  }
  return TAG((sw)maximum);
}
static V g_sched_steals(V d) {
  (void)d;
  uw total = 0;
  for (uw i = 0; i < FPR_HART_SLOTS; i++)
    total += __atomic_load_n(&sched_stats_by_hart[i].steals, __ATOMIC_RELAXED);
  return TAG((sw)total);
}
static V g_sched_set_weight(V av, V w) {
  sw weight = UNTAG(w);
  __atomic_store_n(&(actor_lookup(av))->weight, weight > 0 ? (uw)weight : 1, __ATOMIC_RELAXED);
  return V_UNIT;
}

/* fuel introspection, for /proc */
static V g_fuel_quantum(V d) { (void)d; return TAG(FUEL_QUANTUM); }
static V g_fuel_preempts(V d) {
  (void)d;
  uw t = 0;
  for (int i = 0; i < FPR_HART_SLOTS; i++) t += fpr_harts[i].fuel_preempts;
  return TAG((sw)t);
}

