/* Single-hart scheduler differential. Only the observer records the
 * order of steps; no callback or IO in the measured kernel. */
#include "fpr.h"
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
static uint64_t order = 1, switches, last, elapsed, start;
static uint64_t ns(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000000000ull + t.tv_nsec;
}
static inline uw original(sw cost) {
  fpr_hart_t *h = fpr_hart();
  sw left = fpr_fuel_left(h) - cost;
  fpr_fuel_set(h, left);
  if (left <= 0) fpr_fuel_exhausted();
  return 1;
}
static V run_probe(V who) {
  if (fpr_live_harts != 1) fpr_cpanic("use one hart");
  uw id = UNTAG(who), x = id, i = 0;
  uw n = strtoul(getenv("STEPS"), 0, 10);
  sw weight = strtol(getenv("WEIGHT"), 0, 10);
  int trace = getenv("TRACE") != NULL;
  int chunk = getenv("CHUNK") != NULL;
  fpr_fuel_set(fpr_hart(), strtol(getenv("INITIAL"), 0, 10));
  if (!start) start = ns();
  while (i < n) {
    uw end = i + (chunk ? fpr_fuel_chunk(n-i, 32, weight) : original(weight));
    for (; i < end; i++) {
      x = (x ^ (x >> 13)) * 2654435761u + i;
      if (trace) {
        switches += last != id;
        last = id;
        order = order * 131 + id;
      }
    }
  }
  elapsed = ns() - start;
  if (trace) printf("%lu left=%ld\n", (unsigned long)id, (long)fpr_fuel_left(fpr_hart()));
  return TAG(x & 0x3fffffff);
}
static V report(V ignored) {
  (void)ignored;
  printf("trace=%llu switches=%llu preempts=%lu\n", (unsigned long long)order,
         (unsigned long long)switches, (unsigned long)fpr_hart()->fuel_preempts);
  printf("ns=%llu\n", (unsigned long long)elapsed);
  return V_UNIT;
}
FPR_FN(fpr_g_Probe_x2erun, run_probe, 1);
FPR_FN(fpr_g_Probe_x2ereport, report, 1);
