/* Checked native identity and lifetime; no transfer/retry/protocol policy. */
#include "os_owned.h"
#include <time.h>
static pthread_mutex_t owned_mu = PTHREAD_MUTEX_INITIALIZER;
static fpr_owned_t *owned;
static uw serial;
static void owned_death(void *arg) {
  fpr_owned_t *r = arg;
  pthread_mutex_lock(&owned_mu);
  for (fpr_owned_t **p = &owned; *p; p = &(*p)->next)
    if (*p == r) { *p = r->next; break; }
  pthread_mutex_unlock(&owned_mu);
  r->destroy(r->data, r->fd);
  free(r);
}
uw fpr_owned_add(int kind, int fd, void *data, void (*destroy)(void *, int)) {
  fpr_owned_t *r = calloc(1, sizeof *r);
  if (!r) return 0;
  r->kind = kind; r->fd = fd; r->data = data; r->destroy = destroy;
  r->owner = fpr_hart() ? fpr_hart()->current : 0;
  if (!fpr_actor_resource_add(&r->resource, owned_death, r)) { free(r); return 0; }
  pthread_mutex_lock(&owned_mu);
  for (fpr_owned_t *p = owned; p; p = p->next)
    if (fd >= 0 && p->fd == fd) {
      pthread_mutex_unlock(&owned_mu);
      fpr_actor_resource_remove(&r->resource); free(r); return 0;
    }
  if (serial >= (uw)INTPTR_MAX / 2) {
    pthread_mutex_unlock(&owned_mu);
    fpr_actor_resource_remove(&r->resource); free(r); return 0;
  }
  r->id = ++serial; r->next = owned; owned = r;
  pthread_mutex_unlock(&owned_mu);
  return r->id; /* IDs never reuse, even when native allocations/descriptors do */
}
fpr_owned_t *fpr_owned_lock(V id, int kind, int shared, const char **why) {
  pthread_mutex_lock(&owned_mu);
  fpr_owned_t *r = owned;
  while (r && (!ISINT(id) || r->id != (uw)UNTAG(id))) r = r->next;
  if (!r || r->kind != kind) *why = "closed";
  else if (!shared && r->owner != (fpr_hart() ? fpr_hart()->current : 0)) *why = "wrong owner";
  else return r;
  pthread_mutex_unlock(&owned_mu); return 0;
}
void fpr_owned_unlock(void) { pthread_mutex_unlock(&owned_mu); }
int fpr_owned_take(V id, int kind, int *fd, void **data, const char **why) {
  fpr_owned_t *r = fpr_owned_lock(id, kind, 0, why);
  if (!r) return 0;
  for (fpr_owned_t **p = &owned; *p; p = &(*p)->next)
    if (*p == r) { *p = r->next; break; }
  fpr_actor_resource_remove(&r->resource);
  *fd = r->fd; *data = r->data;
  fpr_owned_unlock(); free(r); return 1;
}
int fpr_owned_close(V id, int kind, const char **why) {
  fpr_owned_t *r = fpr_owned_lock(id, kind, 0, why);
  if (!r) return 0;
  void (*destroy)(void *, int) = r->destroy;
  fpr_owned_unlock();
  int fd; void *data;
  if (!fpr_owned_take(id, kind, &fd, &data, why)) return 0;
  destroy(data, fd); return 1;
}

#ifdef FPR_POSIX_EMBED
typedef struct worker {
  struct worker *next;
  pthread_t thread;
  void *(*run)(void *);
  void *arg;
  int done;
} worker_t;

static pthread_mutex_t worker_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t worker_cv = PTHREAD_COND_INITIALIZER;
static worker_t *workers;

static void worker_done(void *arg) {
  worker_t *w = arg;
  pthread_mutex_lock(&worker_mu);
  w->done = 1;
  pthread_cond_signal(&worker_cv);
  pthread_mutex_unlock(&worker_mu);
}

static void *worker_run(void *arg) {
  worker_t *w = arg;
  pthread_cleanup_push(worker_done, w);
  w->run(w->arg);
  pthread_cleanup_pop(1);
  return NULL;
}

/* Only the guest hart modifies the list. A completed worker never needs the
 * mutex again, so joining under it also covers native thread exit cleanup. */
static int reap_workers(void) {
  for (worker_t **p = &workers; *p;) {
    worker_t *w = *p;
    if (!w->done) { p = &w->next; continue; }
    if (pthread_join(w->thread, NULL)) return -1;
    *p = w->next;
    free(w);
  }
  return 0;
}

int fpr_owned_worker(pthread_attr_t *attr, void *(*run)(void *), void *arg) {
  int error = pthread_attr_setdetachstate(attr, PTHREAD_CREATE_JOINABLE);
  if (error) return error;
  worker_t *w = calloc(1, sizeof *w);
  if (!w) return ENOMEM;
  w->run = run;
  w->arg = arg;
  pthread_mutex_lock(&worker_mu);
  error = reap_workers() ? EIO : pthread_create(&w->thread, attr, worker_run, w);
  if (!error) { w->next = workers; workers = w; }
  pthread_mutex_unlock(&worker_mu);
  if (error) free(w);
  return error;
}

/* Resource destructors have already signalled workers that support
 * cancellation. A stuck native call leaves this instance unrestartable. */
int fpr_embed_stop_owned_workers(void) {
  const uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 1000000000;
  pthread_mutex_lock(&worker_mu);
  int status = reap_workers();
  while (!status && workers) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (now >= deadline) { status = -1; break; }
    uint64_t remaining = deadline - now;
    struct timespec wait = {(time_t)(remaining / 1000000000), (long)(remaining % 1000000000)};
    int result = pthread_cond_timedwait_relative_np(&worker_cv, &worker_mu, &wait);
    status = result && result != ETIMEDOUT ? -1 : reap_workers();
  }
  pthread_mutex_unlock(&worker_mu);
  return status;
}
#endif
