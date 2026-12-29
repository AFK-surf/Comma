// An inheriting Windows build's data folder (src/host_data.pion): a folder made and written to (a file of its
// own made new and let go of, nothing there before touched), and the program's INVAR_DATA_DIR with its %NAMES%
// expanded as the system expands them. Paths are UTF-8. Elsewhere none of it: no folder, nothing ready.
// On every system: the bytes free to this account on the disk that holds a path (the Drive sync picker's free space).

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#include <shlobj.h>

static wchar_t *hd_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (!w) return NULL;
  if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

static uint8_t *hd_utf8(const wchar_t *w, int64_t *out_len) {
  *out_len = 0;
  if (!w || !*w) return NULL;
  int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
  if (n <= 1) return NULL;
  uint8_t *out = (uint8_t *)malloc((size_t)n);
  if (!out) return NULL;
  if (WideCharToMultiByte(CP_UTF8, 0, w, -1, (char *)out, n, NULL, NULL) <= 0) {
    free(out);
    return NULL;
  }
  *out_len = (int64_t)(n - 1);
  return out;
}

// %LOCALAPPDATA% as the shell knows it (SHGetKnownFolderPath, whatever the environment says), UTF-8, malloc'd.
uint8_t *comma_known_local_app_data(int64_t *out_len) {
  *out_len = 0;
  PWSTR local = NULL;
  uint8_t *out = NULL;
  if (SUCCEEDED(SHGetKnownFolderPath(&FOLDERID_LocalAppData, 0, NULL, &local)) && local) out = hd_utf8(local, out_len);
  CoTaskMemFree(local);
  return out;
}

// `path` with its %NAMES% expanded (ExpandEnvironmentStringsW), UTF-8, malloc'd; NULL where it cannot be.
uint8_t *comma_expand_env(const char *path, int64_t *out_len) {
  *out_len = 0;
  wchar_t *w = hd_wide(path);
  if (!w) return NULL;
  DWORD n = ExpandEnvironmentStringsW(w, NULL, 0);
  wchar_t *x = n ? (wchar_t *)malloc((size_t)n * sizeof(wchar_t)) : NULL;
  uint8_t *out = NULL;
  if (x && ExpandEnvironmentStringsW(w, x, n) == n) out = hd_utf8(x, out_len);
  free(x);
  free(w);
  return out;
}

// `path` made (with the folders above it) and written to: a file of this process's own made new in it (never one there
// before), a byte written, the file gone as it is let go of. 1 it can be used, 0 not.
int32_t comma_dir_ready(const char *path) {
  wchar_t *w = hd_wide(path);
  if (!w) return 0;
  size_t n = wcslen(w);
  for (size_t i = 3; i <= n; i++) {
    if (i == n || w[i] == L'\\' || w[i] == L'/') {
      wchar_t c = w[i];
      w[i] = 0;
      if (!CreateDirectoryW(w, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) {
        free(w);
        return 0;
      }
      w[i] = c;
    }
  }
  DWORD a = GetFileAttributesW(w);
  if (a == INVALID_FILE_ATTRIBUTES || !(a & FILE_ATTRIBUTE_DIRECTORY)) {
    free(w);
    return 0;
  }
  int32_t ok = 0;
  wchar_t *probe = (wchar_t *)malloc((n + 64) * sizeof(wchar_t));
  for (int tries = 0; probe && tries < 8 && !ok; tries++) {
    _snwprintf(probe, n + 64, L"%ls\\.comma-write-check-%lu-%lu-%d", w, (unsigned long)GetCurrentProcessId(),
               (unsigned long)GetTickCount(), tries);
    probe[n + 63] = 0;
    HANDLE h = CreateFileW(probe, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (h == INVALID_HANDLE_VALUE) {
      if (GetLastError() == ERROR_FILE_EXISTS) continue;
      break;
    }
    DWORD put = 0;
    ok = WriteFile(h, "1", 1, &put, NULL) && put == 1;
    CloseHandle(h);
    if (!ok) break;
  }
  free(probe);
  free(w);
  return ok;
}

// The bytes free to this account on the disk that holds `path` (GetDiskFreeSpaceExW's caller-available count, which
// a quota lowers); -2 where the folder is not there (ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND), -1 where it cannot be
// read otherwise (refused, no disk).
int64_t comma_disk_free_bytes(const char *path) {
  if (!path || !*path) return -1;
  wchar_t *w = hd_wide(path);
  if (!w) return -1;
  ULARGE_INTEGER avail;
  BOOL ok = GetDiskFreeSpaceExW(w, &avail, NULL, NULL);
  DWORD err = ok ? 0 : GetLastError();
  free(w);
  if (!ok) return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? -2 : -1;
  if (avail.QuadPart > (ULONGLONG)INT64_MAX) return -1;
  return (int64_t)avail.QuadPart;
}

// Local Windows Named Pipe syntax guard (`\\.\pipe\<[A-Za-z0-9._-]+>`, len 10..250),
// mirroring `systems/station/pion/packages/host_connects/native/live_control_ipc.c:lc_is_valid_win_pipe`.
static int hd_is_valid_win_pipe(const char *path) {
  if (!path) return 0;
  size_t len = strlen(path);
  if (len < 10 || len > 250) return 0;
  if (memcmp(path, "\\\\.\\pipe\\", 9) != 0) return 0;
  for (size_t i = 9; i < len; i++) {
    unsigned char c = (unsigned char)path[i];
    int ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
             c == '.' || c == '_' || c == '-';
    if (!ok) return 0;
  }
  return 1;
}

// Probes whether a local Windows Named Pipe currently has an active listener,
// mirroring `systems/station/pion/packages/host_connects/native/live_control_ipc.c:lc_ipc_probe`.
// Returns 1 if reachable within `timeout_ms` (default 50ms), 0 otherwise.
int32_t comma_win_named_pipe_live(const char *path, int32_t timeout_ms) {
  if (!hd_is_valid_win_pipe(path)) return 0;
  wchar_t *w = hd_wide(path);
  if (!w) return 0;
  ULONGLONG deadline = GetTickCount64() + (ULONGLONG)(timeout_ms > 0 ? timeout_ms : 50);
  int32_t live = 0;
  for (;;) {
    HANDLE h = CreateFileW(
        w, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
    if (h != INVALID_HANDLE_VALUE) {
      CloseHandle(h);
      live = 1;
      break;
    }
    DWORD err = GetLastError();
    if (err != ERROR_PIPE_BUSY) break;
    ULONGLONG now = GetTickCount64();
    if (now >= deadline) break;
    ULONGLONG rem = deadline - now;
    DWORD slice = (DWORD)(rem > 50 ? 50 : rem);
    if (!WaitNamedPipeW(w, slice)) {
      DWORD werr = GetLastError();
      if (werr != ERROR_SEM_TIMEOUT) break;
      if (GetTickCount64() >= deadline) break;
    }
  }
  free(w);
  return live;
}

#else

#include <errno.h>
#include <sys/statvfs.h>

// The bytes free to this account on the disk that holds `path` (statvfs: blocks free to an unprivileged user times the
// fragment size, in 64 bits so a large disk on a 32-bit `fsblkcnt_t` does not wrap); -2 where the folder is not there
// (ENOENT), -1 where it cannot be read otherwise (refused, no disk).
int64_t comma_disk_free_bytes(const char *path) {
  struct statvfs st;
  if (!path || !*path) return -1;
  if (statvfs(path, &st) != 0) return errno == ENOENT ? -2 : -1;
  uint64_t frag = st.f_frsize ? (uint64_t)st.f_frsize : (uint64_t)st.f_bsize;
  uint64_t avail = (uint64_t)st.f_bavail;
  if (frag == 0 || avail > (uint64_t)INT64_MAX / frag) return -1;
  return (int64_t)(avail * frag);
}

uint8_t *comma_expand_env(const char *path, int64_t *out_len) {
  (void)path;
  *out_len = 0;
  return NULL;
}
int32_t comma_dir_ready(const char *path) {
  (void)path;
  return 0;
}
uint8_t *comma_known_local_app_data(int64_t *out_len) {
  *out_len = 0;
  return NULL;
}
int32_t comma_win_named_pipe_live(const char *path, int32_t timeout_ms) {
  (void)path;
  (void)timeout_ms;
  return 0;
}

#endif
