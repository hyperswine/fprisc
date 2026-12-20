/* Private wake transport. Called with the watcher mutex held after opening. */
#ifndef FPR_WATCH_WAKE_H
#define FPR_WATCH_WAKE_H
static int watch_wake_open(int fds[2]) {
  if (pipe(fds)) return -1;
  for (int i = 0; i < 2; i++) {
    int flags = fcntl(fds[i], F_GETFL);
    if (flags < 0 || fcntl(fds[i], F_SETFL, flags | O_NONBLOCK) < 0 ||
        fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0) {
      int saved = errno; close(fds[0]); close(fds[1]); errno = saved; return -1;
    }
  }
  return 0;
}
static void watch_wake_close(int fds[2]) { close(fds[0]); close(fds[1]); }
static void watch_wake_signal(int fds[2]) {
  char byte = 1; ssize_t n;
  do n = write(fds[1], &byte, 1); while (n < 0 && errno == EINTR);
  /* Full means a wake is already pending. */
  if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) fpr_cpanic("watcher pipe write failed");
}
static void watch_wake_drain(int fds[2]) {
  char bytes[64]; ssize_t n;
  do n = read(fds[0], bytes, sizeof bytes); while (n > 0 || (n < 0 && errno == EINTR));
}
#endif
