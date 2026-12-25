/* Intent: a board that has been up for a long time. Its clock starts 300 ms before the
 * count of milliseconds outgrows a small Int on RV32 (2^30 ms, 12.4 days), for
 * late_clock.fpr. Built with -DFPR_SCHED_PROBE, which lets this clock stand in for the
 * runtime's (runtime/sched_probe.h). */
#include "fpr.h"
#include "sched_probe.h"
void fpr_sched_probe(unsigned event, uw hart, uw actor) { (void)event; (void)hart; (void)actor; }
uint64_t fpr_sched_mtime(void) { return hal_mtime() + (((uint64_t)1 << 30) - 300) * 10000; }
