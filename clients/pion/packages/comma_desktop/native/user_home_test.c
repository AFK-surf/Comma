/* Native regression test (Linux and macOS): user_home.c's comma_user_home against a stand-in user database. A database
 * that says ERANGE for the buffer sysconf recommends is asked again with a larger one and its home read; one that names
 * no entry, or ERANGE without end, gives none, never a guess.
 *
 *   cc -std=gnu11 -Wall -Wextra -Werror user_home_test.c -o /tmp/user_home_test && /tmp/user_home_test
 */
#include <assert.h>
#include <errno.h>
#include <pwd.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <unistd.h>

static int g_mode = 0; /* 0: ERANGE until 4x the hint; 1: no entry; 2: ERANGE always */
static int g_calls = 0;
static size_t g_hint = 1024;

static int fake_getpwuid_r(uid_t uid, struct passwd *pw, char *buf, size_t n, struct passwd **found) {
  (void)uid;
  g_calls++;
  *found = NULL;
  if (g_mode == 1) return 0;
  if (g_mode == 2 || n < 4 * g_hint) return ERANGE;
  strcpy(buf, "/home/lin");
  memset(pw, 0, sizeof *pw);
  pw->pw_dir = buf;
  *found = pw;
  return 0;
}

#define COMMA_GETPWUID_R fake_getpwuid_r
#include "user_home.c"

int main(void) {
  long hint = sysconf(_SC_GETPW_R_SIZE_MAX);
  g_hint = hint > 0 ? (size_t)hint : 1024;
  int64_t n = 0;

  g_mode = 0;
  g_calls = 0;
  char *s = comma_user_home(&n);
  assert(s && strcmp(s, "/home/lin") == 0 && n == 9 && "ERANGE: asked again with a larger buffer");
  assert(g_calls == 3);
  free(s);

  g_mode = 1;
  s = comma_user_home(&n);
  assert(!s && n == -1 && "no entry: none");

  g_mode = 2;
  g_calls = 0;
  s = comma_user_home(&n);
  assert(!s && n == -1 && "ERANGE without end: none, the asking bounded");
  assert(g_calls < 32);

  printf("user_home_test: ok\n");
  return 0;
}
