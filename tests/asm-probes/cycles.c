/* Linked only into the repeated-workload probes. Never substitute wall time
 * or reference ticks for an unavailable hardware cycle counter. */
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#include <sys/resource.h>
__attribute__((destructor)) static void report_cycles(void) {
    struct rusage_info_v4 usage;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) == 0)
        fprintf(stderr, "cycles=%llu\n", (unsigned long long)usage.ri_cycles);
}
#elif defined(__linux__)
#include <linux/perf_event.h>
#include <sys/syscall.h>
static int counter = -1;
__attribute__((constructor)) static void start_cycles(void) {
    struct perf_event_attr attr = {
        .size = sizeof(attr), .type = PERF_TYPE_HARDWARE,
        .config = PERF_COUNT_HW_CPU_CYCLES, .inherit = 1,
        .exclude_kernel = 1, .exclude_hv = 1
    };
    counter = syscall(SYS_perf_event_open, &attr, 0, -1, -1, 0);
}
__attribute__((destructor)) static void report_cycles(void) {
    uint64_t cycles;
    if (counter >= 0 && read(counter, &cycles, sizeof cycles) == sizeof cycles)
        fprintf(stderr, "cycles=%llu\n", (unsigned long long)cycles);
    if (counter >= 0) close(counter);
}
#endif
