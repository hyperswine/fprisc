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
#ifdef FPR_SCHED_PROBE
/* A probe that defines one of these takes over (sched_probe.h). Everything below
 * then reads the probe's clock. */
void hal_timer_arm(uw hart, uint64_t delta);
void hal_wfi(void);
__attribute__((weak)) sw fpr_sched_slice(uw hart, sw usual) { (void)hart; return usual; }
__attribute__((weak)) uw fpr_sched_rank(uw hart, uw actor) { (void)hart; (void)actor; return 0; }
__attribute__((weak)) uw fpr_sched_home(uw hart) { return hart; }
__attribute__((weak)) uint64_t fpr_sched_mtime(void) { return hal_mtime(); }
__attribute__((weak)) void fpr_sched_timer_arm(uw hart, uint64_t delta) { hal_timer_arm(hart, delta); }
__attribute__((weak)) void fpr_sched_wfi(void) { hal_wfi(); }
#define hal_mtime fpr_sched_mtime
#define hal_timer_arm fpr_sched_timer_arm
#define hal_wfi fpr_sched_wfi
#endif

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
/* Keep explicit initial reservations bounded. Best-effort growth is
 * constrained by the allocator and wrap-safe 32-bit cursor arithmetic.
 * A deployment can lower this ceiling. Admitted inboxes keep their own
 * aggregate message and byte checks before publication. */
#define RING_MAX (1u << 20)
#ifndef FPR_DYNAMIC_RING_MAX
#if UINTPTR_MAX > UINT32_MAX
#define FPR_DYNAMIC_RING_MAX (1u << 30)
#else
#define FPR_DYNAMIC_RING_MAX RING_MAX
#endif
#endif
_Static_assert(FPR_DYNAMIC_RING_MAX >= RING_MAX && FPR_DYNAMIC_RING_MAX <= (1u << 30) &&
               !(FPR_DYNAMIC_RING_MAX & (FPR_DYNAMIC_RING_MAX - 1)),
               "Dynamic ring ceiling must be a power of two from 2^20 to 2^30");
#if UINTPTR_MAX <= UINT32_MAX
_Static_assert(FPR_DYNAMIC_RING_MAX <= (1u << 24), "ring backing must fit a 32-bit allocation");
#endif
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
#ifdef FPR_BOOT_HARTS
  uw stamp[];
#else
  uw stamp[FPR_NHARTS];
#endif
} chblk_t;
static uw channel_block_size(void) {
#ifdef FPR_BOOT_HARTS
  uw mask = _Alignof(chblk_t) - 1;
  return (sizeof(chblk_t) + fpr_live_harts * sizeof(uw) + mask) & ~mask;
#else
  return sizeof(chblk_t);
#endif
}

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
  uw wait_kind, wait_arg; /* while BLOCKED (enum wait_kind): any, from (arg = the sender), res, answer (arg = answer_wait_t *) */
  uint8_t tr[16]; uw tr_i; /* scheduler transition trace (site codes; the deadlock dump reads it) */
  uint32_t running; /* 0, or 1 + the hart whose loop has switched into this context and not yet back */
  uint32_t gone; /* DEAD, and no hart runs it any more: nothing more comes from it (actor_gone) */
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
  uint32_t ending;         /* `why` is still open (0), being written by the one that stops it (1), or settled (2): stopped_for */
  struct pidpol *pol;      /* its process's confinement or ending, if any (Sys.confine, Sys.killPid);
                            * what it spawns into the same process inherits it */
  uint8_t mailbox_claimed; /* one Self type for the lifetime of this actor */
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
 * watchpoint (the removed ESP-IDF host was one: no MMU), so a write into the segment's bottom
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
} __attribute__((aligned(64))) FPR_PER_HART(hart_progress);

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
  if (!b) { b = (chblk_t *)fpr_fl_take(&chb_fl, channel_block_size()); fresh = 1; }
  if (!b) {
    fresh = 1;
    /* fresh backing: the floor-sized block carves several channel
     * blocks; the extras seed the free list (type-stable forever) */
    /* Buddy payloads and loader grants need only be word-aligned.
     * Channel members require cache-line alignment; reserve headroom so
     * even an exact-sized grant still fits four whole channel blocks. */
    uw align = _Alignof(chblk_t), sz = channel_block_size();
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
  for (uw i = 0; i < FPR_HART_SLOTS; i++)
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
static void actor_gone(struct fpr_acb *a);
static int ends_itself(struct fpr_acb *a, const char *failure);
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
static acb_t *FPR_PER_HART(par_workers);
static unsigned char FPR_PER_HART(par_used);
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
  if (!__atomic_load_n(&a->gone, __ATOMIC_ACQUIRE)) actor_gone(a);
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
/* By default every acb ever, newest first (acbs are immortal, so the walk is
 * always safe; readers tolerate concurrent pushes -- push is a single
 * release store of the head) */
static acb_t *g_all;

/* A one-hart kernel recycles the control blocks of ended processes
 * (fpr_retire_process), so it numbers its handles: a process actor gets a
 * never-repeated immediate key for capabilities AND sender matching, and a
 * stale value cannot address a recycled block. System identities stay the
 * original pointers. The kernel owns the lookup across images. When the
 * immediate space runs out, keep new actors permanently.
 *
 * With more harts nothing is recycled, since the ledger walk and unlink are
 * not safe beside other harts, so a pointer stays good and every handle is
 * one. An image asks the kernel which it is, and works under both. */
#ifdef FPR_PROCESS_HANDLES
static acb_t expired_actor = { .tid = T_ACTOR, .var = ST_DEAD, .gone = 1, .pid = (uw)-2 };
static inline int handles_numbered(void) {
  return fpr_plane_actors ? fpr_plane_actors->numbered != 0 : FPR_NHARTS == 1;
}
static V actor_value(acb_t *a) {
  return a && a->pid && a->id && a->id <= 0xffffffu && handles_numbered()
      ? IMM_MAKE(IMM_ACTOR, a->id) : (V)a;
}
V fpr_current_handle(void) { return actor_value(fpr_hart()->current); }
static acb_t *actor_lookup(V value) {
  if (!ISIMM(value)) return (acb_t *)value;
  if (fpr_plane_actors) return fpr_plane_actors->lookup_actor(value);
  for (acb_t *a = g_all; a; a = a->all_nx)
    if (actor_value(a) == value) return a;
  return &expired_actor;
}
#else
static inline V actor_value(acb_t *a) { return (V)a; }
static inline acb_t *actor_lookup(V value) { return (acb_t *)value; }
#endif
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
#ifdef FPR_BOOT_HARTS
static xring_t *wake_rings;
#define XR(src, dst) wake_rings[(src) * fpr_live_harts + (dst)]
#else
static xring_t xr[FPR_NHARTS][FPR_NHARTS];
#define XR(src, dst) xr[src][dst]
#endif
/* where each hart's loop is (1 drained, 2 entering steal, 3 past steal,
 * 4 entering wfi, 5 back from wfi) and how many turns it has taken --
 * the deadlock dump's answer to "is hart N looping or stuck?" */
static uw FPR_PER_HART(hart_loops_at_quiet);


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
static xoverflow_t FPR_PER_HART(xov);
static uw xov_pushes; /* how often a ring was full (the deadlock dump reports it) */

static void xov_push(uw dst, acb_t *a) {
  acb_t *head = __atomic_load_n(&xov[dst].head, __ATOMIC_RELAXED);
  do a->x_next = head;
  while (!__atomic_compare_exchange_n(&xov[dst].head, &head, a, 1, __ATOMIC_RELEASE,
                                      __ATOMIC_RELAXED));
  __atomic_fetch_add(&xov_pushes, 1, __ATOMIC_RELAXED);
}

static void xpush(uw src, uw dst, acb_t *a) {
  xring_t *x = &XR(src, dst);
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


/* ---- Actor subsystems (split from actors.c; single-TU layout) ---- */
#include "actors_sched.inc"
static void init_actor_tables(void);
#include "actors_chan.inc"
#include "actors_api.inc"
#include "actors_sys.inc"

static void init_actor_tables(void) {
  FPR_INIT_HARTS(hart_progress);
  FPR_INIT_HARTS(par_workers);
  FPR_INIT_HARTS(par_used);
  FPR_INIT_HARTS(hart_loops_at_quiet);
  FPR_INIT_HARTS(xov);
  FPR_INIT_HARTS(sched_stats_by_hart);
  FPR_INIT_HARTS(spin_windows);
  FPR_INIT_HARTS(mem_hart_key);
#if !defined(FPR_NO_BLOCK_CACHE) && !defined(FPR_ADMISSION_TEST)
  FPR_INIT_HARTS(blk_cache);
#endif
#ifdef FPR_BOOT_HARTS
  /* Unix hosts are 64-bit and hart ids fit in int. */
  wake_rings = fpr_hart_storage(fpr_live_harts * fpr_live_harts, sizeof(xring_t), _Alignof(xring_t));
#endif
}
