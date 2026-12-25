/* Intent: give a board image a `Sys.timeUs` that counts executed instructions,
 * for tests/sol-checks/kernel-costs.sol. Under QEMU's -icount the count is the
 * same in every run, so a kernel's cost is a number and not a measurement. The
 * board has no Sys.timeUs of its own: linking this into an image adds one. */
#include "fpr.h"

static V executed(V u) {
  (void)u;
  uw n;
  __asm__ volatile("csrr %0, minstret" : "=r"(n));
  return TAG(n & (~(uw)0 >> 3)); /* positive and small on either width */
}
FPR_FN(fpr_g_Sys_x2etimeUs, executed, 1);
