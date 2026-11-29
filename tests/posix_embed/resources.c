#include "fpr.h"
#include "os_job.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

static fpr_resource_t root_resource, child_resource;
static int descriptors[2] = {-1, -1};
static int child_armed;
static int reaped;

static void close_read(void *ignored) {
    (void)ignored;
    assert(close(descriptors[0]) == 0);
    ++reaped;
}

static void close_write(void *ignored) {
    (void)ignored;
    assert(close(descriptors[1]) == 0);
    ++reaped;
}

static V grow_arc(V unit) {
    (void)unit;
    assert(fpr_arc_live_count() == 0);
    for (int i = 0; i < 2500; ++i) {
        V text = (V)fpr_mkstr((const unsigned char *)"held", 4);
        fpr_arc_incref(text);
    }
    assert(fpr_arc_live_count() == 2500);
    return V_UNIT;
}
FPR_FN(fpr_g_Host_x2egrowArc, grow_arc, 1);

static V track(V unit) {
    (void)unit;
    reaped = child_armed = 0;
    assert(pipe(descriptors) == 0);
    assert(fpr_actor_resource_add(&root_resource, close_write, 0));
    return V_UNIT;
}
FPR_FN(fpr_g_Host_x2etrack, track, 1);

int fpr_io_wait(int fd, int events);
static V park_child(V self) {
    (void)self;
    assert(fpr_actor_resource_add(&child_resource, close_read, 0));
    child_armed = 1;
    (void)fpr_io_wait(descriptors[0], 1);
    assert(0 && "The child woke before teardown");
    return V_UNIT;
}
FPR_FN(fpr_g_Host_x2epark, park_child, 1);

static atomic_int in_guest, leave_guest;
static V gate(V unused) {
    (void)unused;
    atomic_store(&in_guest, 1);
    while (!atomic_load(&leave_guest)) usleep(1000);
    return V_UNIT;
}
FPR_FN(fpr_g_Host_x2egate, gate, 1);

int embedded_in_guest(void) { return atomic_load(&in_guest); }
void embedded_leave_guest(void) { atomic_store(&leave_guest, 1); }

int fpr_embed_track_fd(int fd);
static V broken_pipe(V unused) {
    (void)unused;
    int pipefd[2];
    assert(pipe(pipefd) == 0);
    close(pipefd[0]);
    int tracked = fpr_embed_track_fd(pipefd[1]);
    assert(tracked >= 0);
    return TAG(tracked);
}
FPR_FN(fpr_g_Host_x2ebrokenPipe, broken_pipe, 1);

static atomic_int release_job;
int fpr_dns_lookup(const char *host, const char *port, const struct addrinfo *hints,
                   struct addrinfo **out) {
    if (strcmp(host, "wait.example")) {
        assert(!strcmp(host, "localhost"));
        struct addrinfo numeric = *hints;
        numeric.ai_flags |= AI_NUMERICHOST;
        return getaddrinfo("127.0.0.1", port, &numeric, out);
    }
    while (!atomic_load(&release_job)) usleep(1000);
    return EAI_AGAIN;
}

static char *run_job(const fpr_job_t *job) {
    if (job->n) {
        while (!atomic_load(&release_job)) usleep(1000);
    }
    return fpr_job_printf("worker complete");
}

static V work(V slot) {
    const fpr_job_t job = {.run = run_job, .slot = fpr_job_slot(slot)};
    return fpr_job_submit(&job);
}
FPR_FN(fpr_g_Host_x2ework, work, 1);

static V block(V slot) {
    const fpr_job_t job = {.run = run_job, .slot = fpr_job_slot(slot), .n = 1};
    return fpr_job_submit(&job);
}
FPR_FN(fpr_g_Host_x2eblock, block, 1);

void embedded_finish_job(void) {
    atomic_store(&release_job, 1);
}

int embedded_resources_reaped(void) {
    if (!child_armed || reaped != 2) return 0;
    for (int i = 0; i < 2; ++i)
        if (fcntl(descriptors[i], F_GETFD) != -1 || errno != EBADF) return 0;
    return 1;
}
