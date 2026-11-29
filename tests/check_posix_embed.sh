#!/bin/sh
# Run against a rebuilt local compiler on Apple Silicon.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)/$(uname -m)" != Darwin/arm64 ]; then
    printf '%s\n' 'SKIP: POSIX embedding requires Apple Silicon'
    exit 0
fi
fpr=${FPR:-./fpr}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export XDG_CACHE_HOME=${XDG_CACHE_HOME:-"$work/cache"}

cat > "$work/main.fpr" <<'FPR'
unsafe extbase.
P = use "std/program".
Proc = use "std/proc".
Os = use "std/os".
Job = use "std/job".
T = use "std/transport".
Host.track : Unit -> Unit .
Host.growArc : Unit -> Unit .
Host.park : Int -> Unit .
Host.work : Int -> Int .
Host.block : Int -> Int .
Host.gate : Unit -> Unit .
Host.brokenPipe : Unit -> Int .
JobHost.new : Unit -> Int .
DnsHost.begin : Int -> String -> Int -> Result Int String .
DnsHost.pool : Int -> Result Int String .
main = case P.args Unit of
    ["exit"] -> P.fail 23 "requested error"
  | ["panic"] -> error "hosted panic"
  | ["spawn"] -> (case Proc.runWithin 2000 ["/bin/echo", "hello"] of
      Ok r -> if r.status == 0 and r.out == "hello\n" and r.err == "" then 7 else 6
    | Err why -> P.fail 5 why)
  | ["timeout"] -> (case Proc.runWithin 50 ["/bin/sh", "-c", "exec 1>&- 2>&-; exec /bin/sleep 2"] of
      Err why -> if why == "timed out after 50 ms" then 7 else 5
    | _ -> 6)
  | ["job-active"] ->
      _ = Host.block (JobHost.new Unit);
      7
  | ["dns-active"] ->
      pool = case DnsHost.pool 1 of Ok id -> id | Err why -> error why;
      _ = case DnsHost.begin pool "wait.example" 80 of Ok _ -> Unit | Err why -> error why;
      7
  | ["race"] -> _ = Host.gate Unit; 7
  | ["resources"] ->
      _ = Host.growArc Unit;
      _ = if Sys.nextId Unit == 1 then Unit else error "old request ID";
      fd = case Os.open "/dev/null" "w" of Ok f -> f | Err why -> error why;
      _ = case Os.write fd "test" of Ok _ -> Unit | Err why -> error why;
      _ = case Os.write (Host.brokenPipe Unit) "test" of Err _ -> Unit | _ -> error "broken pipe accepted";
      budget = case T.forMs 2000 of Ok b -> b | Err _ -> error "DNS budget";
      pool = case T.resolverCreate 1 of Ok r -> r | Err _ -> error "DNS pool";
      _ = case T.resolve budget "localhost" 80 pool of Ok _ -> Unit | Err _ -> error "DNS lookup";
      _ = case T.resolverClose pool of Ok _ -> Unit | Err _ -> error "DNS close";
      _ = if Job.run Host.work == "worker complete" then Unit else error "job failed";
      watcher = case Os.watchOpen Unit of Ok id -> id | Err why -> error why;
      _ = case Os.watchArmEvents watcher Nil 3000000 of Ok _ -> Unit | Err why -> error why;
      _ = Host.track Unit;
      _ = spawn (fn child -> Host.park child);
      _ = Sys.sleepUs 20000;
      7
  | ["exec"] -> (case Os.exec ["/bin/false"] of Err _ -> 7 | _ -> 6)
  | _ -> 7.
FPR
cat > "$work/resources.c" <<'C'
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
C
cat > "$work/host.c" <<'C'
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
C

"$fpr" build "$work/main.fpr" --embed --with "$work/resources.c" \
    --link -Wl,-exported_symbol,_embedded_resources_reaped \
    --link -Wl,-exported_symbol,_embedded_in_guest \
    --link -Wl,-exported_symbol,_embedded_leave_guest \
    --link -Wl,-exported_symbol,_embedded_finish_job -o "$work/libEmbedded.dylib"
cc -I machine/unix "$work/host.c" -L "$work" -lEmbedded -Wl,-rpath,@executable_path -o "$work/host"
"$work/host" normal 7
"$work/host" exit 23
"$work/host" panic 1
"$work/host" spawn 7
"$work/host" timeout 7
"$work/host" exec 7
"$work/host" bad-heap 2
"$work/host" resources 7
"$work/host" job-active -3
"$work/host" race 7
"$work/host" dns-active -3
