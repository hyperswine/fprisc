#include "embed.h"
#include <assert.h>
#include <libproc.h>
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int fd_count(void) {
    struct proc_fdinfo fds[128];
    int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
    assert(bytes > 0 && bytes < sizeof fds);
    return bytes / sizeof fds[0];
}

static mach_msg_type_number_t thread_count(void) {
    thread_act_array_t threads;
    mach_msg_type_number_t count;
    mach_port_t self = mach_task_self();
    assert(task_threads(self, &threads, &count) == KERN_SUCCESS);
    for (mach_msg_type_number_t i = 0; i < count; ++i) mach_port_deallocate(self, threads[i]);
    assert(vm_deallocate(self, (vm_address_t)threads, count * sizeof *threads) == KERN_SUCCESS);
    return count;
}

int embedded_resources_reaped(void);
void embedded_finish_job(void);
int embedded_in_guest(void);
void embedded_leave_guest(void);

static void *run_guest(void *arg) {
    const char *const *args = arg;
    assert(fpr_embed_run(2, args) == 7);
    return NULL;
}

int main(int argc, char **argv) {
    assert(argc == 3);
    const char *mode = argv[1];
    int expected = atoi(argv[2]);
    if (!strcmp(mode, "bad-heap")) assert(setenv("FPR_HEAP_MB", "bad", 1) == 0);
    else assert(unsetenv("FPR_HEAP_MB") == 0);
    assert(signal(SIGPIPE, SIG_DFL) != SIG_ERR);

    assert(fpr_embed_run(0, NULL) == FPR_EMBED_INVALID_ARGUMENT);
    const char *args[] = {argv[0], mode, NULL};
    const int fds = fd_count();
    const mach_msg_type_number_t threads = thread_count();
    if (!strcmp(mode, "race")) {
        pthread_t runner;
        assert(pthread_create(&runner, NULL, run_guest, (void *)args) == 0);
        for (int i = 0; i < 5000 && !embedded_in_guest(); ++i) usleep(1000);
        assert(embedded_in_guest());
        assert(fpr_embed_run(2, args) == FPR_EMBED_ALREADY_RUN);
        embedded_leave_guest();
        assert(pthread_join(runner, NULL) == 0);
        const char *again[] = {argv[0], "normal", NULL};
        assert(fpr_embed_run(2, again) == 7);
    } else if (expected == 7) {
        const int check_resources = !strcmp(mode, "resources");
        for (int i = 0; i < (check_resources ? 20 : 2); ++i) {
            assert(fpr_embed_run(2, args) == expected);
            if (check_resources) {
                assert(embedded_resources_reaped());
                assert(fd_count() == fds);
                assert(thread_count() == threads);
            }
        }
    } else {
        assert(fpr_embed_run(2, args) == expected);
        assert(fpr_embed_run(2, args) == FPR_EMBED_ALREADY_RUN);
    }
    if (!strcmp(mode, "job-active") || !strcmp(mode, "dns-active")) embedded_finish_job();
    struct sigaction action;
    assert(sigaction(SIGPIPE, NULL, &action) == 0 && action.sa_handler == SIG_DFL);
    printf("Host survived %s; FP-RISC returned %d and preserved SIGPIPE\n", mode, expected);
}
