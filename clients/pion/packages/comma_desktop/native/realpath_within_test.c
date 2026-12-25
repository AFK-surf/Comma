/* Native regression test: realpath_within.c on Linux and macOS, its realpath(3) held for as long as the test says.
 *
 * An ask that a path answers is given its real path; one that is held ends in its time and says none, whatever is
 * answered later; no more than RP_THREADS threads are ever made, an ask past them ends in its time and is never
 * followed; once the volume answers again, so do the asks. Last, the process ends while every thread is held.
 *
 *   cc -std=gnu11 -Wall -Wextra -Werror -pthread realpath_within_test.c -o <dir>/realpath_within_test
 *   <dir>/realpath_within_test
 */
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t t_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t t_cv = PTHREAD_COND_INITIALIZER;
static int t_hold = 0, t_in = 0, t_calls = 0;

/* (a path under /held waits while the test holds it) */
static char *test_realpath(const char *p) {
  pthread_mutex_lock(&t_mu);
  t_calls++;
  if (strncmp(p, "/held", 5) == 0) {
    t_in++;
    pthread_cond_broadcast(&t_cv);
    while (t_hold) pthread_cond_wait(&t_cv, &t_mu);
    t_in--;
    pthread_cond_broadcast(&t_cv);
  }
  pthread_mutex_unlock(&t_mu);
  if (strcmp(p, "/none") == 0) return NULL;
  char *out = (char *)malloc(strlen(p) + 6);
  assert(out);
  strcpy(out, "/real");
  strcat(out, p);
  return out;
}

/* (the test's own clock, `t_ahead` seconds on; with rp_mu held, or while nobody asks) */
static int t_ahead = 0;
static void test_clock(struct timespec *t) {
  clock_gettime(CLOCK_MONOTONIC, t);
  t->tv_sec += t_ahead;
}
#define RP_REALPATH(p) test_realpath(p)
#define RP_CLOCK(t) test_clock(t)
#include "realpath_within.c"

#define LONG_MS 20000

static void wait_in(int n) {
  pthread_mutex_lock(&t_mu);
  while (t_in != n) pthread_cond_wait(&t_cv, &t_mu);
  pthread_mutex_unlock(&t_mu);
}

static void hold(int on) {
  pthread_mutex_lock(&t_mu);
  t_hold = on;
  pthread_cond_broadcast(&t_cv);
  pthread_mutex_unlock(&t_mu);
}

static int calls(void) {
  pthread_mutex_lock(&t_mu);
  int n = t_calls;
  pthread_mutex_unlock(&t_mu);
  return n;
}

static void answers(const char *path, const char *want) {
  int64_t n = -1;
  char *r = comma_proactivity_realpath_within(path, LONG_MS, &n);
  if (want) assert(r && strcmp(r, want) == 0 && n == (int64_t)strlen(want));
  else assert(!r && n == 0);
  free(r);
}

static void late(const char *path) {
  int64_t n = -1;
  assert(!comma_proactivity_realpath_within(path, 5, &n) && n == 0);
}

static void *ask_long(void *path) {
  answers((const char *)path, "/real/a");
  return NULL;
}

static void *ask_held(void *path) {
  answers((const char *)path, NULL);
  return NULL;
}

/* a held path: its time is over once its thread (the `n`th held) is in it, however slow the machine */
static void late_held(const char *path, int n) {
  pthread_t t;
  assert(pthread_create(&t, NULL, ask_held, (void *)path) == 0);
  wait_in(n);
  pthread_mutex_lock(&rp_mu);
  t_ahead = 2 * LONG_MS / 1000;
  pthread_cond_broadcast(&rp_answered);
  pthread_mutex_unlock(&rp_mu);
  assert(pthread_join(t, NULL) == 0);
  t_ahead = 0;
}

int main(void) {
  alarm(25);
  answers("/a", "/real/a");
  answers("/none", NULL);
  answers("", NULL);
  assert(rp_threads == 1);

  /* each held path takes a thread, up to four; its asker goes on in its time */
  hold(1);
  const char *held[] = { "/held/1", "/held/2", "/held/3", "/held/4" };
  for (int i = 0; i < RP_THREADS; i++) {
    late_held(held[i], i + 1);
    if (i == 0) answers("/b", "/real/b");
  }
  assert(rp_threads == RP_THREADS);
  int n = calls();
  late("/c");
  late("/d");
  assert(rp_threads == RP_THREADS && rp_first == NULL && rp_waiting == 0);

  /* one still waited for as the volume answers again is answered; those given up are not followed */
  pthread_t t;
  assert(pthread_create(&t, NULL, ask_long, (void *)"/a") == 0);
  hold(0);
  assert(pthread_join(t, NULL) == 0);
  wait_in(0);
  assert(calls() == n + 1);
  answers("/held/1", "/real/held/1");

  /* the process ends with every thread held */
  hold(1);
  for (int i = 0; i < RP_THREADS; i++) late_held(held[i], i + 1);
  printf("realpath_within_test: ok\n");
  return 0;
}
