/* main.c (posix) -- hosted boot: what crt0.S does on virt, done by the
 * host instead.  fpr_rt_init is the SAME portable init virt runs (buddy
 * over the heap, hart blocks, actor 0 fabricated around fpr_fn_main);
 * harts are pthreads; the scheduler, mailboxes, fuel preemption and the
 * deadlock detector are runtime/actors.c, byte-for-byte the bare-metal
 * ones.  Linux/macOS play the part of the board.
 *
 * This is the Base profile's host: an FP-RISC program compiled with
 * `fpr build` is this file, the hosted HAL and OS facility objects, the shared core,
 * and the program, linked into one ordinary executable. */
#include "host.h"
#include <pthread.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdio.h>
#include <signal.h>
#ifdef FPR_POSIX_EMBED
#include "embed.h"
#include <setjmp.h>
#include <stdatomic.h>
#include <sys/mman.h>
#endif
#ifdef FPR_COST_PROBE
/* FPR_COST_REPORT (host.c cost_report) at SIGTERM too: the drivers that end
 * a server with terminate() would otherwise lose the ledger */
static void probe_term(int sig) { (void)sig; hal_poweroff(143); }
#endif

/* the hosted stand-in for tp (one per hart THREAD): generated x64 code
 * TLS-loads this where generated rv64 code reads tp.  On AArch64 the hart
 * is x28 instead (fpr.h), so there is no cell to define. */
#if !(defined(__aarch64__) && defined(FPR_HART_X28))
__thread fpr_hart_t *fpr_posix_hart;
#endif

#if defined(__x86_64__)
/* X64.hs's staging cells for SysV stack args 7/8 (see the a6/a7 rules in
 * the lowering header): written at arg staging, read by the very next
 * call's spill -- per hart thread, hence TLS, like tp above. */
__thread uw fpr_x64_a6, fpr_x64_a7;
#endif

/* the program's command line, served by Sys.args (base.c) */
int fpr_posix_argc;
char **fpr_posix_argv;

/* An embedding host may reserve FPR_HARTS for a guest runtime. Keep this
 * a link hook: --with C is linked beside the cached Base runtime objects. */
__attribute__((weak)) const char *fpr_posix_harts_env(void) {
  return getenv("FPR_HARTS");
}

void fpr_set_tp(fpr_hart_t *h); /* runtime.c: the hart register (x28 on AArch64) */

#ifdef FPR_POSIX_EMBED
static atomic_flag embedded_started = ATOMIC_FLAG_INIT;
static _Thread_local jmp_buf *embedded_return;
static _Thread_local int embedded_status;
void hal_console_flush(void);
int fpr_embed_stop_jobs(void);
int fpr_embed_stop_io(void);
int fpr_embed_stop_owned_workers(void);
void fpr_embed_close_fds(void);
void fpr_embed_reset_irq(void);
void fpr_embed_reset_actors(void);
void fpr_embed_reset_memory(void);
void fpr_embed_reset_modules(void);

int fpr_embed_stop_watchers(void);
void fpr_embed_release_actor_resources(void);

_Noreturn void fpr_embed_exit(int status) {
  if (!embedded_return) pthread_exit(NULL);
  embedded_status = status;
  longjmp(*embedded_return, 1);
}

/* The assembly entry preserves the host callee-saved hart and fuel
 * registers. Keep the exit target on the original host stack. */
int fpr_embed_run_worker(int argc, const char *const *argv) {
  if (argc < 1 || !argv || !argv[0]) return FPR_EMBED_INVALID_ARGUMENT;
  if (atomic_flag_test_and_set(&embedded_started)) return FPR_EMBED_ALREADY_RUN;
  jmp_buf return_to_host;
  volatile int reclaim_heap = 0;
  embedded_return = &return_to_host;
  fpr_posix_argc = argc;
  fpr_posix_argv = (char **)argv;
  fpr_live_harts = 1;
  fpr_set_tp(0);
  if (setjmp(return_to_host) == 0) {
    fpr_rt_init();
    fpr_hart_main(0);
    V result = fpr_process_result_get();
    embedded_status = ISINT(result) ? (int)(UNTAG(result) & 255) : 0;
    if (fpr_embed_stop_jobs() != 0 ||
        fpr_embed_stop_watchers() != 0 || fpr_embed_stop_io() != 0) {
      /* In-flight native work may still use the guest heap. */
      embedded_status = FPR_EMBED_TEARDOWN_FAILED;
    } else {
      fpr_embed_release_actor_resources();
      if (fpr_embed_stop_owned_workers() == 0) reclaim_heap = 1;
      else embedded_status = FPR_EMBED_TEARDOWN_FAILED;
    }
  }
  hal_console_flush();
  embedded_return = NULL;
  fpr_posix_argc = 0;
  fpr_posix_argv = NULL;
  /* After an abrupt exit, the guest can still own a lock or have
   * an outstanding native completion. Leave its memory mapped. */
  if (fpr_heap_lo && reclaim_heap) {
    fpr_embed_close_fds();
    if (munmap(fpr_heap_lo, (size_t)(fpr_heap_hi - fpr_heap_lo))) {
      return FPR_EMBED_TEARDOWN_FAILED;
    }
    fpr_heap_lo = fpr_heap_hi = NULL;
    fpr_set_tp(0);
    fpr_embed_reset_irq();
    fpr_embed_reset_modules();
    fpr_embed_reset_actors();
    fpr_embed_reset_memory();
    int status = embedded_status;
    atomic_flag_clear(&embedded_started);
    return status;
  }
  return embedded_status;
}
#else
static void *hart_thread(void *arg) {
  fpr_set_tp(0); /* no hart yet: what a fresh thread-local used to read */
  hal_fault_init();
  fpr_hart_secondary((int)(uintptr_t)arg); /* sets tp, joins the loop */
  return 0;
}

#ifdef FPR_BOOT_HARTS
void *fpr_hart_storage(uw count, uw size, uw alignment) {
  void *storage;
  if (alignment < sizeof(void *)) alignment = sizeof(void *);
  if (!count || size > SIZE_MAX / count ||
      posix_memalign(&storage, alignment, count * size)) {
    fprintf(stderr, "cannot allocate runtime tables for %lu harts\n", (unsigned long)fpr_live_harts);
    exit(2);
  }
  return __builtin_memset(storage, 0, count * size);
}
#endif

int main(int argc, char **argv) {
  fpr_set_tp(0); /* x28 holds whatever the loader left: "no hart" until boot sets one */
  fpr_posix_argc = argc;
  fpr_posix_argv = argv;
  /* Fix the table size before any secondary starts. Allow a two-hart
   * test even on a single-core host, as the old default build did. */
  long online = sysconf(_SC_NPROCESSORS_ONLN);
#ifdef FPR_BOOT_HARTS
  long cap = online > 1 ? online : 2;
#else
  long cap = FPR_NHARTS;
#endif
  fpr_live_harts = (online >= 1 && online < cap) ? online : cap;
  /* A reader that has gone (`prog | head`) is EPIPE on the write, which the
   * console path ignores like a closed stdout, and a socket's peer is an
   * Err -- never a death by SIGPIPE.  os_io.c set this only once a file
   * stream was opened, so a program that only printed still died. */
  signal(SIGPIPE, SIG_IGN);
  /* policy, not capacity: the ceiling on ONE actor's stack (actors.c).
   * A setting that is not what it claims to be is refused by name, never
   * clamped or ignored (docs/2026-09-19-BOUNDS.md: limits are never silent). */
  const char *sm = getenv("FPR_STACK_MAX_MB");
  if (sm && *sm) {
    char *end; long mb = strtol(sm, &end, 10);
    if (*end || mb < 1) { fprintf(stderr, "FPR_STACK_MAX_MB=%s: must be a whole number of MiB, at least 1\n", sm); exit(2); }
    fpr_stack_max = (uw)mb << 20;
  }
  const char *e = fpr_posix_harts_env();
  if (e && *e) {
    char *end; long n = strtol(e, &end, 10);
    if (*end || n < 1 || n > cap) {
      fprintf(stderr, "FPR_HARTS=%s: must be 1..%d (at most %d harts available)\n", e, (int)cap, (int)cap);
      exit(2);
    }
    fpr_live_harts = (uw)n;
  }
  hal_fault_init();
#ifdef FPR_COST_PROBE
  signal(SIGTERM, probe_term); /* a terminated probe run still reports its ledger */
#endif
  fpr_rt_init(); /* runtime: buddy, hart blocks, actor 0 */
  for (uintptr_t i = 1; i < fpr_live_harts; i++) {
    pthread_t t;
    if (pthread_create(&t, 0, hart_thread, (void *)i))
      fpr_cpanic("posix: pthread_create");
  }
  fpr_hart_main(0); /* never returns: fpr_exit -> hal_poweroff -> exit */
  return 0;
}
#endif /* FPR_POSIX_EMBED */
