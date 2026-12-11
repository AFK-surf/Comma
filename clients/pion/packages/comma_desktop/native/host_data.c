// An inheriting Windows build's data folder (src/host_data.pion): the folder Invar's host settled on for this run (its
// internal win_life.h mb_win_data_root, until Invar gives one of its API), a folder made and written to (a file of its
// own made new and let go of, nothing there before touched), and the program's MBUI_DATA_DIR with its %NAMES%
// expanded as the system expands them. Paths are UTF-8. Elsewhere none of it: no folder, nothing ready.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#include <shlobj.h>

const wchar_t *mb_win_data_root(void);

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

// The host's data folder for this run, UTF-8, malloc'd (*out_len its length; NULL where the host has none).
uint8_t *comma_host_data_root(int64_t *out_len) { return hd_utf8(mb_win_data_root(), out_len); }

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

#else

uint8_t *comma_host_data_root(int64_t *out_len) {
  *out_len = 0;
  return NULL;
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

#endif
