// The person's home, as the system's account says it (Electron's `app.getPath("home")`, Chromium's DIR_HOME), for
// local_station.pion `system_user_home`. Windows: SHGetKnownFolderPath(FOLDERID_Profile) (Chromium:
// SHGetFolderPath(CSIDL_PROFILE), the same folder); elsewhere the account's home in the user database
// (getpwuid_r(getuid()): what macOS's NSHomeDirectory gives a program that is not sandboxed, whatever HOME says), its
// buffer grown while the database says it is too small (ERANGE). UTF-8, malloc'ed (comma_browser_free, which is free);
// NULL, *out_len -1, when it names none. user_home_test.c runs it against a stand-in user database.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#include <shlobj.h>

void *comma_user_home(int64_t *out_len) {
  *out_len = -1;
  PWSTR wide = NULL;
  char *out = NULL;
  if (SUCCEEDED(SHGetKnownFolderPath(&FOLDERID_Profile, 0, NULL, &wide)) && wide) {
    int n = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
    out = n > 1 ? (char *)malloc((size_t)n) : NULL;
    if (out && WideCharToMultiByte(CP_UTF8, 0, wide, -1, out, n, NULL, NULL) == n) {
      *out_len = (int64_t)(n - 1);
    } else {
      free(out);
      out = NULL;
    }
  }
  CoTaskMemFree(wide);
  return out;
}
#else
#include <errno.h>
#include <pwd.h>
#include <unistd.h>

#ifndef COMMA_GETPWUID_R
#define COMMA_GETPWUID_R getpwuid_r
#endif

// (no growing once the buffer is this large: a user database entry is never near it)
#define COMMA_USER_HOME_MAX_BUF (1024 * 1024)

void *comma_user_home(int64_t *out_len) {
  *out_len = -1;
  long hint = sysconf(_SC_GETPW_R_SIZE_MAX);
  size_t cap = hint > 0 ? (size_t)hint : 1024;
  char *out = NULL;
  for (;;) {
    char *buf = (char *)malloc(cap);
    if (!buf) return NULL;
    struct passwd pw;
    struct passwd *found = NULL;
    int rc = COMMA_GETPWUID_R(getuid(), &pw, buf, cap, &found);
    if (rc == ERANGE && cap < COMMA_USER_HOME_MAX_BUF) {
      free(buf);
      cap *= 2;
      continue;
    }
    if (rc == 0 && found && found->pw_dir && found->pw_dir[0]) {
      size_t n = strlen(found->pw_dir);
      out = (char *)malloc(n + 1);
      if (out) {
        memcpy(out, found->pw_dir, n + 1);
        *out_len = (int64_t)n;
      }
    }
    free(buf);
    return out;
  }
}
#endif
