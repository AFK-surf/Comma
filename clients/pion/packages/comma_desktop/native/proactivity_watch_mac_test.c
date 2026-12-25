/* Native regression test (macOS): the quit's comma_proactivity_watch_shutdown while comma_proactivity_watch_start is held
 * by a volume that does not answer. The shutdown is over at once, the watch's waiter with it, and the start that comes
 * back afterwards starts nothing.
 *
 *   cc -std=gnu11 proactivity_watch_mac_test.c -framework CoreFoundation -framework CoreGraphics \
 *     -framework CoreServices -framework ImageIO -framework Security -framework AppKit -lobjc \
 *     -o <dir>/proactivity_watch_mac_test
 *   <dir>/proactivity_watch_mac_test
 */
#define _DARWIN_C_SOURCE
#include <assert.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static pthread_mutex_t t_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t t_cv = PTHREAD_COND_INITIALIZER;
static int t_hold = 1, t_in = 0;

static char *test_realpath(const char *p, char *out) {
  pthread_mutex_lock(&t_mu);
  t_in = 1;
  pthread_cond_broadcast(&t_cv);
  while (t_hold) pthread_cond_wait(&t_cv, &t_mu);
  pthread_mutex_unlock(&t_mu);
  return realpath(p, out);
}
#define realpath(p, out) test_realpath(p, out)
#include "browser_import_native.c"

static void *start(void *arg) {
  *(int32_t *)arg = comma_proactivity_watch_start("/tmp", "");
  return NULL;
}

int main(void) {
  alarm(20);
  int32_t started = -1;
  pthread_t t;
  assert(pthread_create(&t, NULL, start, &started) == 0);
  pthread_mutex_lock(&t_mu);
  while (!t_in) pthread_cond_wait(&t_cv, &t_mu);
  pthread_mutex_unlock(&t_mu);
  comma_proactivity_watch_shutdown();
  assert(comma_proactivity_watch_wait() == 0);
  pthread_mutex_lock(&t_mu);
  t_hold = 0;
  pthread_cond_broadcast(&t_cv);
  pthread_mutex_unlock(&t_mu);
  assert(pthread_join(t, NULL) == 0);
  assert(started == 0 && g_pw_stream == NULL);
  printf("proactivity_watch_mac_test: ok\n");
  return 0;
}
