/* buddy.c -- a textbook power-of-two buddy allocator over a reserved
 * arena (docs/PROCESS-LOADING.md). Owned by System.qa: hands out the
 * initial code+heap slot for a freshly loaded process, and additional
 * blocks later when that process asks for more memory.
 *
 * Block layout: each returned pointer is preceded by a header whose first
 * word is the order it was allocated at, so free() doesn't need the caller to
 * remember the size -- callers still pass a size to buddy_alloc (they
 * know what they need), but never to buddy_free.
 *
 *   [ tag:56 | order:8 ][ ...block... ]
 *   ^header              ^returned pointer
 *
 * The header is FPR_BUDDY_HEADER = 8 bytes at both word sizes: slabs and
 * actor blocks put heap objects directly in a payload, and a heap pointer
 * is 8-aligned (fpr.h ISPTR; compiled code tests the low three bits).
 *
 * The TAG is whom the block is charged to (0: no one): a confined
 * process's heap, stack and message blocks carry its budget record
 * (actors.c, Sys.confine), and freeing one hands the bytes back through
 * fpr_buddy_uncharge -- outside the lock, from any context.
 *
 * Free lists are singly-linked through the first word of each free
 * block's PAYLOAD (blocks are always >= BUDDY_MIN_BLOCK >= sizeof(uw),
 * so this never overruns). One spinlock: this is System.qa's own
 * allocator, called rarely (process load/unload, memory-growth
 * requests) next to actual computation, so a single lock is fine --
 * same reasoning as the ARC table lock in runtime.c.
 */
#include "fpr.h"

static void buddy_free_locked(void *p); /* the coalescing free, under buddy_lock */
#define BUDDY_ORDER(w) ((int)((w) & 0xff))
/* The header is eight bytes on both targets. RV32 cannot store a
 * 0x80xxxxxx policy address in the high 24 bits of a single word, so a
 * kernel that confines processes uses all eight bytes for order and tag. */
#ifdef FPR_PROCESS_HANDLES
typedef uint64_t buddy_header_t;
#else
typedef uw buddy_header_t;
#endif
_Static_assert(sizeof(buddy_header_t) <= FPR_BUDDY_HEADER, "buddy header overflow");
#define BUDDY_TAG(w) ((uw)((w) >> 8))
/* a charged block's bytes going home (actors.c installs it) */
void (*fpr_buddy_uncharge)(uw tag, uw bytes);

#ifndef BUDDY_MIN_BLOCK
#ifdef FPR_BUDDY_MIN
#define BUDDY_MIN_BLOCK ((uw)FPR_BUDDY_MIN)
#else
#define BUDDY_MIN_BLOCK ((uw)64 * 1024)
#endif
#endif /* order 0 */
#define BUDDY_MAX_ORDER 24               /* generous ceiling; real order set by init */

typedef struct free_node { struct free_node *next; } free_node_t;
#ifdef FPR_COST_PROBE
uint64_t fpr_cost_buddy_allocs, fpr_cost_buddy_frees; /* under buddy_lock */
#define BUDDY_COUNT(c) ((c)++)
#else
#define BUDDY_COUNT(c) ((void)0)
#endif

static char *arena_base;
static uw arena_size;
static uw free_bytes; /* maintained under buddy_lock after initialization */
static int max_order;
static free_node_t *free_lists[BUDDY_MAX_ORDER + 1];
static fpr_lock_t buddy_lock;

static int order_of(uw bytes) {
  if (bytes <= BUDDY_MIN_BLOCK - FPR_BUDDY_HEADER) return 0;
  if (bytes > ~(uw)0 - FPR_BUDDY_HEADER) return BUDDY_MAX_ORDER + 1;
  uw units = (bytes + FPR_BUDDY_HEADER - 1) / BUDDY_MIN_BLOCK;
  /* units is nonzero. Its bit width rounds the request up to a buddy order. */
  return (int)(sizeof(unsigned long long) * 8 - __builtin_clzll(units));
}

static uw block_size(int order) { return BUDDY_MIN_BLOCK << order; }
/* the order a request of `bytes` is served from, and the order of a live
 * block (actors.c's per-hart cache keys blocks by it) */
int buddy_order_for(uw bytes) { return order_of(bytes); }
int buddy_block_order(void *p) { return BUDDY_ORDER(*(buddy_header_t *)((char *)p - FPR_BUDDY_HEADER)); }
uw buddy_order_bytes(int order) { return block_size(order); }

/* the span and its unit, for a per-block side table (runtime.c's image map) */
void buddy_geometry(char **base, uw *size, uw *min_block) {
  *base = arena_base;
  *size = arena_size;
  *min_block = BUDDY_MIN_BLOCK;
}

static uw offset_of(void *p) { return (uw)((char *)p - arena_base); }

void buddy_init(void *base, uw size) {
  arena_base = (char *)base;
  arena_size = size & ~(BUDDY_MIN_BLOCK - 1);
  for (int i = 0; i <= BUDDY_MAX_ORDER; i++) free_lists[i] = 0;
  free_bytes = arena_size;
  max_order = 0;
  /* seed the WHOLE span as a greedy power-of-two decomposition, each
   * block naturally aligned at its offset (96 MiB = 64 MiB + 32 MiB).
   * The old round-down-to-one-power-of-two silently dropped the tail
   * -- which under the unified span was the entire process region.
   * Cross-block coalescing can't happen (a block's buddy at the seam
   * is never on a free list), which is exactly right: these are
   * independent roots. */
  uw off = 0;
  while (arena_size - off >= BUDDY_MIN_BLOCK) {
    uw rem = arena_size - off;
    int order = 0;
    while (block_size(order + 1) <= rem &&
           (off & (block_size(order + 1) - 1)) == 0 &&
           order + 1 <= BUDDY_MAX_ORDER)
      order++;
    free_node_t *b = (free_node_t *)(arena_base + off);
    b->next = free_lists[order];
    free_lists[order] = b;
    if (order > max_order) max_order = order;
    off += block_size(order);
  }
}

/* split a free block at `order` down to `want`, threading the buddy
 * halves onto the intermediate free lists as we go */
static void *split_down(int order, int want) {
  free_node_t *blk = free_lists[order];
  free_lists[order] = blk->next;
  while (order > want) {
    order--;
    free_node_t *buddy = (free_node_t *)((char *)blk + block_size(order));
    buddy->next = free_lists[order];
    free_lists[order] = buddy;
  }
  free_bytes -= block_size(want);
  return blk;
}

/* Caller holds buddy_lock. Free bytes are exact even for partial range takes. */
static void *alloc_locked(int want) {
  if (free_bytes < block_size(want)) return 0;
  int order = want;
  while (order <= max_order && !free_lists[order]) order++;
  if (order > max_order) return 0;
  void *blk = split_down(order, want);
  BUDDY_COUNT(fpr_cost_buddy_allocs);
  *(buddy_header_t *)blk = (uw)want;
  return (char *)blk + FPR_BUDDY_HEADER;
}

/* returns NULL on exhaustion -- a real, user-visible condition, not
 * papered over. bytes is the USABLE size the caller wants (excludes
 * the header; buddy_alloc accounts for it). */
void *buddy_alloc(uw bytes) {
  int want = order_of(bytes);
  if (want > max_order) return 0;
  fpr_lock(&buddy_lock);
  void *p = alloc_locked(want);
  fpr_unlock(&buddy_lock);
  return p;
}

/* ---- address-targeted reservation (the slab refactor's slot fix) ----
 * (Portable's fixed windows) Images statically linked at a fixed address, while buddy
 * now spans heap+proc as ONE region and ordinary allocations land
 * wherever.  These reserve/release the EXACT range a linked image
 * needs, by splitting free blocks TOWARD the aligned blocks that tile the range
 * (split_down's low-half bias keeps this region free in practice).
 * Returns addr, or NULL if any unit is already taken -- a loud, clean
 * load failure, not a corruption. */
/* Take the whole naturally aligned block of order `want` at `blk`.  The
 * range is taken as a few such blocks, never unit by unit: splitting
 * toward a WHOLE block writes free-list nodes only into the halves it
 * gives back, so nothing inside the reserved range is written.  Unit by
 * unit, every 64 KiB of it got a node -- the 1 GiB plugin window was
 * 16384 writes into memory nobody had used, which is 256 MiB resident
 * on 16 KiB pages and, with transparent huge pages, the whole GiB. */
static int take_block(char *blk, int want) {
  for (int order = want; order <= max_order; order++) {
    free_node_t **pp = &free_lists[order];
    for (free_node_t *b = *pp; b; pp = &b->next, b = b->next) {
      char *lo = (char *)b, *hi = lo + block_size(order);
      if (blk < lo || blk >= hi) continue;
      *pp = b->next; /* unlink the containing block */
      while (order > want) { /* split toward blk, freeing the far half */
        order--;
        char *mid = lo + block_size(order);
        if (blk < mid) {
          free_node_t *far = (free_node_t *)mid;
          far->next = free_lists[order];
          free_lists[order] = far;
        } else {
          free_node_t *far = (free_node_t *)lo;
          far->next = free_lists[order];
          free_lists[order] = far;
          lo = mid;
        }
      }
      free_bytes -= block_size(want);
      return 1;
    }
  }
  return 0;
}

/* No free block holds all of it: the free space there is in smaller
 * pieces (or part of it is taken), so take the two halves separately.
 * Only a range that is really occupied recurses all the way to a unit. */
static int take_aligned(char *blk, int order) {
  if (take_block(blk, order)) return 1;
  if (order == 0) return 0;
  return take_aligned(blk, order - 1) && take_aligned(blk + block_size(order - 1), order - 1);
}

static int range_order(uw off, uw remaining) {
  int order = 0;
  while (order < max_order && block_size(order + 1) <= remaining &&
         !(off & (block_size(order + 1) - 1))) order++;
  return order;
}

void *buddy_reserve_range(void *addr, uw bytes) {
  uw units = (bytes + BUDDY_MIN_BLOCK - 1) / BUDDY_MIN_BLOCK;
  uw off = offset_of(addr), end = off + units * BUDDY_MIN_BLOCK;
  fpr_lock(&buddy_lock);
  /* the range as its canonical decomposition: at each step the largest
   * block that is aligned at `off` and still fits.  Alignment is by
   * offset, like every other block, so these are blocks buddy_free can
   * later coalesce back through. */
  while (off < end) {
    int order = range_order(off, end - off);
    if (!take_aligned(arena_base + off, order)) {
      fpr_unlock(&buddy_lock);
      return 0; /* range occupied (earlier blocks stay reserved: loud config error) */
    }
    off += block_size(order);
  }
  fpr_unlock(&buddy_lock);
  return addr;
}

void buddy_release_range(void *addr, uw bytes) {
  uw units = (bytes + BUDDY_MIN_BLOCK - 1) / BUDDY_MIN_BLOCK;
  uw remaining = units * BUDDY_MIN_BLOCK;
  uw off = offset_of(addr);
  while (remaining) {
    int order = range_order(off, remaining);
    uw size = block_size(order);
    char *block = arena_base + off;
    *(buddy_header_t *)block = (uw)order;
    buddy_free(block + FPR_BUDDY_HEADER);
    off += size;
    remaining -= size;
  }
}

/* charge a block to `tag` (a budget record; 0 clears) */
void buddy_tag(void *p, uw tag) {
  buddy_header_t *h = (buddy_header_t *)((char *)p - FPR_BUDDY_HEADER);
  *h = (uw)BUDDY_ORDER(*h) | ((buddy_header_t)tag << 8);
}
uw buddy_tag_of(void *p) { return BUDDY_TAG(*(buddy_header_t *)((char *)p - FPR_BUDDY_HEADER)); }
static void uncharge(buddy_header_t w) {
  if (BUDDY_TAG(w) && fpr_buddy_uncharge) fpr_buddy_uncharge(BUDDY_TAG(w), block_size(BUDDY_ORDER(w)));
}
void buddy_free(void *p) {
  if (!p) return;
  buddy_header_t w = *(buddy_header_t *)((char *)p - FPR_BUDDY_HEADER); /* the tag, before the block is anyone's */
  fpr_lock(&buddy_lock);
  buddy_free_locked(p);
  fpr_unlock(&buddy_lock);
  uncharge(w);
}
/* Per-hart caches only admit untagged blocks. */
void buddy_free_cached(void **blocks, uw count) {
  if (!count) return;
  fpr_lock(&buddy_lock);
  for (uw i = 0; i < count; i++) buddy_free_locked(blocks[i]);
  fpr_unlock(&buddy_lock);
}
/* A freed block this big gives its pages back to whoever backs the heap
 * (hal_heap_release; a no-op on a board).  Only the block being freed, not
 * what it coalesces into: the cost stays proportional to the free, and the
 * small blocks that churn never pay a system call.  The first words stay --
 * the free-list node lives there -- so the HAL trims to whole pages inside. */
#define BUDDY_RELEASE_ORDER 4 /* 1 MiB at the 64 KiB minimum */
__attribute__((weak)) void hal_heap_release(void *p, uw bytes) { (void)p; (void)bytes; }

static void buddy_free_locked(void *p) { /* under buddy_lock */
  char *hdr = (char *)p - FPR_BUDDY_HEADER;
  int order = BUDDY_ORDER(*(buddy_header_t *)hdr);
  free_bytes += block_size(order);
  BUDDY_COUNT(fpr_cost_buddy_frees);
  uw off = offset_of(hdr);
  if (order >= BUDDY_RELEASE_ORDER)
    hal_heap_release(hdr + sizeof(free_node_t), block_size(order) - sizeof(free_node_t));
  while (order < max_order) {
    uw buddy_off = off ^ block_size(order);
    free_node_t *buddy = (free_node_t *)(arena_base + buddy_off);
    /* is `buddy` currently free at exactly this order? scan is O(n) on
     * that order's list, which stays short in practice (few
     * concurrently-live process slots) -- acceptable for an allocator
     * called at load/unload/growth cadence, not per-object cadence */
    free_node_t **pp = &free_lists[order];
    int found = 0;
    while (*pp) {
      if ((char *)*pp == (char *)buddy) { *pp = (*pp)->next; found = 1; break; }
      pp = &(*pp)->next;
    }
    if (!found) break; /* buddy not free (or not same order): stop coalescing */
    off = off & ~block_size(order); /* off of the merged (lower) block */
    order++;
  }
  free_node_t *merged = (free_node_t *)(arena_base + off);
  merged->next = free_lists[order];
  free_lists[order] = merged;
}

/* grow or shrink a buddy block, IN PLACE whenever the structure
 * allows -- the missing third op of the alloc/realloc/dealloc contract
 * (docs/2026-08-25-MEMORY.md).  A power-of-two buddy is the best possible
 * substrate for realloc-by-doubling (contiguous Vec columns lean on
 * exactly this):
 *
 *   shrink: always in place -- split off the upper halves back onto
 *           their free lists (the block is naturally aligned, so every
 *           upper half IS a valid buddy at its order).
 *   grow:   in place while this block is the LOW half of its parent
 *           and the buddy above is free at exactly this order -- absorb
 *           it and double.  The seam rule from buddy_init holds
 *           unchanged: a seeded root's buddy is never on a free list,
 *           so growth can never merge across independent roots.
 *   else:   alloc+copy+free.  NULL on exhaustion with the ORIGINAL
 *           BLOCK INTACT (partial in-place growth is kept -- the
 *           header records it, so a later free releases all of it).
 */
/* A charged block keeps its tag when resized in place; its charge is not
 * resized with it (no pool reallocates a charged block: they grow by
 * copying through fpr_realloc), and an uncharge never goes below zero. */
void *buddy_realloc(void *p, uw bytes) {
  if (!p) return buddy_alloc(bytes);
  char *hdr = (char *)p - FPR_BUDDY_HEADER;
  int have = BUDDY_ORDER(*(buddy_header_t *)hdr);
  uw tag = BUDDY_TAG(*(buddy_header_t *)hdr);
  int want = order_of(bytes);
  if (want == have) return p;
  if (want > max_order) return 0;
  fpr_lock(&buddy_lock);
  if (want < have) { /* shrink: free the upper halves, largest first */
    free_bytes += block_size(have) - block_size(want);
    while (have > want) {
      have--;
      free_node_t *upper = (free_node_t *)(hdr + block_size(have));
      upper->next = free_lists[have];
      free_lists[have] = upper;
    }
    fpr_unlock(&buddy_lock);
    *(buddy_header_t *)hdr = (uw)want | ((buddy_header_t)tag << 8);
    return p;
  }
  /* grow: absorb the free buddy above while we are the low half */
  uw off = offset_of(hdr);
  int order = have;
  while (order < want) {
    if (off & block_size(order)) break; /* high half: cannot extend up */
    char *buddy = arena_base + off + block_size(order);
    free_node_t **pp = &free_lists[order];
    int found = 0;
    while (*pp) {
      if ((char *)*pp == buddy) { *pp = (*pp)->next; found = 1; break; }
      pp = &(*pp)->next;
    }
    if (!found) break; /* buddy live or split: stop */
    order++;
  }
  free_bytes -= block_size(order) - block_size(have);
  fpr_unlock(&buddy_lock);
  *(buddy_header_t *)hdr = (uw)order | ((buddy_header_t)tag << 8); /* record any partial growth for free() */
  if (order == want) return p;
  void *n = buddy_alloc(bytes);
  if (!n) return 0; /* exhausted; original (possibly grown) intact */
  uw old_usable = block_size(have) - FPR_BUDDY_HEADER;
  __builtin_memcpy(n, p, old_usable < bytes ? old_usable : bytes);
  buddy_free(p);
  return n;
}

/* the usable size of a block returned by buddy_alloc (its header's
 * order, minus the header itself) -- lets a caller that requested N
 * bytes discover it actually got block_size(order)-FPR_BUDDY_HEADER, often
 * more, without needing to remember what it asked for. */
uw buddy_block_usable_size(void *p) {
  char *hdr = (char *)p - FPR_BUDDY_HEADER;
  int order = BUDDY_ORDER(*(buddy_header_t *)hdr);
  return block_size(order) - FPR_BUDDY_HEADER;
}

/* ---- the uncontended fast path (the memory actor's inline service) --
 * A requester that finds the lock FREE serves itself on the spot; one
 * that finds it held queues on the memory actor instead (fpr.h,
 * fpr_mem_take).  A round trip through one actor on one hart costs
 * more than the allocation itself -- and stalls whenever that hart is
 * inside a long C section (a big deep copy) -- so the actor is the
 * serialisation point for CONTENTION, not the path every block takes.
 * *busy = 1 means "the lock was held: nothing was tried". */
static int buddy_trylock(void) {
  uw exp = 0;
  return __atomic_compare_exchange_n(&buddy_lock.v, &exp, 1, 0, __ATOMIC_ACQUIRE,
                                     __ATOMIC_RELAXED);
}
void *buddy_alloc_try(uw bytes, int *busy) {
  int want = order_of(bytes);
  *busy = 0;
  if (want > max_order) return 0;
  if (!buddy_trylock()) { *busy = 1; return 0; }
  void *p = alloc_locked(want);
  fpr_unlock(&buddy_lock);
  return p;
}
/* the same for a free: 1 done, 0 the lock was held (queue it) */
int buddy_free_try(void *p) {
  if (!p) return 1;
  buddy_header_t w = *(buddy_header_t *)((char *)p - FPR_BUDDY_HEADER);
  if (!buddy_trylock()) return 0;
  buddy_free_locked(p);
  fpr_unlock(&buddy_lock);
  uncharge(w);
  return 1;
}

/* introspection for /proc-style reporting and tests */
uw buddy_arena_size(void) { return arena_size; }
uw buddy_free_bytes(void) {
  fpr_lock(&buddy_lock);
  uw t = free_bytes;
  fpr_unlock(&buddy_lock);
  return t;
}
