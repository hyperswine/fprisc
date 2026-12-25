/* ---- the two-tier bounded-latency scheduler (docs/2026-10-02-SCHED-MODEL.md) -----
 *
 * READY actors land in the per-hart BACKLOG (owner-only list) stamped
 * with the machine-wide admission counter g_adm. Admission into the
 * (bounded, FIFO) run queue picks per slot:
 *
 *   AGED TIER (deterministic): if any backlog actor has waited more
 *   than FPR_TAU admissions, the OLDEST such actor is admitted — no
 *   randomness, oldest-first. This tier alone carries the WCET bound:
 *   Wait(a) <= tau + (#earlier-stamped actors) * T_slot.
 *
 *   DEFAULT TIER (weighted random): otherwise a weighted reservoir
 *   pick over acb->weight, driven by a per-hart deterministic LCG.
 *   Randomness here decides only WHO runs among the un-aged — it
 *   shapes expected fairness and touches no worst case.
 *
 * Work stealing is per-hart and the THIEF's act (2026-10-02; it was a
 * global donation ring under one lock): an idle hart walks the other
 * harts' backlogs in turn, from its neighbour on, and takes the oldest
 * unpinned READY entry it finds (stamp preserved: the admission clock is
 * machine-wide).  A backlog is its owner's list, under the owner's own
 * lock, which the thief takes for the take; a backlog past DONATE_HI
 * rings an idle hart's doorbell so a sleeper comes to look.  No global
 * scheduling state remains but the admission clock. */

#ifndef FPR_TAU
#define FPR_TAU 64 /* aging threshold, in machine-wide admissions */
#endif
#ifndef RQ_CAP
#define RQ_CAP 4 /* run-queue admissions per refill batch */
#endif
#define DONATE_HI 4 /* backlog length past which an idle hart is rung */
#ifndef FPR_DIRECT_LOCAL_HANDOFF
#define FPR_DIRECT_LOCAL_HANDOFF 0
#endif
#ifndef FPR_LOCAL_HANDOFF
#define FPR_LOCAL_HANDOFF 2 /* preferred local wakes before a normal admission */
#endif

#ifndef FPR_ORDERED_BACKLOG
#define FPR_ORDERED_BACKLOG 1
#endif
static uw g_tau = FPR_TAU;
static inline int single_scheduler(void) {
  return FPR_NHARTS == 1 || fpr_live_harts == 1;
}
static volatile uw g_adm;      /* machine-wide admission counter (the clock) */
/* Each scheduler owns its slot; readers combine the monotonic maxima. */
static struct {
  uw max_wait;
  uw steals;
  uw activity;
} __attribute__((aligned(64))) FPR_PER_HART(sched_stats_by_hart);

static void backlog_add(fpr_hart_t *h, acb_t *a);
static void ship(acb_t *a);

/* a backlog past DONATE_HI: ring one idle hart so it comes to steal.
 * The publish-then-check order (the entry is on the list under the lock
 * before the idle flags are read) pairs with the thief's idle-then-scan
 * order in hart_loop (Dekker): either the thief's scan sees the entry,
 * or we see its idle flag and raise msip. */
static void offer(fpr_hart_t *h) {
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* pairs with idle publication before steal */
  for (uw i = 0; i < fpr_live_harts; i++)
    if (i != h->id && __atomic_load_n(&fpr_harts[i].idle, __ATOMIC_RELAXED)) { hal_ipi_send(i); break; }
}

/* Only a second scheduler hart can steal from the owner's list.
 * Keep SimpleRisc's explicit recursive-entry diagnostics. */
#if FPR_NHARTS > 1 || defined(FPR_SIMPLE_RISC)
#define FPR_BACKLOG_LOCKED 1
#else
#define FPR_BACKLOG_LOCKED 0
#endif
static inline void backlog_lock(fpr_hart_t *h) {
  if (FPR_BACKLOG_LOCKED) fpr_lock(&h->bl_lock);
}
static inline void backlog_unlock(fpr_hart_t *h) {
  if (FPR_BACKLOG_LOCKED) fpr_unlock(&h->bl_lock);
}

/* Writers serialize under bl_lock. Thieves sample the count before taking
 * that lock, so publish each update atomically without a second locked RMW. */
static uw backlog_resize(fpr_hart_t *h, int delta) {
  uw len = __atomic_load_n(&h->bl_len, __ATOMIC_RELAXED) + delta;
  __atomic_store_n(&h->bl_len, len, __ATOMIC_RELAXED);
  return len;
}

/* take the oldest unpinned READY entry of another hart's backlog.  Only
 * ST_READY entries may cross: a BLOCKED actor left in the backlog is ALSO
 * the target of its waker's re-ship (wake CAS -> xr) -- taking it puts the
 * same acb in two harts' backlogs, and two harts then resume the same
 * context.  And never the victim's current: fuel preemption (and yield)
 * enqueue the RUNNING actor before to_sched() saves its context, so until
 * the victim's loop regains control that entry points at an unsaved
 * context. Read the atomic running marker rather than a racy snapshot of
 * the victim's current pointer. A late wake follows ownership under the
 * admission lock below. The thief holds no lock of its own. */
static acb_t *steal_from(fpr_hart_t *v, uw target) {
  backlog_lock(v);
  acb_t *prev = 0, *a = v->bl_head;
  while (a && (a->pin || __atomic_load_n(&a->running, __ATOMIC_ACQUIRE) ||
               __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_READY)) {
    prev = a;
    a = a->bl_next;
  }
  if (a) {
    if (prev) prev->bl_next = a->bl_next;
    else v->bl_head = a->bl_next;
    if (v->bl_tail == a) v->bl_tail = prev;
    backlog_resize(v, -1);
    a->in_bl = 0;
    a->migrating_ready = 1;
    /* Publish the new owner BEFORE releasing the old owner's admission
     * lock. A wake may still be travelling to that old owner. */
    __atomic_store_n(&a->hart, target, __ATOMIC_RELEASE);
  }
  backlog_unlock(v);
  return a;
}
/* an idle hart's round: the other harts in turn, the neighbour first */
static acb_t *steal(fpr_hart_t *h) {
  uw peers = fpr_live_harts;
  uw victim = h->id;
  for (uw i = 1; i < peers; i++) {
    if (++victim == peers) victim = 0;
    fpr_hart_t *v = &fpr_harts[victim];
    if (!__atomic_load_n(&v->bl_len, __ATOMIC_RELAXED)) continue;
    acb_t *a = steal_from(v, h->id);
    if (a) {
      uw *steals = &sched_stats_by_hart[h->id].steals;
      __atomic_store_n(steals, __atomic_load_n(steals, __ATOMIC_RELAXED) + 1, __ATOMIC_RELAXED);
      return a;
    }
  }
  return 0;
}

static void backlog_add(fpr_hart_t *h, acb_t *a) {
  backlog_lock(h);
  /* A BLOCKED entry can become READY while its wake is in flight. If a
   * thief takes that entry, the late wake must follow it, not admit a
   * second copy on the old hart. The owner check and insertion share the
   * same lock as the thief's unlink/ownership publication. */
  if (__atomic_load_n(&a->hart, __ATOMIC_ACQUIRE) != h->id) {
    backlog_unlock(h);
    ship(a);
    return;
  }
  if (a->in_bl || a->in_rq) {
    TR(a, 13);
    backlog_unlock(h);
    return;
  } /* already listed: one entry is the invariant */
  if (h->bl_ordered_ready && (a->prio || a->migrating_ready ||
      __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_READY))
    h->bl_ordered_ready = 0;
  a->in_bl = 1;
  TR(a, 4);
  /* A forwarded wake may insert the stolen actor before the thief does.
   * The first insertion consumes the carried stamp in either ordering. */
  if (!a->migrating_ready) a->ready_at = __atomic_load_n(&g_adm, __ATOMIC_RELAXED);
  a->migrating_ready = 0;
  a->bl_next = 0;
  if (h->bl_tail) h->bl_tail->bl_next = a;
  else h->bl_head = a;
  h->bl_tail = a;
  uw len = backlog_resize(h, 1);
  backlog_unlock(h);
  if (len > DONATE_HI && !single_scheduler()) offer(h);
}

/* one O(backlog) scan: unlink DEAD/BLOCKED, find the oldest aged actor,
 * and run the weighted reservoir over the rest in the same pass */
static void backlog_cycle(fpr_hart_t *h) {
  /* the list walked longer than any list can be: name the ring */
  char buf[96], *p = buf, *e = buf + sizeof buf - 1;
  dl_put(&p, e, "backlog cycle on hart "); dl_num(&p, e, h->id);
  dl_put(&p, e, " len "); dl_num(&p, e, __atomic_load_n(&h->bl_len, __ATOMIC_RELAXED)); dl_put(&p, e, ":");
  acb_t *a = h->bl_head;
  for (int i = 0; a && i < 12; i++, a = a->bl_next) { dl_put(&p, e, " "); dl_num(&p, e, a->id); }
  *p = 0;
  dl_out(buf, (uw)(p - buf));
  fpr_cpanic("actors: backlog list is cyclic");
}
/* Compose n ordinary lottery draws modulo the native unsigned word. */
static uw advance_lottery(uw state, uw n) {
  uw mul = 1103515245u, add = 12345u;
  while (n) {
    if (n & 1) state = state * mul + add;
    add *= mul + 1;
    mul *= mul;
    n >>= 1;
  }
  return state;
}
static acb_t *select_backlog(fpr_hart_t *h) {
retry:
  /* Only the owner inserts here; remote arrivals wait in xr until drain.
   * A thief can make a nonempty observation stale only by removing work. */
  if (!__atomic_load_n(&h->bl_len, __ATOMIC_RELAXED)) {
    h->wake_hint = 0;
    h->handoff_run = 0;
    return 0;
  }
  backlog_lock(h); /* a thief may be walking this list */
#ifdef FPR_COST_PROBE
  uint64_t locked_at = FPR_BACKLOG_LOCKED ? FPR_PROBE_NOW() : 0;
#endif
  acb_t *prev = 0, *a = h->bl_head;
  acb_t *aged = 0, *aged_prev = 0;
  acb_t *pick = 0, *pick_prev = 0;
  /* Only the owning thread writes this hint. A steal/stale wake can make
   * it miss; match it against live backlog entries, never dereference it.
   * Consume once, including when aging or the handoff budget overrides it. */
  acb_t *hint = h->wake_hint, *local = 0, *local_prev = 0;
  h->wake_hint = 0;
  /* A sole ready candidate wins every tier. Its tier only affects the
   * handoff budget when a matching hint can actually be consumed. */
  if (a && !a->bl_next && __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_READY) {
    int handoff = hint == a && !a->prio && h->handoff_run < FPR_LOCAL_HANDOFF &&
        __atomic_load_n(&g_adm, __ATOMIC_RELAXED) - a->ready_at <=
        __atomic_load_n(&g_tau, __ATOMIC_RELAXED);
    h->handoff_run = handoff ? h->handoff_run + 1 : 0;
    h->lcg = h->lcg * 1103515245u + 12345u;
    TR(a, 5);
    h->bl_head = h->bl_tail = 0;
    __atomic_store_n(&h->bl_len, 0, __ATOMIC_RELAXED);
    a->in_bl = 0;
    h->bl_ordered_ready = FPR_ORDERED_BACKLOG && single_scheduler();
#ifdef FPR_COST_PROBE
    if (FPR_BACKLOG_LOCKED) FPR_COST_ADD(h, sched_lock_ns, FPR_PROBE_NOW() - locked_at);
    FPR_COST_ADD(h, sched_scanned, 1);
#endif
    backlog_unlock(h);
    return a;
  }
  /* Backlog insertion uses this lock. All its stamps therefore precede
   * this snapshot, including stamps retained when an actor migrated. */
  uw now = __atomic_load_n(&g_adm, __ATOMIC_RELAXED);
  uw tau = __atomic_load_n(&g_tau, __ATOMIC_RELAXED);
  uw total = 0, walked = 0;
  int ordered = FPR_ORDERED_BACKLOG && single_scheduler();
  if (!FPR_SCHED_RANKED && ordered && h->bl_ordered_ready && a && now - a->ready_at > tau &&
      __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_READY) {
    /* On a single hart no thief or remote actor can invalidate the scan.
     * Ordinary insertions append the current timestamp. An aged head wins
     * every lottery tie, so account for the draws without visiting peers. */
    aged = a;
    h->lcg = advance_lottery(h->lcg, h->bl_len);
    walked = 1;
    a = 0;
  }
  int removed = 0;
  acb_t *ranked = 0, *ranked_prev = 0; /* a probe's choice (sched_probe.h) */
  uw highest = 0;
  while (a) {
    if (++walked > 1000000) backlog_cycle(h);
    acb_t *nx = a->bl_next;
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    if (st != ST_READY) {
      /* unlink; DEAD reaps, BLOCKED re-ships on its real wake */
      TR(a, 6);
      if (prev) prev->bl_next = nx; else h->bl_head = nx;
      if (h->bl_tail == a) h->bl_tail = prev;
      ++removed;
      a->in_bl = 0;
      if (st == ST_DEAD) {
        /* Teardown may wake the memory actor on this hart, re-entering
         * backlog_add. Unlock first, then restart: admissions/steals can
         * invalidate every saved list link while cleanup runs. */
#ifdef FPR_COST_PROBE
        if (FPR_BACKLOG_LOCKED) FPR_COST_ADD(h, sched_lock_ns, FPR_PROBE_NOW() - locked_at);
        FPR_COST_ADD(h, sched_scanned, walked);
#endif
        backlog_resize(h, -removed);
        backlog_unlock(h);
        reap(a);
        goto retry;
      }
      a = nx;
      continue;
    }
    uw rank = FPR_SCHED_RANK(h->id, a->id);
    if (rank > highest) { highest = rank; ranked = a; ranked_prev = prev; }
    uw age = now - a->ready_at;
    if (ordered && (a->prio || (prev && age > now - prev->ready_at))) ordered = 0;
    if (a->prio || age > tau) {
      /* Equal priority actors keep list order. Unsigned age comparisons
       * also order ordinary entries whose stamps straddle clock wrap. */
      if (!aged || (a->prio && !aged->prio) ||
          (!a->prio && !aged->prio && age > now - aged->ready_at)) {
        aged = a;
        aged_prev = prev;
      }
    }
    /* One draw per ready actor, including those scanned after aging
     * has decided the class. Later admissions depend on this state. */
    h->lcg = h->lcg * 1103515245u + 12345u;
    /* A valid handoff outranks every weighted candidate. Once found,
     * keep scanning for aging, priority and stale entries, but skip the
     * remaining weight loads and divisions. Keep the draw above so the
     * generator state for the next admission stays identical. */
    if (!aged && !local && a == hint && h->handoff_run < FPR_LOCAL_HANDOFF) {
      local = a;
      local_prev = prev;
    }
    if (!aged && !local) {
      uw weight = __atomic_load_n(&a->weight, __ATOMIC_RELAXED);
      if (!weight) weight = 1;
      /* A shifted draw is below an overflowing mathematical sum. */
      if (__builtin_add_overflow(total, weight, &total)) total = (uw)-1;
      if (!pick || (h->lcg >> 16) % total < weight) { pick = a; pick_prev = prev; }
    }
    prev = a;
    a = nx;
  }
  h->bl_ordered_ready = ordered;
  int handoff = !aged && local && h->handoff_run < FPR_LOCAL_HANDOFF;
  acb_t *sel = aged ? aged : handoff ? local : pick;
  acb_t *sp = aged ? aged_prev : handoff ? local_prev : pick_prev;
  if (ranked) { sel = ranked; sp = ranked_prev; handoff = 0; }
  h->handoff_run = handoff ? h->handoff_run + 1 : 0;
  if (sel) {
    TR(sel, 5);
    if (sp) sp->bl_next = sel->bl_next; else h->bl_head = sel->bl_next;
    if (h->bl_tail == sel) h->bl_tail = sp;
    ++removed;
    sel->in_bl = 0;
  }
  /* Thieves use the unlocked count only as a hint. Publish the exact
   * length once before handing the list to the next lock holder. */
  if (removed) backlog_resize(h, -removed);
#ifdef FPR_COST_PROBE
  if (FPR_BACKLOG_LOCKED) FPR_COST_ADD(h, sched_lock_ns, FPR_PROBE_NOW() - locked_at);
  FPR_COST_ADD(h, sched_scanned, walked);
#endif
  backlog_unlock(h);
  return sel;
}

#ifdef FPR_COST_PROBE
void fpr_scheduler_scan_costs(uint64_t *entries, uint64_t *held_ns) {
  *entries = 0;
  *held_ns = 0;
  for (uw i = 0; i < fpr_live_harts; i++) {
    *entries += __atomic_load_n(&fpr_harts[i].sched_scanned, __ATOMIC_RELAXED);
    *held_ns += __atomic_load_n(&fpr_harts[i].sched_lock_ns, __ATOMIC_RELAXED);
  }
}
void fpr_scheduler_costs(uint64_t *admissions, uint64_t *selection, uint64_t *clock) {
  uint64_t count = 0, select_ns = 0, clock_ns = 0;
  for (uw i = 0; i < fpr_live_harts; i++) {
    fpr_hart_t *h = &fpr_harts[i];
    count += __atomic_load_n(&h->sched_admissions, __ATOMIC_RELAXED);
    select_ns += __atomic_load_n(&h->sched_select_ns, __ATOMIC_RELAXED);
    clock_ns += __atomic_load_n(&h->sched_clock_ns, __ATOMIC_RELAXED);
  }
  *admissions = count;
  *selection = select_ns;
  *clock = clock_ns;
}
#endif

/* admit up to RQ_CAP backlog actors into the FIFO run queue */
static acb_t *refill(fpr_hart_t *h) {
  while (h->rq_len < RQ_CAP) {
#ifdef FPR_COST_PROBE
    uint64_t select_start = FPR_PROBE_NOW();
#endif
    acb_t *a = select_backlog(h);
    if (!a) return 0;
#ifdef FPR_COST_PROBE
    uint64_t selected = FPR_PROBE_NOW();
#endif
    uw adm;
    if (single_scheduler()) {
      /* Only refill advances the clock. With one scheduler there is no
       * competing writer, even when a host thread posts a wake. */
      adm = __atomic_load_n(&g_adm, __ATOMIC_RELAXED) + 1;
      __atomic_store_n(&g_adm, adm, __ATOMIC_RELAXED);
    } else {
      adm = __atomic_add_fetch(&g_adm, 1, __ATOMIC_RELAXED);
    }
#ifdef FPR_COST_PROBE
    uint64_t advanced = FPR_PROBE_NOW();
    FPR_COST_ADD(h, sched_select_ns, selected - select_start);
    FPR_COST_ADD(h, sched_clock_ns, advanced - selected);
    FPR_COST_ADD(h, sched_admissions, 1);
#endif
    uw wait = adm - a->ready_at;
    uw *maximum = &sched_stats_by_hart[h->id].max_wait;
    if (wait > __atomic_load_n(maximum, __ATOMIC_RELAXED))
      __atomic_store_n(maximum, wait, __ATOMIC_RELAXED);
    /* With an empty FIFO, the last admission is also the next dequeue.
     * A peer may remove backlog entries but only the owner inserts them.
     * Keep hinted dispatch subject to its existing build option. */
    if (!h->rq_head && (!h->handoff_run || FPR_DIRECT_LOCAL_HANDOFF) &&
        !__atomic_load_n(&h->bl_len, __ATOMIC_RELAXED)) {
      if (a->in_rq) fpr_cpanic("actors: run queue double entry");
      if (RQ_CAP > 1) h->handoff_run = 0;
      return a;
    }
    /* Only this hart links or pops its FIFO. refill sets membership on
     * every insertion and deq clears it on every removal. A thief can
     * transfer backlog entries only, never a queued entry. */
    if (a->in_rq) fpr_cpanic("actors: run queue double entry");
    a->next = 0;
    a->in_rq = 1;
    if (h->rq_tail) h->rq_tail->next = a;
    else h->rq_head = a;
    h->rq_tail = a;
    h->rq_len++;
  }
  return 0;
}

static void enq(fpr_hart_t *h, acb_t *a) { backlog_add(h, a); }

static acb_t *deq(fpr_hart_t *h) {
  acb_t *a = refill(h);
  while (a || h->rq_head) {
    if (!a) {
      a = h->rq_head;
      h->rq_head = a->next;
      if (!h->rq_head) h->rq_tail = 0;
      h->rq_len--;
      a->in_rq = 0;
    }
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    /* skip stale entries: DEAD forever; BLOCKED re-ships on real wake */
    if (st == ST_DEAD) reap(a); /* slab refactor: reclaim off its stack */
    if (st == ST_READY) { TR(a, 7); return a; }
    TR(a, 8);
    a = 0;
  }
  return 0;
}

/* ---- device interrupts -> actor messages ----------------------------
 * The no-trap model's last mile: a device source bound with
 * Sys.irqBind is claimed-and-masked by the IRQ HART's loop
 * (hal_irq_claim, plic.c on virt; weak no-ops on hosts, where
 * "interrupts" are the host tier's poll loops) and delivered to its
 * actor as a PLAIN INT message -- copy-free, allocation-free, safe
 * from scheduler context.  The actor services the device and re-arms
 * with Sys.irqAck.  Only the BOUND actor is interrupted; everything
 * downstream of it sees ordinary messages it chooses to send.
 *
 * ALL interrupts land on an AUXILIARY hart: fpr_irq_hart is the last
 * live hart (0 only when the machine has one), so MEIP/MTIP servicing
 * never preempts the prime hart's latency-sensitive work -- the bound
 * actor still runs wherever the scheduler puts it (deliveries are
 * ordinary cross-hart sends). */
uw fpr_irq_hart; /* set in fpr_actors_init, after fpr_live_harts is final */

__attribute__((weak)) void hal_irq_open(uw src) { (void)src; }
__attribute__((weak)) sw hal_irq_claim(void) { return 0; }
__attribute__((weak)) void hal_irq_ack(uw src) { (void)src; }

/* Which actor a source belongs to is FP-RISC: the router in
 * core/prelude.fpr keeps the table (any number of sources, no capacity
 * here) and implements Sys.irqBind / Sys.irqUnbind.  C keeps the
 * mechanism: claim on the irq hart, post the source to the ONE installed
 * router, and the primitives the router and binders need.  A delivery
 * still reaches the bound actor on irq_src_key's channel, so a binder
 * waiting for the router's reply never takes an interrupt for it. */
static acb_t *irq_router;      /* installed once (Sys.irqInstall); never replaced */
static volatile int irq_bound; /* gate: keep the hot loop MMIO-free until a router exists */
static uw irq_src_key;         /* the deliveries' stable channel key */

static acb_t *want_actor(V av, const char *who) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap(who);
  return actor_lookup(av);
}
/* Sys.irqInstall a -> Bool: make a THE router; False if one already is */
static V a_irq_install(V av) {
  fpr_confined_refuse("Sys.irqInstall (the interrupt router)");
  acb_t *a = want_actor(av, "Sys.irqInstall: not an actor");
  acb_t *none = 0;
  if (!__atomic_compare_exchange_n(&irq_router, &none, a, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST))
    return V_FALSE;
  __atomic_store_n(&irq_bound, 1, __ATOMIC_RELEASE);
  return V_TRUE;
}
/* Sys.irqRouter () -> the router, or 0 before one is installed */
static V a_irq_router(V u) {
  (void)u;
  fpr_confined_refuse("Sys.irqRouter (the interrupt router)");
  acb_t *r = __atomic_load_n(&irq_router, __ATOMIC_ACQUIRE);
  return r ? (V)r : TAG(0);
}
/* Sys.irqOpen src: let the device raise it (the router, at bind) */
static V a_irq_open(V srcv) {
  fpr_confined_refuse("Sys.irqOpen (a hardware interrupt)");
  if (!ISINT(srcv) || UNTAG(srcv) < 1) fpr_cpanic("Sys.irqOpen: a source is an Int >= 1");
  hal_irq_open((uw)UNTAG(srcv));
  return V_UNIT;
}
/* Sys.irqDeliver a src -> Result Unit String: the router hands a claimed
 * source to its actor on the deliveries' channel; a full mailbox refuses
 * (the router retries), a dead actor is "dead actor", as `send` says */
static V a_irq_deliver(V av, V srcv) {
  fpr_confined_refuse("Sys.irqDeliver (a hardware interrupt)");
  want_actor(av, "Sys.irqDeliver: not an actor");
  return fpr_send_as((uw)&irq_src_key, av, srcv);
}
/* Sys.irqTarget n: mark (n != 0) or unmark the CALLER as waiting on a
 * device, which the deadlock detector counts as a way to be woken.  Only
 * the running actor changes its own flag: the blocking path counts it
 * around a block. */
static V a_irq_target(V n) {
  if (!ISINT(n)) fpr_trap("Sys.irqTarget: not an Int");
  fpr_hart()->current->irq_target = UNTAG(n) != 0;
  return V_UNIT;
}
static V a_irq_ack(V irqv) {
  fpr_confined_refuse("Sys.irqAck (a hardware interrupt)");
  if (!ISINT(irqv)) fpr_cpanic("Sys.irqAck: irq must be an Int");
  hal_irq_ack((uw)UNTAG(irqv));
  return V_UNIT;
}
FPR_FN(fpr_g_Sys_x2eirqInstall, a_irq_install, 1);
FPR_FN(fpr_g_Sys_x2eirqRouter, a_irq_router, 1);
FPR_FN(fpr_g_Sys_x2eirqOpen, a_irq_open, 1);
FPR_FN(fpr_g_Sys_x2eirqDeliver, a_irq_deliver, 2);
FPR_FN(fpr_g_Sys_x2eirqTarget, a_irq_target, 1);
FPR_FN(fpr_g_Sys_x2eirqAck, a_irq_ack, 1);

uw fpr_irq_unrouted; /* claims the router could not take: acked back to the device, counted */
static void irq_drain(fpr_hart_t *h) {
  if (h->id != fpr_irq_hart || !__atomic_load_n(&irq_bound, __ATOMIC_ACQUIRE)) return;
  acb_t *r = __atomic_load_n(&irq_router, __ATOMIC_ACQUIRE);
  for (;;) {
    sw s = hal_irq_claim(); /* claims AND masks: no same-source spin */
    if (!s) return;
    /* a plain Int: copy-free and allocation-free from scheduler context.
     * A source nobody bound is dropped by the router and stays masked. */
    if (!fpr_sent(fpr_send_as((uw)&irq_src_key, (V)r, TAG(s)))) {
      /* the router's ring could not grow (or the router has ended): the
       * claim must not be lost with the source masked for good.  Ack it
       * so the device raises it again, count it, and leave this pass --
       * a level source would be re-claimed at once and spin here. */
      hal_irq_ack((uw)s);
      __atomic_add_fetch(&fpr_irq_unrouted, 1, __ATOMIC_RELAXED);
      return;
    }
  }
}

/* ---- the CLINT timer -> actor messages ------------------------------
 * The same bridge for TIME: Timer.qa binds itself (Sys.timerBind, which
 * answers whether the machine HAS a hardware timer -- 0 on hosts, whose
 * Timer.qa falls back to sleeper children) and arms ONE deadline at a
 * time (Sys.timerArm, a DELTA in CLINT ticks; the service serializes
 * its pending set and always arms the nearest).  The irq hart's loop
 * compares mtime against the armed deadline and, once due, delivers a
 * bare Int message -- the actor pops everything due, notifies the
 * waiters' mailboxes (backlog -> ready under the scheduler's admission
 * bounds), and re-arms.  mtimecmp is per-hart, so the detector's
 * DETECT_TICKS pacing on hart 0 never collides with this unless the
 * machine is single-hart -- there tmr_wfi_arm just refuses to arm
 * LATER than the detector's next sample, and the due check runs every
 * loop pass either way. */
#ifndef FPR_SCHED_PROBE
__attribute__((weak)) uint64_t hal_mtime(void) { return 0; }
#endif
__attribute__((weak)) int hal_timer_native(void) { return 0; }

static acb_t *tmr_act;
static volatile uint64_t tmr_deadline; /* absolute mtime; 0 = unarmed */
/* A 64-bit deadline on a 32-bit machine: rv32 has no 64-bit atomics (a load
 * or store is two words, and a reader could see half of each).  A lock there;
 * the plain atomic where the word is 64 bits. */
#if UINTPTR_MAX > 0xffffffffu
static uint64_t tmr_dl_get(void) { return __atomic_load_n(&tmr_deadline, __ATOMIC_ACQUIRE); }
static void tmr_dl_set(uint64_t v) { __atomic_store_n(&tmr_deadline, v, __ATOMIC_RELEASE); }
#else
static fpr_lock_t tmr_dl_lock;
static uint64_t tmr_dl_get(void) { fpr_lock(&tmr_dl_lock); uint64_t v = tmr_deadline; fpr_unlock(&tmr_dl_lock); return v; }
static void tmr_dl_set(uint64_t v) { fpr_lock(&tmr_dl_lock); tmr_deadline = v; fpr_unlock(&tmr_dl_lock); }
#endif
static volatile int tmr_bound;
static uw tmr_src_key;

static V a_timer_bind(V av) {
  fpr_confined_refuse("Sys.timerBind (the timer service)");
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("Sys.timerBind: target is not an actor");
  tmr_act = actor_lookup(av);
  __atomic_store_n(&tmr_bound, 1, __ATOMIC_RELEASE);
  return TAG((sw)hal_timer_native());
}
static V a_timer_arm(V dv) {
  fpr_confined_refuse("Sys.timerArm (the machine's timer)");
  if (!ISINT(dv) && !(dv && TID(dv) == T_BIGINT)) fpr_cpanic("Sys.timerArm: delta must be an Int (CLINT ticks)");
  uint64_t d = fpr_count_of_int(dv), now = hal_mtime();
  if (d < 1) d = 1; /* already due: fire on the next drain pass */
  tmr_dl_set(d > UINT64_MAX - now ? UINT64_MAX : now + d);
  if (fpr_hart()->id != fpr_irq_hart)
    hal_ipi_send(fpr_irq_hart); /* wake it to re-arm its mtimecmp */
  return V_UNIT;
}
FPR_FN(fpr_g_Sys_x2etimerBind, a_timer_bind, 1);
FPR_FN(fpr_g_Sys_x2etimerArm, a_timer_arm, 1);

static void tmr_drain(fpr_hart_t *h) {
  if (h->id != fpr_irq_hart || !__atomic_load_n(&tmr_bound, __ATOMIC_ACQUIRE)) return;
  uint64_t dl = tmr_dl_get();
  if (!dl || hal_mtime() < dl) return;
  if (h->id != 0) hal_timer_park(h->id); /* else MTIP pends forever (hart
                                          * 0's detector re-arms its own) */
  /* the deadline is cleared only once the tick is queued: a refused send
   * (the service's ring could not grow) leaves it due, and the next pass
   * delivers it -- Timer.qa re-arms only on a tick it received, so a
   * dropped one was a stalled timer service until the next arm */
  if (fpr_sent(fpr_send_as((uw)&tmr_src_key, (V)tmr_act, TAG((sw)(dl & 0x3FFFFFFFFFFFFFFFull)))))
    tmr_dl_set(0);
}

static void slp_drain(fpr_hart_t *h);   /* the parked sleep, below block_unless */
static void slp_wfi_arm(fpr_hart_t *h);

/* Local shipments enqueue directly, so the diagonal ring is always empty. */
static int incoming_pending(fpr_hart_t *h) {
  for (uw s = 0; s < fpr_live_harts; s++) {
    if (s == h->id) continue;
    xring_t *x = &XR(s, h->id);
    if (__atomic_load_n(&x->rt, __ATOMIC_ACQUIRE) != x->rh) return 1;
  }
  return __atomic_load_n(&xov[h->id].head, __ATOMIC_ACQUIRE) != 0;
}

static void drain_admit(fpr_hart_t *h, acb_t *a) {
  TR(a, 3);
#ifdef FPR_COST_PROBE
  if (a->probe_shipped) {
    uint64_t now = FPR_PROBE_NOW();
    FPR_COST_ADD(h, xl_drain_n, 1);
    FPR_COST_ADD(h, xl_drain_ns, now - a->probe_shipped);
    a->probe_shipped = 0;
    a->probe_drained = now;
  }
#endif
  enq(h, a);
}

static void drain(fpr_hart_t *h) {
  for (uw s = 0; s < fpr_live_harts; s++) {
    if (s == h->id) continue;
    xring_t *x = &XR(s, h->id);
    uint32_t rt = __atomic_load_n(&x->rt, __ATOMIC_ACQUIRE);
    uint32_t head = __atomic_load_n(&x->rh, __ATOMIC_RELAXED);
    while (head != rt) {
      acb_t *batch[8];
      uint32_t count = rt - head;
      if (count > 8) count = 8;
      for (uint32_t i = 0; i < count; i++)
        batch[i] = x->ring[(uint32_t)(head + i) % XCAP];
      head += count;
      /* Return the slots before admission can forward work to a peer. */
      __atomic_store_n(&x->rh, head, __ATOMIC_RELEASE);
      for (uint32_t i = 0; i < count; i++) drain_admit(h, batch[i]);
    }
  }
  /* then what overflowed full rings: take the whole stack and admit it in
   * push order (the rings came first: everything on them was pushed before
   * the push that found its ring full) */
  if (__atomic_load_n(&xov[h->id].head, __ATOMIC_RELAXED)) {
    acb_t *l = __atomic_exchange_n(&xov[h->id].head, (acb_t *)0, __ATOMIC_ACQUIRE), *order = 0;
    while (l) { acb_t *n = l->x_next; l->x_next = order; order = l; l = n; }
    while (order) { acb_t *n = order->x_next; order->x_next = 0; drain_admit(h, order); order = n; }
  }
}

/* ship a runnable actor to its owner hart's queue */
static void ship(acb_t *a) {
  fpr_hart_t *h = fpr_hart();
  uw target = __atomic_load_n(&a->hart, __ATOMIC_ACQUIRE);
  __atomic_fetch_add(&sched_stats_by_hart[h->id].activity, 1, __ATOMIC_RELAXED);
  if (target == h->id) {
    FPR_COST_ADD(h, xs_lship_n, 1);
    enq(h, a);
  } else {
#ifdef FPR_COST_PROBE
    uint64_t s0 = FPR_PROBE_NOW();
    a->probe_shipped = s0;
#endif
    xpush(h->id, target, a); /* publish the work... */
#ifdef FPR_COST_PROBE
    uint64_t s1 = FPR_PROBE_NOW();
#endif
    /* Pair with the idle publication and final ring check before sleep.
     * A busy destination drains its rings on return to the scheduler. */
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    int ring_idle = __atomic_load_n(&fpr_harts[target].idle, __ATOMIC_RELAXED);
    if (ring_idle) hal_ipi_send(target);
#ifdef FPR_COST_PROBE
    uint64_t s2 = FPR_PROBE_NOW();
    FPR_COST_ADD(h, xs_xship_n, 1);
    if (ring_idle) FPR_COST_ADD(h, xs_ipi_n, 1);
    FPR_COST_ADD(h, xs_xpush_ns, s1 - s0);
    FPR_COST_ADD(h, xs_ipi_ns, s2 - s1);
#endif
  }
}

/* ---- the hart loop ----------------------------------------------------
 * Runs on the boot stack.  Every actor's block/yield/death switches back
 * here; picking the next actor switches out.  Hart 0 moonlights as the
 * deadlock detector. */
#ifndef DETECT_TICKS
#define DETECT_TICKS 300000 /* 30 ms of CLINT time between detector samples */
#endif
#ifndef DETECT_QUIET
#define DETECT_QUIET 8      /* consecutive silent samples before declaring */
#endif
#ifndef DETECT_WINDOW
#define DETECT_WINDOW 20000000ull /* AND at least this much CLINT time quiet
                                   * (2 s at 10 MHz): on hosts the sample
                                   * pacing timer is a no-op and the idle
                                   * pass is a 200 us poll, so a count of
                                   * passes alone declared a deadlock after
                                   * ~1.6 ms of lull -- with a cross-hart
                                   * wake still in flight */
#endif

/* going to sleep on the irq hart: make mtimecmp pop the wfi AT the
 * armed timer deadline.  When the irq hart is also hart 0 (single-hart
 * machine) the detector just armed DETECT_TICKS ahead -- only arm over
 * it for a SOONER deadline, so detector pacing is never stretched. */
static void tmr_wfi_arm(fpr_hart_t *h) {
  if (h->id != fpr_irq_hart || !__atomic_load_n(&tmr_bound, __ATOMIC_ACQUIRE)) return;
  uint64_t dl = tmr_dl_get();
  if (!dl) return;
  uint64_t now = hal_mtime();
  uint64_t delta = dl > now ? dl - now : 1;
  if (h->id == 0 && delta > DETECT_TICKS) return;
  hal_timer_arm(h->id, delta);
}

/* process-loading (docs/PROCESS-LOADING.md): a dynamically loaded app
 * runs its OWN instance of this whole file (a separate compiled image,
 * fpr_process_entry.c calls fpr_hart_main directly instead of crt0
 * doing the machine-wide boot dance). Its actor-0 completion needs to
 * RETURN to the C caller (the loader) instead of halting the machine
 * -- fpr_exit does the latter, unconditionally, which would be wrong
 * here. fpr_is_process / fpr_process_done / fpr_process_result reuse
 * the EXISTING to_sched()/ctx_switch machinery (already exercised by
 * every block/yield/fuel-exhaustion path) rather than inventing a
 * second control-transfer mechanism: setting fpr_process_done just
 * makes hart_loop's normal loop condition fail, so it returns like any
 * other C function -- no extra ctx_switch, no unwinding trick needed.
 * Both flags are 0 forever for a normal machine boot: zero behavior
 * change there. */
volatile int fpr_is_process = 0;
volatile int fpr_process_done = 0;
static V fpr_process_result;

/* the deadlock's last words: every parked actor, what it waits for, and
 * what it already holds -- the runtime names the cycle instead of the
 * program guessing at it */
extern void hal_putc(char c); /* the raw console: the log ring's echo is rate-limited */
static void dl_out(const char *b, uw n) { for (uw i = 0; i < n; i++) hal_putc(b[i]); hal_putc('\n'); }
static void dl_put(char **p, const char *e, const char *str) { while (*str && *p < e) *(*p)++ = *str++; }
static void dl_num(char **p, const char *e, uw u) {
  char d[24]; int i = 23; d[i] = 0;
  if (!u) d[--i] = '0';
  while (u) { d[--i] = '0' + (u % 10); u /= 10; }
  dl_put(p, e, d + i);
}
/* <sys/wait.h> defines WAIT_ANY as a macro (macOS, glibc), and a harness that
 * includes this file after it (tests/check_actor_claim.py) stopped compiling */
#undef WAIT_ANY
enum wait_kind { WAIT_ANY = 1, WAIT_FROM, WAIT_RESULT, WAIT_ANSWER };
static void deadlock_dump(void) {
  for (acb_t *a = g_all; a; a = a->all_nx) {
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    char buf[128], *p = buf, *e = buf + sizeof buf - 1;
    dl_put(&p, e, "dl: actor "); dl_num(&p, e, a->id);
    dl_put(&p, e, " hart "); dl_num(&p, e, a->hart);
    dl_put(&p, e, a->pin ? " pinned" : " free");
    dl_put(&p, e, st == ST_DEAD ? " DEAD" : (st == ST_READY ? " READY" : " BLOCKED"));
    if (st == ST_BLOCKED) {
      static const char *const waits[] = {" waits any", " waits any", " waits from ", " waits res", " waits for the answer of "};
      dl_put(&p, e, waits[a->wait_kind]);
      if (a->wait_kind == WAIT_FROM) dl_num(&p, e, actor_lookup(a->wait_arg)->id);
      if (a->wait_kind == WAIT_ANSWER) dl_num(&p, e, actor_lookup(*(uw *)a->wait_arg)->id); /* answer_wait_t: the holder first */
    }
    uw held = 0;
    if (a->ch) for (int i = 0; i < MAXSND; i++) if (a->ch[i].sender) held += ch_count(&a->ch[i]);
    dl_put(&p, e, " holds "); dl_num(&p, e, held);
    dl_put(&p, e, " roots "); dl_num(&p, e, a->rx.n); /* received roots of its current turn */
    dl_put(&p, e, " parent "); dl_num(&p, e, a->parent);
    *p = 0;
    dl_out(buf, (uw)(p - buf));
    { /* the last 16 transitions, oldest first: site.hart */
      char tb[128], *q = tb, *te = tb + sizeof tb - 1;
      dl_put(&q, te, "   trace:");
      uw n = a->tr_i < 16 ? a->tr_i : 16;
      for (uw i = 0; i < n; i++) {
        uint8_t c = a->tr[(a->tr_i - n + i) % 16];
        dl_put(&q, te, " "); dl_num(&q, te, c / 8); dl_put(&q, te, "."); dl_num(&q, te, c % 8);
      }
      *q = 0;
      dl_out(tb, (uw)(q - tb));
    }
  }
  for (uw sx = 0; sx < fpr_live_harts; sx++)
    for (uw dx = 0; dx < fpr_live_harts; dx++) {
      xring_t *x = &XR(sx, dx);
      if (x->rt == x->rh) continue;
      char buf[64], *p = buf, *e = buf + sizeof buf - 1;
      dl_put(&p, e, "dl: xring "); dl_num(&p, e, sx); dl_put(&p, e, "->"); dl_num(&p, e, dx);
      dl_put(&p, e, " rt "); dl_num(&p, e, x->rt); dl_put(&p, e, " rh "); dl_num(&p, e, x->rh);
      dl_put(&p, e, " head actor "); dl_num(&p, e, x->ring[x->rh % XCAP]->id);
      *p = 0;
      dl_out(buf, (uw)(p - buf));
    }
  for (uw dx = 0; dx < fpr_live_harts; dx++) {
    acb_t *o = __atomic_load_n(&xov[dx].head, __ATOMIC_ACQUIRE);
    if (!o) continue;
    char buf[80], *p = buf, *e = buf + sizeof buf - 1;
    dl_put(&p, e, "dl: xoverflow ->"); dl_num(&p, e, dx);
    dl_put(&p, e, " top actor "); dl_num(&p, e, o->id);
    dl_put(&p, e, " overflows "); dl_num(&p, e, __atomic_load_n(&xov_pushes, __ATOMIC_RELAXED));
    *p = 0;
    dl_out(buf, (uw)(p - buf));
  }
  for (uw i = 0; i < fpr_live_harts; i++) {
    char buf[160], *p = buf, *e = buf + sizeof buf - 1;
    dl_put(&p, e, "dl: hart "); dl_num(&p, e, i);
    dl_put(&p, e, __atomic_load_n(&fpr_harts[i].idle, __ATOMIC_RELAXED) ? " idle" : " busy");
    dl_put(&p, e, " current "); dl_num(&p, e, fpr_harts[i].current ? fpr_harts[i].current->id : 0);
    dl_put(&p, e, " phase "); dl_num(&p, e, __atomic_load_n(&hart_progress[i].phase, __ATOMIC_RELAXED));
    dl_put(&p, e, " turns-in-quiet-window "); dl_num(&p, e, __atomic_load_n(&hart_progress[i].loops, __ATOMIC_RELAXED) - hart_loops_at_quiet[i]);
    dl_put(&p, e, " in-wfi-for-ms "); dl_num(&p, e, (uw)((hal_mtime() - hart_progress[i].wfi_at) / 10000));
    *p = 0;
    dl_out(buf, (uw)(p - buf));
  }
}
/* An actor's context may be live on ONE hart.  Two harts resuming the same
 * context corrupt its stack, and the symptom used to be a segfault or a
 * "not the current actor's handle" panic far from the cause.  The hart loop
 * claims the context before switching in and releases it after switching
 * back, when the context is saved; a second claimant stops HERE, naming both
 * harts and the actor's last scheduler transitions. */
static void double_run(acb_t *a, fpr_hart_t *h, uint32_t owner) {
  char buf[512], *p = buf, *e = buf + sizeof buf - 1;
  dl_put(&p, e, "actor "); dl_num(&p, e, a->id);
  dl_put(&p, e, " resumed on hart "); dl_num(&p, e, h->id);
  dl_put(&p, e, " while live on hart "); dl_num(&p, e, owner - 1);
  dl_put(&p, e, " (var "); dl_num(&p, e, a->var);
  dl_put(&p, e, " home "); dl_num(&p, e, a->hart);
  dl_put(&p, e, " in_bl "); dl_num(&p, e, a->in_bl);
  dl_put(&p, e, " in_rq "); dl_num(&p, e, a->in_rq);
  dl_put(&p, e, ") trace oldest-first site@hart:");
  for (uw k = 0; k < 16; k++) {
    uint8_t t = a->tr[(a->tr_i + k) % 16];
    if (!t) continue;
    dl_put(&p, e, " "); dl_num(&p, e, t / 8); dl_put(&p, e, "@"); dl_num(&p, e, t % 8);
  }
  *p = 0;
  dl_out(buf, (uw)(p - buf));
  fpr_cpanic("actors: one context resumed on two harts");
}

/* the hart register must name the hart whose loop this is; if an actor
 * that ran here left it pointing anywhere else, stop and say who */
static void hart_reg_lost(fpr_hart_t *h, acb_t *last) {
  char buf[256], *p = buf, *e = buf + sizeof buf - 1;
  fpr_hart_t *seen = fpr_hart();
  dl_put(&p, e, "hart "); dl_num(&p, e, h->id);
  dl_put(&p, e, ": its hart register now holds ");
  dl_num(&p, e, (uw)seen);
  dl_put(&p, e, " (hart ");
  uw which = (uw)-1;
  for (uw i = 0; i < FPR_HART_SLOTS; i++) if (seen == &fpr_harts[i]) which = i;
  if (which == (uw)-1) dl_put(&p, e, "none"); else dl_num(&p, e, which);
  dl_put(&p, e, ") after actor ");
  dl_num(&p, e, last ? last->id : 0);
  dl_put(&p, e, " ran");
  *p = 0;
  dl_out(buf, (uw)(p - buf));
  fpr_cpanic("actors: the hart register was overwritten");
}

/* A loader publishes code before publishing an actor that can execute it.
 * Each hart acquires that generation and synchronizes its own instruction
 * stream before dispatch. No acknowledgement wait: a busy hart cannot run
 * the new image until it returns through this dispatch boundary. */
static uw code_generation;
__attribute__((weak)) void fpr_instruction_fence(void) {
#if defined(__riscv)
  __asm__ volatile(".option push\n.option arch, +zifencei\nfence.i\n.option pop" ::: "memory");
#endif
}
void fpr_code_publish(void) {
  fpr_instruction_fence(); /* the loader may call the image entry directly */
  __atomic_add_fetch(&code_generation, 1, __ATOMIC_RELEASE);
}
static void code_fence(fpr_hart_t *h) {
  uw code_now = __atomic_load_n(&code_generation, __ATOMIC_ACQUIRE);
  if (code_now != h->code_seen) {
    fpr_instruction_fence();
    h->code_seen = code_now;
  }
}
static void hart_loop(fpr_hart_t *h) {
  int published_idle = __atomic_load_n(&h->idle, __ATOMIC_RELAXED);
  uw last_act = 0, stable = 0;
  int have_activity_sample = 0;
  uint64_t quiet_since = 0; /* CLINT time the current lull began (detector) */
  h->lcg = h->id * 2654435761u + 12345u; /* decorrelated, deterministic */
  hal_wfi_enable(); /* mie on, mstatus.MIE off: wfi wakes, never traps */
  for (;;) {
    h->epoch++; /* the quiescence clock (see chblk above) */
    if (fpr_process_done) return; /* process mode: clean C return to the loader */
    if (__atomic_load_n(&fpr_shutdown, __ATOMIC_ACQUIRE))
      for (;;) hal_wfi();
    /* hot path first, NO MMIO: fuel preempts and local yields bounce
     * through here thousands of times a second (irq_drain/tmr_drain
     * are gated on their bound flags AND on being the irq hart, so
     * other harts pay one comparison and machines with no bound
     * sources one flag read) */
    __atomic_store_n(&hart_progress[h->id].loops, __atomic_load_n(&hart_progress[h->id].loops, __ATOMIC_RELAXED) + 1, __ATOMIC_RELAXED);
    irq_drain(h);
    tmr_drain(h);
    slp_drain(h);
    drain(h);
    __atomic_store_n(&hart_progress[h->id].phase, 1, __ATOMIC_RELAXED);
    acb_t *n = deq(h);
    if (!n) {
      /* nothing visible: arm the sleep protocol.  Clear our doorbell,
       * fence, and look AGAIN -- anything shipped after the clear
       * is observed here, in the final idle check, or by a doorbell. */
      hal_ipi_clear(h->id);
      __atomic_thread_fence(__ATOMIC_SEQ_CST);
      irq_drain(h); /* MEIP/MTIP wakes ride the same doorbell protocol */
      tmr_drain(h);
      slp_drain(h);
      drain(h);
      n = deq(h);
    }
    if (n) {
      if (published_idle) {
        __atomic_store_n(&h->idle, 0, __ATOMIC_RELAXED);
        published_idle = 0;
      }
      stable = 0;
      fpr_bump_close(h); /* the hart loop's window is not the actor's */
      h->pend_stack = 0; /* nor its pending stack (fpr.h) */
      h->current = n;
      h->stk_lo = n->stk_lo; /* the entry check reads the RUNNING actor's segment */
      h->stk_span = n->stk_span;
      FPR_SCHED_EVENT(FPR_SCHED_RACE, h->id, n->id);
      {
        uint32_t free_ = 0;
        if (!__atomic_compare_exchange_n(&n->running, &free_, (uint32_t)h->id + 1, 0,
                                         __ATOMIC_SEQ_CST, __ATOMIC_ACQUIRE))
          double_run(n, h, free_);
      }
      /* Killed since deq looked: the killer saw nobody running it, and has told
       * its end (kill_native_actor). It must not run after that. */
      if (!single_scheduler() && __atomic_load_n(&n->var, __ATOMIC_SEQ_CST) == ST_DEAD) {
        __atomic_store_n(&n->running, 0, __ATOMIC_RELEASE);
        h->current = 0;
        reap(n);
        continue;
      }
      if (n->stack && n->stk_span != ~(uw)0) hal_actor_stack((void *)(n->stk_lo - FPR_STACK_HEADROOM));
#ifdef FPR_COST_PROBE
      if (n->probe_drained) {
        FPR_COST_ADD(h, xl_run_n, 1);
        FPR_COST_ADD(h, xl_run_ns, FPR_PROBE_NOW() - n->probe_drained);
        n->probe_drained = 0;
      }
#endif
      code_fence(h);
      h->direct_run = 0;
      FPR_SCHED_EVENT(FPR_SCHED_DISPATCH, h->id, n->id);
      fpr_ctx_switch(h->sched_ctx, live_block(n)->ctx);
      /* a direct handoff may have run other actors since: the one that
       * switched back to this loop is the current one */
      n = h->current;
      FPR_SCHED_EVENT(FPR_SCHED_RETURN, h->id, n->id);
      hal_actor_stack(0); /* the hart loop may free that stack (reap): nothing watched here */
#if FPR_SENDER_CREDITS
      credit_return(n);
#endif
      FPR_SCHED_EVENT(FPR_SCHED_RACE, h->id, n->id);
      __atomic_store_n(&n->running, 0, __ATOMIC_RELEASE); /* saved: it may run elsewhere now */
      if (fpr_hart() != h) hart_reg_lost(h, n);
      fpr_bump_close(h); /* the actor's window, closed whichever way it left */
      h->pend_stack = 0;
      h->current = 0;
      /* body-return / kill marked it DEAD before switching back; we are
       * on the hart-loop stack now, so ITS stack is safe to reclaim */
      if (__atomic_load_n(&n->var, __ATOMIC_ACQUIRE) == ST_DEAD) reap(n);
      continue;
    }
    /* nothing local: steal -- the other harts' backlogs in turn, the
     * oldest ready entry of the first that has one.  idle is raised
     * BEFORE the scan (fenced), pairing with offer()'s publish-before-
     * idle-check: whichever side loses the race still observes the
     * other's write, so work past DONATE_HI is never left under a
     * sleeping hart. */
    if (!published_idle) {
      __atomic_store_n(&h->idle, 1, __ATOMIC_RELAXED);
      published_idle = 1;
    }
    if (!single_scheduler()) {
      __atomic_thread_fence(__ATOMIC_SEQ_CST);
      __atomic_store_n(&hart_progress[h->id].phase, 2, __ATOMIC_RELAXED);
      /* A sender that observed us busy may have skipped the doorbell
       * after our previous drain. Check its publication before sleeping. */
      if (incoming_pending(h)) continue;
      acb_t *s = steal(h);
      __atomic_store_n(&hart_progress[h->id].phase, 3, __ATOMIC_RELAXED);
      if (s) {
        __atomic_store_n(&h->idle, 0, __ATOMIC_RELAXED);
        published_idle = 0;
        backlog_add(h, s);
        continue;
      }
    }
    if (h->id == 0) {
      /* deadlock detector, timer-paced: hart 0 wakes every DETECT_TICKS
       * even with no doorbell, samples the world, sleeps again.  A real
       * deadlock is (everyone idle) && (someone parked) && (the summed
       * activity counters frozen) across DETECT_QUIET samples; any send
       * in flight keeps its hart non-idle or bumps the counter. */
      uw blk = __atomic_load_n(&g_blocked, __ATOMIC_RELAXED);
      uw slp = __atomic_load_n(&g_sleepers, __ATOMIC_RELAXED);
      /* a world with a sleeper is not a deadlock: its deadline will wake it, and
       * whoever waits on it may be waiting for what it sends then (the rule was
       * blk > slp, which called a waiter on a sleeping actor a deadlock after
       * DETECT_WINDOW).  Nor is a world with an interrupt's actor waiting: a
       * device -- or on a host, a thread blocked in the kernel on a socket
       * (os.c's watcher) -- will wake it.  A server idle between requests used
       * to look "moving" only because its poller ticked. */
      uw irqw = __atomic_load_n(&g_irq_waiting, __ATOMIC_RELAXED);
      /* nor one with an actor parked on a descriptor (fpr_io_wait): the
       * reactor will wake it when the world outside writes */
      uw iow = __atomic_load_n(&g_io_waiting, __ATOMIC_RELAXED);
      int quiet = blk > 0 && slp == 0 && irqw == 0 && iow == 0;
      /* Hart zero just published idle. Sample peers only when their
       * state could advance the deadlock detector. */
      for (uw i = 1; quiet && i < fpr_live_harts; i++)
        quiet = __atomic_load_n(&fpr_harts[i].idle, __ATOMIC_RELAXED);
      if (quiet) {
        uw act = 0;
        for (uw i = 0; i < fpr_live_harts; i++)
          act += __atomic_load_n(&sched_stats_by_hart[i].activity, __ATOMIC_RELAXED);
        quiet = have_activity_sample && act == last_act;
        last_act = act;
        have_activity_sample = 1;
      } else {
        have_activity_sample = 0;
      }
      if (quiet) {
        uint64_t now = hal_mtime();
        if (stable == 0) {
          quiet_since = now;
          for (uw i = 0; i < fpr_live_harts; i++) hart_loops_at_quiet[i] = __atomic_load_n(&hart_progress[i].loops, __ATOMIC_RELAXED);
        }
        if (++stable > DETECT_QUIET && now - quiet_since > DETECT_WINDOW) {
          deadlock_dump();
          fpr_cpanic("actors: deadlock -- every hart idle, someone blocked, nothing moving");
        }
      } else {
        stable = 0;
      }
      hal_timer_arm(0, DETECT_TICKS); /* re-arm clears MTIP until then */
    }
    tmr_wfi_arm(h); /* a sooner timer deadline overrides on the irq hart */
    slp_wfi_arm(h); /* the nearest sleeper, sooner still */
    hart_progress[h->id].wfi_at = hal_mtime();
    /* phase 4 brackets the wfi and nothing else: the channel limbo reads it
     * as "this hart has no send in flight" (chb_matured), so both stores are
     * ordered against a sender's seq_cst load of var */
    __atomic_store_n(&hart_progress[h->id].phase, 4, __ATOMIC_SEQ_CST);
    hal_wfi(); /* sleeps unless msip/mtip is already pending again */
    __atomic_store_n(&hart_progress[h->id].phase, 5, __ATOMIC_SEQ_CST);
  }
}

/* switch from the current actor back to this hart's loop */
/* every actor resumes here (or in direct_handoff): when another actor
 * switched straight to this one, its context is saved now, so it may run
 * again -- on this hart's loop, a later handoff, or a thief */
static inline void resumed(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *from = h->switched_from;
  if (from) {
    h->switched_from = 0;
    __atomic_store_n(&from->running, 0, __ATOMIC_RELEASE);
  }
  fpr_fuel_set(h, FPR_SCHED_SLICE(h->id, FUEL_QUANTUM)); /* fresh slice on resume */
}
static void to_sched(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *p = h->current;
  fpr_ctx_switch(live_block(p)->ctx, h->sched_ctx); /* returns when re-scheduled */
  resumed();
}

/* the compiler-inserted fuel check (0(tp) hit zero) lands here */
void fpr_fuel_exhausted(void) {
  if (fpr_plane_actors) { fpr_plane_actors->fuel(); return; }
  fpr_hart_t *h = fpr_hart();
#ifdef FPR_BUMP_CHECK
  { extern void fpr_bump_check(fpr_hart_t *); fpr_bump_check(h); }
#endif
  h->fuel_preempts++;
  FPR_SCHED_EVENT(FPR_SCHED_FUEL, h->id, h->current->id);
  fpr_fuel_set(h, FPR_SCHED_SLICE(h->id, FUEL_QUANTUM));
  TR(h->current, 14);
  enq(h, h->current); /* still runnable: back of our own queue */
  to_sched();
}

/* first activation of a spawned actor lands here (fabricated ra) */
static void trampoline(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h->current;
  fpr_fuel_set(h, FPR_SCHED_SLICE(h->id, FUEL_QUANTUM));
  if (a->entry == 0) {          /* actor 0: main itself */
    V r = fpr_fn_main();
#ifdef FPR_POSIX_EMBED
    const int return_to_host = 1;
#else
    const int return_to_host = fpr_is_process;
#endif
    if (return_to_host) {       /* normal return hands control to the host */
      fpr_process_result = r;
      fpr_process_done = 1;
      to_sched();
      fpr_cpanic("actors: process resumed after its own exit");
    }
    fpr_exit(r);                /* normal boot: halts the machine */
  }
  V r = fpr_apply(a->entry, actor_value(a));
  /* the body has returned: the roots its last turn took die here (the
   * ones received outside any loop boundary included), and the result has
   * no reader, so it is released too.  A received message root returned as
   * the result (`fn self -> receive self`) kept its whole message slab alive
   * -- the slab goes home only when every root in it is dropped, so one
   * undropped root pinned 49 drained neighbours (tests/base/deadmail.fpr).
   * A pool-local or by-value result is a no-op. */
  fpr_rx_release(a, 0);
  fpr_arc_decref(r);
  (void)ends_itself(a, 0);
  __atomic_store_n(&a->var, ST_DEAD, __ATOMIC_SEQ_CST);
  to_sched(); /* the hart loop reaps it, and tells its watchers */
  fpr_cpanic("actors: dead actor resumed");
}

