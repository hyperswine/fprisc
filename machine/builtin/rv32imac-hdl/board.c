/* Board support for `fpr wcet` images on the hdl library's RV32IMAC core
 * (docs/2026-12-12-FPR-WCET.md). The board has one output, a status
 * register whose low byte goes to the UART and the LEDs. */
#include "builtin.h"

extern char _heap_start[], _heap_end[];
extern V fpr_fn_main(void);

#define STATUS (*(volatile uint32_t *)0x10000000u)

void hal_putc(char c) { STATUS = (uint8_t)c; }
/* The core has no way to stop: it spins. */
void hal_poweroff(int code) { STATUS = code ? 'E' : 'D'; for (;;) {} }
void fpr_cpanic_n(const char *s, uw n) {
  for (uw i = 0; i < n; i++) hal_putc(s[i]);
  hal_poweroff(1);
  for (;;) {}
}
void fpr_cpanic(const char *s) { uw n = 0; while (s[n]) n++; fpr_cpanic_n(s, n); }

void fpr_board_init(void) {
  fpr_set_tp(&fpr_harts[0]);
  fpr_builtin_heap_init(_heap_start, _heap_end);
}
/* A measuring harness (`fpr wcet --with=FILE`) replaces this. */
__attribute__((weak)) void fpr_board_main(void) { (void)fpr_fn_main(); }
