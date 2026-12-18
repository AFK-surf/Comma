/* Native regression test: user_home.c on the system it is built for.
 *
 * Linux and macOS: comma_user_home against a stand-in user database. A database that says ERANGE for the buffer sysconf
 * recommends is asked again with a larger one and its home read; one that names no entry, or ERANGE without end, gives
 * none, never a guess. Then the canonical Downloads directory and the download slot check on a temporary directory.
 *
 * Windows: the system's Downloads read on a bare thread (COM set up there) and in another apartment; the canonical
 * Downloads directory an INVAR_DOWNLOADS_DIR override gives (the long, final path; nothing for
 * a relative, missing or file path, never the person's own Downloads; its old name MBUI_DOWNLOADS_DIR read only where
 * the new one is not set, never over it) and the download slot check (a file or a
 * directory takes it, only a missing name leaves it free; a path that cannot be looked at is taken).
 *
 *   cc -std=gnu11 -Wall -Wextra -Werror user_home_test.c -o /tmp/user_home_test && /tmp/user_home_test
 *   x86_64-w64-mingw32-gcc -std=gnu11 -Wall -Wextra -Werror user_home_test.c -lshell32 -lole32 -o user_home_test.exe
 */
#if defined(_WIN32)
#include <assert.h>
#include <stdio.h>
#include <wchar.h>

#include "user_home.c"

static char *utf8(const wchar_t *w) {
  int64_t n = 0;
  char *s = home_utf8(w, &n);
  assert(s && n == (int64_t)strlen(s));
  return s;
}

static void set_override(const wchar_t *value) {
  assert(_wputenv_s(L"INVAR_DOWNLOADS_DIR", value) == 0);
}

// (the override's old name, read only where INVAR_DOWNLOADS_DIR is not set; "" removes it)
static void set_old_override(const wchar_t *value) {
  assert(_wputenv_s(L"MBUI_DOWNLOADS_DIR", value) == 0);
}

// (the directory's final DOS path, as the system resolves it: a short 8.3 name, a junction or a drive letter's case
// in TEMP read the way the implementation reads them)
static char *final_path(const wchar_t *dir) {
  HANDLE h = CreateFileW(dir, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                         OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  assert(h != INVALID_HANDLE_VALUE);
  wchar_t buf[MAX_PATH + 8];
  DWORD len = GetFinalPathNameByHandleW(h, buf, MAX_PATH + 8, VOLUME_NAME_DOS);
  assert(CloseHandle(h));
  assert(len > 4 && len < MAX_PATH + 8 && !wcsncmp(buf, L"\\\\?\\", 4));
  return utf8(buf + 4);
}

// (no override: the system's Downloads, read on a thread of its own as the download worker's is, COM not set up)
static DWORD WINAPI system_downloads(void *out) {
  int64_t n = 0;
  *(char **)out = comma_canonical_downloads_dir(&n);
  return *(char **)out && n == (int64_t)strlen(*(char **)out) ? 0 : 1;
}

static char *system_downloads_on_thread(void) {
  char *got = NULL;
  HANDLE t = CreateThread(NULL, 0, system_downloads, &got, 0, NULL);
  assert(t && WaitForSingleObject(t, 30000) == WAIT_OBJECT_0);
  DWORD rc = 1;
  assert(GetExitCodeThread(t, &rc) && CloseHandle(t));
  assert(rc == 0 && got && "a fresh thread reads the system's Downloads");
  return got;
}

int main(void) {
  set_override(L"");
  char *fresh = system_downloads_on_thread();
  wchar_t wide[MAX_PATH];
  assert(MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, fresh, -1, wide, MAX_PATH));
  DWORD attrs = GetFileAttributesW(wide);
  assert(attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY));
  // (a thread already in the multithreaded apartment keeps it and gets the same folder)
  assert(SUCCEEDED(CoInitializeEx(NULL, COINIT_MULTITHREADED)));
  int64_t mta_n = 0;
  char *mta = comma_canonical_downloads_dir(&mta_n);
  assert(mta && !strcmp(mta, fresh) && "the same folder in another apartment");
  CoUninitialize();
  free(mta);
  free(fresh);

  wchar_t temp[MAX_PATH], dir[MAX_PATH], slashed[MAX_PATH], path[MAX_PATH];
  DWORD temp_len = GetTempPathW(MAX_PATH, temp);
  assert(temp_len > 0 && temp_len < MAX_PATH);
  assert(swprintf(dir, MAX_PATH, L"%lscomma-home-%lu", temp, (unsigned long)GetCurrentProcessId()) > 0);
  assert(CreateDirectoryW(dir, NULL));
  char *want = final_path(dir);
  int64_t n = 0;

  set_override(dir);
  char *s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, want) && n == (int64_t)strlen(want) && "the override, canonical");
  free(s);
  wcscpy(slashed, dir);
  for (wchar_t *c = slashed; *c; c++) if (*c == L'\\') *c = L'/';
  set_override(slashed);
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, want) && "forward slashes, the same directory");
  free(s);

  // (the old name where the new one is not set; the new one, where set, wins over it)
  set_override(L"");
  set_old_override(dir);
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, want) && "MBUI_DOWNLOADS_DIR where INVAR_DOWNLOADS_DIR is not set");
  free(s);
  set_override(L"Downloads");
  assert(!comma_canonical_downloads_dir(&n) && n == -1 && "INVAR_DOWNLOADS_DIR wins over MBUI_DOWNLOADS_DIR");
  set_old_override(L"");

  set_override(L"Downloads");
  assert(!comma_canonical_downloads_dir(&n) && n == -1 && "a relative override: none, never the person's Downloads");
  assert(swprintf(path, MAX_PATH, L"%ls\\missing", dir) > 0);
  set_override(path);
  assert(!comma_canonical_downloads_dir(&n) && n == -1 && "a missing override: none");

  char *missing = utf8(path);
  assert(comma_download_slot_taken(missing) == 0 && "a missing name is free");
  assert(CreateDirectoryW(path, NULL));
  assert(comma_download_slot_taken(missing) == 1 && "a directory takes it");
  assert(RemoveDirectoryW(path));
  HANDLE f = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
  assert(f != INVALID_HANDLE_VALUE && CloseHandle(f));
  assert(comma_download_slot_taken(missing) == 1 && "a file takes it");
  assert(!comma_canonical_downloads_dir(&n) && n == -1 && "a file override: none");
  char *under_file = malloc(strlen(missing) + sizeof "\\report.pdf");
  assert(under_file);
  strcat(strcpy(under_file, missing), "\\report.pdf");
  assert(comma_download_slot_taken(under_file) == 1 && "under a file: not a free slot");
  assert(DeleteFileW(path));
  assert(comma_download_slot_taken("") == 1 && comma_download_slot_taken(NULL) == 1);
  assert(comma_download_slot_taken("C:\\\xff\xfe.pdf") == 1 && "not UTF-8: taken");
  char *too_long = malloc(MAX_PATH + 16);
  assert(too_long);
  memset(too_long, 'a', MAX_PATH + 15);
  too_long[0] = 'C'; too_long[1] = ':'; too_long[2] = '\\';
  too_long[MAX_PATH + 15] = 0;
  assert(comma_download_slot_taken(too_long) == 1 && "past MAX_PATH: taken");

  free(too_long);
  free(under_file);
  free(missing);
  free(want);
  set_override(L"");
  assert(RemoveDirectoryW(dir));
  printf("user_home_test: ok\n");
  return 0;
}
#else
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
static const char *g_home = "/home/lin";

static int fake_getpwuid_r(uid_t uid, struct passwd *pw, char *buf, size_t n, struct passwd **found) {
  (void)uid;
  g_calls++;
  *found = NULL;
  if (g_mode == 1) return 0;
  if (g_mode == 2 || n < 4 * g_hint) return ERANGE;
  strcpy(buf, g_home);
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

  char tmp[] = "/tmp/comma-home-XXXXXX";
  assert(mkdtemp(tmp));
  char downloads[128], link[128];
  snprintf(downloads, sizeof downloads, "%s/Downloads", tmp);
  snprintf(link, sizeof link, "%s/redirected", tmp);
  assert(setenv("HOME", tmp, 1) == 0 && unsetenv("INVAR_DOWNLOADS_DIR") == 0 && unsetenv("MBUI_DOWNLOADS_DIR") == 0);
  s = comma_canonical_downloads_dir(&n);
  char *real = realpath(downloads, NULL);
  assert(s && real && !strcmp(s, real) && n == (int64_t)strlen(real));
  free(s);
  assert(symlink(downloads, link) == 0 && setenv("INVAR_DOWNLOADS_DIR", link, 1) == 0);
  assert(setenv("HOME", "relative", 1) == 0);
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, real) && n == (int64_t)strlen(real));
  free(s);
  // (the old name, MBUI_DOWNLOADS_DIR, where the new one is not set at all)
  assert(unsetenv("INVAR_DOWNLOADS_DIR") == 0 && setenv("MBUI_DOWNLOADS_DIR", link, 1) == 0);
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, real) && "MBUI_DOWNLOADS_DIR where INVAR_DOWNLOADS_DIR is not set");
  free(s);
  // (the new name, where set, wins over the old one: even set empty, which leaves the default, never the old name's)
  assert(setenv("INVAR_DOWNLOADS_DIR", "relative", 1) == 0);
  assert(!comma_canonical_downloads_dir(&n) && n == -1 && "INVAR_DOWNLOADS_DIR wins over MBUI_DOWNLOADS_DIR");
  assert(setenv("INVAR_DOWNLOADS_DIR", "", 1) == 0 && setenv("MBUI_DOWNLOADS_DIR", "relative", 1) == 0);
  assert(setenv("HOME", tmp, 1) == 0);
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, real) && "INVAR_DOWNLOADS_DIR set empty: the default, not MBUI_DOWNLOADS_DIR");
  free(s);
  assert(unsetenv("MBUI_DOWNLOADS_DIR") == 0 && setenv("HOME", "relative", 1) == 0);
  assert(setenv("INVAR_DOWNLOADS_DIR", link, 1) == 0);
  assert(unlink(link) == 0);
  assert(!comma_canonical_downloads_dir(&n) && n == -1);
  assert(setenv("INVAR_DOWNLOADS_DIR", "relative", 1) == 0);
  assert(!comma_canonical_downloads_dir(&n) && n == -1);
  assert(unsetenv("INVAR_DOWNLOADS_DIR") == 0 && unsetenv("HOME") == 0);
  g_mode = 1;
  assert(!comma_canonical_downloads_dir(&n) && n == -1);
  g_mode = 0;
  g_home = tmp;
  s = comma_canonical_downloads_dir(&n);
  assert(s && !strcmp(s, real));
  free(s);
  free(real);
  assert(comma_download_slot_taken(downloads) == 1);
  assert(rmdir(downloads) == 0);
  assert(comma_download_slot_taken(downloads) == 0);
  assert(symlink(downloads, link) == 0);
  assert(comma_download_slot_taken(link) == 1 && "dangling link");
  assert(unlink(link) == 0);
  FILE *file = fopen(downloads, "w");
  assert(file && fclose(file) == 0);
  assert(comma_download_slot_taken(downloads) == 1);
  assert(comma_download_slot_taken("/dev/null/report.pdf") == 1 && "ENOTDIR is not a free slot");
  assert(!comma_canonical_downloads_dir(&n) && n == -1);
  assert(unlink(downloads) == 0 && rmdir(tmp) == 0);

  printf("user_home_test: ok\n");
  return 0;
}
#endif
