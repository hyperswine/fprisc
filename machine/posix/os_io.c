/* Shared descriptor I/O for Unix and ESP-IDF VFS/lwIP. */
#include "os_value.h"
#include <fcntl.h>
#include <limits.h>
#ifdef FPR_ESP_IDF
#include <sys/poll.h>
#else
#include <poll.h>
#include <signal.h>
#endif
#include <unistd.h>

/* ---- the reactor: descriptor waits off the harts (overhead plan R2) -------
 * One thread waits in epoll_wait (Linux) or kevent (macOS) for every
 * descriptor an actor is parked on (actors.c fpr_io_wait) and hands each ready
 * one back by its token (fpr_io_fire), which wakes the actor on its hart.
 * Started on the first wait.  A registration is one-shot and is removed by the
 * waiter after it wakes.  Elsewhere hal_io_arm stays the runtime's weak "no
 * reactor" and a read waits in the kernel as it did. */
int fpr_io_wait(int fd, int events);
#if defined(__linux__) && !defined(FPR_ESP_IDF)
#include <sys/epoll.h>
#include <pthread.h>
#include <errno.h>
void fpr_io_fire(uint64_t token);
static int reactor_ep = -1;
static pthread_once_t reactor_once = PTHREAD_ONCE_INIT;
static void *reactor_loop(void *arg) {
  (void)arg;
  struct epoll_event ev[64];
  for (;;) {
    int n = epoll_wait(reactor_ep, ev, 64, -1);
    if (n < 0) {
      if (errno == EINTR) continue;
      fpr_cpanic("reactor: epoll_wait failed");
    }
    for (int i = 0; i < n; i++) fpr_io_fire(ev[i].data.u64);
  }
  return 0;
}
static void reactor_start(void) {
  int ep = epoll_create1(EPOLL_CLOEXEC);
  if (ep < 0) return;
  reactor_ep = ep;
  sigset_t all, old;
  sigfillset(&all); /* the harts' signals stay with the harts */
  pthread_sigmask(SIG_BLOCK, &all, &old);
  pthread_attr_t at;
  pthread_attr_init(&at);
  pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
  pthread_t t;
  if (pthread_create(&t, &at, reactor_loop, 0)) { close(ep); reactor_ep = -1; }
  pthread_attr_destroy(&at);
  pthread_sigmask(SIG_SETMASK, &old, 0);
}
/* 0 = armed; anything else = not (a regular file: EPERM; a descriptor some
 * other actor is already waiting on: EEXIST) */
int hal_io_arm(int fd, int events, uint64_t token) {
  pthread_once(&reactor_once, reactor_start);
  if (reactor_ep < 0) return -1;
  struct epoll_event e;
  e.events = ((events & 1) ? EPOLLIN | EPOLLRDHUP : 0) | ((events & 2) ? EPOLLOUT : 0) | EPOLLONESHOT;
  e.data.u64 = token;
  return epoll_ctl(reactor_ep, EPOLL_CTL_ADD, fd, &e);
}
void hal_io_disarm(int fd) {
  if (reactor_ep >= 0) (void)epoll_ctl(reactor_ep, EPOLL_CTL_DEL, fd, 0);
}
#elif defined(__APPLE__) && !defined(FPR_ESP_IDF)
#include <sys/event.h>
#include <pthread.h>
#include <errno.h>
void fpr_io_fire(uint64_t token);
static int reactor_kq = -1;
#ifdef FPR_POSIX_EMBED
static pthread_t reactor_thread;
static const uintptr_t reactor_stop_ident = 1;
#else
static pthread_once_t reactor_once = PTHREAD_ONCE_INIT;
#endif
static void *reactor_loop(void *arg) {
  (void)arg;
  struct kevent ev[64];
  for (;;) {
    int n = kevent(reactor_kq, 0, 0, ev, 64, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      fpr_cpanic("reactor: kevent failed");
    }
    for (int i = 0; i < n; i++) {
#ifdef FPR_POSIX_EMBED
      if (ev[i].filter == EVFILT_USER && ev[i].ident == reactor_stop_ident) return 0;
#endif
      fpr_io_fire((uint64_t)(uintptr_t)ev[i].udata);
    }
  }
  return 0;
}
static void reactor_start(void) {
  int kq = kqueue();
  if (kq < 0) return;
  (void)fcntl(kq, F_SETFD, FD_CLOEXEC);
#ifdef FPR_POSIX_EMBED
  struct kevent stop;
  EV_SET(&stop, reactor_stop_ident, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, 0);
  if (kevent(kq, &stop, 1, 0, 0, 0) < 0) { close(kq); return; }
#endif
  reactor_kq = kq;
  sigset_t all, old;
  sigfillset(&all); /* the harts' signals stay with the harts */
  pthread_sigmask(SIG_BLOCK, &all, &old);
#ifdef FPR_POSIX_EMBED
  if (pthread_create(&reactor_thread, 0, reactor_loop, 0)) { close(kq); reactor_kq = -1; }
#else
  pthread_attr_t at;
  pthread_attr_init(&at);
  pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
  pthread_t t;
  if (pthread_create(&t, &at, reactor_loop, 0)) { close(kq); reactor_kq = -1; }
  pthread_attr_destroy(&at);
#endif
  pthread_sigmask(SIG_SETMASK, &old, 0);
}
#ifdef FPR_POSIX_EMBED
int fpr_embed_stop_io(void) {
  if (reactor_kq < 0) return 0;
  struct kevent stop;
  EV_SET(&stop, reactor_stop_ident, EVFILT_USER, 0, NOTE_TRIGGER, 0, 0);
  int result;
  do { result = kevent(reactor_kq, &stop, 1, 0, 0, 0); }
  while (result < 0 && errno == EINTR);
  if (result < 0 || pthread_join(reactor_thread, 0)) return -1;
  close(reactor_kq);
  reactor_kq = -1;
  return 0;
}
#endif
int hal_io_arm(int fd, int events, uint64_t token) {
#ifdef FPR_POSIX_EMBED
  if (reactor_kq < 0) reactor_start();
#else
  pthread_once(&reactor_once, reactor_start);
#endif
  if (reactor_kq < 0) return -1;
  struct kevent ev[2];
  int n = 0;
  if (events & 1) EV_SET(&ev[n++], (uintptr_t)fd, EVFILT_READ, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 0, (void *)(uintptr_t)token);
  if (events & 2) EV_SET(&ev[n++], (uintptr_t)fd, EVFILT_WRITE, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 0, (void *)(uintptr_t)token);
  if (!n) return -1;
  return kevent(reactor_kq, ev, n, 0, 0, 0) < 0 ? -1 : 0;
}
void hal_io_disarm(int fd) {
  if (reactor_kq < 0) return;
  struct kevent ev[2];
  EV_SET(&ev[0], (uintptr_t)fd, EVFILT_READ, EV_DELETE, 0, 0, 0);
  EV_SET(&ev[1], (uintptr_t)fd, EVFILT_WRITE, EV_DELETE, 0, 0, 0);
  (void)kevent(reactor_kq, ev, 2, 0, 0, 0);
}
#endif
/* a blocking descriptor with nothing to read yet: park the actor until it has
 * (or until it hangs up), instead of the hart; a non-blocking one keeps its
 * "again" answer */
#if (defined(__linux__) || defined(__APPLE__)) && !defined(FPR_ESP_IDF)
/* descriptors Os.open opened on a regular file (until Os.close): a read of
 * one never waits, so it skips the readiness check (a system call a read).
 * A stale bit -- the descriptor closed some other way and reused -- only
 * makes that read wait in the kernel, as every read did before. */
#include <sys/stat.h>
#define REG_FDS 4096
static uint64_t reg_fd[REG_FDS / 64];
static void reg_note(int fd) {
  struct stat st;
  if (fd < 0 || fd >= REG_FDS) return;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) __atomic_fetch_or(&reg_fd[fd / 64], (uint64_t)1 << (fd % 64), __ATOMIC_RELAXED);
}
static void reg_forget(int fd) {
  if (fd >= 0 && fd < REG_FDS) __atomic_fetch_and(&reg_fd[fd / 64], ~((uint64_t)1 << (fd % 64)), __ATOMIC_RELAXED);
}
static int reg_is(int fd) {
  return fd >= 0 && fd < REG_FDS && (__atomic_load_n(&reg_fd[fd / 64], __ATOMIC_RELAXED) >> (fd % 64)) & 1;
}
#else
static void reg_note(int fd) { (void)fd; }
static void reg_forget(int fd) { (void)fd; }
#endif
static void wait_readable(int fd) {
#if (defined(__linux__) || defined(__APPLE__)) && !defined(FPR_ESP_IDF)
  if (reg_is(fd)) return;
  struct pollfd p = {fd, POLLIN, 0};
  int r;
  do r = poll(&p, 1, 0); while (r < 0 && errno == EINTR);
  if (r != 0) return; /* ready, or poll's own error: the read reports it */
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0 || (flags & O_NONBLOCK)) return;
  (void)fpr_io_wait(fd, 1);
#else
  (void)fd;
#endif
}

#ifdef FPR_POSIX_EMBED
/* Raw POSIX descriptors may move between actors. The session owns them
 * until explicit close or transfer to a checked native handle. */
static int *session_fds;
static size_t session_fds_count, session_fds_capacity;

int fpr_embed_track_fd(int fd) {
  if (session_fds_count == session_fds_capacity) {
    size_t cap = session_fds_capacity ? session_fds_capacity * 2 : 16;
    int *fds = realloc(session_fds, cap * sizeof *fds);
    if (!fds) { close(fd); errno = ENOMEM; return -1; }
    session_fds = fds;
    session_fds_capacity = cap;
  }
  session_fds[session_fds_count++] = fd;
  return fd;
}

void fpr_embed_forget_fd(int fd) {
  for (size_t i = 0; i < session_fds_count; ++i)
    if (session_fds[i] == fd) {
      session_fds[i] = session_fds[--session_fds_count];
      return;
    }
}

void fpr_embed_close_fds(void) {
  while (session_fds_count) {
    int fd = session_fds[--session_fds_count];
    reg_forget(fd);
    close(fd);
  }
  free(session_fds);
  session_fds = 0;
  session_fds_capacity = 0;
}
#endif

/* ---- streams: a file or a socket is a descriptor ------------------------- */
static V h_open(V pathv, V modev) {
  char *path = os_cstr(pathv, "Os.open: the path is not a String");
  char *mode = os_cstr(modev, "Os.open: the mode is not a String");
  int flags = !strcmp(mode, "r") ? O_RDONLY
            : !strcmp(mode, "w") ? O_WRONLY | O_CREAT | O_TRUNC
            : !strcmp(mode, "a") ? O_WRONLY | O_CREAT | O_APPEND
            : !strcmp(mode, "rw") ? O_RDWR | O_CREAT
            : !strcmp(mode, "x") ? O_WRONLY | O_CREAT | O_EXCL : -1;
  V r;
  if (flags < 0) r = os_err("mode must be \"r\", \"w\", \"a\", \"rw\" or \"x\"");
  else {
    int fd = open(path, flags | O_CLOEXEC, 0666);
    if (fd >= 0) {
      fd = fpr_embed_track_fd(fd);
      if (fd >= 0) reg_note(fd);
    }
    r = fd < 0 ? os_errno() : os_ok(TAG(fd));
  }
  free(path); free(mode);
  return r;
}
FPR_FN_CSTACK(fpr_g_Os_x2eopen, h_open, 2);

/* Is there something to read (or an end of stream to learn of)?  Answers one
 * of the two STATIC booleans: waiting for a quiet socket allocates nothing, so
 * an idle session costs no memory however long it idles.  (Os.read used to be
 * the poll: it allocated its 64 KiB String BEFORE finding there was nothing,
 * and 600 idle sessions made gigabytes of garbage a second.) */
static V h_ready(V fdv) {
  struct pollfd p = {want_fd(fdv, "Os.ready: the stream is not an Int"), POLLIN, 0};
  int r = poll(&p, 1, 0);
  return (r > 0 || (r < 0 && errno != EINTR)) ? V_TRUE : V_FALSE;
}
FPR_FN(fpr_g_Os_x2eready, h_ready, 1);

/* Directional zero-time readiness; no retry/deadline policy lives here.
 * Static successful results keep quiet readiness checks allocation-free. */
static const struct { hdr_t h; V value; } ready_yes = {{T_RESULT, 0}, V_TRUE};
static const struct { hdr_t h; V value; } ready_no = {{T_RESULT, 0}, V_FALSE};
static V h_ready_for(V fdv, V maskv) {
  int fd = want_fd(fdv, "Os.readyFor: descriptor must be an Int");
  if (UNTAG(fdv) < 0 || UNTAG(fdv) > INT_MAX) return os_err("descriptor outside host range");
  if (!ISINT(maskv) || UNTAG(maskv) < 1 || UNTAG(maskv) > 3)
    return os_err("readiness mask must be 1, 2 or 3");
  int mask = (int)UNTAG(maskv);
  struct pollfd p = {fd, (short)(((mask & 1) ? POLLIN : 0) | ((mask & 2) ? POLLOUT : 0)), 0};
  int r = poll(&p, 1, 0);
  if (r < 0) return errno == EINTR ? (V)&ready_no : os_errno();
  if (p.revents & POLLNVAL) return os_err("invalid descriptor");
  return r > 0 ? (V)&ready_yes : (V)&ready_no;
}
FPR_FN(fpr_g_Os_x2ereadyFor, h_ready_for, 2);

/* ONE system call for every descriptor a server is waiting on (std/poller.fpr).
 * Nothing ready answers the static Nil: an idle server's poller allocates
 * nothing.  A descriptor that has gone bad counts as ready -- its reader will
 * learn why from the read. */
static V h_poll(V fdsv) {
  size_t n = 0;
  for (V c = fdsv; ISPTR(c) && TID(c) == T_LIST && ((hdr_t *)c)->var == 1; c = ((V *)((char *)c + 8))[1]) n++;
  if (!n) return V_NIL;
  struct pollfd small[64], *p = n <= 64 ? small : malloc(n * sizeof *p);
  if (!p) fpr_cpanic("out of memory");
  size_t i = 0;
  for (V c = fdsv; i < n; c = ((V *)((char *)c + 8))[1]) {
    V f = ((V *)((char *)c + 8))[0];
    p[i].fd = ISINT(f) ? (int)UNTAG(f) : -1;
    p[i].events = POLLIN;
    p[i++].revents = 0;
  }
  V out = V_NIL;
  if (poll(p, (nfds_t)n, 0) > 0)
    for (i = n; i-- > 0;)
      if (p[i].revents) out = os_cons(TAG(p[i].fd), out);
  if (p != small) free(p);
  return out;
}
FPR_FN(fpr_g_Os_x2epoll, h_poll, 1);

static V h_read(V fdv, V nv) {
  int fd = want_fd(fdv, "Os.read: the stream is not an Int");
  sw n = ISINT(nv) ? UNTAG(nv) : 0;
  if (n <= 0) return os_ok(os_str("", 0));
  hal_console_flush(); /* what was printed is out before the program waits for input */
  char small[4096], *buf = small;
#ifdef FPR_POSIX_EMBED
  fpr_resource_t scratch;
  int tracked = 0;
#endif
  if ((size_t)n > sizeof small) {
    buf = malloc((size_t)n);
    if (!buf) return os_err("out of memory");
#ifdef FPR_POSIX_EMBED
    tracked = fpr_actor_resource_add(&scratch, free, buf);
#endif
  }
  wait_readable(fd);
  ssize_t r;
  do r = read(fd, buf, (size_t)n); while (r < 0 && errno == EINTR);
  V out = r < 0 ? os_again_or_errno() : os_ok(os_str(buf, (uw)r));
#ifdef FPR_POSIX_EMBED
  if (tracked) fpr_actor_resource_remove(&scratch);
#endif
  if (buf != small) free(buf);
  return out;
}
FPR_FN_CSTACK(fpr_g_Os_x2eread, h_read, 2);

#ifdef FPR_POSIX_EMBED
/* Suppress only this worker's SIGPIPE. The embedding host retains its
 * signal disposition and any signal pending before the write. */
static ssize_t embed_write(int fd, const void *bytes, size_t size) {
  sigset_t pipe, previous, pending;
  sigemptyset(&pipe);
  sigaddset(&pipe, SIGPIPE);
  int error = pthread_sigmask(SIG_BLOCK, &pipe, &previous);
  if (error) { errno = error; return -1; }
  int was_pending = sigpending(&pending) == 0 && sigismember(&pending, SIGPIPE) == 1;
  ssize_t result;
  do result = write(fd, bytes, size); while (result < 0 && errno == EINTR);
  int saved = errno;
  if (result < 0 && saved == EPIPE && !was_pending &&
      sigpending(&pending) == 0 && sigismember(&pending, SIGPIPE) == 1) {
    int signal_number;
    (void)sigwait(&pipe, &signal_number);
  }
  pthread_sigmask(SIG_SETMASK, &previous, NULL);
  errno = saved;
  return result;
}
#endif

static V h_write(V fdv, V datav) {
  int fd = want_fd(fdv, "Os.write: the stream is not an Int");
  if (ISINT(datav) || TID(datav) != T_STR) fpr_cpanic("Os.write: the data is not a String");
  const str_t *d = (const str_t *)datav;
#if !defined(FPR_ESP_IDF) && !defined(FPR_POSIX_EMBED)
  signal(SIGPIPE, SIG_IGN); /* a peer that has gone is an Err, not our death */
#endif
  hal_console_flush(); /* printed lines first: a raw write to descriptor 1 follows them */
#ifdef FPR_POSIX_EMBED
  ssize_t r = embed_write(fd, d->bytes, d->len);
#else
  ssize_t r;
  do r = write(fd, d->bytes, d->len); while (r < 0 && errno == EINTR);
#endif
  return r < 0 ? os_again_or_errno() : os_ok(TAG((sw)r));
}
FPR_FN_CSTACK(fpr_g_Os_x2ewrite, h_write, 2);

static V h_seek(V fdv, V offv) {
  off_t at = lseek(want_fd(fdv, "Os.seek: the stream is not an Int"), (off_t)UNTAG(offv), SEEK_SET);
  return at < 0 ? os_errno() : os_ok(TAG((sw)at));
}
FPR_FN_CSTACK(fpr_g_Os_x2eseek, h_seek, 2);

static V h_close(V fdv) {
  int fd = want_fd(fdv, "Os.close: the stream is not an Int");
  reg_forget(fd);
  fpr_embed_forget_fd(fd);
  return os_unit_or_errno(close(fd));
}
FPR_FN_CSTACK(fpr_g_Os_x2eclose, h_close, 1);

/* Os.sync: the descriptor's data and size on the device (fsync; on macOS
 * F_FULLFSYNC, since its fsync stops at the drive's cache). */
static V h_sync(V fdv) {
  int fd = want_fd(fdv, "Os.sync: the stream is not an Int");
  int r;
#ifdef F_FULLFSYNC
  do r = fcntl(fd, F_FULLFSYNC); while (r < 0 && errno == EINTR);
  if (r < 0 && (errno == ENOTSUP || errno == EINVAL || errno == ENOTTY)) {
    do r = fsync(fd); while (r < 0 && errno == EINTR);
  }
#else
  do r = fsync(fd); while (r < 0 && errno == EINTR);
#endif
  return os_unit_or_errno(r);
}
FPR_FN_CSTACK(fpr_g_Os_x2esync, h_sync, 1);
