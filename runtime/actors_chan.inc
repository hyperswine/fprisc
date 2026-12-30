/* ---- channels --------------------------------------------------------- */

/* What chan_for may do: only look, or claim a slot for the sender. A claim must
 * know whether its caller already holds a->shlock (locks do not nest). */
enum { CH_FIND, CH_CLAIM, CH_CLAIM_LOCKED };

/* Does the shared ring still hold a message from `key`?  Its sender asks before
 * it claims a slot: receivers look at the slots first, so a newer message there
 * would be taken before the older one here.  Only the sender queues under its
 * own key, so "no" stays true until it sends again.  A ring that holds more than
 * its first size is not searched: sharing it is always right. */
static int sh_holds(acb_t *a, chan_t *sh, uw key, int locked) {
  uint32_t rh = __atomic_load_n(&sh->rh, __ATOMIC_ACQUIRE);
  uint32_t n = __atomic_load_n(&sh->rt, __ATOMIC_ACQUIRE) - rh;
  if (!n || n > a->mbcap) return n != 0;
  /* the lock holds off other producers, growth and a selective receive's shift */
  if (!locked) fpr_lock(&a->shlock);
  int found = 0;
  for (uint32_t k = __atomic_load_n(&sh->rh, __ATOMIC_ACQUIRE); k != sh->rt && !found; k++)
    found = TAGAT(sh->rv, k) == key;
  if (!locked) fpr_unlock(&a->shlock);
  return found;
}

/* has it ended, with nothing more to come from it?  (actor_gone) */
static inline int is_gone(acb_t *s) { return __atomic_load_n(&s->gone, __ATOMIC_SEQ_CST) != 0; }

/* the target's channel for messages FROM a given sender; a free slot is
 * claimed by CAS on the sender field -- two first-time senders on
 * different harts race politely for slots.  0: no slot has this key
 * (CH_FIND), or the target has been reaped since its caller looked.
 *
 * SLOT RECLAMATION (the slab-refactor companion fix): the key is the
 * sender identity (a permanent pointer, or in single-hart
 * process mode a non-repeating key resolved against the ledger).  A slot whose sender is gone with a drained ring
 * (rh == rt) is claimable by CAS from the dead key -- without this,
 * every short-lived sender permanently consumed one of the receiver's
 * MAXSND slots, and a spawn/reply/die loop exhausted them at 8. */
static chan_t *chan_for(acb_t *a, uw key, int how) {
  chan_t *ch = __atomic_load_n(&a->ch, __ATOMIC_ACQUIRE);
  if (!ch) return 0;
  for (;;) {
    chan_t *free_slot = 0;
    uw free_expect = 0;
    for (int i = 0; i < SHIDX; i++) {
      uw s = __atomic_load_n(&ch[i].sender, __ATOMIC_ACQUIRE);
      if (s == key) return &ch[i];
      /* Slots are claimed in prefix order and a reclaimed slot changes
       * directly from one sender to another. An unused slot therefore
       * ends the dedicated prefix for this lookup. A concurrent claim
       * is resolved by the CAS below or the receiver's wake/recheck. */
      if (!s) {
        if (!free_slot) { free_slot = &ch[i]; free_expect = 0; }
        break;
      }
      if (how != CH_FIND && !free_slot) {
        if (is_gone(actor_lookup(s))) {
          chan_t *c = &ch[i];
          uint32_t rt = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
          if (__atomic_load_n(&c->rh, __ATOMIC_ACQUIRE) == rt) { free_slot = c; free_expect = s; } /* dead + drained */
        }
      }
    }
    if (how == CH_FIND) return 0;
    /* the dedicated slots are taken, or this sender's last message still waits
     * in the shared ring: share */
    if (!free_slot || sh_holds(a, &ch[SHIDX], key, how == CH_CLAIM_LOCKED)) return &ch[SHIDX];
    /* chan_init / spawn initialize counters and policy BEFORE publishing
     * the actor. Never write them while merely holding a candidate: another
     * sender can win the CAS and publish a message before our CAS fails.
     * Resetting rt here erased that message, stranding receiveRes forever.
     * Reclaimed slots likewise keep their monotonic counters where they stand;
     * the acquire of rh above observes the consumer's release of the last slot. */
    uw expect = free_expect;
    if (__atomic_compare_exchange_n(&free_slot->sender, &expect, key, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
      return free_slot;
    /* lost the race: rescan (our key may now exist, or steal elsewhere) */
  }
}

/* CAS BLOCKED -> READY; the winner ships the actor to its owner hart */
static void wake(acb_t *a) {
  uint32_t exp = ST_BLOCKED;
  FPR_SCHED_EVENT(FPR_SCHED_RACE, fpr_hart()->id, a->id);
  if (__atomic_compare_exchange_n(&a->var, &exp, ST_READY, 0,
                                  __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    TR(a, 1);
    fpr_hart_t *h = fpr_hart();
    if (FPR_LOCAL_HANDOFF && h->current &&
        __atomic_load_n(&a->hart, __ATOMIC_ACQUIRE) == h->id)
      h->wake_hint = a;
    ship(a);
  } else TR(a, 16);
}

/* park the current actor unless `pred(a, arg)` already holds.  The
 * seq_cst fence between the status store and the re-scan is the other
 * half of the Dekker pairing with a_send. */
typedef int (*pred_t)(acb_t *, uw);

/* SPIN BEFORE BLOCKING (2026-10-01, docs/2026-10-01-XHART.md): an actor
 * about to block, on a hart with nothing else to run, re-checks what it is
 * waiting for for up to hal_block_spin_ns() first.  A reply or the next
 * streamed message usually lands inside that window, and then there is no
 * block, no wake, no ship to the hart and no two context switches.  Only
 * when the hart is otherwise idle -- its run queue, backlog and incoming
 * ships empty -- so no other actor waits behind the spin.  0 = block at
 * once: bare metal (wfi and an IPI are cheap on real harts); the posix
 * machine sets it ($FPR_BLOCK_SPIN_NS). */
__attribute__((weak)) uw hal_block_spin_ns(void) { return 0; }
/* the longest gap between two looks (spin_until's backoff doubles up to it) */
#ifndef FPR_SPIN_GAP
#define FPR_SPIN_GAP 64
#endif
static int hart_quiet(fpr_hart_t *h) {
  if (h->rq_head || h->bl_head) return 0;
  if (incoming_pending(h)) return 0;
  return 1;
}
/* Each hart owns its window. An expired spin halves the next budget down
 * to a single probe; a successful probe restores the configured window. */
#ifndef FPR_ADAPTIVE_BLOCK_SPIN
#define FPR_ADAPTIVE_BLOCK_SPIN 0
#endif
static struct spin_window {
  uw configured, current;
  int initialized;
} FPR_PER_HART(spin_windows);

static int spin_until(acb_t *a, pred_t pred, uw arg) {
  fpr_hart_t *h = fpr_hart();
  struct spin_window *window = &spin_windows[h->id];
  if (!window->initialized) {
    window->current = window->configured = hal_block_spin_ns();
    window->initialized = 1;
  }
  if (!window->configured || !hart_quiet(h)) return 0;
  if (FPR_ADAPTIVE_BLOCK_SPIN && !window->current) {
    if (!pred(a, arg)) return 0;
    window->current = window->configured;
    return 1;
  }
  uint64_t start = hal_mtime();
  uw ticks = window->current / 100 + 1;
  /* exponential backoff between looks: an imminent reply is seen almost at
   * once, and a waiter that is only keeping pace with its producer stops
   * re-reading the producer's line (each look at an empty channel reads
   * rt) -- that contention halved cross-hart streaming at a fixed gap */
  int gap = 1;
  do {
    for (int i = 0; i < gap; i++) {
#if defined(__aarch64__)
      __asm__ volatile("isb");
#elif defined(__x86_64__)
      __asm__ volatile("pause");
#endif
    }
    if (pred(a, arg)) {
      if (FPR_ADAPTIVE_BLOCK_SPIN) window->current = window->configured;
      return 1;
    }
    if (gap < FPR_SPIN_GAP) gap <<= 1;
    if (!hart_quiet(h)) return 0;
  } while (hal_mtime() - start < ticks);
  if (FPR_ADAPTIVE_BLOCK_SPIN) window->current /= 2;
  return 0;
}

/* DIRECT HANDOFF (2026-11-10, QOS docs/2026-11-09-ACTOR-ROUND-TRIP.md):
 * an actor that has just woken a peer on its own hart and now blocks
 * switches straight to that peer -- no pass of the hart loop, no backlog
 * selection, no run queue.  A same-hart call (send, then wait for the
 * reply) becomes two direct switches.
 *
 * Only when the peer is the one thing this hart has to do: the only
 * backlog entry, an empty run queue, no ships from other harts, no
 * sleepers, and not the interrupt hart with bound sources (their drains
 * live in the hart loop).  Otherwise, and every FPR_DIRECT_HANDOFF
 * handoffs, the hart loop runs as before.
 *
 * Correctness rests on one rule: the outgoing actor keeps its running
 * mark until the incoming one has resumed (resumed()), after its context
 * is saved.  Until then nothing can dispatch it: a wake or a kill ships it
 * to this hart's backlog, which only this hart's loop reads, and a thief
 * skips running entries.  The peer must be parked in block_unless
 * (wait_kind set): its saved context returns through resumed(), which a
 * fresh actor's entry does not. */
#ifndef FPR_DIRECT_HANDOFF
#define FPR_DIRECT_HANDOFF 64
#endif
/* The sleepers this hart's loop must watch, other than the two actors of the
 * handoff: a deadline receive (receiveFromUntil) keeps its caller on the
 * sleeper list while it waits for the peer's reply, and the peer may be one
 * too.  The incoming actor checks its own deadline when it resumes; the
 * outgoing one is late by at most the incoming actor's turn -- as under the
 * hart loop, which drains sleepers only between turns -- and every
 * FPR_DIRECT_HANDOFF handoffs the hart loop runs regardless.  Any other
 * sleeper needs the hart loop now. */
static int other_sleepers(fpr_hart_t *h, acb_t *a, acb_t *b) {
  int seen = 0;
  for (acb_t *s = h->slp_head; s; s = s->slp_next)
    if ((s != a && s != b) || ++seen > 2) return 1;
  return 0;
}
static int direct_handoff(fpr_hart_t *h, acb_t *a) {
  acb_t *b = h->wake_hint;
  if (!FPR_DIRECT_HANDOFF || !b || b == a || fpr_plane_actors) return 0;
  if (h->direct_run >= FPR_DIRECT_HANDOFF || h->rq_head || other_sleepers(h, a, b)) return 0;
  /* A miss falls back to ordinary scheduling. Recheck under the lock
   * below because another hart can steal while we inspect the rings. */
  if (__atomic_load_n(&h->bl_len, __ATOMIC_RELAXED) != 1) return 0;
  if (h->id == fpr_irq_hart && (__atomic_load_n(&irq_bound, __ATOMIC_RELAXED) ||
                                __atomic_load_n(&tmr_bound, __ATOMIC_RELAXED)))
    return 0;
  if (incoming_pending(h)) return 0;
  backlog_lock(h);
  if (h->bl_head != b || h->bl_len != 1 || !b->in_bl || b->in_rq || !b->wait_kind ||
      __atomic_load_n(&b->hart, __ATOMIC_ACQUIRE) != h->id ||
      __atomic_load_n(&b->running, __ATOMIC_ACQUIRE)) {
    backlog_unlock(h);
    return 0;
  }
  /* `running` first, then its state: as in hart_loop, a kill on another hart
   * either sees the one or is seen in the other */
  if (single_scheduler()) __atomic_store_n(&b->running, (uint32_t)h->id + 1, __ATOMIC_RELEASE);
  else __atomic_store_n(&b->running, (uint32_t)h->id + 1, __ATOMIC_SEQ_CST);
  if (__atomic_load_n(&b->var, __ATOMIC_SEQ_CST) != ST_READY) {
    __atomic_store_n(&b->running, 0, __ATOMIC_RELEASE);
    backlog_unlock(h);
    return 0;
  }
  h->bl_head = h->bl_tail = 0;
  __atomic_store_n(&h->bl_len, 0, __ATOMIC_RELAXED);
  b->in_bl = 0;
  backlog_unlock(h);
  h->wake_hint = 0;
  h->direct_run++;
  TR(b, 5);
  fpr_bump_close(h); /* a's window, as the hart loop closes it */
  h->pend_stack = 0; /* and a's pending stack (fpr.h) */
  h->switched_from = a;
  h->current = b;
  h->stk_lo = b->stk_lo;
  h->stk_span = b->stk_span;
  if (b->stack && b->stk_span != ~(uw)0) hal_actor_stack((void *)(b->stk_lo - FPR_STACK_HEADROOM));
  code_fence(h);
  FPR_SCHED_EVENT(FPR_SCHED_DISPATCH, h->id, b->id);
  fpr_ctx_switch(live_block(a)->ctx, live_block(b)->ctx);
  resumed();
  return 1;
}

static int block_unless(acb_t *a, pred_t pred, uw arg, enum wait_kind kind) {
  if (spin_until(a, pred, arg)) return 0; /* it arrived while we looked */
  FPR_SCHED_EVENT(FPR_SCHED_RACE, fpr_hart()->id, a->id);
  uint32_t exp = ST_READY;
  if (!__atomic_compare_exchange_n(&a->var, &exp, ST_BLOCKED, 0,
                                   __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    to_sched(); /* killed under our feet: park forever (deq skips DEAD) */
    fpr_cpanic("actors: dead actor resumed");
  }
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
  if (pred(a, arg)) { /* a message slid in while we were deciding */
    TR(a, 11);
    exp = ST_BLOCKED;
    __atomic_compare_exchange_n(&a->var, &exp, ST_READY, 0,
                                __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return 0; /* whether we or a waker flipped it, we are READY */
  }
  a->wait_arg = arg;
  a->wait_kind = kind;
  TR(a, 10);
  __atomic_fetch_add(&g_blocked, 1, __ATOMIC_RELAXED);
  if (a->irq_target) __atomic_fetch_add(&g_irq_waiting, 1, __ATOMIC_RELAXED);
  if (!direct_handoff(fpr_hart(), a)) to_sched();
  TR(a, 12);
  if (a->irq_target) __atomic_fetch_sub(&g_irq_waiting, 1, __ATOMIC_RELAXED);
  __atomic_fetch_sub(&g_blocked, 1, __ATOMIC_RELAXED);
  a->wait_kind = 0;
  return 1;
}

/* ---- I/O waits off the hart (overhead plan R2, part 1) ------------------
 * A C entry about to wait in the kernel for a descriptor (Os.read on a
 * blocking stream with nothing to read yet) parks its actor instead, when the
 * machine has a reactor (hal_io_arm: machine/posix/os_io.c, epoll on Linux).
 * The reactor thread waits for every armed descriptor in one system call and
 * wakes the actor the way a ship from a full ring arrives: the BLOCKED ->
 * READY flip, the owner hart's overflow stack, its doorbell.  The hart runs
 * its other actors meanwhile.  Without a reactor, outside an actor, with
 * every slot taken, or for a descriptor the reactor refuses (a regular file;
 * one another actor is already waiting on), fpr_io_wait answers 0 and the
 * caller waits in the kernel as before.
 *
 * A slot's word is gen << 2 | state.  ARMED: the actor's descriptor is with
 * the reactor.  WAKING: the reactor has taken it and is waking the actor.
 * FIRED: the reactor is done with it.  The reactor holds the actor only
 * between ARMED -> WAKING and -> FIRED, and the actor (or reap, if it is
 * killed) waits out that window before it lets the slot go, so the reactor
 * never wakes an actor that has moved on.  The waiter's predicate is
 * "WAKING or later": with the seq_cst status flip in block_unless and the
 * reactor's seq_cst CAS before its wake, either the waiter sees WAKING or the
 * reactor sees BLOCKED (the Dekker pairing block_unless keeps with a_send).
 * The fuel and WCET accounting of the actor is unchanged: the wait was
 * already unbounded, it now costs no hart. */
#ifndef FPR_IO_SLOTS
#define FPR_IO_SLOTS 256
#endif
enum { IO_FREE, IO_ARMED, IO_WAKING, IO_FIRED };
static struct { uw st; acb_t *a; int fd; } io_slot[FPR_IO_SLOTS]; /* a word: no 64-bit atomics on a 32-bit hart */
__attribute__((weak)) int hal_io_arm(int fd, int events, uint64_t token) {
  (void)fd; (void)events; (void)token; return -1;
}
__attribute__((weak)) void hal_io_disarm(int fd) { (void)fd; }

static int p_io(acb_t *a, uw slot) {
  (void)a;
  uw st = __atomic_load_n(&io_slot[slot].st, __ATOMIC_SEQ_CST);
  return (st & 3) >= IO_WAKING;
}
/* until the reactor is done with the slot, then free it for the next taker */
static void io_release(uw slot) {
  uw st;
  while (((st = __atomic_load_n(&io_slot[slot].st, __ATOMIC_ACQUIRE)) & 3) == IO_WAKING) {
#if defined(__aarch64__)
    __asm__ volatile("isb");
#elif defined(__x86_64__)
    __asm__ volatile("pause");
#endif
  }
  io_slot[slot].a = 0;
  __atomic_store_n(&io_slot[slot].st, ((st >> 2) + 1) << 2 | IO_FREE, __ATOMIC_RELEASE);
}
/* the reactor thread: the descriptor behind token is ready (or hung up) */
void fpr_io_fire(uint64_t token) {
  uw slot = (uw)(token & 0xffffffffu);
  if (slot >= FPR_IO_SLOTS) return;
  uw gen = (uw)(token >> 32);
  uw expect = gen << 2 | IO_ARMED;
  if (!__atomic_compare_exchange_n(&io_slot[slot].st, &expect, gen << 2 | IO_WAKING, 0,
                                   __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST))
    return; /* cancelled: its actor was killed */
  acb_t *a = io_slot[slot].a;
  uint32_t exp = ST_BLOCKED;
  if (__atomic_compare_exchange_n(&a->var, &exp, ST_READY, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
    uw target = __atomic_load_n(&a->hart, __ATOMIC_ACQUIRE);
    TR(a, 1);
    __atomic_fetch_add(&sched_stats_by_hart[target].activity, 1, __ATOMIC_RELAXED);
    xov_push(target, a); /* not a hart: no ring of its own, the overflow stack takes any producer */
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    hal_ipi_send(target);
  } /* else it has not blocked yet: its re-check after the flip sees WAKING */
  __atomic_store_n(&io_slot[slot].st, gen << 2 | IO_FIRED, __ATOMIC_RELEASE);
}
/* reap: a killed actor's slot, with the reactor out of it */
static void io_cancel(acb_t *a) {
  uw slot = a->io_slot1 - 1;
  a->io_slot1 = 0;
  hal_io_disarm(io_slot[slot].fd);
  uw st = __atomic_load_n(&io_slot[slot].st, __ATOMIC_ACQUIRE);
  if ((st & 3) == IO_ARMED)
    __atomic_compare_exchange_n(&io_slot[slot].st, &st, (st >> 2) << 2 | IO_FIRED, 0,
                                __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
  io_release(slot);
  __atomic_fetch_sub(&g_io_waiting, 1, __ATOMIC_RELAXED);
}
/* events: 1 readable, 2 writable.  1 = parked until the descriptor was ready
 * (or hung up); 0 = not parked (see above): wait in the kernel instead. */
int fpr_io_wait(int fd, int events) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a || fpr_plane_actors || fd < 0) return 0;
  uw slot = FPR_IO_SLOTS;
  uw st = 0;
  for (uw i = 0; i < FPR_IO_SLOTS; i++) {
    st = __atomic_load_n(&io_slot[i].st, __ATOMIC_ACQUIRE);
    if ((st & 3) == IO_FREE &&
        __atomic_compare_exchange_n(&io_slot[i].st, &st, (st >> 2) << 2 | IO_ARMED, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) { slot = i; break; }
  }
  if (slot == FPR_IO_SLOTS) return 0;
  uw gen = st >> 2;
  io_slot[slot].a = a;
  io_slot[slot].fd = fd;
  if (hal_io_arm(fd, events, (uint64_t)gen << 32 | slot) != 0) {
    __atomic_store_n(&io_slot[slot].st, gen << 2 | IO_FIRED, __ATOMIC_RELEASE);
    io_release(slot);
    return 0;
  }
  __atomic_fetch_add(&g_io_waiting, 1, __ATOMIC_RELAXED);
  a->io_slot1 = slot + 1;
  while (!p_io(a, slot)) block_unless(a, p_io, slot, WAIT_ANY);
  a->io_slot1 = 0;
  hal_io_disarm(fd);
  io_release(slot);
  __atomic_fetch_sub(&g_io_waiting, 1, __ATOMIC_RELAXED);
  return 1;
}

/* Shared monotonic clock in the scheduler's 10 MHz units. */
static V a_mtime(V ignored) { (void)ignored; return fpr_int_of_count(hal_mtime()); }
FPR_FN(fpr_g_Sys_x2emtime, a_mtime, 1);
/* Sys.uptimeMs: milliseconds since boot, from the same 10 MHz timebase.
 * The clock for deadlines on every target. On RV32 it is a cell after 2^30 ms
 * (12.4 days), and Sys.mtime after 107 s; the count goes on. */
static V a_uptime_ms(V ignored) {
  (void)ignored;
  return fpr_int_of_count(hal_mtime() / 10000);
}
FPR_FN(fpr_g_Sys_x2euptimeMs, a_uptime_ms, 1);

/* ---- Sys.sleepUs: a PARKED sleep ------------------------------------
 * The sleeper leaves its hart: parked with a deadline on the hart's
 * own list (only this hart touches it), woken by the hart loop once
 * mtime passes -- qosp's wfi polls every 200 us, bare metal arms the
 * CLINT timer for the nearest deadline (slp_wfi_arm).  It used to
 * nanosleep the HART THREAD on qosp, so every actor sharing that hart
 * -- the memory actor included, and with it every allocation in the
 * system -- waited out the sleep.  A message wakes a sleeper early
 * like any parked actor; it re-parks until its deadline. */
static int p_sleep(acb_t *a, uw unused) {
  (void)unused;
  return hal_mtime() >= a->wake_at;
}
static int p_unlinked(acb_t *a, uw unused) {
  (void)unused;
  return !__atomic_load_n(&a->slp_on, __ATOMIC_ACQUIRE);
}
static void sleeper_link(fpr_hart_t *h, acb_t *a, uint64_t deadline) {
  a->wake_at = deadline;
  a->slp_hart = h->id;
  __atomic_store_n(&a->slp_on, 1, __ATOMIC_RELEASE);
  a->slp_next = h->slp_head;
  h->slp_head = a;
  __atomic_fetch_add(&g_sleepers, 1, __ATOMIC_RELAXED);
}

static void sleeper_unlink_local(acb_t *a) {
  /* woken by the deadline: slp_drain already unlinked us.  Woken early and now
   * past it: still linked.  Unlink here when the list is THIS hart's to touch. */
  if (__atomic_load_n(&a->slp_on, __ATOMIC_ACQUIRE)) {
    fpr_hart_t *hn = fpr_hart();
    if (hn && hn->id == a->slp_hart) {
      for (acb_t **pp = &hn->slp_head; *pp; pp = &(*pp)->slp_next)
        if (*pp == a) {
          *pp = a->slp_next;
          __atomic_fetch_sub(&g_sleepers, 1, __ATOMIC_RELAXED);
          __atomic_store_n(&a->slp_on, 0, __ATOMIC_RELEASE);
          break;
        }
    }
  }
}

/* Leave every sleeper list before linking on one: unlink a stale entry on
 * THIS hart's list here, and ask the owning hart to drop an entry on a list
 * it owns (the actor migrated mid-sleep), parking until it is gone.  Shared
 * by Sys.sleepUs and the deadline receives (receiveUntil/receiveFromUntil),
 * which link on the same list. */
static void sleeper_settle(acb_t *a) {
  sleeper_unlink_local(a);
  while (__atomic_load_n(&a->slp_on, __ATOMIC_ACQUIRE)) {
    uw owner = a->slp_hart;
    __atomic_store_n(&a->slp_cancel, 1, __ATOMIC_RELEASE);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    hal_ipi_send(owner);
    block_unless(a, p_unlinked, 0, WAIT_ANY);
    sleeper_unlink_local(a); /* it migrated back onto the owner meanwhile */
  }
  __atomic_store_n(&a->slp_cancel, 0, __ATOMIC_RELAXED);
}

static V a_sleep_us(V usv) {
  uint64_t us = fpr_count_of_int(usv);
  if (us == 0) return V_UNIT;
  if (fpr_plane_actors) { /* the plane takes a word at a time */
    const uint64_t most = ~(uw)0 >> 2;
    for (; us > most; us -= most) fpr_plane_actors->sleep_us((uw)most);
    fpr_plane_actors->sleep_us((uw)us);
    return V_UNIT;
  }
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  uint64_t now = hal_mtime();
#ifndef FPR_PARKED_SLEEP
#define FPR_PARKED_SLEEP 1 /* 0: the hart-blocking host sleep (the bisecting switch) */
#endif
  if (!a || !now || !FPR_PARKED_SLEEP) { /* no actor to park, or no clock: the host sleep */
    const uint64_t most = ~(uw)0 >> 2;
    for (; us > most; us -= most) fpr_hal_sleep_us((uw)most);
    fpr_hal_sleep_us((uw)us);
    return V_UNIT;
  }
  /* A sleeper woken EARLY by a message returned still linked on the list, and
   * its next sleep linked it a second time: when it was the head it then pointed
   * at itself, and the hart walked that one-node cycle forever, running nothing
   * (an actor that sleeps while messages keep arriving -- std/poller -- did it
   * within a few hundred connections).  So: never link twice.  An actor still on
   * a list another hart owns (it migrated mid-sleep) may not touch that list.
   * It used to take the host sleep this once, blocking every actor on its new
   * hart; now it asks the owning hart to drop the entry (slp_cancel, then the
   * doorbell: that hart's loop runs slp_drain on every pass and again after
   * clearing its doorbell) and parks until the entry is gone. */
  sleeper_settle(a);
  h = fpr_hart(); /* parking may have moved us to another hart */
  /* past the clock's last tick there is no waking: it sleeps for good */
  sleeper_link(h, a, us > (UINT64_MAX - now) / 10 ? UINT64_MAX : now + us * 10);
  while (!p_sleep(a, 0)) block_unless(a, p_sleep, 0, WAIT_ANY);
  sleeper_unlink_local(a);
  return V_UNIT;
}
void fpr_actor_sleep_us(uw us) {
  if (fpr_plane_actors) { fpr_plane_actors->sleep_us(us); return; }
  (void)a_sleep_us(fpr_int_of_count(us));
}
int fpr_actor_cleanup_set(void (*fn)(void *), void *arg) {
  if (fpr_plane_actors) return fpr_plane_actors->cleanup_set(fn, arg);
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a) return 0;
  if (a->external_cleanup) fpr_cpanic("actors: nested external request");
  a->external_arg = arg; a->external_cleanup = fn;
  return 1;
}
void fpr_actor_cleanup_clear(void *arg) {
  if (fpr_plane_actors) { fpr_plane_actors->cleanup_clear(arg); return; }
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (a && a->external_arg == arg) { a->external_cleanup = 0; a->external_arg = 0; }
}
int fpr_actor_resource_add(fpr_resource_t *node, void (*release)(void *), void *arg) {
  if (fpr_plane_actors) return 0; /* no private ACB access across a plane */
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a) return 0;
  node->release = release; node->arg = arg;
  node->next = a->resources; a->resources = node;
  return 1;
}
void fpr_actor_resource_remove(fpr_resource_t *node) {
  if (fpr_plane_actors) return;
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a) return;
  for (fpr_resource_t **p = &a->resources; *p; p = &(*p)->next)
    if (*p == node) { *p = node->next; return; }
}

/* FAIL-STOP: end the CURRENT actor with a named reason instead of halting the
 * machine.  For a device primitive whose request cannot be completed (a
 * deadline passed, the device stalled or refused, an I/O error) the honest
 * outcome belongs to the caller, not to every actor on the system: the
 * reason goes to the error ring, the actor dies (its watchers wake, so an
 * RPC caller hears Err "dead actor"; the reaper runs a pending cleanup
 * hook), and the machine keeps running.  A routed process image fails
 * through the plane's own copy (fpr_plane_actors->fail), so a device failure in
 * a loaded process ends that actor, not the machine.  The boot actor has
 * no one to fail to: it panics with the same reason. */
static V a_kill(V av);
uw fpr_actor_is_program(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  return !a || a->id == 0;
}
/* the reason an actor died, kept on it for its watchers; a long one is cut
 * and marked (FPR_WHY_BYTES: the permanent residue per dead actor) */
static void why_set(acb_t *a, const char *why) {
  uw n = 0;
  while (why[n] && n < FPR_WHY_BYTES - 1) { a->why[n] = why[n]; n++; }
  if (why[n] && n >= 4) { a->why[n - 3] = a->why[n - 2] = a->why[n - 1] = '.'; }
  a->why[n] = 0;
}
/* The reason is settled once, by the first that ends the actor: itself, when it
 * returns or fails, or whoever stops it. What comes after changes nothing, so that
 * everybody who asks, whenever they ask, is told the same. An actor that was stopped
 * goes on until its hart lets go of it, and may then fail for no other reason than that
 * nothing reaches it any more (std/actor's `boundary`): it was stopped, and that is what
 * its watchers hear. */
static void stopped_for(acb_t *a, const char *why) {
  uint32_t open = 0;
  if (__atomic_compare_exchange_n(&a->ending, &open, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
    why_set(a, why);
    __atomic_store_n(&a->ending, 2, __ATOMIC_RELEASE);
  } else {
    /* A second stopper can publish DEAD first. It must acquire the
     * winner's reason before waking anyone who will read it. */
    while (__atomic_load_n(&a->ending, __ATOMIC_ACQUIRE) == 1) { /* writer */ }
  }
}
/* `failure`: 0, it returned. Answers whether this is its end; not when it was stopped
 * before. The one that stops it may still be writing the reason, which is read once this
 * hart has let go: it waits for that. */
static int ends_itself(acb_t *a, const char *failure) {
  uint32_t open = 0;
  if (__atomic_compare_exchange_n(&a->ending, &open, failure ? 1 : 2, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
    if (failure) {
      why_set(a, failure);
      __atomic_store_n(&a->ending, 2, __ATOMIC_RELEASE);
    }
    return 1;
  }
  while (__atomic_load_n(&a->ending, __ATOMIC_ACQUIRE) == 1) {}
  return 0;
}
void fpr_actor_fail(const char *why) {
  if (fpr_plane_actors) { fpr_plane_actors->fail(why); for (;;) FPR_PARK(); }
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a || a->id == 0) fpr_cpanic(why);
  if (ends_itself(a, why)) { /* before DEAD is published: a watcher that reads DEAD reads this */
    char msg[200];
    uw n = 0;
    const char *pre = "actor failed: ";
    for (const char *c = pre; *c && n < sizeof msg - 1; c++) msg[n++] = *c;
    for (const char *c = why; *c && n < sizeof msg - 1; c++) msg[n++] = *c;
    fpr_logput(2, msg, n);
  }
  (void)a_kill((V)a); /* switches away, also when another actor stopped it while it ran here */
  fpr_cpanic("actors: a failed actor resumed");
  for (;;) FPR_PARK();
}

FPR_FN(fpr_g_Sys_x2esleepUs, a_sleep_us, 1);
/* wake the sleepers whose time has come (hart loop, every pass) */
static void slp_drain(fpr_hart_t *h) {
  if (!h->slp_head) return;
  uint64_t now = hal_mtime();
  acb_t **pp = &h->slp_head;
  int fired = 0;
  while (*pp) {
    acb_t *a = *pp;
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    if (now >= a->wake_at || st == ST_DEAD || __atomic_load_n(&a->slp_cancel, __ATOMIC_ACQUIRE)) {
      *pp = a->slp_next;
      __atomic_store_n(&a->slp_on, 0, __ATOMIC_RELEASE); /* after the unlink: a_sleep_us reads it */
      __atomic_fetch_sub(&g_sleepers, 1, __ATOMIC_RELAXED);
      if (st != ST_DEAD) wake(a);
      else if (!__atomic_load_n(&a->running, __ATOMIC_ACQUIRE)) reap(a);
      fired = 1;
    } else
      pp = &a->slp_next;
  }
  if (fired && h->id != 0) hal_timer_park(h->id); /* MTIP would pend forever (see tmr_drain) */
}
/* before wfi: the nearest sleeper deadline arms the hart's timer (bare
 * metal; a no-op on qosp, whose wfi is a 200 us poll) */
static void slp_wfi_arm(fpr_hart_t *h) {
  if (!h->slp_head) return;
  uint64_t now = hal_mtime(), best = 0;
  for (acb_t *a = h->slp_head; a; a = a->slp_next)
    if (!best || a->wake_at < best) best = a->wake_at;
  uint64_t delta = best > now ? best - now : 1;
  if (h->id == 0 && delta > DETECT_TICKS) return; /* the detector's own arm is sooner */
  hal_timer_arm(h->id, delta);
}

/* channel emptiness/content tests (consumer side: acquire on rt) */
static uint32_t ch_count(chan_t *c) {
  return __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE) - c->rh;
}
/* the same, for the CONSUMER only: rt is the producer's line, re-read only
 * when the cached view says the channel is empty -- which is exactly when
 * a wait has to see a newly published message, so blocking stays sound */
static uint32_t ch_avail(chan_t *c) {
  /* signed: receiveRes can take past the cached view (it scans to the
   * real rt), and a reclaimed channel keeps an old view -- either way the
   * cache is behind rh, and that means re-read, never "4 billion queued" */
  int32_t n = (int32_t)(c->rt_seen - c->rh);
  if (n > 0) return (uint32_t)n;
  c->rt_seen = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
  return c->rt_seen - c->rh;
}

static int p_any(acb_t *a, uw unused) {
  (void)unused;
  for (int i = 0; i < SHIDX; i++) {
    chan_t *c = &a->ch[i];
    if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) break;
    if (ch_avail(c)) return 1;
  }
  return ch_avail(sh_chan(a)) != 0;
}

/* the shared ring holds a message from sid?  (tags were written before
 * rt was released, so an acquire on rt makes them visible) */
static int sh_has_from(acb_t *a, uw sid, uint32_t *at) {
  chan_t *c = sh_chan(a);
  uint32_t rt = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
  ringv_t *rv = __atomic_load_n(&c->rv, __ATOMIC_ACQUIRE); /* after rt */
  for (uint32_t k = c->rh; k != rt; k++)
    if (TAGAT(rv, k) == sid) { if (at) *at = k; return 1; }
  return 0;
}
/* A drained dedicated channel can change owners between lookup and the
 * acquire of rt. Once a message is visible, only this consumer can drain
 * the channel and make it reclaimable again. Check ownership in that order. */
static chan_t *ready_from(acb_t *a, uw sid) {
  chan_t *c = chan_for(a, sid, CH_FIND);
  return c && ch_avail(c) && __atomic_load_n(&c->sender, __ATOMIC_ACQUIRE) == sid ? c : 0;
}
static int p_from(acb_t *a, uw sid) {
  return ready_from(a, sid) || sh_has_from(a, sid, 0);
}

/* receiveFromRes waits for a message from sid OR for sid's death */
static int p_from_dead(acb_t *a, uw sid) {
  return p_from(a, sid) || is_gone(actor_lookup(sid));
}

static int channel_result(chan_t *c, uint32_t *at) {
  uint32_t head = c->rh;
  uint32_t tail = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
  if (head == tail) return 0;
  ringv_t *rv = __atomic_load_n(&c->rv, __ATOMIC_ACQUIRE);
  for (uint32_t k = head; k != tail; k++) {
    V m = SLOT(rv, k);
    if (!ISINT(m) && TID(m) == T_RESULT) {
      if (at) *at = k;
      return 1;
    }
  }
  return 0;
}

static int p_res(acb_t *a, uw unused) {
  (void)unused;
  for (int i = 0; i < SHIDX; i++) {
    chan_t *c = &a->ch[i];
    if (!__atomic_load_n(&c->sender, __ATOMIC_ACQUIRE)) break;
    if (channel_result(c, 0)) return 1;
  }
  return channel_result(sh_chan(a), 0);
}

/* Observations only: mailbox consumer indices and the actor's identity stay
 * unchanged. A sender can add work after this check; an early region cycle
 * is harmless. Only this actor can remove a ready message before receiving. */
int fpr_actor_receive_ready(uw kind, V peer) {
  acb_t *a = fpr_hart()->current;
  if (!a) return 1;
  switch (kind) {
    case FPR_RX_ANY: return p_any(a, 0);
    case FPR_RX_RESULT: return p_res(a, 0);
    case FPR_RX_POLL: return 1;
    case FPR_RX_FROM: case FPR_RX_FROM_DEAD:
      /* Leave invalid sender diagnostics to the original receive entry. */
      if (ISINT(peer) || !peer || TID(peer) != T_ACTOR) return 1;
      return kind == FPR_RX_FROM ? p_from(a, (uw)peer) : p_from_dead(a, (uw)peer);
    default: return 0;
  }
}

/* remove the message at logical position k (rh <= k < rt), shifting the
 * head side down one -- all touched slots are consumer-owned (< rt). */
/* a small message carried in its slot (fpr_msg_inline_size) becomes the
 * receiver's own value, a local copy, before the slot is freed.  The copy
 * may allocate, and so park: the slot is still held.  Only the running
 * actor receives into its own memory; the sender never carries a message
 * in a slot for any other receiver (the syscall mailbox). */
static V inline_take(acb_t *a, V m) {
  fpr_hart_t *h = fpr_hart();
  if (!h || h->current != a) fpr_cpanic("receive: a slot-carried message taken by an actor that is not running");
  return fpr_msg_inline_take(m);
}
static V take_at(acb_t *a, chan_t *c, uint32_t k) {
  uint32_t rh = c->rh;
  if (k == rh) { /* the head: no shifting, no lock (the caller loaded rt first) */
    ringv_t *rv = __atomic_load_n(&c->rv, __ATOMIC_ACQUIRE);
    V m = SLOT(rv, k);
    int needs_root = !ISINT(m);
    if (FPR_INL_CELL && needs_root && INL_HERE(rv, k, m)) {
      m = inline_take(a, m);
      needs_root = 0;
    }
    uw charge = rv->charge ? CHARGEAT(rv, k) : 0;
    __atomic_store_n(&c->rh, rh + 1, __ATOMIC_RELEASE); /* frees a slot */
    if (c->budget_owner) inbox_release(a, charge);
    if (needs_root) fpr_rx_push(a, m); /* the root dies with this turn (fpr.h fpr_rx_t) */
    return m;
  }
  /* shifting rewrites consumer-owned slots; a producer growing the
   * ring copies those same slots, so the two exclude each other */
  uw cell[FPR_INL_CELL ? FPR_INL_CELL / sizeof(uw) : 1];
  int inl = 0;
  fpr_lock(&a->shlock);
  ringv_t *rv = c->rv;
  V m = SLOT(rv, k);
  if (FPR_INL_CELL && INL_HERE(rv, k, m)) {
    /* its cell may be overwritten by the shift below: keep it here */
    uw total = fpr_msg_inline_total(m);
    __builtin_memcpy(cell, (char *)m - FPR_MANAGED_PREFIX, total);
    m = (V)((char *)cell + FPR_MANAGED_PREFIX);
    inl = 1;
  }
  uw charge = rv->charge ? CHARGEAT(rv, k) : 0;
  uint32_t first = rh & (rv->cap - 1);
  uint32_t last = k & (rv->cap - 1);
  if (!rv->inl && last > first) {
    /* This prefix is contiguous and contains no slot-relative pointers. */
    uint32_t count = last - first;
    __builtin_memmove(rv->slots + first + 1, rv->slots + first, count * sizeof(*rv->slots));
    if (rv->from)
      __builtin_memmove(rv->from + first + 1, rv->from + first, count * sizeof(*rv->from));
    if (rv->charge)
      __builtin_memmove(rv->charge + first + 1, rv->charge + first, count * sizeof(*rv->charge));
  } else for (uint32_t j = k; j != rh; j--) {
    V s = SLOT(rv, j - 1);
    /* a cell lives at its slot's index: it moves with it, or the producer
     * would reuse it while the message waits one slot up */
    if (FPR_INL_CELL && INL_HERE(rv, j - 1, s)) {
      uw total = fpr_msg_inline_total(s);
      __builtin_memcpy(INLAT(rv, j), INLAT(rv, j - 1), total);
      s = (V)(INLAT(rv, j) + FPR_MANAGED_PREFIX);
    }
    SLOT(rv, j) = s;
    if (rv->from) TAGAT(rv, j) = TAGAT(rv, j - 1);
    if (rv->charge) CHARGEAT(rv, j) = CHARGEAT(rv, j - 1);
  }
  if (!inl) {
    __atomic_store_n(&c->rh, rh + 1, __ATOMIC_RELEASE);
    fpr_unlock(&a->shlock);
    if (c->budget_owner) inbox_release(a, charge);
    if (!ISINT(m)) fpr_rx_push(a, m);
    return m;
  }
  /* the head slot is consumed but not yet released: the copy below may
   * park, and nothing may hold the spinlock across that */
  fpr_unlock(&a->shlock);
  m = inline_take(a, m);
  __atomic_store_n(&c->rh, rh + 1, __ATOMIC_RELEASE);
  if (c->budget_owner) inbox_release(a, charge);
  return m;
}

/* ---- boot: hart entry points (called from crt0) ----------------------- */

static acb_t main_acb; /* actor 0 */
static void *main_bkts[FPR_NBUCKETS];
/* an actor that has ended before it began: never in the ledger, never
 * scheduled.  A send to it answers "dead actor", a receive from it the
 * same; a confined process is shown it in place of the system's logger,
 * so its `log` lines go C's way, echoed on its own console (runtime.c
 * g_logger) */
static acb_t ended_acb;
V fpr_ended_actor(void) { return (V)&ended_acb; }

void fpr_actors_init(void) { /* hart 0, before fpr_smp_go */
  init_actor_tables();
  par_owner = 0;
  par_retired = 0;
  __builtin_memset(par_workers, 0, sizeof *par_workers * FPR_HART_SLOTS);
  __builtin_memset(par_used, 0, sizeof *par_used * FPR_HART_SLOTS);
  fpr_irq_hart = fpr_live_harts - 1; /* interrupts belong to the last hart */
  for (uw i = 0; i < fpr_live_harts; i++) hal_timer_park(i);
  main_acb.tid = T_ACTOR;
  main_acb.var = ST_READY;
  ended_acb.tid = T_ACTOR;
  ended_acb.var = ST_DEAD;
  ended_acb.gone = 1;
  main_acb.ch = chb_take();
  if (!main_acb.ch) fpr_cpanic("boot: no memory for actor 0's channels");
  main_acb.scan = 0;
  __builtin_memset(&main_acb.shlock, 0, sizeof main_acb.shlock);
  main_acb.prio = 0;
  main_acb.in_rq = 0;
  main_acb.mbdyn = 1; /* actor 0 hosts services: its rings grow */
  main_acb.mbcap = RING_CAP;
  for (int i = 0; i < MAXSND; i++) main_acb.ch[i].dyn = 1; /* the shared
                                 * ring too: chan_for only stamps the
                                 * dedicated slots, and a fan-in of
                                 * more than 7 senders lands there */
  main_acb.mem_reply = 0;
  main_acb.entry_hold = 0;
  main_acb.entry = 0; /* trampoline runs fpr_fn_main + fpr_exit */
  main_acb.id = 0;
  main_acb.hart = 0;
  main_acb.pin = 1; /* the result carrier never migrates */
  main_acb.parent = 0;
  main_acb.pid = 0;
  main_acb.external_cleanup = 0; main_acb.external_arg = 0;
  main_acb.mailbox_claimed = 0;
  main_acb.why[0] = 0; main_acb.ending = 0;
  main_acb.resources = 0;
  main_acb.scopes = 0;
  main_acb.rx.roots = 0; main_acb.rx.n = 0; main_acb.rx.cap = 0; main_acb.rx.block = 0;
  ledger_push(&main_acb);
  uw stk_sz = 0;
  char *stk = (char *)stack_block(&stk_sz);
  if (!stk) fpr_cpanic("boot: no block for actor 0's stack");
  fpr_pool_init(&main_acb.pool, main_bkts);
  main_acb.dp_n = main_acb.dp_oldest = 0;
  main_acb.msg_slab = 0;
  main_acb.stack = stk;
  main_acb.stack_sz = stk_sz;
  main_acb.slp_on = 0;
  main_acb.segs = main_acb.spare = 0;
  main_acb.stk_total = 0;
  stk_window(&main_acb, 0, stk, stk_sz);
  for (int i = 0; i < FPR_CTX_WORDS; i++) live_block(&main_acb)->ctx[i] = 0;
  fpr_ctx_fabricate(live_block(&main_acb)->ctx, (void (*)(void))trampoline,
                    ((uw)stk + stk_sz) & ~(uw)15, &fpr_harts[0]);
  enq(&fpr_harts[0], &main_acb);
  fpr_mem_spawn(); /* the memory actor, second in hart 0's queue */
}

void fpr_hart_main(int id) { /* boot stack becomes the hart loop */
  hart_loop(&fpr_harts[id]);
}

void fpr_hart_secondary(int id) {
  fpr_set_tp(&fpr_harts[id]);
  fpr_rvv_enable(); /* mstatus.VS is per-hart */
  hart_loop(&fpr_harts[id]);
}

