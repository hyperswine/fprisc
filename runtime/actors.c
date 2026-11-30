/* actors.c — actor runtime v3: MULTI-HART, ALL-SPSC.
 *
 * v2 gave every actor per-sender SPSC channels precisely so that going
 * multi-hart would be a FENCE INSERTION, not a redesign.  This is that
 * insertion, plus the scheduler restructure it forces:
 *
 *   TOPOLOGY.  Every ring in the system still has exactly one writer
 *   and one reader:
 *     - message channels: writer = the sender ACTOR (an actor runs on
 *       exactly one hart at a time and never migrates), reader = the
 *       owning actor.  The v2 storage is unchanged; head/tail crossings
 *       now carry acquire/release.
 *     - wake/spawn shipping: a FPR_NHARTS x FPR_NHARTS matrix of SPSC
 *       rings of acb pointers; writer = source hart, reader = owner
 *       hart.  No shared run queue, no CAS loop on a list, ever.
 *   The only non-ring shared-mutable state is the actor STATUS word
 *   (a 3-state CAS: the wake protocol needs consensus on who enqueues)
 *   and the ARC table (spin-locked in runtime.c).
 *
 *   SCHEDULER.  Each hart runs a hart loop on its boot stack: drain
 *   inbound wake rings into the local FIFO run queue, run one actor to
 *   its next safepoint (block / yield / fuel exhaustion / death), and
 *   loop.  Actors are PINNED to the hart that spawnOn named (plain
 *   spawn = current hart); `main` itself is actor 0 on hart 0, spawned
 *   like everyone else so the boot stack can become the hart loop.
 *
 *   FUEL is per-hart now: generated code decrements 0(tp) -- see the
 *   fpr_hart_t essay in fpr.h.  The quantum refill sites are unchanged.
 *
 *   THE BLOCK/WAKE PROTOCOL (the one lost-wakeup trap in this design):
 *     sender:   publish message (release rt)
 *               fence seq_cst
 *               if CAS(status, BLOCKED -> READY) succeeds: ship(acb)
 *     receiver: scan channels; if satisfied, take it
 *               CAS(status, READY -> BLOCKED); fence seq_cst
 *               RE-SCAN; if now satisfied: CAS back to READY, continue
 *               else switch to the hart loop
 *     Both sides put a seq_cst fence between "my write" and "their
 *     flag", the Dekker pattern; whoever loses the race still sees the
 *     other's write, so a message published while blocking is either
 *     re-scanned by the receiver or CAS-woken by the sender.  Spurious
 *     wakes and duplicate run-queue entries are possible and HARMLESS:
 *     all entries for an actor land on its one owner hart, so execution
 *     is always sequential; a stale entry for a BLOCKED actor is
 *     skipped by deq (each real wake re-ships).
 *
 *   DEADLOCK detection had to become global: an empty local queue just
 *   means the work is elsewhere.  Hart 0's loop declares deadlock only
 *   when (all harts idle) && (someone is blocked) && (the global
 *   activity counter has not moved) held stable across a long window --
 *   any in-flight send keeps its hart non-idle, so a stable window is a
 *   real deadlock, not a race.
 *
 * Lifetime semantics from v2 kept: body-return = death, send-to-dead =
 * silent no-op, stacks leak on death, selective receive by sender /
 * by Result type over the same rings.  kill of a RUNNING actor on
 * another hart is advisory: it lands at that actor's next safepoint.
 */
#include "fpr.h"
#include "sched_probe.h"

/* An actor's FIRST stack: exactly one 128 KiB buddy block.  It was 256 KiB,
 * which the buddy rounded (with its header) to a 512 KiB block -- reasonable
 * when a stack was all an actor would ever have, and half a megabyte of every
 * session of a live server now that stacks GROW (fpr_stack_grow): an actor that
 * needs depth gets it, in doubling segments, and one that does not never pays. */
#ifndef FPR_STACK_SZ
#define FPR_STACK_SZ (128 * 1024 - 2 * sizeof(uw))
#endif
#define STACK_SZ FPR_STACK_SZ
#define MAXSND 8    /* channel slots per actor: MAXSND-1 dedicated (one
                     * sender each, SPSC) + ONE SHARED overflow ring for
                     * every further sender (MPSC under a lock, entries
                     * tagged with the sender so selective receive still
                     * works).  A hub -- a register with a thousand
                     * sessions, a service with a thousand clients -- is
                     * bounded by memory, not by this constant. */
#define SHIDX (MAXSND - 1) /* the shared ring's slot */
#define SHARED_KEY ((uw)1) /* its sender key: never an acb address */
#define RING_CAP 64  /* the DEFAULT ring: messages per channel, power of
                      * two, inline in the channel block.  spawnCap sets
                      * another: Static n never grows (a WCET bound),
                      * Dynamic n doubles from the buddy when full. */
#define RING_MAX (1u << 20)
/* Opt-in best-effort Dynamic n rings start inline and acquire their
 * requested capacity when the first inline ring fills. */
#ifndef FPR_LAZY_DYNAMIC_RINGS
#define FPR_LAZY_DYNAMIC_RINGS 0
#endif
#ifndef XCAP
#define XCAP 64     /* acb pointers per cross-hart wake ring (a full ring overflows to xov) */
#endif

/* A scheduling slice, in the unit a tick charges.  Ticks are weighted by
 * the target instructions they cover (Codegen.Bounds.tickWeights,
 * docs/2026-11-11-WEIGHTED-TICKS.md), so the slice is an instruction
 * budget for generated code; calls into this runtime are not counted.
 * FPR_UNIT_TICKS (FPR_NO_TICK_WEIGHT=1 builds) is the old unit: one per
 * function entry or loop iteration, about fifty instructions each. */
#ifdef FPR_UNIT_TICKS
#define FUEL_QUANTUM 2000
#else
#define FUEL_QUANTUM 100000
#endif

enum { ST_READY, ST_BLOCKED, ST_DEAD };

/* the ring IN FORCE for a channel: capacity, slots and (the shared ring
 * only) the per-entry sender tags, one block -- so a reader that loads
 * `rv` once sees a consistent (cap, slots) pair.  Growth allocates a
 * new block, copies [rh, rt) by logical index and swaps the pointer;
 * the old block stays on the `old` chain until the channel block is
 * reused (a reader may still hold it), which the epoch limbo already
 * guarantees is quiescent.  The default lives inline (rv0/slots0). */
typedef struct ringv {
  uint32_t cap, pad;
  V *slots;
  uw *from;           /* sender tags, the shared ring only; else 0 */
  uw *charge;         /* per-message admission charge for bounded inboxes */
  char *inl;          /* FPR_INL_CELL bytes per slot: small flat messages
                       * carried in the ring (fpr_msg_inline_size); 0 = none */
  struct ringv *old;  /* the ring this one replaced (freed at reuse) */
} ringv_t;
#define SLOT(rv, k) ((rv)->slots[(k) & ((rv)->cap - 1)])
#define TAGAT(rv, k) ((rv)->from[(k) & ((rv)->cap - 1)])
#define CHARGEAT(rv, k) ((rv)->charge[(k) & ((rv)->cap - 1)])
#define INLAT(rv, k) ((rv)->inl + (uw)((k) & ((rv)->cap - 1)) * FPR_INL_CELL)
/* a slot-carried message lives in ITS slot's cell of the ring in force:
 * pushes write it there, the shift in take_at moves it with its slot, and
 * ring_install moves it into the new ring */
#define INL_HERE(rv, k, m) ((rv)->inl && (char *)(m) == INLAT(rv, k) + FPR_MANAGED_PREFIX)

/* one SPSC channel: bound to a single sender for the actor's lifetime.
 *
 * Cache lines (2026-10-01, docs/2026-10-01-XHART.md): the producer's fields
 * (rt, rv, its cached view of rh) share one line, the consumer's head rh
 * has its own, and the producer re-reads rh only when its cached view says
 * the ring is full.  With both on one line, a producer and a consumer
 * running at the same time on two harts moved that line between the cores
 * on EVERY message: cross-hart streaming ran at 11.5M messages/s against
 * 20M once the receiver stopped sleeping between batches. */
#ifndef FPR_CACHELINE
#if defined(__APPLE__) && defined(__aarch64__)
#define FPR_CACHELINE 128
#else
#define FPR_CACHELINE 64
#endif
#endif
typedef struct {
  uw sender;       /* sender id + 1; 0 = unbound (claimed by CAS) */
  uint32_t rt;     /* free-running tail: producer-owned; count = rt - rh */
  uint32_t rh_seen; /* the producer's last view of rh (never ahead of it) */
  uint32_t dyn;    /* 1 = the ring doubles when full (Dynamic n) */
  uint32_t pad;
  ringv_t *rv;     /* the ring in force (producer swaps it; readers
                    * load it AFTER rt: the producer publishes rv
                    * before rt, so a seen rt is covered by the rv) */
  uint32_t rh __attribute__((aligned(FPR_CACHELINE))); /* free-running head: consumer-owned */
  uint32_t rt_seen; /* the consumer's last view of rt (never ahead of it) */
  ringv_t rv0 __attribute__((aligned(FPR_CACHELINE))); /* the inline default */
  V slots0[RING_CAP];
  struct fpr_acb *budget_owner;
} chan_t;
uw fpr_ring_grows, fpr_send_full; /* growths; sends refused for a full ring */

#define DP_N 16
typedef struct chblk {
  chan_t ch[MAXSND];
  uw shfrom[RING_CAP]; /* the shared ring's per-entry sender tags (its inline ring) */
  /* Only the running owner and its exclusive reaper use these fields.
   * Recycle them with the rings after the existing epoch grace period. */
  uw ctx[FPR_CTX_WORDS];
  fpr_pends_t pends;
  fpr_slab_t *dp[DP_N];
  struct chblk *nx;
  uw stamp[FPR_NHARTS];
} chblk_t;

typedef struct fpr_acb {
  uint32_t tid, var; /* var = status word (atomic; doubles as header) */
  uint32_t reaping; /* exactly one hart may tear down this immortal identity */
  uint32_t migrating_ready; /* carry the backlog timestamp across a steal */
  chan_t *ch; /* first field of the recyclable chblk_t */
  uint32_t scan; /* round-robin cursor for fair receive (owner-only) */
  uint32_t mbdyn;  /* mailbox policy: 1 = rings grow (Dynamic n) */
  uint32_t mbcap;  /* initial ring capacity per channel (spawnCap) */
  fpr_lock_t inbox_lock;
  uw inbox_max_messages, inbox_max_bytes, inbox_messages, inbox_bytes;
  uw *inbox_charges;
  /* A send may park while copying/growing. Reaping the actual sender
   * returns this unpublished reservation and promoted root exactly once. */
  struct fpr_acb *send_to;
  uw send_charge;
#if FPR_SENDER_CREDITS
  struct fpr_acb *credit_to;
  uw credit_bytes;
#endif
  V send_root;
  fpr_slab_t *send_hold;
  fpr_slab_t *entry_hold; /* admitted entry copy: separate from the local heap */
  V entry;       /* PAP to run: body = entry(self); 0 for main */
  struct fpr_acb *next; /* run-queue link (owner hart only) */
  struct fpr_acb *bl_next; /* backlog link (owner hart only) */
  uw ready_at; /* g_adm stamp when it entered a backlog (aging tier) */
  uw weight;   /* selection weight for the randomized default tier (>=1) */
  char *stack;
  uw id;
  uw hart;         /* owner hart (donation can move it unless pin) */
  uw pin;          /* 1 = never donated: actor 0, and spawnOn-placed
                    * actors -- explicit placement is an affinity
                    * contract (a graphics actor's EGL context is bound
                    * to its hart's thread on hosted targets) */
  uw parent;              /* spawner's actor id (0 = the boot actor) */
  uw pid;                 /* owning process: 0 = the boot image
                           * (System.qa / the hosted app); a loaded
                           * process's actors carry its pid -- the ONLY
                           * kernel/process distinction that remains */
  struct fpr_acb *all_nx; /* the all-actors ledger (monitor's walk) */
  /* the borrow window (fpr_drop_park): a message slab whose root this
   * actor dropped stays HELD until its next receive -- the compiler's
   * autodrop drops right after the destructure while the arm still
   * reads the children.  Slabs are shared by many messages now (send
   * packs), so a dropper records a hold per slab instead of chaining
   * the slab itself; DP_N outstanding is plenty (one window holds the
   * messages of one activation), and an overflow retires the oldest. */

  uint8_t dp_n, dp_oldest;
  fpr_slab_t *msg_slab; /* the slab this actor's sends pack into (runtime.c) */
  fpr_pool_t pool; /* this actor's slabs + recycle buckets (slab refactor) */
  struct fpr_pool *pool_override; /* Sys.arena / Sys.loopWith: the arena this ACTOR is
                                   * inside, or 0.  It was a hart field until 2026-10-02:
                                   * an actor parked inside its arena (a call's wait) let
                                   * every other actor the hart ran allocate into that arena,
                                   * torn down at the step's end under them. */
  fpr_lock_t shlock; /* producers' lock on the shared ring */
  uw wait_kind, wait_arg; /* while BLOCKED: 1 any, 2 from(arg = sender acb), 3 res */
  uint8_t tr[16]; uw tr_i; /* scheduler transition trace (site codes; the deadlock dump reads it) */
  uint32_t running; /* 0, or 1 + the hart whose loop has switched into this context and not yet back */
  uint32_t irq_target; /* bound to an interrupt source: the world outside can wake it */
  struct fpr_acb *slp_next; /* the hart's sleeper list (Sys.sleepUs) */
  struct fpr_acb *x_next;   /* the destination hart's wake overflow stack (xpush, a full ring) */
  uint64_t wake_at;         /* its deadline, mtime ticks */
  uw prio; /* 1: admitted ahead of the backlog (the memory actor: every
            * other actor's allocation waits on it, so it never queues
            * behind them -- backlog_add / select_backlog) */
  volatile uw mem_reply; /* the memory actor's answer to this actor's
                          * pending request (fpr_mem_take): MEM_PENDING
                          * while it waits, then the block (0 = denied) */
  uw in_rq; /* owner-only: admitted to the run queue, not yet popped.  A
             * STALE SHIP -- a waker flipped us READY, we noticed and
             * ran on, then parked again and were re-woken and admitted
             * before the first waker's push landed -- must not add us
             * to the backlog a second time: the next admission would
             * queue us twice and the run queue would loop on itself
             * (found with the memory actor, woken thousands of times
             * a second and admitted ahead of everyone). */
  uw in_bl; /* owner-only: on this hart's backlog list right now.  A second
             * enqueue of a listed actor -- a waker's ship racing the
             * receiver's own early un-block, then a yield -- used to
             * re-link it: bl_next zeroed mid-list (entries after it
             * lost) or the tail pointed at itself (a cycle the selector
             * walked forever, the hart "idle" with work in its rings). */
  uw stack_sz; /* the stack's real size, read BEFORE its guard went up (the
                * block header that says so lies inside the guard). */
  /* growable stacks: the segments linked in after `stack` (newest first), one
   * kept warm, and the check values of the segment last known to hold sp */
  struct stkseg *segs, *spare;
  uw stk_lo, stk_span, stk_total;
  /* Sys.sleepUs: linked on hart `slp_hart`'s sleeper list right now (see a_sleep_us) */
  uw slp_on, slp_hart;
  /* set by the sleeper itself when it must sleep again while still linked on
   * another hart's list (it migrated): that hart unlinks it and wakes it */
  uw slp_cancel;
  /* receiveFromRes: the sender this actor is parked on (0 when not; its low
   * bit is set once the dying sender has picked it to wake), and how many
   * actors are parked on THIS one */
  void (*external_cleanup)(void *);
  void *external_arg;
  fpr_resource_t *resources;
  struct fpr_acb *watch;
  uw watchers;
  /* the actors parked on THIS one, linked through their watch_nx under
   * watch_lock: a death wakes them without walking the ledger of every
   * actor ever spawned (it did, and 80,000 watched workers took 110 s) */
  struct fpr_acb *watch_head, *watch_nx;
  fpr_lock_t watch_lock;
  char why[FPR_WHY_BYTES]; /* why it died: a trap's text, "killed"; empty = it returned */
  struct pidpol *pol;      /* its process's confinement or ending, if any (Sys.confine, Sys.killPid);
                            * what it spawns into the same process inherits it */
  uint8_t budget_refused;  /* its last take was refused by that budget, not by the machine */
#ifdef FPR_COST_PROBE
  uint64_t probe_shipped, probe_drained; /* cross-hart latency stamps (XHART.md) */
#endif
  struct fpr_scope *scopes; /* active scratch regions on this actor's stack */
  fpr_rx_t rx; /* the message roots this actor took in the current turn (fpr.h) */
  uw io_slot1; /* fpr_io_wait: 1 + the I/O slot it is parked on, or 0 */

} acb_t;

static chblk_t *live_block(acb_t *a) { return (chblk_t *)a->ch; }
#define TR(a, code) do { (a)->tr[(a)->tr_i++ % 16] = (uint8_t)((code) * 8 + (fpr_hart() ? fpr_hart()->id : 7)); } while (0)

fpr_plane_actors_t *fpr_plane_actors = 0; /* see fpr.h: NULL = this image is the plane */
static void spawn_gate(void);     /* confined processes, at the end of this file */
static void pol_quiet(acb_t *a);
fpr_plane_memory_t *fpr_plane_memory = 0; /* NULL = this image owns its heap */
static void dl_put(char **p, const char *e, const char *str);
static void dl_num(char **p, const char *e, uw u);
static void dl_out(const char *b, uw n);
static int p_from(acb_t *a, uw sid);      /* fwd: the deadlock dump and block_unless name them */
static int p_res(acb_t *a, uw unused);
static uint32_t ch_count(chan_t *c);

/* ---- deferred message-slab release (see fpr.h) ----------------------
 * Called under arc_lock when the last promoted root in an ownerless
 * slab is dropped: the dropper takes a HOLD on the slab until its next
 * receive (its borrow window); a context with no actor has no window,
 * and the slab goes home now unless someone else holds it. */
void fpr_drop_park(fpr_slab_t *sl) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a) { /* hart-loop context: no borrower; home if nothing keeps it */
    if (sl->holds == 0 && sl->escaped == 0) fpr_slab_release(sl);
    return;
  }
  fpr_slab_t **slots = live_block(a)->dp;
  /* This dropper's hold is taken BEFORE a full list gives up its oldest:
   * the oldest entry can be this same slab. Releasing it first let its last
   * hold go while no root was left (escaped 0), freeing the slab, and the
   * re-park then held and later released it again -- a double free that
   * corrupted buddy's lists (a cycle spun every hart: the GUI shell's
   * Files freeze, docs/2026-11-27-DROP-PARK-DOUBLE-FREE.md). */
  sl->holds++;
  if (a->dp_n == DP_N) {
    uw oldest = a->dp_oldest;
    fpr_slab_t *old = slots[oldest];
    slots[oldest] = sl;
    a->dp_oldest = (oldest + 1) % DP_N;
    fpr_slab_unhold(old, 1);
  } else {
    slots[a->dp_n++] = sl;
  }
}
static void drop_drain(acb_t *a) {
  if (!a->dp_n) return;
  uw n = a->dp_n;
  a->dp_n = a->dp_oldest = 0;
  fpr_slabs_unhold(live_block(a)->dp, n);
}
fpr_slab_t **fpr_acb_msg_slot(struct fpr_acb *a) { return &a->msg_slab; }
void fpr_drop_drain_current(void) {
  acb_t *a = fpr_hart()->current;
  if (a) drop_drain(a);
}

fpr_pool_t *fpr_acb_pool(struct fpr_acb *a) { return &a->pool; }
struct fpr_pool **fpr_acb_override_slot(struct fpr_acb *a) { return &a->pool_override; }
struct fpr_scope **fpr_acb_scope_slot(struct fpr_acb *a) { return &a->scopes; }
fpr_rx_t *fpr_acb_rx(struct fpr_acb *a) { return &a->rx; }
fpr_pends_t *fpr_acb_pends(struct fpr_acb *a) { return &live_block(a)->pends; }

/* big raw blocks (stacks, acbs, rings): the memory actor's buddy on an
 * image that owns one (fpr_mem_own -- a machine boot, the qosp app);
 * inside a loaded process without a buddy, a grant from the loader.
 * `direct` asks for the never-waiting path (a spinlock is held). */
static void *big_block_d(uw n, int direct) {
  if (fpr_mem_own) return direct ? fpr_mem_take_direct(n) : fpr_mem_take(n);
  fpr_grant_t g = fpr_grow_counted(n, 4); /* big-block: stacks/acbs */
  return (g.ptr && g.size >= n) ? g.ptr : 0;
}
static void *big_block(uw n) { return big_block_d(n, 0); }
/* the usable size of a block big_block handed out */
static uw big_block_size(void *p, uw want) {
  return fpr_mem_own ? buddy_block_usable_size(p) : want;
}

/* ---- spawn-side blocks ---------------------------------------------
 * With a memory actor, a dead actor's stack simply goes home (a one-
 * way free from the reaper) and the next spawn asks for a fresh one;
 * the recycling that process mode needed -- grants are never returned
 * to a loader, so without it every spawn leaked a stack grant and a
 * mostly-empty acb grant (pshell burned an arena in seconds) -- stays
 * only for that legacy mode (fpr_mem_own == 0):
 *
 *   stacks: all STACK_SZ, so dead stacks go on a free list and the
 *           next spawn pops one;
 *   acbs:   PERMANENT by contract (the acb IS the actor value that
 *           send-to-dead reads), so they cannot be recycled -- but a
 *           bump arena carves many acbs from one block instead of
 *           wasting a 64 KiB minimum block on each 250 B acb.  That
 *           carve stays in both modes. */
static fpr_freelist_t stack_fl; /* the one freelist discipline (fpr.h) */
static fpr_lock_t acb_lock;     /* the acb bump arena below */
static char *acb_hp, *acb_end;
static fpr_freelist_t acb_unpublished;

/* pool telemetry, always on, PULL-based (Sys.memStats reads them):
 * a print at an allocation site is a syscall inside the allocator */
uw fpr_stk_pushes, fpr_stk_misses, fpr_spawns, fpr_chb_carves;
static void stack_recycle(void *p, uw size);
static V spawn_on_pid(uw hart, V f, uw pin, uw pid);

/* ---- the stack guard ---------------------------------------------------
 * A stack is a fixed STACK_SZ, and running off its low end used to be
 * silent: SIGBUS with no word said on a hosted system, whatever lay below
 * overwritten on bare metal (docs/2026-09-19-BOUNDS.md: building a 20,000-element
 * list by plain recursion).  The core cannot fix that -- a guard is a fact
 * about the MACHINE (an inaccessible page, a PMP region) -- so it asks the
 * HAL at the two places a stack changes hands.  The defaults do nothing.
 * The buddy header and the recycler's list node both live at a stack's
 * low end, inside the guard, so it comes off before a stack goes home. */
__attribute__((weak)) void hal_stack_guard(void *lo, uw size) { (void)lo; (void)size; }
__attribute__((weak)) void hal_stack_unguard(void *lo, uw size) { (void)lo; (void)size; }
/* The RUNNING actor's current stack segment starts at `lo` (0: no actor runs
 * on this hart now).  For a machine without guard pages whose CPU has a
 * watchpoint (machine/esp-idf: no MMU), so a write into the segment's bottom
 * -- C code past the headroom -- is a named fault, not a quiet write into
 * the neighbouring heap block.  Told at switch-in, whenever the segment
 * changes, and on the way back to the hart loop. */
__attribute__((weak)) void hal_actor_stack(void *lo) { (void)lo; }

/* A stack is as big as the block it was GIVEN.  STACK_SZ is what is asked
 * for; the buddy rounds (size + its header) up to a power of two, so a
 * 256 KiB request is a 512 KiB block -- and the top half used to sit
 * unused while the stack overflowed out of the bottom.  (tests/dtree.fpr
 * needs ~400 KiB: it ran past a 256 KiB stack on every run, into the
 * previous block's unused half, and passed by that accident until the
 * guard said so.)  Same memory, the whole block, the guard at its true
 * low end.  A process's grant is only known to be what was wanted. */
/* A stack keeps its guard while it waits in its hart's cache (warm_put,
 * with the block caches below): guarding and unguarding are two mprotect
 * calls per actor, and under four spawners they were most of the time
 * left.  Whether the block is charged to a budget is in its buddy header,
 * which the guard covers, so stack_guarded notes it in the block's top
 * word (STACK_NOTE bytes the stack does not use) before the guard goes on:
 * only a plain stack is kept, and only an uncharged spawner is given one. */
#define STACK_NOTE 16
static void *warm_take(uw *size);
static int warm_put(void *p, uw size);
static int spawner_charged(void);
static void *stack_guarded(void *p, uw *size) {
  if (!p) return 0;
  *size = big_block_size(p, STACK_SZ); /* reads the header the guard is about to cover */
  if (fpr_mem_own) {
    if (!fpr_charge_sized(p, *size)) return 0;
    *size -= STACK_NOTE;
    *(uw *)((char *)p + *size) = buddy_tag_of(p) == 0;
  }
  hal_stack_guard(p, *size);
  return p;
}
static void *stack_block(uw *size) {
  if (fpr_mem_own) {
    void *warm = spawner_charged() ? 0 : warm_take(size);
    if (warm) return warm; /* guarded already, and nobody's to pay for */
    return stack_guarded(fpr_mem_take(STACK_SZ), size);
  }
  void *p = fpr_fl_take(&stack_fl, STACK_SZ);
  if (p) return stack_guarded(p, size);
  __atomic_add_fetch(&fpr_stk_misses, 1, __ATOMIC_RELAXED);
  /* SELF-TOPPING on a miss: take two, keep one warm.  A miss means
   * live+in-flight actors exceeded pool depth, so depth converges to
   * the real concurrency and each level is paid for at most once --
   * without this the boot immortals consume any fixed pre-warm and
   * the spawn-vs-death-epilogue race keeps finding an empty pool
   * (measured: 13 misses/8k spawns, ~12KB/s of permanent stacks). */
  void *spare = big_block(STACK_SZ);
  if (spare) stack_recycle(spare, 0); /* never guarded */
  return stack_guarded(big_block(STACK_SZ), size);
}

/* a dead actor's stack: home to the memory actor, or the recycler */
static void stack_recycle(void *p, uw size) {
  if (size && fpr_mem_own && *(uw *)((char *)p + size) && warm_put(p, size)) return; /* kept, guard on */
  if (size) hal_stack_unguard(p, size);
  if (fpr_mem_own) { fpr_mem_give(p); return; }
  fpr_fl_put(&stack_fl, p, STACK_SZ);
  __atomic_add_fetch(&fpr_stk_pushes, 1, __ATOMIC_RELAXED);
}

/* ---- growable stacks ----------------------------------------------------
 * An actor's stack is not a size.  Every function entry the compiler cannot
 * prove shallow checks that sp still has FPR_STACK_HEADROOM below it in the
 * segment it is in (two loads, a subtract, a branch: Codegen.hs stackCheck);
 * when it has not, fpr_stack_grow links in a NEW segment twice the size of
 * the last -- the mailbox ring's `Dynamic n` doubling -- and the function
 * continues with sp there.  Nothing moves: a frame is addressed through its
 * frame pointer and the epilogue restores sp FROM the frame pointer, so the
 * function that grew returns into the old segment by itself, with no
 * trampoline and no per-architecture assembly.  (Moving a live stack is not
 * possible here: C frames and saved frame pointers hold addresses into it.)
 *
 * Release is lazy.  Once sp has returned to an older segment the newer ones
 * are dead, but nothing runs at that moment; the next failed check notices
 * sp is not in the newest segment, pops the dead ones (keeping one warm, so a
 * call that straddles a boundary in a loop never allocates twice) and
 * re-answers.  reap() frees the rest.
 *
 * The headroom is what C gets: the runtime's own calls run on the actor's
 * stack and are not checked.  The guard page stays below every segment as
 * the backstop for them, and for a single frame larger than the headroom.
 * fpr_stack_max is policy, not capacity: the ceiling on one actor's stack,
 * so that run-away recursion is a named panic instead of the machine's
 * memory.  Bare metal has no guard page, and needs none for FP-RISC frames
 * any more: the check is the guard. */
/* The headroom comes out of the first segment, so it must be smaller than
 * it: half of it, up to 64 KiB (unix: 64 KiB less 8 bytes of a 128 KiB first
 * segment, as before; the ESP32-P4's 64 KiB segment: 32 KiB).  It was a flat 64 KiB,
 * and on the board's 64 KiB segment `size - FPR_STACK_HEADROOM` wrapped to
 * a huge span: the check always passed, stacks never grew, and deep
 * recursion wrote past the segment until the board reset
 * (docs/2026-10-03-ESP-LIMITS.md item 1).  Grown segments are at least twice
 * the first, so the first is the one this must fit. */
#ifndef FPR_STACK_HEADROOM
#define FPR_STACK_HEADROOM ((uw)STACK_SZ / 2 < (uw)64 * 1024 ? (uw)STACK_SZ / 2 : (uw)64 * 1024)
#endif
_Static_assert(FPR_STACK_HEADROOM < STACK_SZ,
               "FPR_STACK_HEADROOM must leave the first stack segment room to run: "
               "the stack check subtracts it from the segment size");
/* A shallow leaf (Codegen.Target.Common.shallowEntry, the hosted x86-64
 * default) skips its check and runs at most 1048 bytes below stk_lo: the
 * check's 8-byte slack, the call pad and return address, a frame of at most
 * 1024 bytes.  The runtime's own calls from it still need room under that. */
#define FPR_SHALLOW_RESERVE 1048
_Static_assert(FPR_STACK_HEADROOM > FPR_SHALLOW_RESERVE,
               "FPR_STACK_HEADROOM must cover a shallow leaf's reserve: generated code stays inside the segment");
uw fpr_stack_max = (uw)1 << 30;

/* A stack that cannot grow is the ACTOR's failure, not the machine's
 * (docs/2026-10-17-CONFINED-PROCESSES.md): it runs on what is left of the
 * headroom -- the message is built on this stack, fpr_exhausted takes no
 * lock and allocates nothing -- and the actor ends with the reason (its
 * whole process, when that is confined); actor 0 still panics. */
static void fpr_panic_stack(const char *what, uw kib) __attribute__((noreturn));
static void fpr_panic_stack(const char *what, uw kib) { /* "<what><kib> KiB" */
  char msg[128];
  char *p = msg;
  for (; *what && p < msg + 96; what++) *p++ = *what;
  char d[24];
  int n = 0;
  do { d[n++] = (char)('0' + kib % 10); kib /= 10; } while (kib);
  while (n) *p++ = d[--n];
  for (const char *t = " KiB"; *t; t++) *p++ = *t;
  *p = 0;
  fpr_exhausted(msg);
}

typedef struct stkseg { struct stkseg *prev; char *lo; uw size; } stkseg_t; /* at the segment's TOP */

static void stk_window(acb_t *a, fpr_hart_t *h, char *lo, uw size) {
  /* a segment no larger than the headroom would wrap the span below, and
   * the check would never fire: refuse it by name, never run on it */
  if (size <= FPR_STACK_HEADROOM) {
    if (h) { h->stk_lo = 0; h->stk_span = ~(uw)0; }
    fpr_panic_stack("stack: a segment no larger than the headroom cannot be checked: ", size >> 10);
  }
  a->stk_lo = (uw)lo + FPR_STACK_HEADROOM;
  a->stk_span = size - FPR_STACK_HEADROOM;
  if (h) { h->stk_lo = a->stk_lo; h->stk_span = a->stk_span; hal_actor_stack(lo); }
}
static void stkseg_free(stkseg_t *g) {
  char *lo = g->lo;
  uw size = g->size;
  hal_stack_unguard(lo, size);
  if (fpr_mem_own) fpr_mem_give(lo);
  else fpr_fl_put(&stack_fl, lo, size); /* a loader's grant is never returned */
}
static void stk_release_all(acb_t *a) {
  while (a->segs) { stkseg_t *g = a->segs; a->segs = g->prev; stkseg_free(g); }
  if (a->spare) { stkseg_free(a->spare); a->spare = 0; }
  a->stk_total = 0;
}

static uw stack_grow_at(uw sp);
static uw stack_reserve_at(uw sp, uw bytes);
uw fpr_stack_grow(void) {
  uw sp = (uw)__builtin_frame_address(0);
  /* a loaded process's actors are the PLANE's: its scheduler grows them */
  if (fpr_plane_memory) return fpr_plane_memory->stack_grow(sp);
  return stack_grow_at(sp);
}
uw fpr_stack_reserve(uw sp, uw bytes) {
  if (fpr_plane_memory) {
    if (fpr_plane_memory->abi != FPR_PLANE_MEMORY_ABI || !fpr_plane_memory->stack_reserve)
      fpr_cpanic("plane memory ABI mismatch: sized stack reservation unavailable");
    return fpr_plane_memory->stack_reserve(sp, bytes);
  }
  return stack_reserve_at(sp, bytes);
}
static uw stack_grow_at(uw sp) { return stack_reserve_at(sp, 0); }
static uw stack_reserve_at(uw sp, uw bytes) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a || !a->stack) { /* the hart loop, a boot stack: not ours to grow */
    if (bytes) fpr_cpanic("stack reservation requires an actor-owned stack");
    if (h) { h->stk_lo = 0; h->stk_span = ~(uw)0; }
    return 0;
  }
  /* Reject a sized foreign-stack request before considering any live
   * segment for reclamation. The entry shim passes its actual pre-frame SP. */
  if (bytes) {
    int known = sp >= (uw)a->stack && sp <= (uw)a->stack + a->stack_sz;
    for (stkseg_t *g = a->segs; !known && g; g = g->prev)
      known = sp >= (uw)g->lo && sp < (uw)g->lo + g->size;
    if (!known) fpr_cpanic("stack reservation requires an actor-owned stack");
  }
  /* segments sp has left are dead: pop them, the largest stays warm.  The
   * watched segment is the one being popped, and freeing writes its bottom
   * (the allocator's header): unwatch first; stk_window below re-arms. */
  if (a->segs && !(sp >= (uw)a->segs->lo && sp < (uw)a->segs->lo + a->segs->size)) hal_actor_stack(0);
  while (a->segs && !(sp >= (uw)a->segs->lo && sp < (uw)a->segs->lo + a->segs->size)) {
    stkseg_t *g = a->segs;
    a->segs = g->prev;
    a->stk_total -= g->size;
    if (!a->spare) a->spare = g;
    else if (g->size > a->spare->size) { stkseg_free(a->spare); a->spare = g; }
    else stkseg_free(g);
  }
  char *lo = a->segs ? a->segs->lo : (char *)a->stack;
  uw size = a->segs ? a->segs->size : a->stack_sz;
  if (sp < (uw)lo || sp > (uw)lo + size || (!bytes && sp == (uw)lo + size)) {
    if (bytes) fpr_cpanic("stack reservation requires an actor-owned stack");
    h->stk_lo = 0; h->stk_span = ~(uw)0;
    return 0;
  }
  stk_window(a, h, lo, size);
  if (bytes <= sp - (uw)lo && sp - bytes - a->stk_lo < a->stk_span) return 0;
  /* Every sized request includes C headroom and the top segment header.
   * Round before allocation: a large frame can need more than one doubling.
   * No subtraction, rounding or actor-total calculation may wrap. */
  const uw max = ~(uw)0;
  if (bytes > max - FPR_STACK_HEADROOM - sizeof(stkseg_t) - 31 || size > (max - FPR_BUDDY_HEADER)/2)
    fpr_panic_stack("stack overflow -- reservation exceeds the address range: ", bytes >> 10);
  uw minimum = bytes + FPR_STACK_HEADROOM + sizeof(stkseg_t) + 31;
  uw capacity = 1;
  while (capacity < size + FPR_BUDDY_HEADER) {
    if (capacity > max/2) fpr_panic_stack("stack overflow -- reservation exceeds the address range: ", bytes >> 10);
    capacity *= 2;
  }
  if (capacity > max/2) fpr_panic_stack("stack overflow -- reservation exceeds the address range: ", bytes >> 10);
  capacity *= 2;
  while (capacity - FPR_BUDDY_HEADER < minimum) {
    if (capacity > max/2) fpr_panic_stack("stack overflow -- reservation exceeds the address range: ", bytes >> 10);
    capacity *= 2;
  }
  uw want = capacity - FPR_BUDDY_HEADER;
  if (a->stack_sz > fpr_stack_max || a->stk_total > fpr_stack_max - a->stack_sz ||
      want > fpr_stack_max - a->stack_sz - a->stk_total) {
    h->stk_lo = 0; h->stk_span = ~(uw)0; /* the panic path runs on what is left */
    fpr_panic_stack("stack overflow -- the actor's stack reached its ceiling, fpr_stack_max, at ", (a->stack_sz + a->stk_total) >> 10);
  }
  stkseg_t *g = 0;
  char *nlo;
  uw nsz;
  if (a->spare && a->spare->size >= want && a->spare->size <= fpr_stack_max - a->stack_sz - a->stk_total) {
    nlo = a->spare->lo; nsz = a->spare->size; a->spare = 0;
  } else {
    nlo = (char *)big_block_d(want, 1);
    if (nlo) {
      nsz = big_block_size(nlo, want);
      nlo = (char *)fpr_charge_sized(nlo, nsz);
    }
    if (!nlo) {
      h->stk_lo = 0; h->stk_span = ~(uw)0;
      fpr_panic_stack("stack overflow -- no memory to grow the actor's stack by ", want >> 10);
    }
    if (nsz > fpr_stack_max - a->stack_sz - a->stk_total) {
      if (fpr_mem_own) fpr_mem_give(nlo);
      fpr_panic_stack("stack overflow -- rounded segment exceeds the actor ceiling: ", nsz >> 10);
    }
    hal_stack_guard(nlo, nsz);
  }
  g = (stkseg_t *)((uw)(nlo + nsz - sizeof(stkseg_t)) & ~(uw)15);
  g->prev = a->segs; g->lo = nlo; g->size = nsz;
  a->segs = g;
  a->stk_total += nsz;
  stk_window(a, h, nlo, nsz);
  return (uw)g & ~(uw)15;
}

/* for a HAL's fault handler: the stack of the actor running on THIS hart
 * (NULL between actors), its size and the actor's id.  Reads only. */
void *fpr_current_stack(uw *id, uw *size) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a || !a->stack) return 0;
  if (id) *id = a->id;
  if (a->segs) { /* the newest segment: where a C frame would run off */
    if (size) *size = a->segs->size;
    return a->segs->lo;
  }
  if (size) *size = a->stack_sz;
  return a->stack;
}

static acb_t *acb_block(void) {
  acb_t *reserved = (acb_t *)fpr_fl_take(&acb_unpublished, sizeof(acb_t));
  if (reserved) return reserved;
  uw sz = (sizeof(acb_t) + 15) & ~(uw)15;
  for (;;) {
    fpr_lock(&acb_lock);
    if (acb_hp + sz <= acb_end) {
      acb_t *a = (acb_t *)acb_hp;
      acb_hp += sz;
      fpr_unlock(&acb_lock);
      return a;
    }
    fpr_unlock(&acb_lock);
    /* refill OUTSIDE the lock: the block may come from the memory
     * actor (a wait), and no spinlock is ever held across a wait.
     * No growlog here either: the trace print is a uart SYSCALL under
     * qosp, and printing inside an allocator stalls the world. */
    uw want = 16 * sz;
    char *p = (char *)big_block(want);
    if (!p) return 0;
    uw got = big_block_size(p, want);
    if (got < sz) return 0;
    fpr_lock(&acb_lock);
    if (acb_hp + sz > acb_end) { /* still empty: install ours */
      acb_hp = p;
      acb_end = p + got;
      fpr_unlock(&acb_lock);
    } else { /* a racer refilled first: give ours back, carve from theirs */
      fpr_unlock(&acb_lock);
      if (fpr_mem_own) fpr_mem_give(p);
    }
  }
}

/* ---- out-of-line channel blocks: type-stable, epoch-deferred --------
 * The acb permanence contract exists so a stale handle's send is a
 * harmless read of var==ST_DEAD.  But send CHECKS var and then TOUCHES
 * the channels -- so channel memory cannot be handed to anything else
 * while such a send may be in flight.  Two properties make reuse
 * sound:
 *
 *   TYPE-STABLE: a channel block is only ever reused as a channel
 *   block, so a racing access reads well-formed channel memory;
 *
 *   EPOCH-DEFERRED: every hart bumps h->epoch once per hart-loop
 *   iteration, and a send runs INSIDE one scheduler segment on its
 *   hart -- its hart's epoch cannot advance past it.  A reaped block
 *   parks on a limbo list stamped with every live hart's epoch and is
 *   reused only after each has advanced by 2: any send that loaded a
 *   stale var==READY has long since completed.  A hart seen parked in
 *   its wfi after the stamp counts as advanced: it has no send in
 *   flight, and one it starts on waking reads var==DEAD.  Without that
 *   a single sleeping hart held every reaped block in limbo for as long
 *   as it slept.
 *
 * The limbo is a queue, oldest first.  Stamps only grow, so when the
 * head has not matured nothing behind it has, and a take looks at one
 * block (it used to walk the whole list under the lock, past every
 * block reaped since the last quiet moment).
 *
 * Without this, frame-per-actor designs retire 8 KiB of dead rings
 * per frame forever (pshell exhausted a Pi 4's arena in minutes). */
static fpr_freelist_t chb_fl; /* never-referenced carve extras ONLY --
                               * reaped blocks go to limbo and are
                               * reused from there, so the flnode
                               * overlay can't race a stale send */
static chblk_t *chb_limbo, *chb_limbo_tail; /* a queue: put at the tail, take the head */
static fpr_lock_t chb_lock; /* the limbo queue + its epoch stamps */
/* Updated by the owning scheduler and sampled by reclamation and diagnostics. */
static struct {
  uw phase; /* 4 only while inside hal_wfi */
  uw loops;
  volatile uint64_t wfi_at;
} __attribute__((aligned(64))) hart_progress[FPR_NHARTS];

static void chb_drain(chan_t *ch); /* below reap: releases what a dead actor's rings still hold */
static int chb_matured(chblk_t *b) {
  for (uw i = 0; i < fpr_live_harts; i++)
    if (fpr_harts[i].epoch < b->stamp[i] + 2 &&
        __atomic_load_n(&hart_progress[i].phase, __ATOMIC_SEQ_CST) != 4) return 0;
  return 1;
}

/* a channel's rings to their inline default: grown blocks (the `old`
 * chain above the inline one) go back to the buddy -- inside a process
 * they are grants, kept until exit like every other grant */
static void chan_init(chan_t *c, uw *shfrom, int fresh) {
  /* a reused block (limbo) carries a sane rv chain: free what grew.
   * A fresh carve or free-list block carries nothing readable. */
  ringv_t *rv = fresh ? 0 : c->rv;
  while (rv && rv != &c->rv0) {
    ringv_t *o = rv->old;
    if (fpr_mem_own) fpr_mem_give(rv); /* a loader grant is kept until exit */
    rv = o;
  }
  c->sender = 0;
  c->rh = c->rt = 0;
  c->rh_seen = c->rt_seen = 0; /* the cached views go with the counters: a
                                * reused block's stale rt_seen claimed
                                * messages that were never sent */
  c->dyn = 0;
  c->rv0.cap = RING_CAP;
  c->rv0.slots = c->slots0;
  c->rv0.from = shfrom;
  c->rv0.charge = 0;
  c->rv0.inl = 0;
  c->budget_owner = 0;
  c->rv0.old = 0;
  c->rv = &c->rv0;
}
/* a ring of cap slots (plus tags when the channel is the shared one),
 * in one block; 0 when there is no memory */
static uw ring_block_words(uint32_t cap, int tagged, int budgeted) {
  return (uw)cap * sizeof(V) + (tagged ? (uw)cap * sizeof(uw) : 0) + (budgeted ? (uw)cap * sizeof(uw) : 0);
}
static uw ring_block_bytes(uint32_t cap, int tagged, int budgeted, int inl) {
  return sizeof(ringv_t) + ring_block_words(cap, tagged, budgeted) + (inl ? 15 + (uw)cap * FPR_INL_CELL : 0);
}
static ringv_t *ring_block_di(uint32_t cap, int tagged, ringv_t *old, int direct, int budgeted, int inl) {
  uw words = ring_block_words(cap, tagged, budgeted);
  uw bytes = ring_block_bytes(cap, tagged, budgeted, inl);
  ringv_t *nv = (ringv_t *)big_block_d(bytes, direct);
  if (!nv) return 0;
  nv->cap = cap;
  nv->pad = 0;
  nv->slots = (V *)(nv + 1);
  nv->from = tagged ? (uw *)(nv->slots + cap) : 0;
  nv->charge = budgeted ? (uw *)(nv->slots + cap) + (tagged ? cap : 0) : 0;
  nv->inl = inl ? (char *)(((uw)((char *)nv->slots + words) + 15) & ~(uw)15) : 0;
  nv->old = old;
  return nv;
}
static ringv_t *ring_block_d(uint32_t cap, int tagged, ringv_t *old, int direct, int budgeted) {
  return ring_block_di(cap, tagged, old, direct, budgeted, 0);
}
static ringv_t *ring_block(uint32_t cap, int tagged, ringv_t *old) {
  return ring_block_d(cap, tagged, old, 0, 0);
}
static chan_t *chb_take(void) {
  chblk_t *b = 0;
  int fresh = 0;
  fpr_lock(&chb_lock);
  /* the oldest limbo block if it has matured, then the free list */
  if (chb_limbo && chb_matured(chb_limbo)) {
    b = chb_limbo;
    chb_limbo = b->nx;
    if (!chb_limbo) chb_limbo_tail = 0;
  }
  fpr_unlock(&chb_lock);
  if (b) chb_drain(b->ch); /* a send that raced the kill landed here: release it */
  if (!b) { b = (chblk_t *)fpr_fl_take(&chb_fl, sizeof(chblk_t)); fresh = 1; }
  if (!b) {
    fresh = 1;
    /* fresh backing: the floor-sized block carves several channel
     * blocks; the extras seed the free list (type-stable forever) */
    /* Buddy payloads and loader grants need only be word-aligned.
     * Channel members require cache-line alignment; reserve headroom so
     * even an exact-sized grant still fits four whole channel blocks. */
    uw align = _Alignof(chblk_t), sz = sizeof(chblk_t);
    uw want = sz * 4 + align - 1;
    fpr_chb_carves++;
    char *p = (char *)big_block(want);
    if (!p) return 0;
    uw got = big_block_size(p, want);
    uw skip = (-(uw)p) & (align - 1);
    p += skip;
    got -= skip;
    b = (chblk_t *)p;
    for (char *q = p + sz; q + sz <= p + got; q += sz)
      fpr_fl_put(&chb_fl, q, sz);
  }
  for (int i = 0; i < MAXSND; i++) chan_init(&b->ch[i], i == SHIDX ? b->shfrom : 0, fresh);
  b->ch[SHIDX].sender = SHARED_KEY; /* the overflow ring is always bound */
  b->pends = (fpr_pends_t){0};
  return b->ch;
}
static chan_t *sh_chan(acb_t *a) { return &a->ch[SHIDX]; }

static void chb_limbo_put(chan_t *ch) {
  chblk_t *b = (chblk_t *)ch; /* ch is the block's first member */
  fpr_lock(&chb_lock);
  for (uw i = 0; i < FPR_NHARTS; i++)
    b->stamp[i] = (i < fpr_live_harts) ? fpr_harts[i].epoch : 0;
  b->nx = 0;
  if (chb_limbo_tail) chb_limbo_tail->nx = b; else chb_limbo = b;
  chb_limbo_tail = b;
  fpr_unlock(&chb_lock);
}

/* release what is still queued on a channel: each slot's root is dropped
 * exactly as the receiver's own drop would have (a send's copy or an ARC
 * share goes back, a transferred root is released), and the head catches
 * up with the tail.  Called by reap on the owner hart, and again when a
 * matured limbo block is taken: a sender that read var != DEAD before the
 * kill may push after reap drained -- its message waits in limbo (the
 * block is type-stable and epoch-deferred, so the slot is well-formed)
 * and is released here, two epochs later, before the block is reused.
 * Before this, 300 deaths with 50 one-KiB messages unread lost 16.5 MB
 * per round (docs/2026-10-07-STATES.md 1.5). */
/* Global limits include every sender and unpublished copies. These locks
 * never cover allocation, ARC operations or a scheduler park. */
#ifdef FPR_INBOX_TEST
extern void fpr_inbox_test_phase(uw phase, V target);
#define INBOX_TEST(phase, actor) fpr_inbox_test_phase(phase, (V)(actor))
#else
#define INBOX_TEST(phase, actor) ((void)0)
#endif
static void inbox_release(acb_t *a, uw bytes) {
  if (!a || !a->inbox_max_messages) return;
  fpr_lock(&a->inbox_lock);
  if (!a->inbox_messages || bytes > a->inbox_bytes) fpr_cpanic("inbox: reservation underflow");
  a->inbox_messages--; a->inbox_bytes -= bytes;
  fpr_unlock(&a->inbox_lock);
}
#if FPR_SENDER_CREDITS
/* One prepaid message of exactly the previous charge. The hart owns these
 * fields until it releases running. Published actor identities survive reap. */
static void credit_return(acb_t *sender) {
  if (!sender->credit_to) return;
  inbox_release(sender->credit_to, sender->credit_bytes);
  sender->credit_to = 0;
}
#endif
static const char *inbox_reserve_bytes(acb_t *a, uw bytes, uw *charged) {
  acb_t *sender = fpr_hart()->current;
#if FPR_SENDER_CREDITS
  if (sender && sender->credit_to) {
    if (sender->credit_to == a && sender->credit_bytes == bytes &&
        __atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) {
#ifdef FPR_INBOX_PROFILE
      extern void fpr_inbox_profile_credit_hit(void);
      fpr_inbox_profile_credit_hit();
#endif
      sender->credit_to = 0;
      *charged = bytes;
      if (sender->send_to) fpr_cpanic("inbox: nested send reservation");
      sender->send_to = a; sender->send_charge = bytes;
      INBOX_TEST(1, a);
      return 0;
    }
    credit_return(sender);
  }
#endif
  if (bytes > a->inbox_max_bytes) return "message too large";
  fpr_lock(&a->inbox_lock);
  const char *why = 0;
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD) why = "dead actor";
  else if (a->inbox_messages >= a->inbox_max_messages || bytes > a->inbox_max_bytes - a->inbox_bytes) why = "mailbox full";
  else {
    a->inbox_messages++; a->inbox_bytes += bytes;
#if FPR_SENDER_CREDITS
    if (sender && a->inbox_messages < a->inbox_max_messages &&
        bytes <= a->inbox_max_bytes - a->inbox_bytes) {
      a->inbox_messages++; a->inbox_bytes += bytes;
      sender->credit_to = a; sender->credit_bytes = bytes;
    }
#endif
  }
  fpr_unlock(&a->inbox_lock);
  if (!why) *charged = bytes;
  if (!why && sender) {
    if (sender->send_to) fpr_cpanic("inbox: nested send reservation");
    sender->send_to = a; sender->send_charge = bytes;
  }
  if (!why) INBOX_TEST(1, a);
  return why;
}
#ifdef FPR_INBOX_PROFILE
extern uw fpr_inbox_profile_clock(void);
extern void fpr_inbox_profile_sample(uw charge_ns, uw reserve_ns, int admitted);
#endif
static const char *inbox_reserve(acb_t *a, V m, int shared, uw *charged) {
  *charged = 0;
  if (!a->inbox_max_messages) return 0;
#ifdef FPR_INBOX_PROFILE
  uw start = fpr_inbox_profile_clock();
#endif
  uw bytes = fpr_msg_charge_to(m, a->pid, shared, a->inbox_max_bytes);
#ifdef FPR_INBOX_PROFILE
  uw sized = fpr_inbox_profile_clock();
#endif
  const char *why = inbox_reserve_bytes(a, bytes, charged);
#ifdef FPR_INBOX_PROFILE
  fpr_inbox_profile_sample(sized - start, fpr_inbox_profile_clock() - sized, !why);
#endif
  return why;
}
static void send_cancel(acb_t *sender) {
  acb_t *target = sender->send_to;
  uw bytes = sender->send_charge;
  V root = sender->send_root;
  fpr_slab_t *hold = sender->send_hold;
  sender->send_to = 0; sender->send_charge = 0;
  sender->send_root = 0; sender->send_hold = 0;
  if (root) fpr_arc_decref(root);
  if (hold) fpr_slab_unhold(hold, 0);
  if (target) inbox_release(target, bytes);
#if FPR_SENDER_CREDITS
  credit_return(sender);
#endif
}
static void send_committed(acb_t *a) {
  if (a->inbox_max_messages && fpr_hart()->current) {
    acb_t *sender = fpr_hart()->current;
    sender->send_to = 0; sender->send_charge = 0; sender->send_root = 0;
  }
}
/* Charge slots exist only for opted-in actors. Reuse their own type-stable
 * blocks; unbounded legacy channels do not carry inline charge arrays. */
static fpr_freelist_t inbox_charges_fl;
#define INBOX_CHARGES_SIZE ((uw)MAXSND * RING_CAP * sizeof(uw))
static uw *inbox_charges_take(void) {
  uw *slots = fpr_fl_take(&inbox_charges_fl, INBOX_CHARGES_SIZE);
  if (slots) return slots;
  uw want = INBOX_CHARGES_SIZE * 4;
  char *p = big_block(want);
  if (!p) return 0;
  uw got = big_block_size(p, want);
  if (got < INBOX_CHARGES_SIZE) return 0;
  for (uw off = INBOX_CHARGES_SIZE; off + INBOX_CHARGES_SIZE <= got; off += INBOX_CHARGES_SIZE)
    fpr_fl_put(&inbox_charges_fl, p + off, INBOX_CHARGES_SIZE);
  return (uw *)p;
}
static void inbox_charges_put(uw *slots) {
  if (slots) fpr_fl_put(&inbox_charges_fl, slots, INBOX_CHARGES_SIZE);
}
static void chan_drain(chan_t *c) {
  uint32_t rt = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
  ringv_t *rv = __atomic_load_n(&c->rv, __ATOMIC_ACQUIRE); /* after rt: covers every slot below it */
  for (uint32_t k = c->rh; k != rt; k++) {
    if (c->budget_owner) inbox_release(c->budget_owner, CHARGEAT(rv, k));
    fpr_arc_decref(SLOT(rv, k));
  }
  __atomic_store_n(&c->rh, rt, __ATOMIC_RELEASE);
}
static void chb_drain(chan_t *ch) {
  for (int i = 0; i < MAXSND; i++)
    if (__atomic_load_n(&ch[i].sender, __ATOMIC_ACQUIRE)) chan_drain(&ch[i]);
}

/* death reclamation (called from the hart loop, NEVER on the dying
 * actor's own stack): slabs via the ARC-locked teardown, stack -- which
 * cannot escape -- straight back to buddy. A migrated sleeper can be seen
 * by its sleep hart and its admission hart: claim teardown exactly once,
 * and never while the actor is still switched in. */
static void mem_cancel(acb_t *a);
static volatile uw g_blocked;      /* actors currently parked */
static volatile uw g_sleepers;     /* of which: parked with a deadline */
static volatile uw g_irq_waiting;  /* of which: an interrupt's actor, waiting for it */
static volatile uw g_io_waiting;   /* of which: parked on a descriptor (fpr_io_wait) */
static void watch_del(struct fpr_acb *a); /* with wake_watchers, below */
static void io_cancel(acb_t *a);  /* fpr_io_wait's slot, below */
static void release_host_resources(acb_t *a) {
  if (a->external_cleanup) {
    void (*fn)(void *) = a->external_cleanup;
    void *arg = a->external_arg;
    a->external_cleanup = 0; a->external_arg = 0;
    fn(arg);
  }
  while (a->resources) {
    fpr_resource_t *r = a->resources;
    a->resources = r->next;
    r->release(r->arg);
  }
}

/* A parallel map owns the extra harts for one fork/join. Nested and
 * concurrent callers run locally instead of waiting for a worker slot. */
static acb_t *par_owner;
/* Only the lease owner accesses these slots. Its reaper takes over after
 * running clears. Release/acquire on the lease publishes both tables. */
static acb_t *par_workers[FPR_NHARTS];
static unsigned char par_used[FPR_NHARTS];
/* Dead actor identities remain valid runtime handles. Limit replacements
 * after exceptional batches as well as live workers during healthy use. */
static uw par_retired;
#define PAR_RETIRED_PER_HART 4
static void par_abort_workers(void);
static void par_release(acb_t *owner) {
  __atomic_compare_exchange_n(&par_owner, &owner, 0, 0, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
}

static void reap(acb_t *a) {
  if (__atomic_load_n(&a->running, __ATOMIC_ACQUIRE)) return;
  uint32_t expected = 0;
  if (!__atomic_compare_exchange_n(&a->reaping, &expected, 1, 0,
                                   __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return;
  if (!a->stack) return;
  if (__atomic_load_n(&par_owner, __ATOMIC_ACQUIRE) == a) {
    par_abort_workers();
    par_release(a);
  }
  mem_cancel(a);
  send_cancel(a);
  if (a->inbox_max_messages) { /* wait for an already publishing producer */
    fpr_lock(&a->shlock); fpr_unlock(&a->shlock);
  }
  watch_del(a); /* killed while parked on a sender: off that sender's watcher list */
  if (a->io_slot1) io_cancel(a); /* killed while parked on a descriptor (fpr_io_wait) */
  if (a->wait_kind) { /* a killed parked actor never returns through block_unless */
    __atomic_fetch_sub(&g_blocked, 1, __ATOMIC_RELAXED);
    if (a->irq_target) __atomic_fetch_sub(&g_irq_waiting, 1, __ATOMIC_RELAXED);
    a->wait_kind = 0;
  }
  release_host_resources(a);
  if (a->ch) chb_drain(a->ch); /* mail it never read: released, not stranded (holds park below) */
  fpr_rx_reclaim(a); /* the roots of a turn it never finished (killed, or trapped) */
  fpr_pends_reclaim(a); /* the call regions of a call it never left */
  /* Bounded producers cannot pass their locked death check now. The drained
   * limbo rings are empty and never dereference charges again before init. */
  inbox_charges_put(a->inbox_charges); a->inbox_charges = 0;
  drop_drain(a); /* the holds of windows the dead actor never closed */
  if (a->msg_slab) { fpr_slab_unhold(a->msg_slab, 0); a->msg_slab = 0; } /* its packing slab */
  fpr_pool_reclaim(a);
  stk_release_all(a);
  stack_recycle(a->stack, a->stack_sz); /* home to the memory actor (or the recycler) */
  a->stack = 0;
  if (a->ch) {
    chb_limbo_put(a->ch); /* deferred: see the epoch essay above */
    a->ch = 0;
  }
  if (a->entry_hold) { fpr_slab_unhold(a->entry_hold, 0); a->entry_hold = 0; a->entry = 0; }
  else if (a->entry) { fpr_arc_decref(a->entry); a->entry = 0; } /* unpin the closure */
  /* a process's actor reclaimed: its loader may end the image once none
   * is left (fpr_pid_live is 0 only when no hart runs that code) */
  if (a->pid && fpr_pid_quiet) fpr_pid_quiet(a->pid);
  if (a->pol) pol_quiet(a);
  /* the acb itself stays: it IS the actor value other actors hold
   * (send-to-dead reads a->var).  ~sizeof(acb_t) per actor, stated. */
}

extern void fpr_ctx_switch(uw *save, uw *load);
extern V fpr_fn_main(void);
extern void fpr_exit(V result);
extern void fpr_set_tp(fpr_hart_t *h);
extern volatile uint32_t fpr_shutdown;
extern void fpr_rvv_enable(void); /* mstatus.VS is per-hart; weak default defined in runtime.c */

/* hal.c: CLINT-based sleep/wake (see the wfi essay there) */
void hal_ipi_send(uw hart);
void hal_ipi_clear(uw hart);
void hal_timer_park(uw hart);
void hal_timer_arm(uw hart, uint64_t delta);
void hal_wfi_enable(void);
void hal_wfi(void);

/* ---- shared counters (the deadlock detector's whole world) ----------- */
static uw next_id;                 /* atomic fetch_add */
/* every acb ever, newest first (acbs are immortal, so the walk is
 * always safe; readers tolerate concurrent pushes -- push is a single
 * release store of the head) */
static acb_t *g_all;
static void wake_watchers(acb_t *s); /* receiveFromRes: a dying actor wakes its watchers */
static int p_from_dead(acb_t *a, uw sid);
static void ledger_push(acb_t *a) {
  acb_t *h;
  do {
    h = __atomic_load_n(&g_all, __ATOMIC_ACQUIRE);
    a->all_nx = h;
  } while (!__atomic_compare_exchange_n(&g_all, &h, a, 0, __ATOMIC_RELEASE,
                                        __ATOMIC_ACQUIRE));
}

#ifdef FPR_POSIX_EMBED
/* The only hart has returned to the host. Close registered native
 * resources while the actor storage is still mapped. Never schedule
 * another actor, even when resource cleanup signals readiness. */
void fpr_embed_release_actor_resources(void) {
  for (acb_t *a = g_all; a; a = a->all_nx)
    release_host_resources(a);
}
#endif

/* ---- cross-hart wake rings: xr[src][dst], strictly SPSC -------------- */
typedef struct {
  /* Each side writes its cursor independently. Keep returning consumed
   * slots off the producer cursor line and both cursors off slot data. */
#if FPR_NHARTS > 1
  _Alignas(64)
#endif
  uint32_t rh;
#if FPR_NHARTS > 1
  _Alignas(64)
#endif
  uint32_t rt;
  uint32_t producer_head; /* last consumer position observed by the producer */
#if FPR_NHARTS > 1
  _Alignas(64)
#endif
  acb_t *ring[XCAP];
} xring_t;
static xring_t xr[FPR_NHARTS][FPR_NHARTS];
/* where each hart's loop is (1 drained, 2 entering steal, 3 past steal,
 * 4 entering wfi, 5 back from wfi) and how many turns it has taken --
 * the deadlock dump's answer to "is hart N looping or stuck?" */
static uw hart_loops_at_quiet[FPR_NHARTS];


/* The overflow of every ring into one hart: a lock-free stack (Treiber push,
 * linked through acb->x_next) that only the destination empties, all at once
 * with an exchange, so it has no ABA.  A producer whose ring is full pushes
 * here instead of waiting for the destination to drain: a hart never spins on
 * another hart's progress.  An actor is in transit at most once (one
 * BLOCKED -> READY transition ships it), so it is on a ring or on this stack,
 * never both, and its x_next is free while it is here. */
typedef struct {
#if FPR_NHARTS > 1
  _Alignas(64)
#endif
  acb_t *head;
} xoverflow_t;
static xoverflow_t xov[FPR_NHARTS];
static uw xov_pushes; /* how often a ring was full (the deadlock dump reports it) */

static void xov_push(uw dst, acb_t *a) {
  acb_t *head = __atomic_load_n(&xov[dst].head, __ATOMIC_RELAXED);
  do a->x_next = head;
  while (!__atomic_compare_exchange_n(&xov[dst].head, &head, a, 1, __ATOMIC_RELEASE,
                                      __ATOMIC_RELAXED));
  __atomic_fetch_add(&xov_pushes, 1, __ATOMIC_RELAXED);
}

static void xpush(uw src, uw dst, acb_t *a) {
  xring_t *x = &xr[src][dst];
  TR(a, 2);
  uint32_t tail = __atomic_load_n(&x->rt, __ATOMIC_RELAXED);
  /* A stale head only understates available space. Refresh it when all
   * slots covered by the previous observation have been consumed. */
  if (tail - x->producer_head == XCAP) {
    x->producer_head = __atomic_load_n(&x->rh, __ATOMIC_ACQUIRE);
    /* still full: overflow, never wait (the ship's fence and doorbell that
     * follow cover this stack exactly as they cover the ring) */
    if (tail - x->producer_head == XCAP) { xov_push(dst, a); return; }
  }
  x->ring[tail % XCAP] = a;
  __atomic_store_n(&x->rt, tail + 1, __ATOMIC_RELEASE);
}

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
} __attribute__((aligned(64))) sched_stats_by_hart[FPR_NHARTS];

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
  if (ordered && h->bl_ordered_ready && a && now - a->ready_at > tau &&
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
  return (acb_t *)av;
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
__attribute__((weak)) uint64_t hal_mtime(void) { return 0; }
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
  tmr_act = (acb_t *)av;
  __atomic_store_n(&tmr_bound, 1, __ATOMIC_RELEASE);
  return TAG((sw)hal_timer_native());
}
static V a_timer_arm(V dv) {
  fpr_confined_refuse("Sys.timerArm (the machine's timer)");
  if (!ISINT(dv)) fpr_cpanic("Sys.timerArm: delta must be an Int (CLINT ticks)");
  sw d = UNTAG(dv);
  if (d < 1) d = 1; /* already due: fire on the next drain pass */
  tmr_dl_set(hal_mtime() + (uint64_t)d);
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
    xring_t *x = &xr[s][h->id];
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
    xring_t *x = &xr[s][h->id];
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
#define DETECT_TICKS 300000 /* 30 ms of CLINT time between detector samples */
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
enum wait_kind { WAIT_ANY = 1, WAIT_FROM, WAIT_RESULT };
static void deadlock_dump(void) {
  for (acb_t *a = g_all; a; a = a->all_nx) {
    uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
    char buf[128], *p = buf, *e = buf + sizeof buf - 1;
    dl_put(&p, e, "dl: actor "); dl_num(&p, e, a->id);
    dl_put(&p, e, " hart "); dl_num(&p, e, a->hart);
    dl_put(&p, e, a->pin ? " pinned" : " free");
    dl_put(&p, e, st == ST_DEAD ? " DEAD" : (st == ST_READY ? " READY" : " BLOCKED"));
    if (st == ST_BLOCKED) {
      dl_put(&p, e, a->wait_kind == WAIT_FROM ? " waits from " : (a->wait_kind == WAIT_RESULT ? " waits res" : " waits any"));
      if (a->wait_kind == WAIT_FROM) dl_num(&p, e, ((acb_t *)a->wait_arg)->id);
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
      xring_t *x = &xr[sx][dx];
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
  for (uw i = 0; i < FPR_NHARTS; i++) if (seen == &fpr_harts[i]) which = i;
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
      {
        uint32_t free_ = 0;
        if (!__atomic_compare_exchange_n(&n->running, &free_, (uint32_t)h->id + 1, 0,
                                         __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
          double_run(n, h, free_);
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
  fpr_fuel_set(h, FUEL_QUANTUM); /* fresh slice on resume */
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
  fpr_fuel_set(h, FUEL_QUANTUM);
  TR(h->current, 14);
  enq(h, h->current); /* still runnable: back of our own queue */
  to_sched();
}

/* first activation of a spawned actor lands here (fabricated ra) */
static void trampoline(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h->current;
  fpr_fuel_set(h, FUEL_QUANTUM);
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
  V r = fpr_apply(a->entry, (V)a);
  /* the body has returned: the roots its last turn took die here (the
   * ones received outside any loop boundary included), and the result has
   * no reader, so it is released too.  A received message root returned as
   * the result (`fn self -> receive self`) kept its whole message slab alive
   * -- the slab goes home only when every root in it is dropped, so one
   * undropped root pinned 49 drained neighbours (tests/base/deadmail.fpr).
   * A pool-local or by-value result is a no-op. */
  fpr_rx_release(a, 0);
  fpr_arc_decref(r);
  __atomic_store_n(&a->var, ST_DEAD, __ATOMIC_SEQ_CST);
  wake_watchers(a);
  to_sched();
  fpr_cpanic("actors: dead actor resumed");
}

/* ---- channels --------------------------------------------------------- */

/* the target's channel for messages FROM a given sender; a free slot is
 * claimed by CAS on the sender field -- two first-time senders on
 * different harts race politely for slots.
 *
 * SLOT RECLAMATION (the slab-refactor companion fix): the key is the
 * sender's acb POINTER (acbs are immortal, so its status word is
 * always readable).  A slot whose sender is DEAD with a drained ring
 * (rh == rt) is claimable by CAS from the dead key -- without this,
 * every short-lived sender permanently consumed one of the receiver's
 * MAXSND slots, and a spawn/reply/die loop exhausted them at 8. */
static chan_t *chan_for(acb_t *a, uw skey, int create) {
  uw key = skey;
  for (;;) {
    chan_t *free_slot = 0;
    uw free_expect = 0;
    for (int i = 0; i < SHIDX; i++) {
      uw s = __atomic_load_n(&a->ch[i].sender, __ATOMIC_ACQUIRE);
      if (s == key) return &a->ch[i];
      /* Slots are claimed in prefix order and a reclaimed slot changes
       * directly from one sender to another. An unused slot therefore
       * ends the dedicated prefix for this lookup. A concurrent claim
       * is resolved by the CAS below or the receiver's wake/recheck. */
      if (!s) {
        if (!free_slot) { free_slot = &a->ch[i]; free_expect = 0; }
        break;
      }
      if (create && !free_slot) {
        if (__atomic_load_n(&((acb_t *)s)->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
          chan_t *c = &a->ch[i];
          uint32_t rt = __atomic_load_n(&c->rt, __ATOMIC_ACQUIRE);
          if (__atomic_load_n(&c->rh, __ATOMIC_ACQUIRE) == rt) { free_slot = c; free_expect = s; } /* dead + drained */
        }
      }
    }
    if (!create) return 0;
    if (!free_slot) return sh_chan(a); /* the dedicated slots are taken: share */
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
} spin_windows[FPR_NHARTS];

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
      __atomic_load_n(&b->var, __ATOMIC_ACQUIRE) != ST_READY ||
      __atomic_load_n(&b->running, __ATOMIC_ACQUIRE)) {
    backlog_unlock(h);
    return 0;
  }
  h->bl_head = h->bl_tail = 0;
  __atomic_store_n(&h->bl_len, 0, __ATOMIC_RELAXED);
  b->in_bl = 0;
  __atomic_store_n(&b->running, (uint32_t)h->id + 1, __ATOMIC_RELEASE);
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
static V a_mtime(V ignored) { (void)ignored; return TAG((sw)hal_mtime()); }
FPR_FN(fpr_g_Sys_x2emtime, a_mtime, 1);
/* Sys.uptimeMs: milliseconds since boot, from the same 10 MHz timebase.
 * The clock for deadlines on every target: as a 31-bit Int on RV32 it
 * lasts 2^30 ms (12.4 days); Sys.mtime's ticks last 107 s there. Past the
 * Int range it fails loudly rather than wrapping into a negative time. */
static V a_uptime_ms(V ignored) {
  (void)ignored;
  uint64_t ms = hal_mtime() / 10000;
  if (ms > (uint64_t)(UINTPTR_MAX >> 2)) fpr_cpanic("Sys.uptimeMs exceeds Int range");
  return TAG((sw)ms);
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
  if (!ISINT(usv)) fpr_trap("Sys.sleepUs: microseconds must be an Int");
  sw us = UNTAG(usv);
  if (us <= 0) return V_UNIT;
  if (fpr_plane_actors) {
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
  sleeper_link(h, a, now + (uint64_t)us * 10);
  while (!p_sleep(a, 0)) block_unless(a, p_sleep, 0, WAIT_ANY);
  sleeper_unlink_local(a);
  return V_UNIT;
}
void fpr_actor_sleep_us(uw us) {
  if (fpr_plane_actors) { fpr_plane_actors->sleep_us(us); return; }
  (void)a_sleep_us(TAG((sw)us));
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
void fpr_actor_fail(const char *why) {
  if (fpr_plane_actors) { fpr_plane_actors->fail(why); for (;;) FPR_PARK(); }
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  if (!a || a->id == 0) fpr_cpanic(why);
  char msg[200];
  uw n = 0;
  const char *pre = "actor failed: ";
  for (const char *c = pre; *c && n < sizeof msg - 1; c++) msg[n++] = *c;
  for (const char *c = why; *c && n < sizeof msg - 1; c++) msg[n++] = *c;
  fpr_logput(2, msg, n);
  why_set(a, why); /* before DEAD is published: a watcher that reads DEAD reads this */
  (void)a_kill((V)a);
  /* a_kill returns only when the actor was ALREADY dead: another actor
   * killed it while it ran here (a kill is advisory until a safepoint).
   * This failure is that safepoint: switch away, never to run again. */
  to_sched();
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
static int p_from(acb_t *a, uw sid) {
  chan_t *c = chan_for(a, sid, 0);
  return (c && ch_avail(c)) || sh_has_from(a, sid, 0);
}

/* receiveFromRes waits for a message from sid OR for sid's death */
static int p_from_dead(acb_t *a, uw sid) {
  return p_from(a, sid) || __atomic_load_n(&((acb_t *)sid)->var, __ATOMIC_SEQ_CST) == ST_DEAD;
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
  par_owner = 0;
  par_retired = 0;
  __builtin_memset(par_workers, 0, sizeof par_workers);
  __builtin_memset(par_used, 0, sizeof par_used);
  fpr_irq_hart = fpr_live_harts - 1; /* interrupts belong to the last hart */
  for (uw i = 0; i < fpr_live_harts; i++) hal_timer_park(i);
  main_acb.tid = T_ACTOR;
  main_acb.var = ST_READY;
  ended_acb.tid = T_ACTOR;
  ended_acb.var = ST_DEAD;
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
  main_acb.why[0] = 0;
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
                              fpr_slab_t *grant, uw heap_bytes, admission_t *admitted);
static V spawn_on_pid_cap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn) {
  return spawn_on_pid_cap_heap(hart, f, pin, pid, cap, dyn, 0, 0, 0);
}
static V spawn_on_pid_cap_heap(uw hart, V f, uw pin, uw pid, uint32_t cap, uint32_t dyn,
                              fpr_slab_t *grant, uw heap_bytes, admission_t *admitted) {
  fpr_spawns++;
  if (hart >= fpr_live_harts) fpr_trap("spawnOn: no such hart (Sys.harts is the live count)");
  if (ISINT(f) || TID(f) != T_PAP) fpr_trap("spawn: argument must be a function");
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
  a->next = 0;
  a->stack = stk;
  a->stack_sz = stk_sz;
  a->external_cleanup = 0; a->external_arg = 0;
  a->why[0] = 0;
  a->resources = 0;
  a->wait_kind = a->wait_arg = 0;
  a->slp_on = 0;
  a->segs = a->spare = 0;
  a->stk_total = 0;
  stk_window(a, 0, stk, stk_sz);
  a->id = __atomic_add_fetch(&next_id, 1, __ATOMIC_RELAXED);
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
  return (V)a;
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
  if (!ISINT(nv)) fpr_trap("spawnCap: n must be an Int");
  sw n = UNTAG(nv);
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
  if (ad->channels) fpr_fl_put(&chb_fl, ad->channels, sizeof(chblk_t));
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
  V actor = spawn_on_pid_cap_heap(fpr_hart()->id, entry, 0, (uw)-1, RING_CAP, 0, ad.grant, bytes, &ad);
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
  V actor = spawn_on_pid_cap_heap(hart, entry, pin, (uw)-1, RING_CAP, 0, 0, 0, &ad);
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
  return TAG((sw)((acb_t *)av)->pid);
}
FPR_FN(fpr_g_Sys_x2epidOf, a_pid_of, 1);

/* Sys.alive a -> Bool: has the actor not ended?  A service that holds a
 * client's session (the graphics service's focus) asks before keeping it;
 * a reply's refusal is the other way a dead client is learned of. */
static V a_alive(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("Sys.alive: argument is not an actor");
  return BOOL(__atomic_load_n(&((acb_t *)av)->var, __ATOMIC_ACQUIRE) != ST_DEAD);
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
    if (!c) { c = chan_for(a, key, 1); shared = c->sender == SHARED_KEY; }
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
    int can = c->dyn && rv->cap < RING_MAX;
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
    c = chan_for(a, key, 1);
    fpr_unlock(&a->shlock);
  } else c = chan_for(a, key, 1);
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
  acb_t *a = (acb_t *)av;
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
  int pushed = -1;
  if (a->inbox_max_messages) {
    INBOX_TEST(4, a);
    pushed = ring_push(a, 0, sender_key, m, charge);
  } else if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) {
    chan_t *c = chan_for(a, sender_key, 1);
    pushed = ring_push(a, c, sender_key, m, charge);
  }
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
  uw key = (uw)sender;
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
  return fpr_send_as((uw)fpr_hart()->current, av, m);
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
  acb_t *a = (acb_t *)av;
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
  if (!movable && SEND_INLINE_MAY(a, m) && send_inline(a, (uw)fpr_hart()->current, m)) {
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
  chan_t *c = 0;
  if (!movable) {
    V orig = m;
    m = fpr_msg_copy_to(m, a->pid);
    fpr_arc_incref(m);
    if (!ISINT(orig) && fpr_in_heap(orig) && TID(orig) == T_VEC)
      fpr_vec_release(orig); /* the bulk case: consume frees it now */
  }
  int pushed = -1;
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) {
    c = chan_for(a, (uw)fpr_hart()->current, 1);
    pushed = ring_push(a, c, (uw)fpr_hart()->current, m, 0);
  }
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
  acb_t *target = (acb_t *)av;
  acb_t *sender = fpr_hart()->current;
  if (fpr_plane_memory || !sender ||
      target->pid != fpr_current_pid())
    return a_send(av, fpr_prim_fn_strcat(left, right));
  return send_built(target, sender, left, right, 0);
}
static V a_send_int_pair(V av, V left, V right) {
  if (fpr_plane_actors) return fpr_plane_actors->send_int_pair(av, left, right);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendIntPair: target is not an actor");
  acb_t *target = (acb_t *)av;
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

/* fair receive: round-robin over channels, FIFO within a channel */
static V a_receive(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receive: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
#ifdef FPR_COST_PROBE
  uint64_t r0 = FPR_PROBE_NOW();
#endif
  for (;;) {
    chan_t *c = next_ready_channel(a);
    if (c) {
      V got = take_at(a, c, c->rh);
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
static V a_receive_now(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_now(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receiveNow: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  chan_t *c = next_ready_channel(a);
  if (c) {
    V m = take_at(a, c, c->rh);
    V *ok = (V *)fpr_alloc(8 + sizeof(uw));
    ((hdr_t *)ok)->tid = T_RESULT;
    ((hdr_t *)ok)->var = 0;
    FPR_FLD(ok, 0) = m;
    return (V)ok;
  }
  return (V)&recv_empty;
}

/* selective receive by SENDER: only that sender's channel, FIFO */
static V a_receive_from(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from(me, fromv);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receiveFrom: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFrom: sender is not an actor");
  acb_t *a = h->current;
  drop_drain(a); /* the previous activation's borrows are dead here */
  uw sid = (uw)fromv; /* the key IS the sender's acb */
#ifdef FPR_COST_PROBE
  uint64_t r0 = FPR_PROBE_NOW();
#define RECV_DONE(x) do { V got_ = (x); FPR_COST_ADD(fpr_hart(), xr_recv_n, 1); FPR_COST_ADD(fpr_hart(), xr_scan_ns, FPR_PROBE_NOW() - r0); return got_; } while (0)
#else
#define RECV_DONE(x) return (x)
#endif
  for (;;) {
    chan_t *c = chan_for(a, sid, 0);
    if (c && ch_avail(c)) RECV_DONE(take_at(a, c, c->rh));
    uint32_t k;
    if (sh_has_from(a, sid, &k)) RECV_DONE(take_at(a, sh_chan(a), k));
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

static V ok_of(V m) {
  V *ok = (V *)fpr_alloc(8 + sizeof(uw));
  ((hdr_t *)ok)->tid = T_RESULT;
  ((hdr_t *)ok)->var = 0;
  FPR_FLD(ok, 0) = m;
  return (V)ok;
}

/* Selective poll, including the shared overflow channel. Empty/dead are
 * static Results: a deadline loop allocates only when it receives a message.
 * Read death before the queues, as receiveFromRes does, so a final queued
 * reply wins over the sender's exit. Unrelated messages remain untouched. */
static int receive_from_native(V me, V fromv, V *message) {
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receiveFromNow: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFromNow: sender is not an actor");
  acb_t *a = h->current;
  drop_drain(a);
  int dead = __atomic_load_n(&((acb_t *)fromv)->var, __ATOMIC_SEQ_CST) == ST_DEAD;
  chan_t *c = chan_for(a, (uw)fromv, 0);
  if (c && ch_avail(c)) { *message = take_at(a, c, c->rh); return 1; }
  uint32_t k;
  if (sh_has_from(a, (uw)fromv, &k)) { *message = take_at(a, sh_chan(a), k); return 1; }
  return dead ? -1 : 0;
}

static V a_receive_from_now(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from_now(me, fromv);
  V message;
  int status = receive_from_native(me, fromv, &message);
  if (status > 0) return ok_of(message);
  return status < 0 ? dead_of((acb_t *)fromv) : (V)&recv_empty;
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

static int wait_mailbox_until(V me, V from, uint64_t deadline) {
  if (fpr_plane_actors) return 0;
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h->current;
  if (!a || (V)a != me || (from && (ISINT(from) || TID(from) != T_ACTOR)))
    fpr_cpanic("waitFromUntil: invalid actor");
  if ((from ? p_from_dead(a, (uw)from) : p_any(a, 0)) || hal_mtime() >= deadline) return 1;
  /* An earlier ordinary sleep can still be linked, here or on a remote hart
   * (it migrated mid-sleep): leave that list first, never link twice. */
  sleeper_settle(a);
  h = fpr_hart(); /* settling may have parked us onto another hart */
  if ((from ? p_from_dead(a, (uw)from) : p_any(a, 0)) || hal_mtime() >= deadline) return 1;
  /* Only the running actor changes its pin after spawn. Thieves read it
   * under bl_lock, so synchronize transitions only for migratable actors. */
  int temporary_pin = FPR_NHARTS > 1 && !a->pin;
  if (temporary_pin) {
    backlog_lock(h);
    a->pin = 1;
    backlog_unlock(h);
  }
  sleeper_link(h, a, deadline);
  if (from) watch_add(a, (acb_t *)from);
  pred_t ready = from ? from_dead_or_due : any_or_due;
  int parked = 0;
  while (!ready(a, (uw)from))
    parked |= block_unless(a, ready, (uw)from, from ? WAIT_FROM : WAIT_ANY);
  if (from) watch_del(a);
  sleeper_unlink_local(a);
  if (temporary_pin) {
    backlog_lock(h);
    a->pin = 0;
    backlog_unlock(h);
  }
  return 1 + parked;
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
 * 0: already due.  A deadline past the 64-bit tick range (or a positive
 * BigInt) never comes due: the wait then ends only by a message. */
static uint64_t deadline_ticks(V dlv, const char *who) {
  if (ISINT(dlv)) {
    sw ms = UNTAG(dlv);
    if (ms <= 0) return 0;
    if ((uint64_t)ms > UINT64_MAX / 10000) return UINT64_MAX;
    return (uint64_t)ms * 10000;
  }
  if (dlv && TID(dlv) == T_BIGINT) return ((hdr_t *)dlv)->var ? 0 : UINT64_MAX;
  fpr_cpanic(who);
  return 0;
}

/* the any-sender poll of receiveNow, consuming the message without a box */
static int receive_any_native(V me, V *message) {
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receiveUntil: not the current actor's handle");
  acb_t *a = h->current;
  drop_drain(a);
  chan_t *c = next_ready_channel(a);
  if (!c) return 0;
  *message = take_at(a, c, c->rh);
  return 1;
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
    if (status < 0) return dead_of((acb_t *)fromv);
    if (hal_mtime() >= deadline) return (V)&recv_deadline;
    wait_mailbox_until(me, fromv, deadline);
  }
}
FPR_FN(fpr_g_receiveUntil, a_receive_until, 2);
FPR_FN(fpr_g_receiveFromUntil, a_receive_from_until, 3);

static V a_receive_from_res(V me, V fromv) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_from_res(me, fromv);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("receiveFromRes: not the current actor's handle");
  if (ISINT(fromv) || TID(fromv) != T_ACTOR)
    fpr_trap("receiveFromRes: sender is not an actor");
  acb_t *a = h->current;
  acb_t *s = (acb_t *)fromv;
  drop_drain(a); /* the previous activation's borrows are dead here */
  uw sid = (uw)fromv;
  for (;;) {
    /* read DEAD first: its seq_cst load orders every send the sender
     * made before dying ahead of the queue check below */
    int dead = __atomic_load_n(&s->var, __ATOMIC_SEQ_CST) == ST_DEAD;
    chan_t *c = chan_for(a, sid, 0);
    if (c && ch_avail(c)) return ok_of(take_at(a, c, c->rh));
    uint32_t k;
    if (sh_has_from(a, sid, &k)) return ok_of(take_at(a, sh_chan(a), k));
    if (dead) return dead_of(s);
    watch_add(a, s);
    block_unless(a, p_from_dead, sid, WAIT_FROM);
    watch_del(a);
  }
}

/* selective receive by TYPE: next T_RESULT from any channel */
static V a_receive_res(V me) {
  if (fpr_plane_actors) return fpr_plane_actors->receive_res(me);
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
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
    if (ISINT(me) || (acb_t *)me != h->current)
      fpr_cpanic("yield: not the current actor's handle");
    fpr_plane_actors->fuel();
    return V_UNIT;
  }
  fpr_hart_t *h = fpr_hart();
  if (ISINT(me) || (acb_t *)me != h->current)
    fpr_cpanic("yield: not the current actor's handle");
  TR(h->current, 9);
  enq(h, h->current);
  to_sched();
  return V_UNIT;
}

static V kill_native_actor(acb_t *a);
static V a_kill(V av) {
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("kill: target is not an actor");
  acb_t *a = (acb_t *)av;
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
  if (a != fpr_hart()->current && !a->why[0]) why_set(a, "killed"); /* its own failure, if racing, says more */
  if (single_scheduler()) fpr_hart()->bl_ordered_ready = 0;
  uint32_t st = __atomic_load_n(&a->var, __ATOMIC_ACQUIRE);
  while (st != ST_DEAD &&
         !__atomic_compare_exchange_n(&a->var, &st, ST_DEAD, 0, __ATOMIC_SEQ_CST, __ATOMIC_ACQUIRE)) {}
  if (st == ST_DEAD) return V_UNIT; /* already ended: its watchers were woken then */
  wake_watchers(a);
  if (a == fpr_hart()->current) {
    to_sched(); /* never resumed: deq skips DEAD */
    fpr_cpanic("actors: dead actor resumed");
  }
  /* A READY actor is on a queue and a RUNNING one returns to its hart loop:
   * both are reaped there.  A BLOCKED one is on no queue, and nothing would
   * ever reap it -- its stack, pool and channel block leaked.  Hand it to
   * its owner hart, as a wake does: only that hart dequeues it, so it has
   * switched out before deq or the backlog scan reaps it (reap is idempotent,
   * and a sleeper's list entry is unlinked by slp_drain). */
  if (st == ST_BLOCKED) ship(a);
  return V_UNIT;
}

static V a_myself(V dummy) {
  (void)dummy;
  return (V)fpr_hart()->current;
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

static V par_claim(V size) {
  /* A local lease is meaningful only when this runtime owns the actors. */
  if (fpr_plane_actors || fpr_current_pid() != 0 || fpr_live_harts < 2 || UNTAG(size) < 256) return TAG(1);
  acb_t *none = 0;
  if (!__atomic_compare_exchange_n(&par_owner, &none, fpr_hart()->current, 0,
                                   __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return TAG(1);
  if (par_retired >= PAR_RETIRED_PER_HART * fpr_live_harts) {
    par_release(fpr_hart()->current);
    return TAG(1);
  }
  uw chunks = (uw)UNTAG(size) / 128;
  return TAG((sw)(chunks < fpr_live_harts ? chunks : fpr_live_harts));
}
static V par_worker(V slot, V entry) {
  uw hart = (uw)UNTAG(slot);
  if (hart >= fpr_live_harts || fpr_hart()->current != __atomic_load_n(&par_owner, __ATOMIC_ACQUIRE))
    fpr_trap("parMap: invalid worker lease");
  if (par_used[hart]) fpr_trap("parMap: repeated worker slot");
  acb_t *w = par_workers[hart];
  if (!w || __atomic_load_n(&w->var, __ATOMIC_ACQUIRE) == ST_DEAD) {
    if (w) ++par_retired;
    par_workers[hart] = w = (acb_t *)spawn_on(hart, entry, 1);
  }
  par_used[hart] = 1;
  return (V)w;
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
    __builtin_memset(par_used, 0, sizeof par_used);
    par_release(fpr_hart()->current);
  }
  return V_UNIT;
}
FPR_FN(fpr_g_Par_x2eclaim, par_claim, 1);
FPR_FN(fpr_g_Par_x2efinish, par_finish, 1);

/* scheduler introspection + tuning (docs/2026-10-02-SCHED-MODEL.md) */
static V g_sched_tau(V d) { (void)d; return TAG((sw)__atomic_load_n(&g_tau, __ATOMIC_RELAXED)); }
static V g_sched_set_tau(V n) { __atomic_store_n(&g_tau, (uw)UNTAG(n), __ATOMIC_RELAXED); return V_UNIT; }
static V g_sched_max_wait(V d) {
  (void)d;
  uw maximum = 0;
  for (uw i = 0; i < FPR_NHARTS; i++) {
    uw value = __atomic_load_n(&sched_stats_by_hart[i].max_wait, __ATOMIC_RELAXED);
    if (value > maximum) maximum = value;
  }
  return TAG((sw)maximum);
}
static V g_sched_steals(V d) {
  (void)d;
  uw total = 0;
  for (uw i = 0; i < FPR_NHARTS; i++)
    total += __atomic_load_n(&sched_stats_by_hart[i].steals, __ATOMIC_RELAXED);
  return TAG((sw)total);
}
static V g_sched_set_weight(V av, V w) {
  sw weight = UNTAG(w);
  __atomic_store_n(&((acb_t *)av)->weight, weight > 0 ? (uw)weight : 1, __ATOMIC_RELAXED);
  return V_UNIT;
}

/* fuel introspection, for /proc */
static V g_fuel_quantum(V d) { (void)d; return TAG(FUEL_QUANTUM); }
static V g_fuel_preempts(V d) {
  (void)d;
  uw t = 0;
  for (int i = 0; i < FPR_NHARTS; i++) t += fpr_harts[i].fuel_preempts;
  return TAG((sw)t);
}

/* ---- the discoverable-symbol table ------------------------------------ */
FPR_FN(fpr_g_spawn, a_spawn, 1);
FPR_FN(fpr_g_spawnHeap, a_spawn_heap, 2);
FPR_FN(fpr_g_spawnCap, a_spawn_cap, 3);
FPR_FN(fpr_g_spawnCapOn, a_spawn_cap_on, 4);
FPR_FN(fpr_g_spawnOn, a_spawn_at, 2);
/* sendArc: SHARE by explicit promotion (docs/2026-08-25-MEMORY.md v2) -- the
 * only path by which an object becomes cross-actor shared.  The
 * pointer itself crosses (no copy); the object is FROZEN BY CONTRACT
 * from this send onward (writes after sharing are races the runtime
 * cannot see -- which is why a Vector, linear bulk whose whole point
 * is mutation, is refused: move it or copy it).  Every holder,
 * sender included, releases with `drop`; the last drop reclaims.
 * Deep trees reclaim shallowly at zero (children are pool-scoped) --
 * share flat records/tuples, or accept pool lifetime for the rest. */
static V a_send_arc(V av, V m) {
  if (fpr_plane_actors) return fpr_plane_actors->send_arc(av, m);
  if (ISINT(av) || TID(av) != T_ACTOR) fpr_trap("sendArc: target is not an actor");
  if (!ISINT(m) && fpr_in_heap(m) && TID(m) == T_VEC)
    fpr_cpanic("sendArc: a Vector is linear bulk -- sendLinear moves it, send copies it");
  acb_t *a = (acb_t *)av;
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) == ST_DEAD)
    return send_err("dead actor"); /* no promotion happened; sender keeps sole ownership */
  /* sharing across processes would let the receiver hold the sender's
   * image statics past its end: across processes, a share is a copy */
  if (a->pid != fpr_current_pid()) return fpr_send_as((uw)fpr_hart()->current, av, m);
  if (a->inbox_max_messages) {
    uw charge;
    const char *why = inbox_reserve(a, m, 1, &charge);
    if (why) return send_err(why);
    fpr_arc_promote_share(m);
    acb_t *sender = fpr_hart()->current;
    if (sender) sender->send_root = m;
    return bounded_publish(a, m, charge);
  }
  /* Promotion can park, so resolve the channel afterward. */
  chan_t *c = 0;
  fpr_arc_promote_share(m);
  int pushed = -1;
  if (__atomic_load_n(&a->var, __ATOMIC_ACQUIRE) != ST_DEAD) {
    c = chan_for(a, (uw)fpr_hart()->current, 1);
    pushed = ring_push(a, c, (uw)fpr_hart()->current, m, 0);
  }
  if (pushed != 1) {
    fpr_arc_decref(m); /* the receiver's share, returned */
    return send_err(pushed < 0 ? "dead actor" : "mailbox full");
  }
  __atomic_thread_fence(__ATOMIC_SEQ_CST); /* Dekker: publish before flag read */
  wake(a);
  return OK_UNIT;
}

FPR_FN(fpr_g_send, a_send, 2);
FPR_FN(fpr_g_sendLinear, a_send_linear, 2);
FPR_FN(fpr_g_sendArc, a_send_arc, 2);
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
static acb_t mem_hart_key[FPR_NHARTS]; /* var pinned READY: never "dead" */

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
static blkcache_t blk_cache[FPR_NHARTS];
uw fpr_mem_cache_hits, fpr_mem_cache_puts, fpr_mem_cache_flushes;
uw fpr_mem_cached_bytes(void) {
  uw bytes = 0;
  for (uw i = 0; i < FPR_NHARTS; i++) {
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
  for (uw i = 0; i < FPR_NHARTS; i++) {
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
  if (!mem_post((uw)a, TAG((sw)((bytes << 1) | 1)))) {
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
  uw key = a ? (uw)a : (uw)&mem_hart_key[h ? h->id : 0];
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
      acb_t *r = (acb_t *)from;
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
  for (uw i = 0; i < FPR_NHARTS; i++) {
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
void fpr_plane_export(fpr_plane_actors_t *actors, fpr_plane_memory_t *memory) {
  actors->abi = FPR_PLANE_ACTORS_ABI;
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
  memory->slab_new = fpr_slab_new;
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
static int spawner_charged(void) {
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  pidpol_t *p = a ? a->pol : 0;
  return p && p->budget && !((uw)p >> (8 * (sizeof(uw) - 1)));
}
void *fpr_charge_sized(void *blk, uw usable) {
  if (!blk || !fpr_mem_own) return blk; /* only this image's own buddy blocks carry tags */
  fpr_hart_t *h = fpr_hart();
  acb_t *a = h ? h->current : 0;
  pidpol_t *p = a ? a->pol : 0;
  if (!p || !p->budget || ((uw)p >> (8 * (sizeof(uw) - 1)))) return blk;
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
      put_dec(&w, end, p->budget >> 20);
      put_str(&w, end, " MiB is used up (");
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
