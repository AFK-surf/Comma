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
#include <wchar.h>

static char *home_utf8(const wchar_t *wide, int64_t *out_len) {
  int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, -1, NULL, 0, NULL, NULL);
  char *out = n > 1 ? (char *)malloc((size_t)n) : NULL;
  if (!out || WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide, -1, out, n, NULL, NULL) != n) {
    free(out);
    return NULL;
  }
  *out_len = n - 1;
  return out;
}

void *comma_user_home(int64_t *out_len) {
  *out_len = -1;
  PWSTR wide = NULL;
  char *out = NULL;
  if (SUCCEEDED(SHGetKnownFolderPath(&FOLDERID_Profile, 0, NULL, &wide)) && wide) {
    out = home_utf8(wide, out_len);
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

// The browser can only publish into an existing, canonical directory. A test override
// must itself be absolute. Never fall through to the person's files on a bad override.
#if defined(_WIN32)
static int drive_path(const wchar_t *p) {
  return ((p[0] >= L'A' && p[0] <= L'Z') || (p[0] >= L'a' && p[0] <= L'z')) &&
         p[1] == L':' && (p[2] == L'\\' || p[2] == L'/');
}

void *comma_canonical_downloads_dir(int64_t *out_len) {
  *out_len = -1;
  // (INVAR_DOWNLOADS_DIR; MBUI_DOWNLOADS_DIR is its old name, read only where the new one is not set at all, as Invar's
  // invar_getenv does)
  const wchar_t *path = _wgetenv(L"INVAR_DOWNLOADS_DIR");
  if (!path) path = _wgetenv(L"MBUI_DOWNLOADS_DIR");
  PWSTR known = NULL;
  wchar_t *fallback = NULL;
  if (!path || !*path) {
    // (it runs on the download worker's thread, which nothing else gives COM: a redirected or OneDrive Downloads is
    // read through it. A thread already in another apartment keeps it)
    HRESULT com = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    HRESULT found = SHGetKnownFolderPath(&FOLDERID_Downloads, KF_FLAG_CREATE, NULL, &known);
    if (com == S_OK || com == S_FALSE) CoUninitialize();
    if (SUCCEEDED(found) && known) {
      path = known;
    } else {
      const wchar_t *profile = _wgetenv(L"USERPROFILE");
      if (profile && drive_path(profile)) {
        size_t n = wcslen(profile);
        fallback = malloc(n * sizeof(wchar_t) + sizeof L"\\Downloads");
        if (fallback) {
          wmemcpy(fallback, profile, n);
          memcpy(fallback + n, L"\\Downloads", sizeof L"\\Downloads");
          CreateDirectoryW(fallback, NULL);
        }
      }
      path = fallback;
    }
  }
  HANDLE h = path && drive_path(path)
    ? CreateFileW(path, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                  NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL)
    : INVALID_HANDLE_VALUE;
  CoTaskMemFree(known);
  free(fallback);
  if (h == INVALID_HANDLE_VALUE) return NULL;

  BY_HANDLE_FILE_INFORMATION info;
  char *out = NULL;
  if (GetFileInformationByHandle(h, &info) && (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
    DWORD cap = GetFinalPathNameByHandleW(h, NULL, 0, VOLUME_NAME_DOS);
    wchar_t *final = cap ? malloc(cap * sizeof(wchar_t)) : NULL;
    DWORD len = final ? GetFinalPathNameByHandleW(h, final, cap, VOLUME_NAME_DOS) : 0;
    if (len && len < cap && !wcsncmp(final, L"\\\\?\\", 4) && drive_path(final + 4)) {
      out = home_utf8(final + 4, out_len);
    }
    free(final);
  }
  CloseHandle(h);
  return out;
}
#else
#include <sys/stat.h>

void *comma_canonical_downloads_dir(int64_t *out_len) {
  *out_len = -1;
  const char *path = getenv("INVAR_DOWNLOADS_DIR");  // (its old name where it is not set at all, as above)
  if (!path) path = getenv("MBUI_DOWNLOADS_DIR");
  char *owned = NULL;
  if (!path || !*path) {
    const char *home = getenv("HOME");
    char *account = NULL;
    if (!home || !*home) {
      int64_t n;
      home = account = comma_user_home(&n);
    }
    if (home && home[0] == '/') {
      owned = malloc(strlen(home) + sizeof "/Downloads");
      if (owned) strcat(strcpy(owned, home), "/Downloads");
    }
    free(account);
    path = owned;
  }
  if (!path || path[0] != '/' || strpbrk(path, "\r\n")) {
    free(owned);
    return NULL;
  }
  struct stat st;
  if (owned && stat(path, &st) < 0 && errno == ENOENT) mkdir(path, 0755);
  char *resolved = realpath(path, NULL);
  free(owned);
  if (!resolved || strpbrk(resolved, "\r\n") || stat(resolved, &st) || !S_ISDIR(st.st_mode)) {
    free(resolved);
    return NULL;
  }
  *out_len = (int64_t)strlen(resolved);
  return resolved;
}
#endif

// Match Invar's publish check. A dangling link still owns its directory entry.
// Only a definite "file not found" leaves the slot available.
int32_t comma_download_slot_taken(const char *path) {
  if (!path || !*path) return 1;
#if defined(_WIN32)
  // The staging path must fit MAX_PATH, so the shorter destination must too.
  wchar_t wide[MAX_PATH];
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, MAX_PATH)) return 1;
  DWORD attrs = GetFileAttributesW(wide);
  return attrs != INVALID_FILE_ATTRIBUTES || GetLastError() != ERROR_FILE_NOT_FOUND;
#else
  struct stat st;
  return lstat(path, &st) == 0 || errno != ENOENT;
#endif
}
