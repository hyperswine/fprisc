/* fpr.h — the value representation contract.
 *
 * Everything is a machine-word V (64-bit on rv64, 32-bit on rv32):
 *   integers: (n << 1) | 1     (XLEN-1 bit, tag in bit 0)
 *   else: 8-aligned pointer to [ u32 typeid | u32 variant | word fields... ]
 *
 * The generated assembly hard-codes exactly this layout (header loads at
 * 0/4, fields at 8 + W*i where W = XLEN/8), so this header and Codegen.hs
 * must move together.  `uw` is the word type: every field the generated
 * code touches is a `uw`, never a fixed-width 64-bit type.
 */
#ifndef FPR_H
#define FPR_H

#include <stddef.h>
#include <stdint.h>

typedef uintptr_t V;
/* Constructor metadata is copied into a process-lifetime registry before a
 * module is published. Values may outlive the image that defined their type. */
int fpr_layout_register(const uintptr_t *table);
uintptr_t fpr_layout_fields(uintptr_t tid, uintptr_t variant);
/* C6 stage 3a: bit i set when field i of the constructor holds a raw word
 * (an F64 or F32 field); 0 when unknown, which is always safe. *f32, when
 * not null, gets the F32 subset. */
uintptr_t fpr_layout_raw_mask(uintptr_t tid, uintptr_t variant, uintptr_t *f32, uintptr_t *i64);
extern int fpr_layout_any_raw; /* set once the image's masks are registered */
#define FPR_LAYOUT_RAW_FILTER_WORDS 64 /* 4096 bits on a 64-bit target */
#define FPR_LAYOUT_RAW_FILTER_BIT(tid, var) ((((tid) * (uintptr_t)2654435761u) ^ (var)) % (FPR_LAYOUT_RAW_FILTER_WORDS * 8 * sizeof(uintptr_t)))
extern uintptr_t fpr_layout_raw_filter[FPR_LAYOUT_RAW_FILTER_WORDS];
typedef uintptr_t uw; /* one machine word: field / length / count type */
typedef intptr_t sw;

enum {
  T_UNIT = 0, T_BOOL = 1, T_LIST = 2, T_RESULT = 3,
  T_TUP2 = 4, T_TUP3 = 5, T_ATOM = 6, T_OPTION = 7,
  /* wide tuples (Codegen builtinCons): 10..14 = Tup4..Tup8 */
  T_TUP4 = 10, T_TUP5 = 11, T_TUP6 = 12, T_TUP7 = 13, T_TUP8 = 14,
  /* a tuple wider than 8 is T_TUPN + its arity (FPRISC.hs tupWideBase): a range
   * of its own between the record shapes and the unit types */
  T_TUPN = 0x10000000, T_TUPN_END = 0x10000000 + (1 << 24),
  /* runtime-internal typeids, far above user types (10+) and shapes (100+) */
  T_STR = 9000, T_PAP = 9001, T_DEVICE = 9002, T_REGISTER = 9003, T_BITS = 9004,
  T_ACTOR = 9005, T_VEC = 9006,
  /* Hosted private list: 1..8 tagged payload slots, then a tail. The
   * nominal alternative occupies the upper bits of var. Nil stays Nil. */
  T_STORED_LIST = 9008,
  /* Arbitrary-precision Int promoted past the tagged immediate range.
   * Normalized: values in [INT_MIN_TAGGED, INT_MAX_TAGGED] stay tagged. */
  T_BIGINT = 9009,
  /* The persistent Vector (vec.c): var = length, then that many V fields.
   * Immutable once built; a write copies.  Generic walkers see its fields
   * like any cell's (the allocation's padding is zero). */
  T_PVEC = 9010,
};

/* The two messages only a waiting caller reads (std/typedactor, the prelude's
 * `ask`): a pair whose variant says what it is. FPR_ANSWER is (request id, the
 * answer), FPR_MOVED is (request id, the actor that has the request now). A
 * program's own pairs are all variant 0, so an ordinary message is never read as
 * an answer, whatever its type, nor an answer as a message (actors_api.inc,
 * Handle.await). Every other reader of cells sees a pair. */
enum { FPR_ANSWER = 1, FPR_MOVED = 2 };

typedef struct { volatile uw v; } fpr_lock_t; /* the spinlock (actors.c fpr_lock); declared here for the hart's backlog lock */
typedef struct { uint32_t tid, var; } __attribute__((aligned(8))) hdr_t;
typedef struct { uint32_t tid, var; uw fn, arity, nargs, args[]; } __attribute__((aligned(8))) pap_t;
typedef struct { uint32_t tid, var; uw fn, arity, nargs; } __attribute__((aligned(8))) pap0_t;
typedef struct { uint32_t tid, var; uw len; uint8_t bytes[]; } __attribute__((aligned(8))) str_t;
typedef struct { uint32_t tid, var; /* var: 0 = pos, 1 = neg */ uw len; uint64_t limbs[]; } __attribute__((aligned(8))) bigint_t;
typedef struct { uint32_t tid, var; uw base; } __attribute__((aligned(8))) fpr_dev_t;
typedef struct { uint32_t tid, var /* = width in bytes */; uw addr; } __attribute__((aligned(8))) reg_t;
typedef struct { uint32_t tid, var /* 0 LE, 1 BE; Builtin: 2 Word, 3 Addr; 6 boxed F32; 7 boxed I32 */; uw len, val; } __attribute__((aligned(8))) bits_t;
/* Wide numeric leaves keep the complete payload on both word sizes. On
 * RV64 this is exactly the historical I64 bits_t layout (24 bytes, value
 * at 16). RV32 must not put a uint64_t into bits_t.val: it is one word.
 * T_BITS variants 4/5 are I64/boxed F64; variant 6 is boxed F32 in bits_t.
 * Generic walkers copy T_BITS as opaque bytes, never as pointer fields. */
typedef struct { uint32_t tid, var; uint64_t len, val; } __attribute__((aligned(8))) fpr_num64_t;
V fpr_f64_from_bits32(uint32_t hi, uint32_t lo);
V fpr_f32_from_bits32(uint32_t bits);
/* I32 representation helpers live in i32.h; they are inline so a runtime.c
 * link which does not use the I32 integer library gains no dependency. */

#define TAG(n) ((V)((((uw)(n)) << 1) | 1))
#define UNTAG(v) (((sw)(v)) >> 1)
#define ISINT(v) ((v) & 1)
/* An Int has no largest value: one past the small range is a cell, and UNTAG of
 * it is that cell's address. Where only the sign matters, or where nothing
 * reaches the end of the small range (a position in a text, a length, a time to
 * wait), read it with fpr_int_negative and fpr_int_near, below. */
#define INT_MIN_TAGGED (-((sw)1 << (sizeof(sw) * 8 - 2)))
#define INT_MAX_TAGGED (((sw)1 << (sizeof(sw) * 8 - 2)) - 1)
static inline int fpr_int_negative(V n) { return ISINT(n) ? UNTAG(n) < 0 : ((hdr_t *)n)->var != 0; }
static inline sw fpr_int_near(V n) {
  return ISINT(n) ? UNTAG(n) : ((hdr_t *)n)->var ? INT_MIN_TAGGED : INT_MAX_TAGGED;
}
/* A clock counts in 64 bits on every board, and a 32-bit word holds eighteen minutes
 * of microseconds: an Int that is this count, and the count of an Int (0 for one below
 * 0, the last count there is for one past it). bigint.inc */
V fpr_int_of_count(uint64_t n);
uint64_t fpr_count_of_int(V n);
/* v1.0 §1.3 / Q12: 010 small immediates: (payload << 8) | (code << 3) | 2.
 * Heap pointers are 8-aligned (low 3 bits 000) and non-null. */
#define ISIMM(v) (((v) & 7u) == 2u)
#define ISPTR(v) ((v) && (((v) & 7u) == 0u))
#define ISNONPTR(v) (!(v) || (((v) & 7u) != 0u))
#define IMM_MAKE(code, payload) ((V)((((uw)(payload)) << 8) | (((uw)(code)) << 3) | 2u))
#define IMM_CODE(v) ((((uw)(v)) >> 3) & 31u)
#define IMM_PAYLOAD(v) (((uw)(v)) >> 8)
enum {
  IMM_UNIT = 0,
  IMM_BOOL = 1,
  IMM_NIL  = 2,
  IMM_BYTE = 3,
  IMM_NONE = 4,
#ifdef FPR_PROCESS_HANDLES
  IMM_ACTOR = 5,
#endif
};
#define V_UNIT  IMM_MAKE(IMM_UNIT, 0) /* 0x002 */
#define V_FALSE IMM_MAKE(IMM_BOOL, 0) /* 0x00A */
#define V_TRUE  IMM_MAKE(IMM_BOOL, 1) /* 0x10A */
#define V_NIL   IMM_MAKE(IMM_NIL,  0) /* 0x012 */
#define V_NONE  IMM_MAKE(IMM_NONE, 0) /* 0x022 */
#define BOOL(b) ((b) ? V_TRUE : V_FALSE)
#define ISBOOL(v) ((v) == V_FALSE || (v) == V_TRUE)
#define BOOL_VAL(v) ((v) == V_TRUE)

static inline uint32_t fpr_imm_tid(V v) {
  switch (IMM_CODE(v)) {
    case IMM_UNIT: return T_UNIT;
    case IMM_BOOL: return T_BOOL;
    case IMM_NIL:  return T_LIST;
    case IMM_NONE: return T_OPTION;
#ifdef FPR_PROCESS_HANDLES
    case IMM_ACTOR: return T_ACTOR;
#endif
    default: return 0xffffffffu;
  }
}
static inline uint32_t fpr_imm_var(V v) { return (uint32_t)IMM_PAYLOAD(v); }
#define TID(v) (ISIMM(v) ? fpr_imm_tid(v) : ((hdr_t *)(v))->tid)
#define VAR(v) (ISIMM(v) ? fpr_imm_var(v) : ((hdr_t *)(v))->var)

/* ---- SMP: the per-hart control block ---------------------------------
 * Every hart's tp register points at its fpr_hart_t FOR THE LIFE OF THE
 * HART (set in boot code, saved/restored verbatim by fpr_ctx_switch --
 * actors never migrate, so an actor's saved tp is always its owner
 * hart's block).  The FIRST field is the fuel counter: generated code
 * decrements 0(tp) at every function entry.  That is the whole
 * codegen<->SMP contract: one register, one offset.
 *
 * The heap is split into per-hart arenas at boot; allocation and the
 * segregated free lists are hart-local and therefore LOCK-FREE.  A
 * block allocated on hart A and freed on hart B simply migrates to B's
 * free list -- the memory is shared and the bump pointers never revisit
 * carved space, so no double-allocation is possible.
 */
#ifndef FPR_NHARTS
#define FPR_NHARTS 2
#endif
/* Only ordinary Unix executables opt into boot sizing. All storage lives
 * until process exit, with the same alignment as a static array. */
#ifdef FPR_BOOT_HARTS
#define FPR_HART_SLOTS fpr_live_harts
#define FPR_PER_HART(name) *name
void *fpr_hart_storage(uw count, uw size, uw alignment);
#define FPR_INIT_HARTS(name) ((name) = fpr_hart_storage(fpr_live_harts, sizeof *(name), __alignof__(*(name))))
#else
#define FPR_HART_SLOTS FPR_NHARTS
#define FPR_PER_HART(name) name[FPR_NHARTS]
#define FPR_INIT_HARTS(name) ((void)0)
#endif
#define FPR_NBUCKETS 512
/* One default managed layout on 64-bit runtimes. Builtin and RV32 retain
 * their independent heap contracts. The old prefix is a diagnostic rollback,
 * never compatible with compact modules or a compact shared-memory plane. */
#if UINTPTR_MAX > UINT32_MAX && !defined(FPR_BUILTIN) && !defined(FPR_LEGACY_CELLS)
#ifndef FPR_COMPACT_CELLS
#define FPR_COMPACT_CELLS
#endif
#endif
#if (defined(FPR_BUILTIN) || UINTPTR_MAX <= UINT32_MAX) && defined(FPR_COMPACT_CELLS)
#undef FPR_COMPACT_CELLS
#endif
#ifdef FPR_COMPACT_CELLS
#define FPR_MANAGED_PREFIX 8u
#define FPR_SLAB_PAD 15u
#else
#define FPR_MANAGED_PREFIX 16u
#define FPR_SLAB_PAD 0u
#endif
#define FPR_RAW_PREFIX 16u
/* argument-spill cells per hart: max supported call arity is
 * 8 (registers) + FPR_ARGSPILL (cells) = 64.  Codegen.hs and callf()
 * both bake this number; change all three together. */
#define FPR_ARGSPILL 56 /* arity ceiling 8+56 = 64.  Cells are cheap
                          * (W bytes x cells x harts); the hard limit is
                          * the rv64 12-bit tp-relative immediate
                          * (~250 cells).  Codegen.hs spillCells and
                          * callf() move with this. */
#define FPR_RBUF_SZ 4096

struct fpr_acb; /* actors.c */
struct fpr_scope; /* runtime.c: stack-resident scratch-region cleanup */

/* ---- per-actor slab pools (the slab refactor) -----------------------
 * Buddy is the ONE lower allocator (init'd over heap+proc regions at
 * boot).  Every actor owns a chain of slabs cut from buddy; fpr_alloc
 * bumps the current slab, actor death returns the chain.  A slab that
 * holds PROMOTED objects (escaped > 0, maintained under the ARC lock)
 * is ORPHANED on death instead of freed (owner = NULL) and returns to
 * buddy when its last promoted object is dropped -- cross-actor
 * references can never dangle.  Stacks are buddy blocks too and never
 * escape, so death always reclaims them: the v2 "stacks leak on death"
 * caveat is structurally gone.  Managed blocks keep the owning slab at value-8. Compact 64-bit blocks
 * omit the size word; raw storage and the legacy layout retain it. */
typedef struct fpr_slab {
  struct fpr_slab *next;
  struct fpr_pool *owner; /* NULL = orphaned (freed when escaped hits 0) */
  uw escaped;             /* promoted objects resident here (ARC lock) */
  uw holds;               /* an ownerless slab's other keepers (ARC lock):
                           * the sender still packing messages into it,
                           * and every dropper whose borrow window is
                           * still open.  Released when escaped and
                           * holds are both 0 -- see fpr_msg_copy. */
  char *hp, *end;
  uw promoted;            /* sticky: an object of this slab has been in the
                           * ARC table at some point in the slab's current
                           * life.  Set under arc_lock on first promotion,
                           * read with acquire BEFORE the lock by
                           * fpr_arc_decref: a drop of a value whose slab
                           * never held a promoted object has no entry to
                           * find and takes no lock (runtime.c, the
                           * soundness argument sits on the decref). */
  uw pushed;              /* a cell of this slab has been pushed to its pool's
                           * buckets (fpr_free) since the slab was issued:
                           * an arena's turn reset zeroes the bucket heads only
                           * when a slab it walks says so, and clears it on the
                           * slab it keeps.  (Also what keeps sizeof a multiple
                           * of 16: objects start at sl + 1, 16-aligned.) */
} fpr_slab_t;
/* Buddy payloads are only 8-aligned. Compact slabs explicitly align
 * block starts so opaque raw storage retains 16-byte alignment. */
static inline char *fpr_slab_start(fpr_slab_t *sl) {
#ifdef FPR_COMPACT_CELLS
  return (char *)(((uw)(sl+1)+15)&~(uw)15);
#else
  return (char *)(sl+1);
#endif
}
_Static_assert(sizeof(fpr_slab_t) % 16 == 0, "fpr_slab_t: objects start at sl + 1, keep it 16-aligned");

typedef struct fpr_pool {
  fpr_slab_t *cur;  /* bump target; also the chain head */
  void **buckets;   /* FPR_NBUCKETS recycled-block heads, OUT-OF-LINE
                     * (CAS push any hart, owner drains).  Out-of-line
                     * so the array is reclaimed at actor death -- with
                     * it inline, every dead acb kept 4 KiB forever.
                     * Reuse is type-stable under arc_lock; a dead
                     * pool is unreachable by fpr_free (teardown
                     * orphans escaped slabs first).  runtime.c owns
                     * the recycler (bkt_take/bkt_put). */
  uw allocated;     /* gauge: bytes ever bumped by this owner */
  uw fixed_heap;   /* explicit pool-byte cap; 0 = legacy growable pool */
  void *bigfree;    /* freed blocks ABOVE the bucket ceiling: an
                     * exact-fit LIFO (CAS push any hart, owner
                     * swaps out on alloc).  Headers stay intact --
                     * [0] total, [1] slab -- link rides the first
                     * payload word.  Cleared at teardown/reset:
                     * the blocks die with their slabs. */
} fpr_pool_t;

/* THE pool constructor.  fpr_pool_t is created in five places (hart
 * init, actor 0, spawn, process entry, Sys.arena); a stack-built pool
 * that hand-initializes fields WILL eventually miss one (Sys.arena
 * shipped with bigfree uninitialized -- a wild-pointer walk on any
 * above-ceiling alloc inside an arena).  Every creation site goes
 * through here; buckets must be zeroed by the caller's source
 * (fpr_bkt_take and the static boot arrays both are). */
static inline void fpr_pool_init(fpr_pool_t *p, void **buckets) {
  p->cur = 0;
  p->buckets = buckets;
  p->allocated = 0;
  p->bigfree = 0;
  p->fixed_heap = 0;
}
void **fpr_bkt_take(void);   /* runtime.c: bucket-array recycler */
void fpr_bkt_put(void **b);

/* ---- the SHARED PLANE (transparent ACBs): two contracts -------------
 * The unification: everything that runs is an ACB with a pid on ONE
 * set of per-hart queues -- System.qa's actors are pid 0, a loaded
 * process's actors are pid N, and the same donation/steal machinery
 * moves all of them.  A separately-compiled process image reaches the
 * ONE scheduler and the ONE heap by routing its STRUCTURAL operations
 * through two tables of the kernel's own functions; pool-local hot
 * paths (bucket take, slab bump, fpr_free) need no routing because the
 * slab refactor made them acb-carried.
 *
 * The two tables are two contracts, versioned apart from each other and
 * from FPR_NATIVE_ABI (which covers the shared struct layouts and the
 * boot block that carries the tables):
 *
 *   fpr_plane_actors_t -- what the Base profile means by an actor:
 *     send, receive in its five forms, spawn with its placement and
 *     mailbox policy, the process root, admission, yield/fuel, sleep,
 *     the one cleanup hook, fail-stop.  Owned by the scheduler.
 *   fpr_plane_memory_t -- the shared heap: ARC, slab growth and release,
 *     pool reset, stack growth, the heap span.  Owned by the memory
 *     plane (today the kernel's buddy behind the memory actor).
 *
 * Both pointers are NULL on every normal boot (kernel, qosp, bare-metal:
 * zero behavior change); the loader hands a process both at entry, and
 * the process refuses to start on a version it was not built against.
 * Every operation here still speaks in tagged values (V): the tables
 * bind one FP-RISC runtime to another.  A plain-word API for other
 * languages is the next step, not this one. */
/* Versions 19-26 move owner-only execution state into the recyclable channel block. */
#if defined(FPR_POSIX) && defined(__aarch64__) && !defined(FPR_QOSAPP)
#define FPR_NATIVE_ABI 19u
#elif defined(FPR_POSIX) && defined(__aarch64__)
#define FPR_NATIVE_ABI 21u
#elif defined(__riscv)
#define FPR_NATIVE_ABI 23u
#else
#define FPR_NATIVE_ABI 25u
#endif
#ifdef FPR_COMPACT_CELLS
#undef FPR_NATIVE_ABI
#if defined(FPR_POSIX) && defined(__aarch64__) && !defined(FPR_QOSAPP)
#define FPR_NATIVE_ABI 20u
#elif defined(FPR_POSIX) && defined(__aarch64__)
#define FPR_NATIVE_ABI 22u
#elif defined(__riscv)
#define FPR_NATIVE_ABI 24u
#else
#define FPR_NATIVE_ABI 26u
#endif
#endif
#ifdef FPR_PROCESS_HANDLES
/* A kernel that loads process images, and every such image, at either word
 * size (actors.c, actor_value). v9: the kernel says whether it numbers its
 * handles, so one image runs under kernels of one hart or many; v8: numbered
 * handles and lookup_actor, one RV32 hart only. */
#define FPR_PLANE_ACTORS_ABI 11u /* v11: answers carry a mark (await_answer, drop_late) */
V fpr_current_handle(void);
uw fpr_retire_process(uw pid);
#else
#define FPR_PLANE_ACTORS_ABI 10u /* v10: answers carry a mark (await_answer, drop_late); 8 and 9 were the numbered-handle table's; v7: deadline receives (receive_until, receive_from_until); v6: packed integer-pair send; v5: fused flat-string send; v4: recyclable actor execution state; v3: opt-in transactional spawn_inbox; v2: receive_from_now */
#endif
#ifdef FPR_COMPACT_CELLS
#define FPR_PLANE_MEMORY_ABI 7u /* v7: as v6, with compact cells (v5: as v4) */
#else
#define FPR_PLANE_MEMORY_ABI 6u /* v6: the plane copies Vectors, and an Int column may be wide (vec_layout.h); v4: loop_turn, the compiler-placed turn that moves owned Vectors; v3: sized stack reservation before a generated frame */
#endif
typedef struct fpr_plane_actors {
  uw abi;                             /* FPR_PLANE_ACTORS_ABI of the exporter */
  V (*send_as)(uw sender_key, V target, V m);
  V (*receive)(V me);
  V (*receive_now)(V me);             /* receive without waiting */
  V (*receive_from)(V me, V from);
  V (*receive_from_res)(V me, V from); /* receiveFrom that answers a dead sender */
  V (*receive_res)(V me);
  V (*spawn)(V f);                    /* pid inherits from the spawner */
  V (*spawn_at)(V hart, V f);         /* explicit placement pins */
  V (*spawn_cap)(V hart, uw pinned, V mode, V n, V f); /* the mailbox policy: Static/Dynamic n, optionally pinned */
  V (*spawn_pid)(V f, uw pid);        /* the process root: explicit pid */
  V (*spawn_heap)(V bytes, V f);      /* transactional initial admission */
  void (*fuel)(void);                 /* fpr_fuel_exhausted / yield: requeue through the plane */
  void (*sleep_us)(uw us);
  int (*cleanup_set)(void (*fn)(void *), void *arg);
  void (*cleanup_clear)(void *arg);
  void (*fail)(const char *why);      /* fpr_actor_fail: the plane kills the current actor */
  V (*receive_from_now)(V me, V from); /* Ok message, Err empty/dead actor */
  V (*spawn_inbox)(V hart, V messages, V bytes, V f); /* global inbox admission */
  V (*send_linear)(V target, V m);    /* preserves move ownership on the plane */
  V (*send_arc)(V target, V m);       /* preserves same-process shares */
  V (*send_concat)(V target, V left, V right);
  V (*send_int_pair)(V target, V left, V right);
  V (*receive_until)(V me, V deadline_ms);           /* v7: Some message | None at the deadline */
  V (*receive_from_until)(V me, V from, V deadline_ms); /* v7: Ok | Err deadline | Err dead actor */
  V (*await_answer)(V me, V holder, V id, V deadline); /* v10, v11: Handle.await */
  V (*drop_late)(V id);                                /* v10, v11: Handle.dropLate */
#ifdef FPR_PROCESS_HANDLES
  struct fpr_acb *(*lookup_actor)(V handle);
  uw numbered;                        /* v9: process actors are named by number, not address */
#endif
} fpr_plane_actors_t;
typedef struct fpr_plane_memory {
  uw abi;                             /* FPR_PLANE_MEMORY_ABI of the exporter */
  void (*arc_incref)(V v);
  void (*arc_decref)(V v);
  uw (*arc_live)(void);
  fpr_slab_t *(*slab_new)(uw want);   /* pool growth: the shared buddy */
  void (*slab_release)(fpr_slab_t *sl);
  void (*pool_reset)(void);
  uw (*stack_grow)(uw sp);            /* a stack segment for the current actor, from the shared heap */
  char *heap_lo, *heap_hi;            /* fpr_in_heap bounds, shared span */
  V (*arena)(V f);                    /* scopes, transfers and ARC share one allocator */
  V (*loop)(V state, V f);
  V (*loop_with)(V vec, V state, V f);
  V (*loop_turn)(V state, V f);       /* v4: g_loop with owned Vectors moved, not refused (REGIONS-STAGE2) */
  uw (*stack_reserve)(uw sp, uw bytes); /* pre-frame SP; frame bytes plus runtime headroom */
#ifdef FPR_COMPACT_CELLS
  int (*layout_register)(const uw *table);
  uw (*layout_fields)(uw tid, uw variant);
#endif
} fpr_plane_memory_t;
extern fpr_plane_actors_t *fpr_plane_actors; /* NULL = this image is the plane */
extern fpr_plane_memory_t *fpr_plane_memory; /* NULL = this image owns its heap */
int fpr_pid_has_live(uw pid);
uw fpr_pid_live(uw pid); /* actors of process pid not yet dead and off every hart */
void fpr_memory_scopes_export(fpr_plane_memory_t *memory);
void fpr_plane_export(fpr_plane_actors_t *actors, fpr_plane_memory_t *memory); /* fill with THIS image's impls */
/* Call on the scheduler's runtime after code writes, before spawning an
 * actor or directly entering the image. Remote harts fence at dispatch. */
void fpr_code_publish(void);
void fpr_instruction_fence(void); /* weak platform operation; RV fence.i */
/* the IMAGE-STATICS window carved out of the heap span: a loaded
 * process's code/rodata/data sit INSIDE the buddy span (the fixed
 * slot), but its cells are statics -- no 16-byte alloc preheader, so
 * the deep-copier and ARC must treat them like any other immortal
 * static.  Set by the kernel at load (slot..image_end) and by the
 * process image itself at shared boot (its own link symbols); empty
 * (0,0) everywhere else. */
extern char *fpr_static_lo, *fpr_static_hi;
/* MORTAL PROCESS IMAGES (runtime.c; qos docs/2026-10-01-PROCESS-IMAGES.md):
 * a loaded image is a buddy block like any other, owned by process `pid`.
 * Registered, its cells are statics to fpr_in_heap (no preheader), and the
 * deep copier will not let them outlive it: a data static crossing to
 * another process is copied, a function into its code is refused.  The
 * loader removes it, then frees the block, once the pid has ended. */
typedef struct fpr_image {
  struct fpr_image *next;
  char *lo, *hi; /* the whole buddy block */
  uw pid;
  void *owner;   /* the loader's own record */
} fpr_image_t;
void fpr_image_add(fpr_image_t *im);
void fpr_image_remove(fpr_image_t *im);
fpr_image_t *fpr_image_of_pid(uw pid);   /* NULL when none */
uw fpr_image_adopt(const void *p, uw pid); /* the pid-0 image holding p becomes pid's; 1 if so */
uw fpr_image_count(void);                /* images registered now */
extern void (*fpr_pid_quiet)(uw pid);    /* actors.c reap: an actor of pid was reclaimed */
uw fpr_current_pid(void);                /* actors.c: the running actor's process (0 = boot) */
int fpr_entry_copy_try(V v, uw pid, V *out, fpr_slab_t **hold);
uw fpr_msg_slab_charge(uw need);
uw fpr_msg_pair_size(void);
V fpr_msg_int_pair(V a, V b, fpr_slab_t **hold);
uw fpr_msg_con_size(uw n);
V fpr_msg_con(uint32_t tid, uint32_t var, uw n, const V *fs, fpr_slab_t **hold);
int fpr_msg_con_flat(uint32_t tid, uint32_t var, uw n, const V *fs, uw pid);
uw fpr_msg_concat_size(V left, V right);
V fpr_msg_concat(V left, V right, uw size, fpr_slab_t **hold);
V fpr_prim_fn_strcat(V left, V right);
V fpr_msg_copy_to(V v, uw pid);          /* fpr_msg_copy for a receiver in process pid */
uw fpr_msg_charge_to(V v, uw pid, int shared, uw limit);       /* conservative queued representation charge */
V fpr_msg_copy_held_to(V v, uw pid, fpr_slab_t **hold); /* unpublished send hold */
fpr_slab_t *fpr_slab_new(uw want);   /* runtime.c: buddy-backed pool slab */
void fpr_pool_reset_c(void);         /* runtime.c: Sys.poolReset, C-callable */
uw fpr_arc_live_count(void);         /* runtime.c: the arc gauge */
int fpr_arc_movable_root(V v);       /* runtime.c: sendLinear's transfer test */
int fpr_arc_promote_share(V v);      /* runtime.c: sendFrozen's promotion; 1 when it made the sender's standing share */
V fpr_receive_res_c(V me);           /* actors.c: receiveRes, C-callable */
int fpr_receive_from_status_c(V me, V from, V *message); /* 1 message, 0 empty, -1 dead */
int fpr_wait_any_until_c(V me, uint64_t deadline_ticks);
int fpr_wait_from_until_c(V me, V from, uint64_t deadline_ticks); /* 0 unavailable, 1 ready without parking, 2 resumed after parking */
V fpr_receive_from_now_c(V me, V from); /* selective nonblocking C wait */
V fpr_receive_from_res_c(V me, V from); /* actors.c: receiveFromRes, C-callable (a dead sender answers Err) */
void fpr_fuel_exhausted(void);       /* actors.c: the fuel trap */

/* deferred message-slab release (the drop-what-you-receive law's
 * runtime half): dropping a received root parks its ownerless slab on
 * the DROPPING actor's pending list instead of freeing it mid-borrow;
 * the next receive -- the boundary where copy-on-retain says every
 * borrow is dead -- returns the batch.  actors.c owns the list;
 * runtime.c owns the actual release. */
void fpr_drop_park(fpr_slab_t *sl);      /* actors.c (arc_lock held) */
void fpr_drop_drain_current(void);       /* actors.c: drain now */
void fpr_slab_release(fpr_slab_t *sl);   /* runtime.c: grant/buddy */
void fpr_vec_release(V v);               /* vec.c: universal vector free */

fpr_pool_t *fpr_acb_pool(struct fpr_acb *a); /* actors.c: &a->pool */
struct fpr_pool **fpr_acb_override_slot(struct fpr_acb *a); /* actors.c: the arena the actor is inside */
struct fpr_scope **fpr_acb_scope_slot(struct fpr_acb *a); /* cancellation cleanup, before stack recycling */

/* ---- the received roots of the current turn (docs/2026-10-24-REGIONS-STAGE1.md)
 * Every message root an actor takes from its mailbox is recorded here until
 * the turn that took it ends: a Sys.loop / Sys.loopWith / receive-loop turn
 * boundary, a Sys.arena exit or the actor's own end releases them (the
 * next state has been copied out by then, so nothing the actor keeps can
 * point into the dying message).  A manual `drop` or a sendLinear move
 * takes a root out early.  The list starts inline and doubles into a buddy
 * block when a turn receives more than FPR_RX_INLINE roots; every doubling
 * is counted (fpr_rx_grows_count) and the most roots one actor held at once
 * is kept (fpr_rx_hwm): a receive outside any boundary holds its roots
 * until the actor ends, visibly, never silently. */
#define FPR_RX_INLINE 8
typedef struct fpr_rx {
  V *roots;       /* rx0, or the grown block's cells */
  uw n, cap;
  fpr_slab_t *block; /* the grown block (a slab in all but use), or 0 */
  V rx0[FPR_RX_INLINE];
} fpr_rx_t;
fpr_rx_t *fpr_acb_rx(struct fpr_acb *a);         /* actors.c: &a->rx */
/* Compiler boundary probes observe the next receive without taking a message.
 * Keep the tags with Core.Region.Runtime.receiveReady. Unknown prefixes end
 * the preceding turn conservatively; polls never trigger a park cycle. */
enum fpr_receive_probe { FPR_RX_UNKNOWN, FPR_RX_ANY, FPR_RX_FROM,
  FPR_RX_FROM_DEAD, FPR_RX_RESULT, FPR_RX_POLL };
int fpr_actor_receive_ready(uw kind, V peer);
void fpr_rx_push(struct fpr_acb *a, V m);         /* runtime.c: a root taken from the mailbox */
void fpr_rx_release(struct fpr_acb *a, uw mark);  /* runtime.c: a turn ends; the roots above mark die */
void fpr_rx_forget(struct fpr_acb *a, V m);       /* runtime.c: a drop or a move took the root out */
void fpr_rx_release_outer(struct fpr_acb *a);     /* runtime.c: Sys.poolReset: the roots no open region owns die */
void fpr_rx_reclaim(struct fpr_acb *a);           /* runtime.c: the actor ends: release all, free the block */
uw fpr_rx_grows_count(void);
uw fpr_rx_hwm(void);

/* ---- compiler-placed regions (docs/2026-10-25-REGIONS-LOOPS-CALLS.md) ----
 * A pure loop marks its pool on entry and tests the mark at its back edge;
 * the region opens, lazily, the first time a slab's worth (FPR_REGION_SLAB)
 * has been allocated since, and from then on the loop's changing arguments
 * are copied out and the region reset each time another slab has been used.
 * A costly call pushes a PENDING region: nothing happens unless the call
 * allocates a slab directly in the pool it started in, in which case the
 * allocator's slab-refill path opens the region on the spot; the call's
 * (bounded) result is copied out when it returns.  The pending stack is
 * per actor, starts inline and doubles (counted: fpr_pend_grows_count). */
#ifndef FPR_REGION_SLAB
#define FPR_REGION_SLAB ((uw)64 * 1024) /* a buddy block, the allocator's floor; Codegen ORegionRoom's 65536 */
#endif
typedef struct fpr_pend { uw seq; struct fpr_pool *pool; uw mark; struct fpr_scope *scope; } fpr_pend_t;
#define FPR_PEND_INLINE 8
/* past the inline eight the stack grows into a buddy block (as fpr_rx_t),
 * never the actor's pool: Sys.poolReset frees that pool in place, and the
 * stack outlives every reset (it held garbage entries once, in QOS's tidy
 * loops: "call region: a nested region is still open") */
typedef struct fpr_pends { fpr_pend_t *v; uw n, cap; fpr_slab_t *block; fpr_pend_t v0[FPR_PEND_INLINE]; } fpr_pends_t;
void fpr_pends_reclaim(struct fpr_acb *a);       /* runtime.c: the actor ends: free the block */
fpr_pends_t *fpr_acb_pends(struct fpr_acb *a);    /* owner or exclusive reaper only */
uw fpr_pend_grows_count(void);
uw fpr_region_opens_count(void);   /* loop regions opened (lazily, at a back edge) */
uw fpr_region_cycles_count(void);  /* loop region resets after the first open */
uw fpr_region_call_opens_count(void); /* call regions the allocator opened */
uw fpr_region_adopted_bytes_count(void); /* cumulative allocator bytes transferred on region close */
uw fpr_region_adoptions_count(void); /* regions closed by handing their slabs to the enclosing pool */
void fpr_pool_reclaim(struct fpr_acb *a);    /* runtime.c: death teardown */
void *buddy_alloc(uw bytes);                 /* buddy.c */
void *buddy_realloc(void *p, uw bytes);      /* grow/shrink; in-place when
                                              * the buddy structure allows
                                              * (see buddy.c), else
                                              * alloc+copy+free.  NULL on
                                              * exhaustion, original intact. */
void buddy_free(void *p);
void buddy_free_cached(void **blocks, uw count);
uw buddy_block_usable_size(void *p);
void buddy_geometry(char **base, uw *size, uw *min_block);
uw buddy_free_bytes(void);
void *buddy_alloc_try(uw bytes, int *busy); /* inline when the lock is free */
int buddy_free_try(void *p);                /* 1 done, 0 the lock was held */
void *buddy_reserve_range(void *addr, uw bytes);
void buddy_release_range(void *addr, uw bytes);
/* Bytes between a block and the payload buddy_alloc returns.  Not one word:
 * heap pointers are 8-aligned on a 32-bit word too (ISPTR above). */
#define FPR_BUDDY_HEADER ((uw)8)
void buddy_init(void *base, uw size);
void buddy_tag(void *p, uw tag);            /* charge a block to tag (0: no one) */
uw buddy_tag_of(void *p);
int buddy_order_for(uw bytes);              /* the order a request is served from */
int buddy_block_order(void *p);             /* a live block's order */
uw buddy_order_bytes(int order);            /* a block of that order, header included */
uw fpr_mem_cached_bytes(void);              /* actors.c: free blocks held in the harts' caches */
extern void (*fpr_buddy_uncharge)(uw tag, uw bytes); /* a charged block went home */

/* Saved actor context: integer slots, then callee-saved FP state where
 * required. Linux RV64 adds fs0..fs11 and fcsr; libc's gp/tp never migrate. */
#if defined(FPR_POSIX) && defined(__riscv) && __riscv_xlen == 64 && !defined(__riscv_float_abi_double)
#error "Linux RV64 requires the LP64D ABI (-march=rv64gc -mabi=lp64d)"
#endif
#ifndef FPR_CTX_WORDS
#if defined(FPR_POSIX) && defined(__riscv) && __riscv_xlen == 64
#define FPR_CTX_WORDS 29 /* integer state, fs0..fs11, fcsr */
#elif defined(FPR_POSIX) && defined(__aarch64__)
#define FPR_CTX_WORDS 24 /* integer state plus d8..d15 (AAPCS64 callee-saved; QOS apps too) */
#else
#define FPR_CTX_WORDS 16
#endif
#endif
typedef struct {
  sw fuel; /* x86-64's fuel counter, at offset 0 (X64.hs).  Unused on AArch64 and RISC-V, where x27/s11 is the counter (fpr_fuel_set) */
  /* ARGUMENT SPILL CELLS: the memory lane for call arguments past the
   * eight the IR carries in a0..a7.  Caller stores arg i (i >= 8) to
   * W*(1+i-8)(tp) right before transfer; callee's prologue copies the
   * cells into frame slots BEFORE the fuel check, so the cells are
   * never live across any safepoint (call is not a safepoint, C
   * entries never preempt, fuel runs after the copy).  Per-hart, not
   * per-frame -- which is exactly why known saturated TAIL calls to
   * wide functions stay plain jumps (a tail call just overwrites the
   * cells; no stack-arg-area ownership problem).  MUST stay at offset
   * W: generated code addresses the cells tp-relative (Codegen.hs
   * spillRef).  This is the x64 a6/a7 TLS-cell mechanism promoted to
   * the portable convention. */
  sw argspill[FPR_ARGSPILL];
  /* the running actor's stack segment, as the function-entry check wants it
   * (Codegen.hs stackCheck): there is room iff  sp - stk_lo < stk_span
   * (unsigned).  stk_lo is the segment's low end plus the headroom C calls
   * need; 0 / ~0 means "not an actor's stack: never grow".  MUST stay at
   * offsets W*57 and W*58: generated code reads them tp-relative. */
  uw stk_lo, stk_span;
  /* bytes this hart's allocator has bumped, bulk storage aside: the clock a
   * loop region's back edge reads, inline, as hart cell 58 (W*59: Codegen
   * Lower.regionCell; docs/2026-10-25-REGIONS-LOOPS-CALLS.md).  A migrated
   * actor reads another hart's clock, which can only make a reset early,
   * never put one off for ever. */
  uw region_bytes;
  /* THE INLINE BUMP WINDOW (hart cells 59 and 60: Codegen Lower.bumpSlabCell,
   * docs/2026-11-03-INLINE-BUMP-ALLOC.md).  Generated code allocates a
   * constructor cell without calling fpr_alloc when bump_slab is set, the
   * cell fits below bump_slab->end, and bump_bkt[idx] (the size class's
   * recycled-block head) is empty: it bumps bump_slab->hp itself, adds the
   * cell to bump_slab->owner->allocated and to region_bytes, and writes the
   * same preheader (total, slab) and zero pad that alloc_in writes.  The slab
   * is ALWAYS the current pool's bump slab: the runtime sets the window only
   * at the end of fpr_alloc (bump_open) and clears bump_slab (bump_close) at
   * every change of current pool, of that pool's slab or buckets, and of the
   * running actor.  0 means closed, so a zeroed hart block (.bss, a QOS app
   * image's harts) is a closed window.  bump_bkt points at the pool's bucket
   * array, or at an all-empty one for a bucketless region arena. */
  struct fpr_slab *bump_slab;
  void **bump_bkt;
  /* THE INLINE PENDING STACK (hart cell 61: Codegen Target.Common
   * pendStackCell, docs/2026-11-14-GAP-FOLLOWUPS.md).  The running
   * actor's (or the hart loop's) pending call-region stack, as pends_of
   * answers it, or 0.  Only g_call_pend/g_call_leave set it, and every change
   * of the running actor clears it, so it is never another actor's stack.
   * While it and the bump window are both open, generated code pushes a
   * pending region itself (the window's slab owner is the current pool) and
   * pops one that never opened; anything else calls the runtime. */
  struct fpr_pends *pend_stack;
  uw id;
  fpr_pool_t pool;                /* boot/hart-loop allocs (pre-actor, never freed) */
  struct fpr_acb *current;        /* running actor, 0 = in the hart loop */
  struct fpr_acb *rq_head, *rq_tail; /* local run queue (owner-only) */
  uw sched_ctx[FPR_CTX_WORDS];    /* the hart loop's context */
  volatile uw idle;               /* 1 while polling with nothing to run */
  volatile uw epoch;              /* hart-loop iteration count: the
                                   * quiescence clock for deferred
                                   * channel-block reuse (actors.c) */
  uw fuel_preempts;
  char rbuf[FPR_RBUF_SZ];         /* reserved for existing QOS hart layouts */
  int rpos;
  /* two-tier bounded-latency scheduler (docs/2026-10-02-SCHED-MODEL.md) */
  struct fpr_acb *bl_head, *bl_tail; /* ready backlog (owner-only) */
  uw bl_len;
  int bl_ordered_ready; /* owner verified an all-ready, ordinary FIFO backlog */
  uw rq_len;
  uw lcg; /* per-hart deterministic PRNG state (weighted default tier) */
  struct fpr_pool *pool_override; /* Sys.arena: non-NULL while a scoped
                                   * arena pool shadows the actor's own
                                   * (appended field: nothing in the
                                   * asm contract addresses past fuel) */
  struct fpr_acb *slp_head; /* actors parked by Sys.sleepUs on this hart,
                             * each with a deadline; the hart loop wakes
                             * them (appended, owner-hart only) */
  uw copy_pid;              /* the process a deep copy in progress is for
                             * (runtime.c msg_copy_in; appended) */
  fpr_lock_t bl_lock;       /* the backlog's lock: the owner for every
                             * change, a thief for a take (appended) */
  uw copy_movevec;          /* a turn's state copy in progress: a Vector this
                             * actor's base pool owns crosses by handle
                             * (runtime.c transfer_copy; REGIONS-STAGE2; appended) */
  struct fpr_acb *wake_hint; /* owner-only, one-shot local wake preference;
                              * never a queue entry or an ownership transfer */
  uw handoff_run;           /* consecutive preferred admissions, bounded */
  struct fpr_acb *switched_from; /* direct handoff (actors.c): the actor that
                              * switched straight to the current one; whoever
                              * resumes clears its running mark (appended) */
  uw direct_run;            /* direct handoffs since the hart loop last ran */
  uw code_seen;             /* code generation this hart last fenced for */
#ifdef FPR_COST_PROBE
  uint64_t cost_alloc_requests, cost_alloc_bytes;
  uint64_t cost_copies, cost_copy_bytes, cost_msg_slabs;
  /* the cross-hart ledger (docs/2026-10-01-XHART.md): ns spent and counts,
   * each recorded on the hart where the work happened */
  uint64_t xs_send_n, xs_send_ns, xs_copy_ns, xs_arc_ns, xs_push_ns, xs_wake_ns;
  uint64_t xs_xship_n, xs_xpush_ns, xs_ipi_ns, xs_lship_n, xs_ipi_n;
  uint64_t xr_recv_n, xr_scan_ns, xr_block_n, xr_drop_ns;
  uint64_t xr_drop_hit_n, xr_drop_miss_n; /* decrefs that found an entry / had none
                                           * (docs/2026-10-18-ARC-TABLE-CHURN.md) */
  uint64_t sched_admissions, sched_select_ns, sched_clock_ns;
  uint64_t sched_scanned, sched_lock_ns;
  uint64_t xl_drain_n, xl_drain_ns, xl_run_n, xl_run_ns;
  uint64_t xp_park_n, xp_park_ns, xp_bell_n, xp_bell_ns;
  uint64_t cost_turns; /* value-state turns run (Sys.loop, loopWith, the
                        * receive trampoline): the denominator of the
                        * per-turn ledgers (docs/2026-10-19-RECEIVE-TURN-ARENA.md) */
  uint64_t cost_state_copies, cost_state_bytes; /* of cost_copies/cost_copy_bytes: the
                        * transfer copies across a turn boundary. Bytes count what
                        * was actually copied: retained generations can cost zero;
                        * full compactions still count the complete live graph. */
#endif
} fpr_hart_t;

/* the codegen contract for the spill cells: argspill[0] at exactly
 * one word past fuel.  If this fires, a field moved -- fix Codegen.hs
 * spillRef or move argspill back. */
_Static_assert(__builtin_offsetof(fpr_hart_t, argspill) == sizeof(sw),
               "argspill must sit at offset W (tp-relative, Codegen.hs)");
_Static_assert(__builtin_offsetof(fpr_hart_t, region_bytes) == sizeof(sw) * (3 + FPR_ARGSPILL),
               "region_bytes must follow stk_lo/stk_span: hart cell 58 (Lower.regionCell)");
_Static_assert(__builtin_offsetof(fpr_hart_t, bump_slab) == sizeof(sw) * (4 + FPR_ARGSPILL) &&
               __builtin_offsetof(fpr_hart_t, bump_bkt) == sizeof(sw) * (5 + FPR_ARGSPILL),
               "bump_slab/bump_bkt must follow region_bytes: hart cells 59, 60 (Lower.bumpSlabCell)");
_Static_assert(__builtin_offsetof(fpr_hart_t, pend_stack) == sizeof(sw) * (6 + FPR_ARGSPILL),
               "pend_stack must follow bump_bkt: hart cell 61 (Common.pendStackCell)");
/* the slab and pool words the inline bump reads and writes (Lower.bump*Offset) */
_Static_assert(__builtin_offsetof(fpr_slab_t, owner) == sizeof(sw) * 1 &&
               __builtin_offsetof(fpr_slab_t, hp) == sizeof(sw) * 4 &&
               __builtin_offsetof(fpr_slab_t, end) == sizeof(sw) * 5 &&
               __builtin_offsetof(fpr_pool_t, allocated) == sizeof(sw) * 2,
               "slab owner/hp/end and pool allocated: the inline bump's offsets (Codegen Lower)");
_Static_assert(__builtin_offsetof(fpr_hart_t, stk_lo) == sizeof(sw) * (1 + FPR_ARGSPILL) &&
               __builtin_offsetof(fpr_hart_t, stk_span) == sizeof(sw) * (2 + FPR_ARGSPILL),
               "stk_lo/stk_span must follow the spill cells (Codegen.hs stackCheck)");

/* close the hart's inline bump window (the field's comment says when) */
static inline void fpr_bump_close(fpr_hart_t *h) { if (h) h->bump_slab = 0; }

/* Opt-in per-hart cost ledger. Ordinary builds emit no increments. */
#ifdef FPR_COST_PROBE
void fpr_scheduler_scan_costs(uint64_t *entries, uint64_t *held_ns);
void fpr_scheduler_costs(uint64_t *admissions, uint64_t *selection, uint64_t *clock);
uint64_t hal_probe_ns(void); /* machine/posix/hal.c: a fine monotonic clock */
#define FPR_PROBE_NOW() hal_probe_ns()
#else
#define FPR_PROBE_NOW() 0
#endif
#ifdef FPR_COST_PROBE
#define FPR_COST_ADD(h, field, n) do { if (h) __atomic_fetch_add(&(h)->field, (uint64_t)(n), __ATOMIC_RELAXED); } while (0)
/* the buddy's own ledger (buddy.c, counted under its lock): blocks handed
 * out and taken back, whoever asked -- a hart is not always known there */
extern uint64_t fpr_cost_buddy_allocs, fpr_cost_buddy_frees;
#else
#define FPR_COST_ADD(h, field, n) ((void)0)
#endif

extern fpr_hart_t FPR_PER_HART(fpr_harts);
/* how many hart blocks are LIVE this run (threads actually started):
 * FPR_HART_SLOTS is the allocated count (fixed on static targets); the
 * hosted boots (posix main.c, qosapp entry.c) may run fewer -- env
 * FPR_HARTS, or the host's resolved core count under qosp.  Scheduler
 * scans, the deadlock detector, and spawnOn bounds all use this. */
extern uw fpr_live_harts;

/* the hart that drains device irqs and the timer bridge: the LAST live
 * hart, so external interrupts land on an auxiliary hart and the prime
 * hart (0) keeps the latency-sensitive work.  Equals 0 on single-hart
 * machines.  Set once in fpr_actors_init, read by plic.c (context
 * selection) and the hart loop (drain gating). */
extern uw fpr_irq_hart;

#if defined(FPR_QOSAPP_SINGLE)
/* Darwin's TLV model has no stable displacement from TPIDR_EL0.  A
 * single-hart loaded image instead owns one plain hart cell. */
#define FPR_TLS
extern fpr_hart_t *fpr_posix_hart;
static inline fpr_hart_t *fpr_hart(void) { return fpr_posix_hart; }
#elif defined(FPR_QOSAPP)
/* a loaded QOS Portable app image (runtime/qosapp): fixed-slot with no
 * dynamic loader behind it -- nothing registers a TLS block for the
 * image, and link-time TLS constants would index the HOST's TCB at
 * meaningless offsets. Architecture-specific answers:
 *
 * AArch64 (v3): x28 IS the hosted world's tp.  Generated
 * code never allocates it (the IR map is x19..x27 + x29), ctx_a64.S
 * neither saves nor restores it, and every app TU compiles with
 * -ffixed-x28, so the global register declaration below is exact:
 * set once per hart thread by fpr_set_tp, invariant across actor
 * switches and cross-hart migration -- bare metal's tp discipline,
 * with zero TLS and therefore zero Darwin/Linux TLV divergence.
 *
 * x86-64 (v2): BORROW THE HOST'S TLS -- qosp keeps one __thread
 * borrow block {hart, a6, a7} per hart thread and publishes its %fs
 * displacement in the boot record; entry.c lands it in fpr_g_tlsoff.
 * Linux RV64 borrows the same block using libc's tp; argument spills stay
 * in the hart structure. The displacement is identical in every thread.
 * The lvalue macros let shared runtime sources read the block unchanged. */
#define FPR_TLS
#if defined(__aarch64__)
/* read x28 with a volatile asm (see the hosted AArch64 case below: C must
 * never save x28, so app C is compiled -ffixed-x27 as well, qos-app.mk) */
static inline fpr_hart_t *fpr_hart(void) { fpr_hart_t *h; __asm__ volatile("mov %0, x28" : "=r"(h)); return h; }
#elif defined(__riscv) && __riscv_xlen == 64
extern uw fpr_g_tlsoff;
static inline char *fpr_tls_blk(void) {
  char *p;
  __asm__ volatile("add %0, tp, %1" : "=&r"(p) : "r"(fpr_g_tlsoff) : "memory");
  return p;
}
#define fpr_posix_hart (*(fpr_hart_t **)fpr_tls_blk())
static inline fpr_hart_t *fpr_hart(void) {
  fpr_hart_t *h;
  __asm__ volatile("add %0, tp, %1\nld %0, 0(%0)"
                   : "=&r"(h) : "r"(fpr_g_tlsoff) : "memory");
  return h;
}
#else
extern uw fpr_g_tlsoff; /* entry.c: boot->tls_off */
static inline char *fpr_tls_blk(void) {
  return (char *)__builtin_thread_pointer() + fpr_g_tlsoff;
}
#define fpr_posix_hart (*(fpr_hart_t **)fpr_tls_blk())
#define fpr_x64_a6 (*(uw *)(fpr_tls_blk() + 8))
#define fpr_x64_a7 (*(uw *)(fpr_tls_blk() + 16))
static inline fpr_hart_t *fpr_hart(void) { return fpr_posix_hart; }
#endif
#elif defined(FPR_POSIX) && defined(__aarch64__) && defined(FPR_HART_X28)
/* hosted AArch64 (every fpr build; FPR_HART_X28 travels with
 * -ffixed-x28, without which clang refuses a register variable): x28 is the hart register, as it is for QOS apps above.
 * It used to be a __thread cell -- and an actor is a green thread that
 * MIGRATES between hart pthreads mid-function.  The compiler may compute a
 * thread-local's address once per function (on Darwin that is a call to
 * _tlv_get_addr, which it is entitled to reuse), so a C function that
 * switched away and resumed on another hart went on reading the OLD hart:
 * it saved itself into that hart's `current` (NULL: a fault in
 * fpr_ctx_switch; another actor: "not the current actor's handle") and ran
 * on that hart's scheduler stack.  x28 names the hart of the thread the
 * code is running on, always: fpr build compiles every C file
 * -ffixed-x28, ctx_a64.S neither saves nor restores it, libc preserves it
 * (callee-saved), and each hart thread sets it once (fpr_set_tp).
 * Generated code reads it too (Compile.hs applies deTlsQosAppA64). */
#define FPR_TLS
/* Read with a volatile asm: every read happens where it is written, so none
 * is carried across a switch.  And x28 must never be SAVED by C: AArch64
 * saves callee-saved registers in pairs, and Apple clang saves the whole
 * (x27, x28) pair in any function that uses x27, -ffixed-x28 or not.  A
 * function that saved x28 on hart 0's thread and returned after its actor
 * migrated restored hart 0's pointer onto hart 1's thread (fpr_apply, around
 * an actor's whole body: found by checking x28 against a thread-local shadow
 * when the body returned).  So every C file is compiled -ffixed-x27 as well
 * (compiler/Build.hs), and no C function needs that pair. */
static inline fpr_hart_t *fpr_hart(void) { fpr_hart_t *h; __asm__ volatile("mov %0, x28" : "=r"(h)); return h; }
#elif defined(FPR_POSIX) && defined(__riscv) && __riscv_xlen == 64
/* Every read must use the running pthread's TLS, including after actor
 * migration. A C-computed TLS address may otherwise survive a switch. */
#define FPR_TLS __thread
extern __thread fpr_hart_t *fpr_posix_hart;
static inline fpr_hart_t *fpr_hart(void) {
  fpr_hart_t *h;
#ifdef FPR_POSIX_MODULE
  __asm__ volatile("la.tls.ie %0, fpr_posix_hart\n"
                   "add %0, %0, tp\nld %0, 0(%0)"
                   : "=&r"(h) :: "memory");
#else
  __asm__ volatile("lui %0, %%tprel_hi(fpr_posix_hart)\n"
                   "add %0, %0, tp, %%tprel_add(fpr_posix_hart)\n"
                   "ld %0, %%tprel_lo(fpr_posix_hart)(%0)"
                   : "=&r"(h) :: "memory");
#endif
  return h;
}
#elif defined(FPR_POSIX)
/* hosted x86-64: no free per-thread register (fs belongs to libc TLS);
 * the SAME thread-local that X64.hs makes generated code load.  __thread:
 * each hart pthread carries its own, so actors see their OWNER hart's
 * block exactly as tp gives them on bare metal.  (A local-exec %fs load
 * reads the running thread's cell each time; there is no address for the
 * compiler to carry across a migration.) */
#define FPR_TLS __thread
extern __thread fpr_hart_t *fpr_posix_hart;
static inline fpr_hart_t *fpr_hart(void) { return fpr_posix_hart; }
#else
/* bare metal: tp IS the hart.  VOLATILE, as on every other target: an asm
 * with no inputs is otherwise a constant to the compiler, which may read tp
 * once and reuse it across a call -- and an actor may resume on another hart
 * inside that call.  (gcc hoisted it out of g_loop_in's loop, and
 * scope_roots_die released the roots of whatever actor the OLD hart was
 * running, on two harts at once.) */
static inline fpr_hart_t *fpr_hart(void) {
  fpr_hart_t *h;
  __asm__ volatile("mv %0, tp" : "=r"(h));
  return h;
}
#endif

/* THE FUEL COUNTER.  Generated code decrements it at every tick and calls
 * fpr_fuel_exhausted when it is no longer positive; the runtime only ever
 * refills it.  It is one counter per HART THREAD, not per actor: an actor
 * that parks and resumes continues on whatever the running hart has left.
 *
 * AArch64 and RISC-V: the counter IS x27 (docs/2026-11-10-REGISTER-FUEL.md;
 * s11 by its RISC-V name).  On AArch64  It
 * follows x28's discipline exactly: generated code never allocates it
 * (A64.hs budget x19..x26), every C file is compiled -ffixed-x27 (it
 * already was, for the (x27, x28) pair), and fpr_ctx_switch neither saves
 * nor restores it, so it stays the running hart's counter across actor
 * switches and migration, as the memory cell was.  The write is an
 * untracked inline-asm mov for fpr_set_tp's reason: clang would wrap a
 * tracked write in a save and restore.  hart->fuel is then unused.
 * Elsewhere the counter is the hart block's first word. */
#if defined(__aarch64__) && !defined(FPR_FUEL_CELL)
#define FPR_FUEL_REGISTER 1
static inline void fpr_fuel_set(fpr_hart_t *h, sw n) { (void)h; __asm__ volatile("mov x27, %0" :: "r"(n)); }
static inline sw fpr_fuel_left(fpr_hart_t *h) { (void)h; sw n; __asm__ volatile("mov %0, x27" : "=r"(n)); return n; }
#elif defined(__riscv) && !defined(FPR_FUEL_CELL)
/* RISC-V: s11, which is x27 there too.  The same three rules: RV.hs never
 * allocates it (s1..s10), every C file is compiled -ffixed-x27, and no
 * context switch saves it (machine/virt, machine/unix). */
#define FPR_FUEL_REGISTER 1
static inline void fpr_fuel_set(fpr_hart_t *h, sw n) { (void)h; __asm__ volatile("mv s11, %0" :: "r"(n)); }
static inline sw fpr_fuel_left(fpr_hart_t *h) { (void)h; sw n; __asm__ volatile("mv %0, s11" : "=r"(n)); return n; }
#else
static inline void fpr_fuel_set(fpr_hart_t *h, sw n) { h->fuel = n; }
static inline sw fpr_fuel_left(fpr_hart_t *h) { return h->fuel; }
#endif

void fpr_cpanic(const char *msg) __attribute__((noreturn));

/* Opt-in for counted native kernels only. A step charges weight BEFORE
 * doing work. Reserve only a prefix that cannot exhaust the counter.
 * At the boundary charge exactly one step, park, then do that step on
 * the resumed hart. The caller must finish the entire returned prefix:
 * no effects, calls, traps, early exits, fuel reads or nested ticks.
 * The caller bounds straight-line work by its choice of limit (1..128).
 * weight is the original positive tick cost, not a new fuel quantum. */
static inline uw fpr_fuel_chunk(uw remaining, uw limit, sw weight) {
  if (!remaining) return 0;
  if (!limit || limit > 128 || weight <= 0) fpr_cpanic("invalid counted fuel policy");
  fpr_hart_t *h = fpr_hart();
  sw left = fpr_fuel_left(h);
  if (left <= weight) {
    fpr_fuel_set(h, left > 0 ? left - weight : 0);
    fpr_fuel_exhausted();
    return 1;
  }
  uw count = (uw)(left - 1) / (uw)weight;
  if (count > remaining) count = remaining;
  if (count > limit) count = limit;
  fpr_fuel_set(h, left - (sw)count * weight);
  return count;
}

/* test-and-test-and-set with EXPONENTIAL BACKOFF (AMO acquire/release;
 * A is in imac).  The concurrency rule (docs/2026-08-25-MEMORY.md): no spin site
 * may burn a hart at full rate -- a loser backs off exponentially
 * (capped) before retrying, so contention degrades bandwidth instead
 * of livelocking a core.  These locks are TRANSITIONAL: the end-state
 * moves each one behind an owning actor's mailbox (Memory.qa for
 * buddy/grants, ARC.qa for promotion) and deletes it -- see
 * docs/2026-08-29-MEMORY-V2-PLAN.md.  Until then, backoff is the law here too. */
/* field i of a heap object: after the 8-byte header, one WORD each -- the
 * layout Codegen.hs emits.  Not `((V *)p)[1 + i]`: that is the same address
 * only when a word is 8 bytes, and on rv32 it lands field 0 on the header's
 * variant half. */
#define FPR_FLD(p, i) (((V *)((char *)(p) + 8))[i])
#define FPR_BACKOFF_CAP 1024 /* max pause iterations between retries */
static inline void fpr_backoff(uw *delay) {
  for (uw i = 0; i < *delay; i++) __asm__ volatile("nop");
  if (*delay < FPR_BACKOFF_CAP) *delay <<= 1;
}
static inline void fpr_lock(fpr_lock_t *l) {
#ifdef FPR_SIMPLE_RISC
  /* Exactly one non-preemptible core, no interrupt handlers. A held lock
   * therefore means re-entry, not contention from another execution context. */
  if (l->v) fpr_cpanic("SimpleRisc: recursive runtime lock");
  l->v = 1;
#else
  uw delay = 1;
  for (;;) {
    if (!__atomic_exchange_n(&l->v, 1, __ATOMIC_ACQUIRE)) return;
    while (__atomic_load_n(&l->v, __ATOMIC_RELAXED)) fpr_backoff(&delay);
  }
#endif
}
static inline void fpr_unlock(fpr_lock_t *l) {
#ifdef FPR_SIMPLE_RISC
  l->v = 0;
#else
  __atomic_store_n(&l->v, 0, __ATOMIC_RELEASE);
#endif
}

/* ---- the ONE freelist discipline (docs/2026-08-29-MEMORY-V2-PLAN.md phase 1) --
 * Every recycled-block pool in the runtime is the same structure: a
 * locked LIFO of free blocks, each node carrying its capacity, taken
 * first-fit.  Fixed-size users (stacks, bucket arrays, channel
 * blocks) match every node trivially; the grant pool's variable
 * sizes use the capacity for real.  What stays at each call site is
 * POLICY: where a miss is filled from (buddy on a machine boot, the
 * loader's grant in process mode), telemetry, and any deferred-reuse
 * discipline layered on top (the chblk epoch limbo).  The node rides
 * the free block's first two words -- callers must not hand out
 * blocks smaller than one node. */
typedef struct fpr_flnode { struct fpr_flnode *next; uw cap; } fpr_flnode_t;
typedef struct { fpr_flnode_t *head; fpr_lock_t mu; } fpr_freelist_t;
void *fpr_fl_take(fpr_freelist_t *fl, uw want); /* first-fit; NULL = miss */
void fpr_fl_put(fpr_freelist_t *fl, void *p, uw cap);

/* ---- buddy.c: the machine's one lower allocator ------------------------
 * A power-of-two allocator over the heap, owned by whichever image calls
 * buddy_init (fpr_rt_init, for the machine's boot image).  A loaded process
 * image is one of its blocks (QOS docs/2026-10-01-PROCESS-IMAGES.md).
 */
void buddy_init(void *base, uw size);
void *buddy_alloc(uw bytes);   /* NULL on exhaustion */
void *buddy_realloc(void *p, uw bytes);
void buddy_free(void *p);
uw buddy_arena_size(void);
uw buddy_free_bytes(void);
void *buddy_reserve_range(void *addr, uw bytes);
void buddy_release_range(void *addr, uw bytes);
uw buddy_block_usable_size(void *p);


/* The heap's span, decided at run time by the machine layer:
 *   [*lo, *hi)       what the buddy runs over
 *   [*lo, *span_hi)  what fpr_in_heap calls heap (a board's process slot
 *                    follows its heap; elsewhere span_hi == hi)
 * A board answers with its RAM.  A hosted system answers with a RESERVATION
 * of address space, committed by the OS page by page as it is touched, so
 * the heap has no size of its own.  hal_heap_release gives the pages of a
 * large free block back (weak no-op where there is nobody to give them to). */
void hal_heap_span(char **lo, char **hi, char **span_hi);
void hal_heap_release(void *p, uw bytes);
/* machine/posix: the largest span in [min, max] (halving) the system will
 * reserve, at `at` if given -- committed only as it is touched */
void *fpr_heap_reserve(void *at, uw max, uw min, uw *bytes);
extern char *fpr_heap_lo, *fpr_heap_hi;

/* the memory-growth grant a process's fpr_alloc asks for on bump
 * exhaustion (runtime.c) -- ptr NULL means denied. fpr_grow_memory is
 * NULL for a normal machine boot (unchanged hard-panic-on-exhaustion
 * behavior there); a loaded process's entry point wires it to a
 * callback into System.qa's buddy allocator. */
typedef struct { void *ptr; uw size; } fpr_grant_t;
extern fpr_grant_t (*fpr_grow_memory)(uw want_bytes);
fpr_grant_t fpr_grow_counted(uw want_bytes, uw site); /* the counted gateway;
  site names the caller (fpr_growsite_name): 1 slab, 2 slab-spare,
  3 buckets, 4 big-block, 5 stack -- attributed in the growlog ring */
const char *fpr_growsite_name(uw site);

/* ---- the MEMORY ACTOR (docs/2026-08-25-MEMORY.md: Memory.qa, stage 1) ----------
 * The image that runs buddy_init (a machine boot, the qosp app over
 * the arena the host hands it) sets fpr_mem_own and spawns ONE actor
 * that owns the buddy: every block the runtime needs from actor
 * context -- slabs, stacks, acb and channel carves, ring growth, the
 * ARC table -- is a message to it (an Int request: no allocation on
 * the request path) and the reply lands in the requester's acb with a
 * wake, never in a mailbox that could be full.  Frees are one-way
 * messages.  Contexts with no actor to park (boot, the hart loop's
 * reaper, IRQ delivery), the memory actor itself, and a request that
 * could not be queued go to the buddy directly -- those direct
 * callers are why buddy_lock still exists (fpr_mem_direct counts
 * them).  A loaded process without its own buddy (fpr_mem_own == 0)
 * keeps the loader-grant path above. */
extern int fpr_mem_own;            /* 1: this image runs the buddy + the actor */
void *fpr_mem_take(uw bytes);      /* a buddy block (>= bytes usable); 0 = denied */
void *fpr_mem_take_direct(uw bytes); /* the same, never waits (under a spinlock) */
void fpr_mem_give(void *p);        /* one-way; safe from any context */
void fpr_mem_spawn(void);          /* actors.c: after actor 0, before any hart runs */
void fpr_actor_sleep_us(uw us); /* parks the actor; routes through the scheduler plane */
int fpr_actor_cleanup_set(void (*fn)(void *), void *arg); /* one pending external request */
void fpr_actor_cleanup_clear(void *arg);
/* Native owned resources, separate from the one transactional request hook.
 * Nodes are supplied by the owner and may be embedded in a native object or
 * on its actor stack (never a shared host/CSTACK stack). Death unlinks before
 * calling release, before freeing stacks.
 * Routed planes without this capability refuse registration (return 0). */
typedef struct fpr_resource {
  struct fpr_resource *next;
  void (*release)(void *);
  void *arg;
} fpr_resource_t;
int fpr_actor_resource_add(fpr_resource_t *node, void (*release)(void *), void *arg);
void fpr_actor_resource_remove(fpr_resource_t *node);
/* end the current actor with a logged reason (fail-stop; never returns);
 * the boot actor panics; routed processes fail through the shared plane */
__attribute__((noreturn)) void fpr_actor_fail(const char *why);
/* a death reason is kept on the actor (its watchers read it: "dead actor: why"); longer ones are cut, marked "..." */
#define FPR_WHY_BYTES 160
/* ---- confined processes (actors.c; docs/2026-10-17-CONFINED-PROCESSES.md) ----
 * A launcher may confine a process it started: its heap, stack and message
 * blocks are charged to a budget, it may not use the machine's devices or
 * start processes, and it ends WHOLE -- every actor, with one reason -- when
 * its budget refuses a block.  Sys.killPid ends any process whole. */
void *fpr_charge_sized(void *blk, uw usable);
void *fpr_charge(void *blk);      /* a block just taken, charged to the current actor's process when it has a
                                   * budget: the block, or 0 when the budget refuses it (the block went home) */
/* a take failed (a heap slab, a stack segment, a message slab): a budgeted
 * process ends whole with the reason, any other actor fails alone, the
 * program (actor 0) panics.  No lock may be held. */
__attribute__((noreturn)) void fpr_exhausted(const char *what);
int fpr_actor_confined(void);     /* 1 when the current actor's process is confined */
int fpr_budget_refused(void);     /* 1 when the current actor's last take was refused by its budget */
/* the start of a primitive a confined process may not use: it fails, named */
void fpr_confined_refuse(const char *what);
/* an actor that has ended, never scheduled: what a confined process is
 * shown in place of a system actor it may not hold (Sys.logger) */
V fpr_ended_actor(void);
/* 1 when the current actor is the program (actor 0) or there is none: a trap there is a panic */
uw fpr_actor_is_program(void);
int fpr_hal_sleep_us(uw us);      /* the host sleep: Sys.sleepUs's fallback (runtime.c weak) */
extern uw fpr_mem_reqs, fpr_mem_waits, fpr_mem_direct, fpr_mem_frees, fpr_mem_denied,
    fpr_mem_inline; /* takes served on the spot (the lock was free) */

/* elfload.c: a minimal ELF32/ELF64 PT_LOAD segment loader. FIXED-SLOT
 * ONLY -- p_vaddr must already equal the intended physical load
 * address (no relocation is performed; see docs/PROCESS-LOADING.md for
 * why that is a real, stated scope limit, not an oversight). Segments
 * must fall entirely within [slot_base, slot_base+slot_size). */
typedef struct { void *entry; void *image_end; int ok; const char *err;
                 void *exec_end; /* high-water mark of PF_X PT_LOADs (0 if none) */
                 void *rw_start; /* low-water mark of PF_W PT_LOADs ((void*)-1 if
                                  * none); together these let a hosted loader
                                  * mprotect code r-x and leave data rw (macOS
                                  * arm64 forbids w+x on one page) */
} fpr_elf_load_t;

/* qaimg.c -- placing a QAR2 flat image (docs/QA-FORMAT.md).  The LOAD
 * section's TEXT is read in FP-RISC (QOS programs/mods/qaimg.fpr: the six
 * numbers, the sha line, the consistency refusals) by whoever is loading --
 * the portable host, an app attaching a plugin, the native kernel.  What is
 * left for C is the part that guards and performs a copy: the image must lie
 * inside the window it was given; then copy, and zero the tail. */
typedef struct { uw base, entry, execsz, rwoff, memsz; } fpr_qaimg_t;
fpr_elf_load_t fpr_qaimg_place(const fpr_qaimg_t *q, const unsigned char *img, uw img_len,
                               void *window, uw window_size);
/* a relocatable image (linked at 0): add its address to each RELOC word */
const char *fpr_qaimg_relocate(unsigned char *dst, uw img_len,
                               const unsigned char *rel, uw rel_len);
/* the first n Ints of an FP-RISC List, for a C primitive handed numbers that
 * FP-RISC computed (qaimg.fpr's `nums`); 0 if the list is short or not Ints */
int fpr_list_ints(V list, uw *out, uw n);

/* proc_entry.c: compiled into an APP image (not the top-level boot).
 * Plain callable function -- ENTRY(fpr_process_entry) in link-app.ld
 * just points the ELF header's e_entry at it, no assembly needed. */
V fpr_process_entry(void *heap_base, uw heap_size, fpr_grant_t (*grow)(uw want_bytes),
                    const unsigned char *caps, uw caps_len,
                    sw (*syscall_fn)(uw, const char *, uw, char *, uw),
                    void *shared_boot); /* NULL = legacy nested scheduler */

/* actors.c: process-mode flags/result (see the essay in actors.c) */
extern volatile int fpr_is_process;
extern volatile int fpr_process_done;
V fpr_process_result_get(void);
V fpr_prim_fn_str(V v); /* runtime.c: render() a value to a String, same as `str`/print */
extern void fpr_hart_main(int id); /* actors.c: runs hart_loop; returns when fpr_process_done */
extern void fpr_actors_init(void); /* actors.c: sets up actor 0 on hart 0 */
void fpr_proc_arena_init(void);
void fpr_set_tp(fpr_hart_t *h); /* runtime.c */
/* park-forever, portably: rv wfi on metal, a libc pause when hosted
 * (only reached if hal_poweroff ever returns -- real-HW behavior) */
#ifdef FPR_POSIX
void fpr_park(void);
#define FPR_PARK() fpr_park()
#else
#define FPR_PARK() __asm__ volatile("wfi")
#endif
/* boot entry points (virt: called from crt0.S; posix: from main.c) */
void fpr_rt_init(void);          /* runtime.c: buddy, harts, actor 0 */
void fpr_hart_main(int id);      /* actors.c: hart 0's loop */
void fpr_hart_secondary(int id); /* actors.c: secondary hart's loop */
void fpr_ctx_fabricate(uw *ctx, void (*entry)(void), uw stack_top16,
                       fpr_hart_t *owner); /* ctx layer (virt/posix) */

V fpr_alloc(V raw_bytes); /* managed object; byte count is untagged */
/* small flat messages carried in ring slots (runtime.c, actors.c) */
#if !defined(FPR_INL_CELL) && defined(FPR_BUILTIN)
#define FPR_INL_CELL 0 /* the builtin profile keeps its own message path */
#endif
#ifndef FPR_INL_CELL
#define FPR_INL_CELL 64 /* bytes per slot cell, preheader included; 0 turns it off */
#endif
uw fpr_msg_inline_size(V v, uw pid);
V fpr_msg_inline_put(char *cell, V v, uw total);
uw fpr_msg_inline_total(V v);
V fpr_msg_inline_take(V v);
uw fpr_msg_inline_charge(uw total);
/* Opaque bulk storage (a Vector's directory and columns, runtime/vec.c):
 * allocated in the actor's BASE pool whatever region is open, so an owned
 * Vector survives a turn's reset and crosses the boundary by handle; it is
 * linear, so its one owner frees it (docs/2026-10-24-REGIONS-STAGE2.md) */
V fpr_alloc_bulk(V raw_bytes);
/* a MapLin store: note whether the element may live outside the base pool
 * (runtime.c, map_inplace) */
void fpr_mapLin_note(void *map, V element);
V fpr_realloc_bulk(V v, V want);
V fpr_realloc(V buffer, V raw_bytes); /* hosted opaque-buffer growth; alias of
                                       * fpr_realloc_raw, using raw capacity */
void fpr_free(V obj);     /* runtime-specific deallocation; not a recursive ADT drop */
/* Opaque bytes have no type header from which a walker can derive a size.
 * Keep these calls distinct from managed values, including vector storage. */
#ifdef FPR_BUILTIN
#define fpr_alloc_raw fpr_alloc
#define fpr_realloc_raw fpr_realloc
#define fpr_free_raw fpr_free
#define fpr_alloc_object_bulk fpr_alloc_bulk
#else
V fpr_alloc_raw(V bytes);
V fpr_realloc_raw(V buffer,V bytes);
void fpr_free_raw(V buffer);
V fpr_alloc_object_bulk(V bytes);
#endif
int fpr_in_heap(V v);     /* heap pointer (promotable) vs int/immortal static */
V fpr_msg_copy(V v);      /* deep copy into the sender's message slab (packed) */
V fpr_msg_copy_fresh(V v); /* ... into a slab of its own (Sys.arena's transfer) */
fpr_slab_t **fpr_acb_msg_slot(struct fpr_acb *a); /* actors.c: the packing slab */
void fpr_slab_unhold(fpr_slab_t *sl, int locked); /* runtime.c: holds--, release
                                                   * when nothing keeps it */
void fpr_slabs_unhold(fpr_slab_t **sls, uw n);   /* the same, one lock */
void fpr_arc_incref(V v);
void fpr_arc_decref(V v);
uw fpr_arc_live(void);
V fpr_apply(V f, V a);
V fpr_apply2(V f, V a, V b);       /* f a b, no partial application when f takes exactly two more */
V fpr_apply3(V f, V a, V b, V c);
uw *fpr_sort_perm(V cmp, const V *keys, uw *idx, uw *tmp, uw n); /* runtime.c: stable, cmp answers an Ordering */
V fpr_applyN(V f, uw n, V *rargs);
V fpr_send_as(uw sender_key, V av, V m); /* Result Unit String: Ok queued */
int fpr_sent(V r);                          /* 1 when a send's Result is Ok */
void *fpr_syscall_mailbox(void);
V fpr_syscall_wait_result(void);
V fpr_mkresult(uw variant, const char *s);
V fpr_mkresultn(uw variant, const char *s, uw n);
void fpr_panic(V str_obj) __attribute__((noreturn));
void fpr_cpanic_n(const char *msg, uw n) __attribute__((noreturn));
/* a TRAP: a failure the program caused (`error`, an Int overflow, a division
 * by zero).  On an actor other than 0 it ends that actor with the reason and
 * the machine keeps running; actor 0 is the program, and panics as before */
void fpr_trap_n(const char *msg, uw n) __attribute__((noreturn));
void fpr_trap(const char *msg) __attribute__((noreturn));
void fpr_cpanic_num(const char *pre, sw n, const char *post) __attribute__((noreturn)); /* pre, the number, post */
void fpr_trap_num(const char *pre, sw n, const char *post) __attribute__((noreturn));  /* the same, as a trap */
void fpr_trap_range(const char *what, sw k, uw len) __attribute__((noreturn));        /* an index past the end */
void fpr_trap_index(const char *what, V k, uw len) __attribute__((noreturn));
void fpr_trap_at(const char *op, V k, uw len) __attribute__((noreturn));            /* an index outside what it reads */
void fpr_trap_at_n(const char *op, sw k, uw len) __attribute__((noreturn));         /* the same, of an Int of any size */
void fpr_int_overflow_kernel(void) __attribute__((noreturn)); /* a vector kernel's Int overflow trap */
void fpr_div_zero_kernel(void) __attribute__((noreturn));
/* exact Int band/bor/bxor, including T_BIGINT (two's-complement infinite) */
V fpr_prim_fn__x2b(V a, V b); /* + and - on Ints of any size (prims.inc) */
V fpr_prim_fn__x2d(V a, V b);
V fpr_int_band(V a, V b);
V fpr_int_shl(V a, V k);
V fpr_int_shr(V a, V k);
V fpr_int_bor(V a, V b);
V fpr_int_bxor(V a, V b);
/* the /logs rings (runtime.c): sev 0 normal / 1 warn / 2 error / 3 host */
void fpr_logput(int sev, const char *line, uw n);
/* #24: set by hosted entries (qosp) to persist a panic's last words */
extern void (*fpr_panic_persist)(const char *msg, uw n);
str_t *fpr_mkstr(const uint8_t *src, uw n);

void hal_putc(char c); /* hal.c: raw console for panics + runtime */
void hal_diag_bytes(const char *bytes, uw len);
void hal_console_bytes(const char *bytes, uw len);
void hal_console_flush(void); /* posix hosts: write out buffered standard output (machine/posix/hal.c) */
void hal_eputc(char c); /* diagnostics: hal_putc, or stderr where the board has one */
/* posix hosts (machine/posix/hal.c): interrupt sources for host threads that
 * raise on actors' behalf (the readiness watcher, the job broker), taken from
 * one pool instead of ranges carved out by convention.  0: none left.  The
 * space is the runtime's (actors.c IRQ_MAX). */
#define FPR_HOST_IRQ_MAX 1024
uw hal_irq_host_alloc(void);
void hal_irq_host_free(uw src);
uint64_t hal_mtime(void); /* hal.c: the machine timer (actors.c has the weak zero) */
/* the stack guard (actors.c): a HAL that can make memory inaccessible does
 * so at a stack's low end, and reports the overflow by name when it faults */
/* Growable stacks (actors.c): generated code calls this when the entry check
 * fails; it answers the sp to continue on (a fresh, larger segment) or 0
 * (there was room after all -- the segment sp is in was not the newest).
 * fpr_stack_max is the POLICY ceiling on one actor's stack, all segments
 * together: run-away recursion is a named panic, not the machine's memory. */
uw fpr_stack_grow(void);
uw fpr_stack_reserve(uw sp, uw bytes); /* raw entry SP and raw frame size; 0 = current stack fits */
extern uw fpr_stack_max;
void hal_stack_guard(void *lo, uw size);
void hal_stack_unguard(void *lo, uw size);
void *fpr_current_stack(uw *id, uw *size);
void hal_poweroff(int code); /* hal.c: terminate the machine if the
                              * platform can (QEMU virt: sifive test
                              * finisher).  May return (real silicon:
                              * no-op); callers park in wfi after. */

/* static PAP definition helper: NAME must already be mangled */
#define FPR_FN(sym, cfn, ar) \
  const pap0_t sym = {T_PAP, 0, (uw)(uintptr_t)(cfn), (ar), 0}; \
  FPR_FN_CALL_##ar(sym, cfn)

/* The DIRECT entry of a primitive: generated code calls a saturated
 * primitive of known arity as `call <sym>_call<arity>` instead of staging
 * the spine for fpr_applyN (Codegen.hs, tgtHal).  The arity is in the
 * name, so a compiler that disagrees with the C side about it fails to
 * LINK rather than calling with the wrong number of arguments. */
#define FPR_FN_CALL_0(sym, cfn)
#define FPR_FN_CALL_1(sym, cfn) \
  V sym##_call1(V a) { return ((V(*)(V))(uintptr_t)(cfn))(a); }
#define FPR_FN_CALL_2(sym, cfn) \
  V sym##_call2(V a, V b) { return ((V(*)(V, V))(uintptr_t)(cfn))(a, b); }
#define FPR_FN_CALL_3(sym, cfn) \
  V sym##_call3(V a, V b, V c) { return ((V(*)(V, V, V))(uintptr_t)(cfn))(a, b, c); }
#define FPR_FN_CALL_4(sym, cfn) \
  V sym##_call4(V a, V b, V c, V d) { return ((V(*)(V, V, V, V))(uintptr_t)(cfn))(a, b, c, d); }
#define FPR_FN_CALL_5(sym, cfn) \
  V sym##_call5(V a, V b, V c, V d, V e) { return ((V(*)(V, V, V, V, V))(uintptr_t)(cfn))(a, b, c, d, e); }
#define FPR_FN_CALL_6(sym, cfn) \
  V sym##_call6(V a, V b, V c, V d, V e, V f) { return ((V(*)(V, V, V, V, V, V))(uintptr_t)(cfn))(a, b, c, d, e, f); }

/* A primitive whose C work must run on an internal-RAM stack.  The removed
 * ESP-IDF host moved such calls off its PSRAM actor stacks; every current
 * host runs them in place, so it is FPR_FN.  The wrapper takes three arguments and passes them on; a primitive
 * of lower arity ignores the registers it does not read. */
#define FPR_FN_CSTACK(sym, cfn, ar) FPR_FN(sym, cfn, ar)


#endif /* FPR_H */
