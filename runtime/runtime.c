/* Intent: Provide the allocator, generic function application, core
 * primitives and panic handling shared by native targets (ABI in fpr.h).
 * The desugarer emits calls to operators, str/strcat and error directly.
 * Target-specific services arrive as fpr_g_* externs that hal.c or another
 * linked module supplies.
 */
#include "fpr.h"
#ifdef FPR_BUILTIN
#include "builtin.h" /* the heap's region operations (machine/builtin/heap.c) */
#endif
#include "i32.h"
#include "vec_layout.h" /* the deep copier lays vectors into slabs */
#ifdef FPR_QOSAPP
#include "qos_abi.h"
#endif

/* No fused multiply-add contraction anywhere in the runtime. clang on arm64
 * fuses a*b+c by default and x86-64 builds do not, so the transcendentals
 * and float printing below answered differently per target (325 fused
 * operations in this file, 35 in fsin_ alone), and Sol, whose port of them
 * runs unfused, could not match. One meaning on every target (core spec Q6). */
#if defined(__clang__)
#pragma clang fp contract(off)
#elif defined(__GNUC__)
#pragma GCC optimize ("fp-contract=off")
#endif

/* Unit, Bool, Nil, and None are 010 immediates (V_UNIT/V_TRUE/V_FALSE/V_NIL/V_NONE in fpr.h). */

/* ---- allocator: bump + owning slab + segregated free list ------------
 * Compact managed cells carry an 8-byte slab prefix and derive their size
 * from initialized object headers and constructor metadata. Legacy cells
 * and opaque raw buffers retain a 16-byte size/slab prefix. Freed blocks go into
 * exact-fit free lists by size class (16-byte steps up to the bucket
 * ceiling); blocks ABOVE the ceiling recycle through the pool's
 * exact-fit bigfree LIFO (the "larger blocks leak by design" PoC rule
 * is retired -- Vector.free of a big column block comes back).  Actor
 * stacks were never the leak: they ride the stack pool. */
/* The heap's span is a run-time fact, not a link-time one: the machine layer
 * says where it is (hal_heap_span) and how big -- RAM on a board, a
 * reservation of address space on a hosted system (docs/2026-09-19-BOUNDS.md). */
char *fpr_heap_lo, *fpr_heap_hi;

/* per-hart control blocks; tp points at ours (see fpr.h essay) */
fpr_hart_t FPR_PER_HART(fpr_harts);
uw fpr_live_harts = FPR_NHARTS; /* hosted boots may lower this (fpr.h) */

/* process-loading growth hook; NULL for a normal machine boot */
fpr_grant_t (*fpr_grow_memory)(uw want_bytes) = 0;

/* the SMP release flag secondaries spin on.  Lives in .data (explicit
 * section + volatile) so it is 0 straight from the ELF image -- a
 * secondary that reaches its spin loop before hart 0 clears bss reads
 * a real 0, not garbage. */
#ifdef __APPLE__
__attribute__((section("__DATA,__data"))) volatile uint32_t fpr_smp_go = 0;
#else
__attribute__((section(".data"))) volatile uint32_t fpr_smp_go = 0;
#endif

void fpr_actors_init(void);       /* actors.c: global (hart 0, pre-release) */
void fpr_hart_main(int id);       /* actors.c: the hart loop */
void fpr_hart_secondary(int id);  /* actors.c: tp setup + hart loop */

/* emitted by the compiler only under --rvv (sets mstatus.VS).  Weak no-op
 * default here so images built without --rvv link and never touch the
 * CSR: a --rvv unit's own (strong) definition from the generated
 * assembly overrides this one via ordinary weak/strong symbol
 * coalescing (true on both ELF and Mach-O; plain `extern ... weak`
 * with NO definition anywhere is what Apple's ld refuses to leave
 * unresolved). mstatus is PER-HART: every hart's init calls it. */
__attribute__((weak)) void fpr_rvv_enable(void) {}

/* the hart pools live forever: static bucket arrays, no recycler */
typedef void *hart_buckets[FPR_NBUCKETS];
static hart_buckets FPR_PER_HART(hart_bkts);

static void hart_init(int id) {
  fpr_hart_t *h = &fpr_harts[id];
  h->id = (uw)id;
  fpr_pool_init(&h->pool, hart_bkts[id]);
  for (int i = 0; i < FPR_NBUCKETS; i++) h->pool.buckets[i] = 0;
  h->current = 0;
  h->pend_stack = 0;
  h->rq_head = h->rq_tail = 0;
  __atomic_store_n(&h->idle, 0, __ATOMIC_RELAXED);
  h->fuel_preempts = 0;
  h->rpos = 0;
}

#if defined(FPR_POSIX)
#if defined(__aarch64__) && ((defined(FPR_QOSAPP) && !defined(FPR_QOSAPP_SINGLE)) || (!defined(FPR_QOSAPP) && defined(FPR_HART_X28)))
/* v3 (QOS apps) and hosted posix on AArch64: x28 is the hart register.  Clang wraps a global-
 * register-variable WRITE in a callee-save spill/reload (verified:
 * str x28 / mov x28, x0 / ldr x28 -- the write annihilated on
 * return); gcc compiles it correctly, but the Mac toolchain is clang.
 * Writes therefore bypass the register variable with an untracked
 * inline-asm mov, which clang has no license to save around.  Reads
 * stay on the register variable -- those compile correctly. */
void fpr_set_tp(fpr_hart_t *h) { __asm__ volatile("mov x28, %0" ::"r"(h)); }
#else
void fpr_set_tp(fpr_hart_t *h) { fpr_posix_hart = h; }
#endif
#else
void fpr_set_tp(fpr_hart_t *h) { __asm__ volatile("mv tp, %0" ::"r"(h)); }
#endif

static void init_region_tables(void);
void fpr_rt_init(void) {
  FPR_INIT_HARTS(fpr_harts);
  FPR_INIT_HARTS(hart_bkts);
  init_region_tables();
  for (int i = 0; i < FPR_HART_SLOTS; i++) hart_init(i);
  /* buddy over heap + process regions TOGETHER: the ONE lower
   * allocator (per-actor slabs, stacks, acbs, and process slots all
   * come from here).  Init before actors: actor 0's stack is a buddy
   * block.  Skipped when running AS a loaded process -- a process's
   * heap is the grant its loader handed it, not this machine's RAM. */
  if (!fpr_is_process) {
    /* buddy over the heap region: slabs, stacks, acbs, growth grants,
     * and loaded process images (QOS's loader takes them as blocks) */
#ifdef FPR_BUDDY_MIN
    uw minb = (uw)FPR_BUDDY_MIN;
#else
    uw minb = 64u * 1024;
#endif
    char *lo, *hi, *span_hi; /* the buddy's [lo, hi); fpr_in_heap's [lo, span_hi) */
    hal_heap_span(&lo, &hi, &span_hi);
    uw base = ((uw)lo + (minb - 1)) & ~(uw)(minb - 1);
    buddy_init((void *)base, (uw)hi - base);
    fpr_heap_lo = lo;
    fpr_heap_hi = span_hi;
    fpr_mem_own = 1; /* this image runs the buddy: the memory actor follows */
  }
  fpr_set_tp(&fpr_harts[0]);
#ifdef FPR_COMPACT_CELLS
  /* Metadata allocation must precede ARC-locked frees and worker startup. */
  if (fpr_layout_register(0)) fpr_cpanic("layout table: cannot initialize constructor metadata");
#endif
  fpr_rvv_enable();
  fpr_actors_init();
  /* everything above happens-before any secondary's first instruction */
  __atomic_store_n(&fpr_smp_go, 1, __ATOMIC_RELEASE);
}

char *fpr_static_lo, *fpr_static_hi; /* image-statics window (fpr.h) */

/* ---- mortal process images (fpr.h) -----------------------------------
 * One bit per buddy minimum block over the buddy's span says "this block
 * is a loaded image": fpr_in_heap's test is O(1) and takes no lock.  The
 * map is sized from the span at the first registration (a fact of the
 * machine, not a chosen limit) and lives as long as the buddy does.  The
 * records -- range and pid -- are a list under img_lock, read only on the
 * slow paths: the copier deciding what may leave an image, and teardown.
 * Image blocks are whole buddy blocks, so they are whole units here. */
static uint8_t *img_bits;
static char *img_base;
static uw img_units, img_shift;
static fpr_image_t *img_list;
static fpr_image_t *img_pid_hit; /* first matching registry entry at last lookup */
static fpr_image_t *img_recent; /* protected by img_lock */
static uw img_count; /* writers serialized by img_lock */
static uw img_inside; /* images in buddy blocks: with none, no map to read */
static fpr_lock_t img_lock;
#ifdef FPR_IMAGE_WINDOW_START
/* An optional, separately reserved single-hart executable region. It
 * never belongs to buddy. A positive range test still requires the
 * ordinary registry lookup to determine the actual image and owner. */
_Static_assert(FPR_NHARTS == 1 && FPR_IMAGE_WINDOW_START < FPR_IMAGE_WINDOW_END, "bad reserved window");
static int external_image(fpr_image_t *im) {
  return (uw)im->lo >= FPR_IMAGE_WINDOW_START && (uw)im->hi > (uw)im->lo &&
         (uw)im->hi <= FPR_IMAGE_WINDOW_END &&
         FPR_IMAGE_WINDOW_START >= (uw)img_base + (img_units << img_shift);
}
#endif
static int in_image(const void *p) {
#ifdef FPR_IMAGE_WINDOW_START
  if ((uw)p >= FPR_IMAGE_WINDOW_START && (uw)p < FPR_IMAGE_WINDOW_END) return 1;
#endif
  if (!__atomic_load_n(&img_inside, __ATOMIC_ACQUIRE)) return 0;
  uint8_t *b = __atomic_load_n(&img_bits, __ATOMIC_ACQUIRE);
  if (!b || (const char *)p < img_base) return 0;
  uw u = (uw)((const char *)p - img_base) >> img_shift;
  return u < img_units && ((__atomic_load_n(&b[u >> 3], __ATOMIC_RELAXED) >> (u & 7)) & 1);
}
static void img_mark(fpr_image_t *im, int on) {
#ifdef FPR_IMAGE_WINDOW_START
  if (external_image(im)) return;
#endif
  /* counted before its bits appear and until after they are gone */
  if (on) __atomic_fetch_add(&img_inside, 1, __ATOMIC_RELEASE);
  uw u0 = (uw)(im->lo - img_base) >> img_shift;
  uw u1 = (uw)(im->hi - img_base + ((uw)1 << img_shift) - 1) >> img_shift;
  if (u1 > img_units) u1 = img_units;
  while (u0 < u1) {
    unsigned bit = (unsigned)(u0 & 7);
    uw span = u1 - u0 < 8 - bit ? u1 - u0 : 8 - bit;
    uint8_t mask = (uint8_t)(((1u << span) - 1) << bit);
    uint8_t *byte = &img_bits[u0 >> 3];
    /* img_lock serializes writers. Only boundary bytes need their old bits. */
    uint8_t value = on ? mask : 0;
    if (mask != UINT8_MAX) value |= __atomic_load_n(byte, __ATOMIC_RELAXED) & ~mask;
    __atomic_store_n(byte, value, __ATOMIC_RELEASE);
    u0 += span;
  }
  if (!on) __atomic_fetch_sub(&img_inside, 1, __ATOMIC_RELEASE);
}
void fpr_image_add(fpr_image_t *im) {
  fpr_lock(&img_lock);
  if (!img_bits) {
    char *base; uw size, unit;
    buddy_geometry(&base, &size, &unit);
    uw shift = 0;
    while (((uw)1 << shift) < unit) shift++;
    uw units = size >> shift;
    uint8_t *b = (uint8_t *)buddy_alloc(units / 8 + 1);
    if (!b) fpr_cpanic("images: no memory for the image map");
    for (uw i = 0; i < units / 8 + 1; i++) b[i] = 0;
    img_base = base; img_units = units; img_shift = shift;
    __atomic_store_n(&img_bits, b, __ATOMIC_RELEASE);
  }
  if (
#ifdef FPR_IMAGE_WINDOW_START
      !external_image(im) &&
#endif
      ((uw)im->lo < (uw)img_base || (uw)im->hi <= (uw)im->lo ||
       (uw)im->hi - (uw)img_base > (img_units << img_shift)))
    fpr_cpanic("images: an image block outside the buddy span");
#ifdef FPR_IMAGE_WINDOW_START
  /* Several disjoint images can share a reserved range. Never allow
   * two live owners for a static value. */
  if (external_image(im))
    for (fpr_image_t *it=img_list; it; it=it->next)
      if ((uw)im->lo < (uw)it->hi && (uw)it->lo < (uw)im->hi)
        fpr_cpanic("images: overlapping reserved images");
#endif
  im->next = img_list;
  img_list = im;
  img_pid_hit = 0;
  img_recent = im;
  img_mark(im, 1);
  __atomic_store_n(&img_count, __atomic_load_n(&img_count, __ATOMIC_RELAXED) + 1, __ATOMIC_RELEASE);
  fpr_unlock(&img_lock);
}
void fpr_image_remove(fpr_image_t *im) {
  fpr_lock(&img_lock);
  for (fpr_image_t **pp = &img_list; *pp; pp = &(*pp)->next) {
    if (*pp != im) continue;
    *pp = im->next;
    if (img_pid_hit == im) img_pid_hit = 0;
    if (img_recent == im) img_recent = 0;
    img_mark(im, 0);
    __atomic_store_n(&img_count, __atomic_load_n(&img_count, __ATOMIC_RELAXED) - 1, __ATOMIC_RELEASE);
    break;
  }
  fpr_unlock(&img_lock);
}
fpr_image_t *fpr_image_of_pid(uw pid) {
  fpr_lock(&img_lock);
  fpr_image_t *im = img_pid_hit;
  if (!im || im->pid != pid) {
    im = img_list;
    while (im && im->pid != pid) im = im->next;
    img_pid_hit = im;
  }
  fpr_unlock(&img_lock);
  return im;
}
/* the pid of the image p lies in, when that is not the process the copy in
 * progress is for (0: not an image, or the receiver's own) */
static fpr_image_t *image_at_locked(const void *p) {
  const char *addr = (const char *)p;
  if (img_recent && addr >= img_recent->lo && addr < img_recent->hi) return img_recent;
  for (fpr_image_t *im = img_list; im; im = im->next) {
    if (addr >= im->lo && addr < im->hi) {
      img_recent = im;
      return im;
    }
  }
  return 0;
}
static uw image_owner_pid(const void *p) {
  if (!in_image(p)) return 0;
  fpr_lock(&img_lock);
  fpr_image_t *im = image_at_locked(p);
  uw pid = im ? im->pid : 0;
  fpr_unlock(&img_lock);
  return pid;
}
static uw img_foreign(const void *p) {
  uw pid = image_owner_pid(p);
  if (!pid) return 0;
  fpr_hart_t *h = fpr_hart();
  return (!h || pid != h->copy_pid) ? pid : 0;
}
/* an image still owned by no process (pid 0: attached, not yet launched)
 * that holds p becomes process pid's: Sys.spawnApp adopts the image its
 * root function lives in, so the image ends with the pid (the loader's
 * fpr_pid_quiet hook frees it).  1 when an image was adopted. */
uw fpr_image_adopt(const void *p, uw pid) {
  if (!in_image(p)) return 0;
  uw took = 0;
  fpr_lock(&img_lock);
  fpr_image_t *im = image_at_locked(p);
  if (im && im->pid == 0) { im->pid = pid; img_pid_hit = 0; took = 1; }
  fpr_unlock(&img_lock);
  return took;
}
uw fpr_image_count(void) {
  return __atomic_load_n(&img_count, __ATOMIC_ACQUIRE);
}
void (*fpr_pid_quiet)(uw pid);

/* Debug-only independent allocation extent oracle. This records the actual
 * rounded allocator/copier request, before the object's header exists. It is
 * deliberately separate from layout_total's type-derived answer. Entries are
 * overwritten when a slab address is reused; exhaustion fails explicitly. */
#if defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK)
#define LAYOUT_EXTENTS (1u << 18)
static struct { V address; uw total; } layout_extents[LAYOUT_EXTENTS];
static fpr_lock_t layout_extent_lock;
static uw layout_extent(V address,uw record) {
  fpr_lock(&layout_extent_lock);
  uw at=(address>>3)&(LAYOUT_EXTENTS-1);
  for (uw n=0;n<LAYOUT_EXTENTS;n++,at=(at+1)&(LAYOUT_EXTENTS-1)) {
    if (layout_extents[at].address==address || !layout_extents[at].address) {
      uw total=layout_extents[at].total;
      if (record) { layout_extents[at].address=address; layout_extents[at].total=record; total=record; }
      fpr_unlock(&layout_extent_lock);
      if (!total) fpr_cpanic("layout check: allocation extent missing");
      return total;
    }
  }
  fpr_unlock(&layout_extent_lock);
  fpr_cpanic("layout check: extent oracle capacity exhausted");
  return 0;
}
#endif

#if !defined(FPR_LAYOUT_CHECK) && !defined(FPR_COMPACT_CELLS)
/* Targets without layout metadata (the builtin profile, 32-bit runtimes) have
 * no raw-field masks: every field may be a pointer, as before C6 stage 3b.
 * The walkers and veq below test these names on every target. */
static inline uw cell_raw(V v) { (void)v; return 0; }
#define RAW_FIELD(mask, i) ((i) < 8 * sizeof(uw) && (((mask) >> (i)) & 1))
#define RAW_LAZY uw raw_mask_ = 0; int raw_known_ = 0
#define RAW_AT(cell, i) (raw_known_ ? RAW_FIELD(raw_mask_, i) : (raw_known_ = 1, raw_mask_ = cell_raw(cell), RAW_FIELD(raw_mask_, i)))
#define CANDIDATE(x) ISPTR(x)
#endif
#if defined(FPR_LAYOUT_CHECK) || defined(FPR_COMPACT_CELLS)
/* Managed extents come from the object's class and constructor metadata.
 * A legacy check compares with the size preheader; a compact check compares
 * with independently recorded allocation requests. Fault injection must stop
 * the program rather than make an unexercised rule pass vacuously. */
#define LAYOUT_ROUND(n) ((((n) + 15) & ~(uw)15))
static uw layout_arity(uw tid, uw var) { return fpr_layout_fields(tid,var); }
/* C6 stage 3b: the raw-field mask of a constructor cell (bit i: field i is a
 * raw float word, never a pointer, so a walker copies or compares it and does
 * not follow it). Only user types (tid >= 0x20000000) have masks; an image
 * with none pays one load. Fields past the 64th are never raw. */
#if defined(FPR_POSIX) && !defined(FPR_QOSAPP) && UINTPTR_MAX > 0xffffffffu
static __thread uw raw_cache_key, raw_cache_mask;
#endif
static inline uw cell_raw(V v) {
  uw tid = TID(v);
  if (__builtin_expect(!__atomic_load_n(&fpr_layout_any_raw, __ATOMIC_RELAXED), 1) || tid < 0x20000000u) return 0;
  uw var = ((hdr_t *)v)->var, bit = FPR_LAYOUT_RAW_FILTER_BIT(tid, var);
  if (!((__atomic_load_n(&fpr_layout_raw_filter[bit / (8 * sizeof(uw))], __ATOMIC_ACQUIRE) >> (bit % (8 * sizeof(uw)))) & 1)) return 0;
#if defined(FPR_POSIX) && !defined(FPR_QOSAPP) && UINTPTR_MAX > 0xffffffffu
  /* the last answer on this thread: a walk meets runs of one constructor
   * (a list of points). Masks never change once any_raw is set. */
  uw key = tid < 0x80000000u && var < (1u << 24) ? ((tid + 1) << 24) | var : 0;
  if (key && key == raw_cache_key) return raw_cache_mask;
  uw m = fpr_layout_raw_mask(tid, var, 0, 0);
  if (key) { raw_cache_key = key; raw_cache_mask = m; }
  return m;
#else
  return fpr_layout_raw_mask(tid, var, 0, 0);
#endif
}
#define RAW_FIELD(mask, i) ((i) < 8 * sizeof(uw) && (((mask) >> (i)) & 1))
/* The mask is looked up lazily, at the cell's first field that could be a
 * pointer (not a tagged Int, not 0): a cell of Ints and nullary constructors
 * never asks. Declare RAW_LAZY once per cell, then test RAW_AT(cell, i). */
#define RAW_LAZY uw raw_mask_ = 0; int raw_known_ = 0
#define RAW_AT(cell, i) (raw_known_ ? RAW_FIELD(raw_mask_, i) : (raw_known_ = 1, raw_mask_ = cell_raw(cell), RAW_FIELD(raw_mask_, i)))
#define CANDIDATE(x) ISPTR(x)
/* Round the combined prefix and payload, exactly as fpr_alloc does. Actor
 * handles are not allocated cells; managed Device/Register values are fixed. */
static uw layout_total(V v) {
  uw raw;
  switch (TID(v)) {
    case T_STR: raw = sizeof(str_t) + ((str_t *)v)->len; break;
    case T_BIGINT: raw = sizeof(bigint_t) + ((bigint_t *)v)->len * sizeof(uint64_t); break;
    case T_BITS:
      raw = (((bits_t *)v)->var == 4 || ((bits_t *)v)->var == 5)
              ? sizeof(fpr_num64_t) : sizeof(bits_t);
      break;
    case T_PAP: raw = sizeof(pap_t) + ((pap_t *)v)->arity * sizeof(V); break;
    case T_VEC: raw = sizeof(vec_t); break;
    case T_PVEC: raw = sizeof(hdr_t) + sizeof(V) * ((hdr_t *)v)->var; break;
    case T_DEVICE: raw = sizeof(fpr_dev_t); break;
    case T_REGISTER: raw = sizeof(reg_t); break;
    case T_ACTOR: return 0;
    default: raw = sizeof(hdr_t) + sizeof(uw) * layout_arity(TID(v), ((hdr_t *)v)->var);
  }
  return LAYOUT_ROUND(raw + FPR_MANAGED_PREFIX);
}
#ifdef FPR_LAYOUT_REPORT
static void praw(const char *s); /* declared for real further down */
static void pdec(uw u);
/* one line per class, so a harness can tell "the rule held" from "no object of
 * that class was ever walked" -- the vacuity the first version of this check
 * could not see */
static uw layout_seen;
static void layout_report(V v) {
  uw bit;
  const char *name;
  switch (TID(v)) {
    case T_STR: bit = 1; name = "string"; break;
    case T_BITS: case T_BIGINT: bit = 2; name = "bits"; break;
    case T_PAP: bit = 4; name = "pap"; break;
    case T_VEC: bit = 8; name = "vector"; break;
    case T_ACTOR: case T_DEVICE: case T_REGISTER: return;
    default: bit = 16; name = "constructor"; break;
  }
  if (bit == 16 && !(layout_seen & 32)) {
    /* C6 stage 3a: the first constructor met with raw fields, so a harness
     * can tell the masks reached the runtime */
    uw raw = fpr_layout_raw_mask(TID(v), ((hdr_t *)v)->var, 0, 0);
    if (raw) {
      layout_seen |= 32;
      praw("[layout] raw fields ");
      pdec(raw);
      praw("\n");
    }
  }
  if (layout_seen & bit) return;
  layout_seen |= bit;
  praw("[layout] verified ");
  praw(name);
  praw("\n");
}
#endif
static uw preheader_total(V v) {
#if defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK)
  uw total = layout_extent(v,0);
#elif defined(FPR_COMPACT_CELLS)
  uw total = layout_total(v);
#else
  uw total = *(uw *)((char *)v - 16);
#endif
#ifdef FPR_LAYOUT_CHECK
  uw want = layout_total(v);
#ifdef FPR_LAYOUT_FAULT
  want = want ? want + 16 : 16;
#endif
  if (want != 0 && want != total)
    fpr_cpanic("layout check: derived size disagrees with the allocation");
#endif
#ifdef FPR_LAYOUT_REPORT
  layout_report(v);
#endif
  return total;
}
#define PREHEADER(v) preheader_total(v)
#else
#define PREHEADER(v) (*(uw *)((char *)(v) - 16))
#endif
#define RAW_TOTAL(v) (*(uw *)((char *)(v) - FPR_RAW_PREFIX))
static void allocation_header(char *p,uw total,fpr_slab_t *sl,uw prefix) {
  if (prefix==FPR_RAW_PREFIX) *(uw *)p=total;
  *(fpr_slab_t **)(p+prefix-8)=sl;
#if defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK)
  if (prefix==FPR_MANAGED_PREFIX) layout_extent((V)(p+prefix),total);
#endif
}
#ifndef FPR_BUILTIN
int fpr_in_heap(V v) { /* the buddy span: heap + process regions */
  if (!ISPTR(v)) return 0;
  /* a loaded process's IMAGE lives inside the span (the fixed slot)
   * but its cells are statics without alloc preheaders -- exclude the
   * window before either span test below can claim them */
  if ((char *)v >= fpr_static_lo && (char *)v < fpr_static_hi)
    return 0;
  if (in_image((const void *)v)) /* a loaded image's statics */
    return 0;
  if (fpr_plane_memory) /* shared plane: the KERNEL's span is the heap */
    return (char *)v >= fpr_plane_memory->heap_lo && (char *)v < fpr_plane_memory->heap_hi;
  return (char *)v >= fpr_heap_lo && (char *)v < fpr_heap_hi;
}

#endif

/* ---- the slab allocator (see the fpr.h essay) ----------------------- */
#ifndef FPR_SLAB_SZ
#define FPR_SLAB_SZ ((uw)256 * 1024)
#endif
#define SLAB_SZ FPR_SLAB_SZ
/* one minimum buddy block, less the buddy's own header word */
#ifndef FPR_SLAB_MIN
#define FPR_SLAB_MIN ((uw)64 * 1024 - 2 * sizeof(uw))
#endif

/* the arena override belongs to the ACTOR inside the arena (hart-loop
 * context, with no actor, keeps the hart's): an actor parked in its arena
 * must not shadow the pools of the actors the hart runs meanwhile */
static struct fpr_pool **override_slot(fpr_hart_t *h) {
  return h->current ? fpr_acb_override_slot(h->current) : &h->pool_override;
}
static fpr_pool_t *cur_pool(fpr_hart_t *h) {
  struct fpr_pool *ov = *override_slot(h);
  if (ov) return (fpr_pool_t *)ov;
  return h->current ? fpr_acb_pool(h->current) : &h->pool;
}

/* free_block can publish from another hart while alloc_window checks for
 * recycled space. A relaxed atomic read is enough to choose a path. Missing
 * a concurrent push only delays reuse. Only bucket_take's acquire exchange
 * gives the owner a list whose links it can safely follow. */
static inline int bucket_nonempty(void **buckets, uw idx) {
  return __atomic_load_n(&buckets[idx], __ATOMIC_RELAXED) != 0;
}

/* pop from this pool's bucket: the bucket head is CAS-pushed by any
 * hart (cross-actor drop-to-zero), so the owner drains by atomic
 * exchange -- ABA-free, and everything taken is exclusively ours. */
static void *bucket_take(fpr_pool_t *pool, uw idx) {
  if (!pool->buckets || !bucket_nonempty(pool->buckets, idx)) return 0;
  void *head = __atomic_exchange_n(&pool->buckets[idx], (void *)0, __ATOMIC_ACQUIRE);
  if (!head) return 0;
  void *rest = *(void **)head;
  /* re-push the remainder (we own it; pushers only touch the head) */
  while (rest) {
    void *nx = *(void **)rest;
    void *old;
    do {
      old = __atomic_load_n(&pool->buckets[idx], __ATOMIC_RELAXED);
      *(void **)rest = old;
    } while (!__atomic_compare_exchange_n(&pool->buckets[idx], &old, rest, 0,
                                          __ATOMIC_RELEASE, __ATOMIC_RELAXED));
    rest = nx;
  }
  return head;
}

/* ---- process-mode slab recycling -----------------------------------
 * The host never takes grants back (wholesale-at-exit is the loader
 * contract), but the PROCESS can certainly reuse them: a dead actor's
 * escape-free slabs go on this list and the next slab request shops
 * here before asking the loader to grow.  Without it, any
 * actor-per-unit-of-work design leaks its whole footprint per unit --
 * found the hard way when pshell's frame-per-actor renderer exhausted
 * a 256 MiB arena in fourteen seconds of idle shell on a Pi 4.
 * Own lock, taken while arc_lock may be held (never the reverse). */
static fpr_freelist_t grant_fl; /* released grants, variable-size */
static fpr_lock_t arc_lock; /* declared early: the deep-copy transfer,
                             * arena teardown, and ARC paths all take it */

/* the one freelist discipline (fpr.h) -- every recycler below and in
 * actors.c is an instance of these two functions plus local policy */
void *fpr_fl_take(fpr_freelist_t *fl, uw want) {
  fpr_lock(&fl->mu);
  fpr_flnode_t **pp = &fl->head, *n = fl->head;
  while (n) {
    if (n->cap >= want) { *pp = n->next; break; }
    pp = &n->next;
    n = n->next;
  }
  fpr_unlock(&fl->mu);
  return n;
}
void fpr_fl_put(fpr_freelist_t *fl, void *p, uw cap) {
  fpr_flnode_t *n = (fpr_flnode_t *)p;
  n->cap = cap;
  fpr_lock(&fl->mu);
  n->next = fl->head;
  fl->head = n;
  fpr_unlock(&fl->mu);
}
static fpr_slab_t *slab_of(V v); /* fwd (defined with the ARC table) */
 /* declared early: the arena teardown and
                             * the deep-copy paths run under it */
/* arena telemetry, always on: how many times and how much the process
 * arena has grown.  Cheap (two adds under the existing paths), and the
 * difference between a healthy acb-floor drift and a leak is exactly
 * these numbers over time -- the Pi should not need gdb to say which. */
uw fpr_grow_count, fpr_grow_bytes;
/* THE one gateway to arena growth: every site calls this so the
 * ledger the UI shows is the whole truth.  (Its first version counted
 * only the slab site -- the on-screen number read 4x low.) */
/* ---- grow attribution -----------------------------------
 * The ONE counted gateway now records WHO grew: a lock-free ring of
 * the last GROWLOG_N (site, want, got, actor) events, written with an
 * atomic sequence bump and NOTHING else -- no lock, no print, no
 * allocation (the instrumentation-poison law: this runs at allocation
 * sites, sometimes under allocator locks).  Readers pull copies via
 * Sys.growLog; a torn slot (seq moved during the copy) is skipped.
 * Sites are the gateway's callers, named in growsite_name below. */
#define GROWLOG_N 32
typedef struct {
  uw seq; /* published LAST (release); 0 = never written */
  uw site, want, got, actor;
} growev_t;
static growev_t growlog[GROWLOG_N];
/* Each successful growth reserves its ring position in fpr_grow_count. */
const char *fpr_growsite_name(uw site) {
  static const char *names[] = {"?", "slab", "slab-spare", "buckets",
                                "big-block", "stack", "msg"};
  return site < sizeof names / sizeof *names ? names[site] : "?";
}
extern uw fpr_current_id(void);

fpr_grant_t fpr_grow_counted(uw want, uw site) {
  fpr_grant_t g = {0, 0};
  if (fpr_mem_own) { /* the memory actor's buddy (fpr.h) */
    g.ptr = fpr_mem_take(want);
    /* an actor's own blocks are its process's to pay for (a confined one has
     * a budget: actors.c); the ARC table (5) and the shared spare (2) are
     * the machine's, whoever happened to grow them */
    if (g.ptr) {
      g.size = buddy_block_usable_size(g.ptr);
      if (site != 5 && site != 2) {
        g.ptr = fpr_charge_sized(g.ptr, g.size);
        if (!g.ptr) g.size = 0;
      }
    }
  } else if (fpr_grow_memory)
    g = fpr_grow_memory(want); /* a loaded process: the loader's grant */
  if (g.ptr) {
    uw s = __atomic_fetch_add(&fpr_grow_count, 1, __ATOMIC_RELAXED);
    __atomic_add_fetch(&fpr_grow_bytes, g.size, __ATOMIC_RELAXED);
    growev_t *e = &growlog[s % GROWLOG_N];
    __atomic_store_n(&e->seq, 0, __ATOMIC_RELAXED); /* invalidate for readers */
    e->site = site;
    e->want = want;
    e->got = g.size;
    e->actor = fpr_current_id();
    __atomic_store_n(&e->seq, s + 1, __ATOMIC_RELEASE);
  }
  return g;
}

static void praw(const char *s);
static void pdec(uw u);
extern uw fpr_current_id(void);
#ifdef FPR_GROWTRACE
static uw grant_pool_len(void);
/* one line per arena grow, whichever site asked -- the slab-only trace
 * hid three other growers and cost a day of wrong conclusions */
void fpr_growlog(const char *site, uw want) {
  praw("[grow] ");
  praw(site);
  praw(" actor ");
  pdec(fpr_current_id());
  praw(" want ");
  pdec(want);
  praw("\n");
}
#endif
static fpr_slab_t *grant_take(uw total) {
  /* the flnode rides next+owner; sl->end survives, which is the one
   * field reuse needs (grant_put derived cap from it) */
  return (fpr_slab_t *)fpr_fl_take(&grant_fl, total);
}

static void grant_put(fpr_slab_t *sl); /* fwd: defined just below */
/* a slab goes home: to the memory actor on an image that owns the
 * buddy, to the grant recycler in a loaded process (the loader never
 * takes grants back), else straight to buddy.  Safe from any context
 * and under any lock: the memory actor's path never waits. */
static void slab_home(fpr_slab_t *sl) {
  if (fpr_mem_own) fpr_mem_give(sl);
  else if (fpr_is_process) grant_put(sl);
  else buddy_free(sl);
}
/* the actual release of an ownerless (message) slab.  Split out so
 * actors.c's deferred-drop list can call it at drain time. */
void fpr_slab_release(fpr_slab_t *sl) {
  if (fpr_plane_memory) { fpr_plane_memory->slab_release(sl); return; }
  slab_home(sl);
}

/* a fresh pool slab from THIS image's lower allocator -- the shared
 * plane's growth path for routed process pools (fpr.h fpr_plane_memory_t);
 * the caller is the process's actor, so the request parks it like
 * any other */
fpr_slab_t *fpr_slab_new(uw want) {
  fpr_slab_t *sl = (fpr_slab_t *)(fpr_mem_own ? fpr_mem_take(want) : buddy_alloc(want));
  if (!sl) return 0;
  sl->end = (char *)sl + buddy_block_usable_size(sl);
  return sl;
}

#ifdef FPR_GROWTRACE
static uw grant_pool_len(void) {
  uw n = 0;
  for (fpr_flnode_t *p = grant_fl.head; p; p = p->next) n++;
  return n;
}
#endif

static void grant_put(fpr_slab_t *sl) {
  fpr_fl_put(&grant_fl, sl, (uw)(sl->end - fpr_slab_start(sl)));
}

/* bucket-array recycler (see fpr.h): fixed-size, type-stable */
typedef struct bktblk { void *b[FPR_NBUCKETS]; } bktblk_t;
static fpr_freelist_t bkt_fl;

void **fpr_bkt_take(void) {
  bktblk_t *k = (bktblk_t *)fpr_fl_take(&bkt_fl, sizeof(bktblk_t));
  if (!k) {
#ifdef FPR_GROWTRACE
    fpr_growlog("bkt", sizeof(bktblk_t));
#endif
    /* a 4 KiB array from a 64 KiB-floor allocator: carve the whole
     * block and seed the recycler with the rest (a block per array
     * left 6 MiB behind a hundred dead workers) */
    fpr_grant_t g = fpr_grow_counted(sizeof(bktblk_t), 3); /* buckets */
    if (g.ptr && g.size >= sizeof(bktblk_t)) {
      k = (bktblk_t *)g.ptr;
      for (char *q = (char *)g.ptr + sizeof(bktblk_t); q + sizeof(bktblk_t) <= (char *)g.ptr + g.size;
           q += sizeof(bktblk_t))
        fpr_fl_put(&bkt_fl, q, sizeof(bktblk_t));
    }
  }
  if (!k) return 0;
  __builtin_memset(k->b, 0, sizeof k->b);
  return k->b;
}

void fpr_bkt_put(void **b) {
  fpr_fl_put(&bkt_fl, b, sizeof(bktblk_t));
}

#ifndef FPR_BUILTIN
static fpr_pool_t *base_pool(fpr_hart_t *h) { return h->current ? fpr_acb_pool(h->current) : &h->pool; }
static int region_trip(fpr_hart_t *h, fpr_pool_t *pool); /* below, with the regions */
/* The rounding pad (under 16 bytes) is cleared inline: bytes up to the next
 * word, then whole words, so a String's odd length no longer costs a memset
 * call.  The payload itself is never touched (check_alloc_fast). */
/* Zero from the payload's last byte to the cell's end.  The word that holds
 * byte raw_bytes is zeroed whole: its bytes below raw_bytes are fresh payload
 * that the caller has not written yet (and will), so one word store does what
 * a byte loop up to the word boundary did. */
static inline void alloc_zero_pad(char *payload, uw raw_bytes, uw total, uw prefix) {
  uw end = total - prefix;
  for (uw o = raw_bytes & ~(uw)(sizeof(uw) - 1); o < end; o += sizeof(uw)) *(uw *)(payload + o) = 0;
}
/* The inline bump window (fpr.h, bump_slab).  Opened at the end of every
 * fpr_alloc over the pool that is then current; generated code (and
 * fpr_alloc's own leaf fast path) then bumps that pool's slab directly
 * until the slab is full or the size class has a recycled block, when it
 * refills through alloc_slow and reopens here.  Never opened:
 *   - in a cost-probe or compact-layout-check build, so every allocation
 *     stays on the counted/checked path;
 *   - over a bucketless pool in a plane-routed process (whose static
 *     bump_nobuckets array would not belong to the kernel).  Actor base
 *     pools and Sys.arena/Sys.loop pools all carry kernel-owned buckets,
 *     and the kernel closes bump_slab on every actor switch and arena
 *     transition on the shared fpr_hart_t. */
static void *bump_nobuckets[FPR_NBUCKETS]; /* a region arena's: always empty */
static inline void bump_set(fpr_hart_t *h, fpr_pool_t *pool) {
  if (!pool->cur) return;
  if (fpr_plane_memory && !pool->buckets) return;
  h->bump_bkt = pool->buckets ? pool->buckets : bump_nobuckets;
  h->bump_slab = pool->cur;
}
/* bump_open over a pool the caller already knows is h's current one */
static inline void bump_open_pool(fpr_hart_t *h, fpr_pool_t *pool) {
#if defined(FPR_COST_PROBE) || (defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK))
  (void)h; (void)pool;
#else
  bump_set(h, pool);
#endif
}
static inline void bump_open(fpr_hart_t *h) {
#if defined(FPR_COST_PROBE) || (defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK))
  (void)h;
#else
  bump_set(h, cur_pool(h));
#endif
}
#ifdef FPR_BUMP_CHECK
/* the bump-check build (FPR_BUMP_CHECK=1 fpr build): at every fuel tick and
 * every fpr_alloc, an open window must be the current pool's bump slab, its
 * buckets the pool's, its cursor inside the slab.  A close missing from
 * some change of pool or slab shows up here at the next tick instead of as a
 * cell bumped into a pool that is no longer current.  The counts printed at
 * exit say whether open windows were ever seen (not vacuous). */
static uw bump_checks, bump_checks_open, bump_refills;
void fpr_bump_check(fpr_hart_t *h) {
  if (!h) return;
  __atomic_fetch_add(&bump_checks, 1, __ATOMIC_RELAXED);
  fpr_slab_t *sl = h->bump_slab;
  if (!sl) return;
  __atomic_fetch_add(&bump_checks_open, 1, __ATOMIC_RELAXED);
  fpr_pool_t *pool = cur_pool(h);
  if (fpr_plane_memory && !pool->buckets) fpr_cpanic("bump check: a bucketless window in a plane-routed process");
  if (sl != pool->cur) fpr_cpanic("bump check: the window is not the current pool's bump slab");
  if (sl->owner != pool) fpr_cpanic("bump check: the window's slab belongs to another pool");
  if (h->bump_bkt != (pool->buckets ? pool->buckets : bump_nobuckets))
    fpr_cpanic("bump check: the window's buckets are not the current pool's");
  if (sl->hp < fpr_slab_start(sl) || sl->hp > sl->end) fpr_cpanic("bump check: the cursor is outside its slab");
}
__attribute__((destructor)) static void bump_check_report(void) {
  praw("[bump-check] checks ");
  pdec(__atomic_load_n(&bump_checks, __ATOMIC_RELAXED));
  praw(" open ");
  pdec(__atomic_load_n(&bump_checks_open, __ATOMIC_RELAXED));
  praw(" calls ");
  pdec(__atomic_load_n(&bump_refills, __ATOMIC_RELAXED));
  praw("\n");
}
#endif
#ifdef FPR_COST_PROBE
/* Allocation sites (FPR_ALLOC_SITES=<file> on a probe build, host.c): each
 * allocation's return-address chain, a few frames deep along the frame
 * pointers, counted in a fixed table; host.c writes it at exit and
 * tools/alloc_sites.py resolves the addresses.  A chain that leaves the
 * stack's shape stops early; a full table counts the rest as dropped. */
#define SITE_N 16384
#define SITE_DEPTH 6
uw fpr_site_keys[SITE_N][SITE_DEPTH], fpr_site_counts[SITE_N], fpr_site_bytes[SITE_N], fpr_site_dropped;
static int sites_on = -1;
/* the host's switch (machine/unix/host.c); weak: other hosts have none */
__attribute__((weak)) int fpr_alloc_sites_enabled(void);
static __attribute__((noinline)) void site_note(uw bytes) {
  if (sites_on < 0) sites_on = fpr_alloc_sites_enabled ? fpr_alloc_sites_enabled() : 0;
  if (!sites_on) return;
  uw key[SITE_DEPTH] = {0};
  uw *fp = (uw *)__builtin_frame_address(0);
  extern int main(int, char **);
  uw text = (uw)&main;
  for (int d = 0; d < SITE_DEPTH && fp; d++) {
    uw ret = fp[1];
    /* a return address outside the program's text: the chain left the
     * frame records (generated code keeps no frame pointer of its own) */
    if ((ret > text ? ret - text : text - ret) > ((uw)1 << 28)) break;
    key[d] = ret;
    uw *next = (uw *)fp[0];
    if ((uw)next <= (uw)fp || (uw)next - (uw)fp > ((uw)1 << 20) || ((uw)next & 7)) break;
    fp = next;
  }
  uw hsh = 1469598103934665603ull;
  for (int d = 0; d < SITE_DEPTH; d++) hsh = (hsh ^ key[d]) * 1099511628211ull;
  for (uw i = 0, j = hsh % SITE_N; i < SITE_N; i++, j = (j + 1) % SITE_N) {
    if (fpr_site_counts[j] == 0) {
      for (int d = 0; d < SITE_DEPTH; d++) fpr_site_keys[j][d] = key[d];
    } else if (__builtin_memcmp(fpr_site_keys[j], key, sizeof key)) continue;
    fpr_site_counts[j]++;
    fpr_site_bytes[j] += bytes;
    return;
  }
  fpr_site_dropped++;
}
#define SITE_NOTE(b) site_note(b)
#else
#define SITE_NOTE(b) ((void)0)
#endif
static V alloc_in_size(fpr_hart_t *h, fpr_pool_t *pool, V raw_bytes, int bulk,uw prefix) {
  if (raw_bytes>(uw)-1-prefix-15-sizeof(fpr_slab_t)-FPR_SLAB_PAD) fpr_cpanic("allocation size overflow");
  uw total = (raw_bytes+prefix+15)&~(uw)15;
  FPR_COST_ADD(h, cost_alloc_requests, 1);
  FPR_COST_ADD(h, cost_alloc_bytes, total);
  SITE_NOTE(total);
  if (total <= (uw)16 * FPR_NBUCKETS) {
    uw idx = total / 16 - 1;
    void *p = bucket_take(pool, idx);
    if (p) {
      fpr_slab_t *owner=*(fpr_slab_t **)((char *)p+8);
      allocation_header(p,total,owner,prefix);
      /* The deep copier may read pad words as constructor fields. */
      alloc_zero_pad((char *)p + prefix, raw_bytes, total,prefix);
      return (V)((char *)p + prefix);
    }
  }
  if (total > (uw)16 * FPR_NBUCKETS && pool->bigfree) {
    /* exact-fit reuse of a freed big block: owner-only, so swap the
     * whole LIFO out, take one match, CAS the rest back (frees may
     * race in meanwhile -- prepending is safe) */
    void *lst = __atomic_exchange_n(&pool->bigfree, 0, __ATOMIC_ACQUIRE);
    void *take = 0, *keep = 0;
    while (lst) {
      void *nx = *(void **)((char *)lst + 16);
      if (!take && *(uw *)lst == total) take = lst;
      else { *(void **)((char *)lst + 16) = keep; keep = lst; }
      lst = nx;
    }
    while (keep) {
      void *nx = *(void **)((char *)keep + 16), *old;
      do {
        old = __atomic_load_n(&pool->bigfree, __ATOMIC_RELAXED);
        *(void **)((char *)keep + 16) = old;
      } while (!__atomic_compare_exchange_n(&pool->bigfree, &old, keep, 0,
                                            __ATOMIC_RELEASE, __ATOMIC_RELAXED));
      keep = nx;
    }
    if (take) {
      char *p = (char *)take;         /* header ([0] total, [1] slab) intact */
      fpr_slab_t *owner=*(fpr_slab_t **)(p+8);
      allocation_header(p,total,owner,prefix);
      *(uw *)(p+prefix)=0;
      alloc_zero_pad(p+prefix,raw_bytes,total,prefix);
      return (V)(p+prefix);
    }
  }
  fpr_slab_t *sl = pool->cur;
  if (!sl || total > (uw)(sl->end - sl->hp)) {
    /* the slab refill: a pending call region whose call has used a slab of
     * this pool opens here, and the allocation goes to its arena instead */
    if (!bulk && region_trip(h, pool)) return alloc_in_size(h, cur_pool(h), raw_bytes, 0,prefix);
    if (pool->fixed_heap) fpr_actor_fail("fixed heap: local grant exhausted");
    uw want = total + sizeof(fpr_slab_t) + FPR_SLAB_PAD;
    /* A pool's slabs START SMALL AND DOUBLE, to SLAB_SZ: the first is one
     * buddy block (64 KiB), each next twice the last.  Every actor that
     * allocated anything used to take a whole SLAB_SZ (256 KiB) at once, so a
     * thousand small session actors cost half a gigabyte before doing any
     * work (docs/2026-09-19-BOUNDS.md); an actor that really does grow pays a few extra
     * blocks on the way up.  A loaded process without a buddy keeps the one
     * size: its grant recycler matches by size. */
    uw floor = SLAB_SZ;
    if (fpr_mem_own || fpr_plane_memory) {
      floor = sl ? 2 * (uw)(sl->end - (char *)sl) : FPR_SLAB_MIN;
      if (floor > SLAB_SZ) floor = SLAB_SZ;
    }
    if (want < floor) want = floor;
    if (fpr_plane_memory) {
      /* shared plane: pools grow from the KERNEL's buddy, so every
       * value this process builds lives in the one heap span and the
       * kernel reaps its acbs like any other */
      sl = fpr_plane_memory->slab_new(want);
      if (!sl) fpr_exhausted("heap exhausted (shared buddy has no free block)");
    } else {
      sl = 0;
      if (!fpr_mem_own && fpr_is_process && fpr_grow_memory) {
        /* a loaded process without a buddy grows through its loader's
         * grant: recycled grant first; only a miss grows the arena */
        sl = grant_take(total);
        /* SELF-TOPPING on a miss, same reasoning as the stack pool: a
         * miss here is the spawn-vs-reap epilogue race finding the
         * grant recycler empty (a dying worker's slab returns
         * microseconds after the next worker's first alloc shops for
         * it).  Take a spare so recycler depth converges to real
         * concurrency and each level is a one-time cost, not a
         * permanent 256KB/N-frames drip. */
        if (!sl && want == SLAB_SZ) {
          fpr_grant_t sp = fpr_grow_counted(SLAB_SZ, 2); /* slab-spare */
          if (sp.ptr) {
            fpr_slab_t *ss = (fpr_slab_t *)sp.ptr;
            ss->end = (char *)sp.ptr + sp.size;
            grant_put(ss);
          }
        }
      }
      if (!sl) {
        /* the memory actor's buddy (or the loader's grant): one block */
        fpr_grant_t g = fpr_grow_counted(want, 1); /* slab */
#ifdef FPR_GROWTRACE
        { /* which actor, and is the recycler empty? */
          praw("[grow] slab actor ");
          pdec(fpr_current_id());
          praw(" want ");
          pdec(want);
          praw(" recycled ");
          pdec(grant_pool_len());
          praw("\n");
        }
#endif
        if (!g.ptr || g.size < total + sizeof(fpr_slab_t) + FPR_SLAB_PAD) {
          /* the post-mortem journal should carry the numbers: how much
           * had been taken and what was being asked when it died (a
           * process's budget says its own: fpr_exhausted) */
          if (!fpr_budget_refused()) {
            praw("[mem] exhausted: want ");
            pdec(want);
            praw(" after ");
            pdec(__atomic_load_n(&fpr_grow_count, __ATOMIC_RELAXED));
            praw(" blocks / ");
            pdec(fpr_grow_bytes >> 20);
            praw(" MiB taken\n");
          }
          fpr_exhausted("heap exhausted (no block for a slab)");
        }
        sl = (fpr_slab_t *)g.ptr;
        sl->end = (char *)g.ptr + g.size;
      }
    }
    sl->owner = pool;
    sl->escaped = 0;
    sl->holds = 0;
    sl->promoted = 0;
    sl->pushed = 0;
    sl->hp = fpr_slab_start(sl);
    sl->next = pool->cur;
    fpr_bump_close(fpr_hart()); /* this pool's bump slab changes (it may be the window's) */
    pool->cur = sl;
  }
  char *p = sl->hp;
  sl->hp += total;
  pool->allocated += total;
  if (!bulk) h->region_bytes += total;
  allocation_header(p,total,sl,prefix);
  alloc_zero_pad(p+prefix,raw_bytes,total,prefix);
  return (V)(p+prefix);
}
static V alloc_in(fpr_hart_t *h,fpr_pool_t *pool,V bytes,int bulk) {
  return alloc_in_size(h,pool,bytes,bulk,FPR_MANAGED_PREFIX);
}
static V alloc_raw_in(fpr_hart_t *h,fpr_pool_t *pool,V bytes,int bulk) {
  return alloc_in_size(h,pool,bytes,bulk,FPR_RAW_PREFIX);
}
/* A managed object from the inline bump window (fpr.h, bump_slab), as
 * generated code and fpr_alloc take a constructor cell: the window is always
 * the current pool's bump slab, so this is fpr_alloc's fast path without the
 * pool lookup or stack frame. 0 when the window is closed (a cost-probe
 * build, before the first fpr_alloc), the cell does not fit, or its size
 * class has a recycled block: the caller then falls through to alloc_slow. */
static inline __attribute__((always_inline)) V alloc_window(fpr_hart_t *h, uw raw_bytes) {
  fpr_slab_t *sl = h->bump_slab;
  if (!sl || raw_bytes > (uw)16 * FPR_NBUCKETS - FPR_MANAGED_PREFIX) return 0;
  uw total = (raw_bytes + FPR_MANAGED_PREFIX + 15) & ~(uw)15;
  if (total > (uw)(sl->end - sl->hp) || bucket_nonempty(h->bump_bkt, total / 16 - 1)) return 0;
  char *p = sl->hp;
  sl->hp += total;
  sl->owner->allocated += total;
  h->region_bytes += total;
  allocation_header(p, total, sl, FPR_MANAGED_PREFIX);
  alloc_zero_pad(p + FPR_MANAGED_PREFIX, raw_bytes, total, FPR_MANAGED_PREFIX);
  return (V)(p + FPR_MANAGED_PREFIX);
}
static __attribute__((noinline)) V alloc_slow(V raw_bytes) {
  fpr_hart_t *h = fpr_hart();
#ifdef FPR_BUMP_CHECK
  fpr_bump_check(h);
  __atomic_fetch_add(&bump_refills, 1, __ATOMIC_RELAXED);
#endif
  fpr_pool_t *pool = cur_pool(h);
  /* Compiler regions have no small-block buckets. Only admit small sizes
   * before rounding, so this shortcut cannot overflow the size arithmetic.
   * Big blocks, bucketed pools and refills retain alloc_in's reuse/trip path. */
  if (!pool->buckets && raw_bytes <= (uw)16 * FPR_NBUCKETS - FPR_MANAGED_PREFIX) {
    uw total = (raw_bytes + FPR_MANAGED_PREFIX + 15) & ~(uw)15;
    fpr_slab_t *sl = pool->cur;
    if (sl && total <= (uw)(sl->end - sl->hp)) {
      char *p = sl->hp;
      sl->hp += total;
      pool->allocated += total;
      h->region_bytes += total;
      FPR_COST_ADD(h, cost_alloc_requests, 1);
      FPR_COST_ADD(h, cost_alloc_bytes, total);
      SITE_NOTE(total);
      allocation_header(p,total,sl,FPR_MANAGED_PREFIX);
      alloc_zero_pad(p+FPR_MANAGED_PREFIX,raw_bytes,total,FPR_MANAGED_PREFIX);
      bump_open_pool(h, pool); /* nothing above parks: h's current pool is still pool */
      return (V)(p + FPR_MANAGED_PREFIX);
    }
  }
  V r = alloc_in(h, pool, raw_bytes, 0);
  bump_open(fpr_hart()); /* the allocation can park: the actor can migrate */
  return r;
}
V fpr_alloc(V raw_bytes) {
#if !defined(FPR_BUMP_CHECK) && !defined(FPR_COST_PROBE) && !(defined(FPR_COMPACT_CELLS) && defined(FPR_LAYOUT_CHECK))
  V cell = alloc_window(fpr_hart(), raw_bytes);
  if (__builtin_expect(cell != 0, 1)) return cell;
#endif
  return alloc_slow(raw_bytes);
}
/* a Vector's storage: the base pool, never a turn's arena (fpr.h) */
V fpr_alloc_bulk(V raw_bytes) { fpr_hart_t *h = fpr_hart(); return alloc_raw_in(h, base_pool(h), raw_bytes, 1); }
V fpr_alloc_raw(V raw_bytes) {
  fpr_hart_t *h=fpr_hart();
  V v=alloc_raw_in(h,cur_pool(h),raw_bytes,0);
  bump_open(fpr_hart());
  return v;
}
V fpr_alloc_object_bulk(V raw_bytes) { fpr_hart_t *h=fpr_hart(); return alloc_in(h,base_pool(h),raw_bytes,1); }

/* called ONLY from the ARC drop path, under arc_lock -- which is what
 * makes reading slab->owner race-free against death teardown (also
 * under arc_lock).  An orphaned slab's blocks are not recycled: the
 * whole slab goes back to buddy when its last promoted object drops. */
/* the third op of the allocator contract (docs/2026-08-25-MEMORY.md): grow a
 * block to hold `want` payload bytes.  Copy-based through the pool
 * tiers today: the preheader's total names the old payload capacity,
 * and the freed predecessor recycles exactly (buckets below the
 * ceiling, the bigfree LIFO above it), so a doubling ladder reuses
 * its own history.  In-place growth arrives when bulk storage moves
 * behind Memory.qa's buddy (docs/2026-08-29-MEMORY-V2-PLAN.md), where
 * buddy_realloc already provides it. */
V fpr_realloc(V v, V want) {
  if (!v) return fpr_alloc_raw(want);
  uw old = RAW_TOTAL(v) - FPR_RAW_PREFIX; /* payload capacity */
  if (old >= (uw)want) return v;
  V n = fpr_alloc_raw(want);
  __builtin_memcpy((void *)n, (void *)v, old);
  fpr_free_raw(v);
  return n;
}
V fpr_realloc_bulk(V v, V want) {
  if (!v) return fpr_alloc_bulk(want);
  uw old = RAW_TOTAL(v) - FPR_RAW_PREFIX;
  if (old >= (uw)want) return v;
  V n = fpr_alloc_bulk(want);
  __builtin_memcpy((void *)n, (void *)v, old);
  fpr_free_raw(v);
  return n;
}
V fpr_realloc_raw(V v,V want) { return fpr_realloc(v,want); }

static void free_block(V v,uw prefix,uw total) {
  char *p = (char *)v-prefix;
  fpr_slab_t *sl = *(fpr_slab_t **)((char *)v-8);
  if (total == 0) return; /* corrupt or double-freed: stays in slab */
  if (!sl || !sl->owner) return;
  /* All recycled blocks expose the same link/owner/size slots, even if
   * the next allocation uses the other prefix. */
  *(fpr_slab_t **)(p+8)=sl;
  *(uw *)p=total;
  if (total > (uw)16 * FPR_NBUCKETS) {
    /* above the bucket ceiling: exact-fit bigfree LIFO.  The header
     * stays intact (reuse needs total + slab), the link rides the
     * first payload word -- so no poison tripwire here. */
    fpr_pool_t *bpool = sl->owner;
    void *old;
    do {
      old = __atomic_load_n(&bpool->bigfree, __ATOMIC_RELAXED);
      *(void **)(p + 16) = old;
    } while (!__atomic_compare_exchange_n(&bpool->bigfree, &old, p, 0,
                                          __ATOMIC_RELEASE, __ATOMIC_RELAXED));
    return;
  }
  fpr_pool_t *pool = sl->owner;
  uw idx = total / 16 - 1;
  *(uw *)p = 0; /* initialize the free-list link */
  void *old;
  if (!pool->buckets) return;
  sl->pushed = 1; /* an arena's turn reset zeroes the buckets only then */
  do {
    old = __atomic_load_n(&pool->buckets[idx], __ATOMIC_RELAXED);
    *(void **)p = old;
  } while (!__atomic_compare_exchange_n(&pool->buckets[idx], &old, p, 0,
                                        __ATOMIC_RELEASE, __ATOMIC_RELAXED));
}

void fpr_free(V v) { free_block(v,FPR_MANAGED_PREFIX,PREHEADER(v)); }
void fpr_free_raw(V v) { free_block(v,FPR_RAW_PREFIX,RAW_TOTAL(v)); }

#else
/* builtin targets allocate through machine/builtin/heap.c and have no inline
 * bump window: the window is always closed, so callers take fpr_alloc */
static inline __attribute__((always_inline)) V alloc_window(fpr_hart_t *h, uw raw_bytes) { (void)h; (void)raw_bytes; return 0; }
#endif



/* ---- Runtime subsystems (split from runtime.c; single-TU layout) ---- */
#include "xfer.inc"
#include "regions.inc"
#include "prims.inc"
#include "logs.inc"
#include "numeric.inc"

static void init_region_tables(void) {
  FPR_INIT_HARTS(bootstrap_scopes);
#ifndef FPR_BUILTIN
  FPR_INIT_HARTS(region_seq_next);
  FPR_INIT_HARTS(boot_pends);
#endif
}
