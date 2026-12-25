/* A path made real (realpath(3)) within a time, for local_station.pion `ls_realpath_within`: the Electron app's
 * `createRealpathProbe` (file-probes.ts). The path is followed on a thread of this file's own, so a volume that does not
 * answer holds up neither the asker nor the app's end: one that answers too late is left to its thread, its answer
 * dropped. At most RP_THREADS threads, as Node's own pool has; an ask they are all too busy for ends in time as well,
 * and is then never followed. No thread is ever joined. realpath_within_test.c holds its calls. */

#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
char *comma_proactivity_realpath_within(const char *path, int64_t ms, int64_t *out_len) {
  (void)path; (void)ms;
  if (out_len) *out_len = 0;
  return NULL;
}
#else
#include <errno.h>
#include <pthread.h>
#include <string.h>
#include <time.h>

#ifndef RP_REALPATH
#define RP_REALPATH(p) realpath((p), NULL)
#endif
#ifndef RP_CLOCK
#define RP_CLOCK(t) clock_gettime(CLOCK_MONOTONIC, (t))
#endif
#define RP_THREADS 4

typedef struct rp_ask {
  struct rp_ask *next;
  char *path;
  char *real;
  int done; /* answered (`real`, NULL where the path cannot be made real) */
  int left; /* nobody waits for it any more: its thread frees it */
} rp_ask;

static pthread_mutex_t rp_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t rp_work = PTHREAD_COND_INITIALIZER;
static pthread_cond_t rp_answered; /* on the monotonic clock */
static pthread_once_t rp_once = PTHREAD_ONCE_INIT;
static rp_ask *rp_first = NULL; /* not yet taken by a thread, oldest first */
static int rp_waiting = 0;      /* how many are not yet taken */
static int rp_threads = 0;
static int rp_idle = 0;

static void rp_init(void) {
#ifdef __APPLE__
  pthread_cond_init(&rp_answered, NULL); /* (waited on by pthread_cond_timedwait_relative_np) */
#else
  pthread_condattr_t a;
  pthread_condattr_init(&a);
  pthread_condattr_setclock(&a, CLOCK_MONOTONIC);
  pthread_cond_init(&rp_answered, &a);
  pthread_condattr_destroy(&a);
#endif
}

static int64_t rp_now_ns(void) {
  struct timespec t;
  RP_CLOCK(&t);
  return (int64_t)t.tv_sec * 1000000000LL + (int64_t)t.tv_nsec;
}

static void rp_free(rp_ask *a) {
  free(a->path);
  free(a->real);
  free(a);
}

static void *rp_run(void *arg) {
  (void)arg;
  pthread_mutex_lock(&rp_mu);
  for (;;) {
    while (!rp_first) {
      rp_idle++;
      pthread_cond_wait(&rp_work, &rp_mu);
      rp_idle--;
    }
    rp_ask *a = rp_first;
    rp_first = a->next;
    rp_waiting--;
    pthread_mutex_unlock(&rp_mu);
    char *real = RP_REALPATH(a->path);
    pthread_mutex_lock(&rp_mu);
    a->real = real;
    a->done = 1;
    if (a->left) rp_free(a);
    else pthread_cond_broadcast(&rp_answered);
  }
  return NULL;
}

/* (with rp_mu held: one more thread, where the idle ones cannot take all that waits) */
static void rp_staff(void) {
  if (rp_waiting <= rp_idle || rp_threads >= RP_THREADS) return;
  pthread_attr_t at;
  pthread_t t;
  if (pthread_attr_init(&at) != 0) return;
  pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
  if (pthread_create(&t, &at, rp_run, NULL) == 0) rp_threads++;
  pthread_attr_destroy(&at);
}

/* (with rp_mu held: whether `a` was answered before `until`) */
static int rp_wait(rp_ask *a, int64_t until) {
  while (!a->done) {
    int64_t left = until - rp_now_ns();
    if (left <= 0) return 0;
#ifdef __APPLE__
    struct timespec t = { (time_t)(left / 1000000000LL), (long)(left % 1000000000LL) };
    pthread_cond_timedwait_relative_np(&rp_answered, &rp_mu, &t);
#else
    struct timespec t = { (time_t)(until / 1000000000LL), (long)(until % 1000000000LL) };
    pthread_cond_timedwait(&rp_answered, &rp_mu, &t);
#endif
  }
  return 1;
}

/* malloc'ed (free), *out_len its bytes; NULL where the path cannot be made real or not within `ms`. */
char *comma_proactivity_realpath_within(const char *path, int64_t ms, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!path || !path[0]) return NULL;
  rp_ask *a = (rp_ask *)calloc(1, sizeof(rp_ask));
  if (!a) return NULL;
  if (!(a->path = strdup(path))) { free(a); return NULL; }
  pthread_once(&rp_once, rp_init);
  int64_t until = rp_now_ns() + ms * 1000000LL;
  pthread_mutex_lock(&rp_mu);
  rp_ask **end = &rp_first;
  while (*end) end = &(*end)->next;
  *end = a;
  rp_waiting++;
  rp_staff();
  pthread_cond_signal(&rp_work);
  char *real = NULL;
  if (rp_wait(a, until)) {
    real = a->real;
    a->real = NULL;
    rp_free(a);
  } else {
    /* (taken by a thread: freed there. Not taken: never followed) */
    rp_ask **p = &rp_first;
    while (*p && *p != a) p = &(*p)->next;
    if (*p) {
      *p = a->next;
      rp_waiting--;
      rp_free(a);
    } else {
      a->left = 1;
    }
  }
  pthread_mutex_unlock(&rp_mu);
  if (real && out_len) *out_len = (int64_t)strlen(real);
  return real;
}
#endif
