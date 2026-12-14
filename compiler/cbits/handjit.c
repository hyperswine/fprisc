/* handjit.c — executable memory for the hand-rolled JIT tier.
 * Installs native drivers and dispatches independent map slices on Darwin.
 * W^X honored: RW during copy, RX after. */
#include <string.h>
#include <sys/mman.h>
#include <stdint.h>

void *hj_alloc(const uint8_t *buf, long n) {
  long sz = (n + 4095) & ~4095L;
  void *p = mmap(0, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (p == MAP_FAILED) return 0;
  memcpy(p, buf, n);
  if (mprotect(p, sz, PROT_READ | PROT_EXEC) != 0) return 0;
  /* A64 has separate I/D caches: freshly written code must be flushed
   * before the first fetch (a no-op on x86-64) */
  __builtin___clear_cache((char *)p, (char *)p + sz);
  return p;
}

/* the x86-64 emitter uses roundsd (SSE4.1) for floor / round; refuse
 * the tier on a CPU without it rather than trap. Other ISAs: 1. */
#if defined(__x86_64__)
#include <cpuid.h>
int hj_has_sse41(void) {
  unsigned a, b, c, d;
  if (!__get_cpuid(1, &a, &b, &c, &d)) return 0;
  return (c & bit_SSE4_1) ? 1 : 0;
}
#else
int hj_has_sse41(void) { return 1; }
#endif

#ifdef __APPLE__
#include <dispatch/dispatch.h>

/* Synchronous map only. Each slice has private fuel and a disjoint output.
 * The caller replays serially on poison to preserve first-error ordering. */
typedef int64_t (*list_driver)(int64_t *, int64_t *, int64_t, int64_t *);
typedef int64_t (*vec_driver)(int64_t *, int64_t *, int64_t **, int64_t, int64_t *);
struct map_job {
  intptr_t code;
  int64_t *extras, *input, *output;
  size_t n, lanes, columns;
  int64_t fuel[32];
};

static void map_slice(void *context, size_t lane) {
  struct map_job *j = context;
  size_t start = j->n * lane / j->lanes;
  size_t count = j->n * (lane + 1) / j->lanes - start;
  int64_t fuel = 0;
  if (j->columns) {
    int64_t *cols[32];
    for (size_t i = 0; i < j->columns; ++i) {
      int64_t *base = ((int64_t **)j->input)[i];
      cols[i] = base ? base + start : NULL; /* unused boxed column */
    }
    ((vec_driver)j->code)(&fuel, j->extras, cols, count, j->output + start);
  } else {
    ((list_driver)j->code)(&fuel, j->input + start, count, j->output + start);
  }
  j->fuel[lane] = fuel;
}

int64_t hj_parallel_map(intptr_t code, int64_t *extras, int64_t *input,
                        int64_t *output, size_t n, size_t lanes, size_t columns) {
  if (lanes < 2 || lanes > 32 || columns > 32 || n < lanes) return 0;
  struct map_job job = {code, extras, input, output, n, lanes, columns, {0}};
  dispatch_apply_f(lanes, DISPATCH_APPLY_AUTO, &job, map_slice);
  for (size_t i = 0; i < lanes; ++i) {
    /* Eligible callbacks tick exactly once per row. */
    size_t count = n * (i + 1) / lanes - n * i / lanes;
    if (job.fuel[i] != -(int64_t)count) return 0;
  }
  return 1;
}
#endif
