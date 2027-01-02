/* Cross-platform native helpers for Chromium browser cookie import (browser_import.pion):
 * - Root-contained, symlink-rejecting (`O_NOFOLLOW` / `FILE_FLAG_OPEN_REPARSE_POINT`), regular-file-only probe & read.
 * - Exclusive owner-only temp directory & file creation (`0700`/`0600` + `O_EXCL` on POSIX; restricted current-user
 *   DACL + `CREATE_NEW` on Windows).
 * - Windows DPAPI `CryptUnprotectData`/`CryptProtectData` (NULL entropy, matching Chromium `os_crypt_win.cc`) via
 *   `crypt32`.
 * - macOS installed `.app` bundle icon PNG extraction via CoreFoundation / CoreGraphics / ImageIO.
 * - Windows installed browser icon PNG extraction via shared `win_shell_image.h` (WIC + Shell) and
 *   `RegGetValueW` `App Paths` lookup. */

#if !defined(COMMA_CALL_DELIVERY_WIN_TEST) && !defined(COMMA_BROWSER_WIN_ICON_TEST) && !defined(COMMA_WIN_SHELL_IMAGE_TEST)
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE
#endif
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#if !defined(_WIN32) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif
#include <windows.h>
#include <winternl.h>
#include <wincrypt.h>
#include <winreg.h>
#include <sddl.h>
#include <shlobj.h>
#include "win_wic.h"
#include "win_shell_image.h"
#else
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#endif
#if !defined(_WIN32) && !defined(__APPLE__)
#include <sys/syscall.h>
#endif

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreServices/CoreServices.h>
#include <ImageIO/ImageIO.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdatomic.h>
#endif

#define BI_MAX_FILE_BYTES (64 * 1024 * 1024)
#define COMMA_MAX_SNAPSHOT_BYTES (512LL * 1024LL * 1024LL)

/* Validates that `rel` is a clean relative path with no empty, `.`, or `..` segments and no drive colon. */
static int bi_valid_rel_path(const char *rel) {
  if (!rel || !*rel) return 0;
  if (rel[0] == '/' || rel[0] == '\\') return 0;
  const char *p = rel;
  while (*p) {
    const char *seg = p;
    while (*p && *p != '/' && *p != '\\') {
      if (*p == ':') return 0;
      p++;
    }
    size_t len = (size_t)(p - seg);
    if (len == 0) return 0;
    if (len == 1 && seg[0] == '.') return 0;
    if (len == 2 && seg[0] == '.' && seg[1] == '.') return 0;
    if (*p) {
      p++;
      if (!*p) return 0; /* trailing slash */
    }
  }
  return 1;
}
#endif /* !COMMA_CALL_DELIVERY_WIN_TEST && !COMMA_BROWSER_WIN_ICON_TEST && !COMMA_WIN_SHELL_IMAGE_TEST */

#if defined(_WIN32) || defined(COMMA_CALL_DELIVERY_WIN_TEST) || defined(COMMA_BROWSER_WIN_ICON_TEST) || defined(COMMA_WIN_SHELL_IMAGE_TEST)
static wchar_t *bi_wide(const char *s) {
  if (!s) return NULL;
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
    free(w);
    return NULL;
  }
  return w;
}
#endif /* _WIN32 || COMMA_CALL_DELIVERY_WIN_TEST || COMMA_BROWSER_WIN_ICON_TEST || COMMA_WIN_SHELL_IMAGE_TEST */

#if defined(_WIN32) || defined(COMMA_CALL_DELIVERY_WIN_TEST)
/* Builds a protected DACL granting Generic All exclusively to the current user SID (no inheritance). */
static int bi_win_owner_sd(PSECURITY_DESCRIPTOR *out_sd) {
  *out_sd = NULL;
  HANDLE tok = NULL;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok)) return 0;
  DWORD needed = 0;
  GetTokenInformation(tok, TokenUser, NULL, 0, &needed);
  if (needed == 0) {
    CloseHandle(tok);
    return 0;
  }
  TOKEN_USER *tu = (TOKEN_USER *)malloc(needed);
  if (!tu) {
    CloseHandle(tok);
    return 0;
  }
  BOOL ok = GetTokenInformation(tok, TokenUser, tu, needed, &needed);
  CloseHandle(tok);
  if (!ok) {
    free(tu);
    return 0;
  }
  LPWSTR sid_str = NULL;
  ok = ConvertSidToStringSidW(tu->User.Sid, &sid_str);
  free(tu);
  if (!ok || !sid_str) return 0;
  size_t sddl_len = wcslen(sid_str) + 32;
  wchar_t *sddl = (wchar_t *)malloc(sddl_len * sizeof(wchar_t));
  if (!sddl) {
    LocalFree(sid_str);
    return 0;
  }
  swprintf(sddl, sddl_len, L"D:P(A;OICI;GA;;;%ls)", sid_str);
  LocalFree(sid_str);
  ok = ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, out_sd, NULL);
  free(sddl);
  return ok ? 1 : 0;
}
#endif /* _WIN32 || COMMA_CALL_DELIVERY_WIN_TEST */

#if !defined(COMMA_CALL_DELIVERY_WIN_TEST) && !defined(COMMA_BROWSER_WIN_ICON_TEST) && !defined(COMMA_WIN_SHELL_IMAGE_TEST)
#ifdef _WIN32

static wchar_t *bi_win_final_path(HANDLE h) {
  DWORD n = GetFinalPathNameByHandleW(h, NULL, 0, FILE_NAME_NORMALIZED);
  if (n == 0 || n > 32768) return NULL;
  wchar_t *buf = (wchar_t *)malloc((size_t)(n + 1) * sizeof(wchar_t));
  if (!buf) return NULL;
  DWORD got = GetFinalPathNameByHandleW(h, buf, n + 1, FILE_NAME_NORMALIZED);
  if (got == 0 || got > n) {
    free(buf);
    return NULL;
  }
  buf[got] = L'\0';
  return buf;
}

static int bi_win_path_under_root(const wchar_t *root_final, const wchar_t *file_final) {
  size_t rlen = wcslen(root_final);
  while (rlen > 0 && (root_final[rlen - 1] == L'\\' || root_final[rlen - 1] == L'/')) rlen--;
  if (rlen == 0) return 0;
  if (_wcsnicmp(root_final, file_final, rlen) != 0) return 0;
  return file_final[rlen] == L'\\' || file_final[rlen] == L'/';
}

/* Opens a regular file strictly under `root` without following reparse points/symlinks. */
static HANDLE bi_open_under_root_win(const char *root, const char *rel_path, int32_t *out_err) {
  *out_err = 3;
  if (!root || !*root || !bi_valid_rel_path(rel_path)) {
    *out_err = 1;
    return INVALID_HANDLE_VALUE;
  }
  wchar_t *wroot = bi_wide(root);
  if (!wroot) return INVALID_HANDLE_VALUE;
  HANDLE hroot = CreateFileW(
      wroot, FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  free(wroot);
  if (hroot == INVALID_HANDLE_VALUE) {
    DWORD e = GetLastError();
    if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *out_err = 1;
    else if (e == ERROR_ACCESS_DENIED) *out_err = 2;
    return INVALID_HANDLE_VALUE;
  }
  wchar_t *root_final = bi_win_final_path(hroot);
  CloseHandle(hroot);
  if (!root_final) return INVALID_HANDLE_VALUE;

  size_t rlen = strlen(root);
  size_t llen = strlen(rel_path);
  char *full = (char *)malloc(rlen + 1 + llen + 1);
  if (!full) {
    free(root_final);
    return INVALID_HANDLE_VALUE;
  }
  memcpy(full, root, rlen);
  size_t pos = rlen;
  if (pos > 0 && full[pos - 1] != '/' && full[pos - 1] != '\\') full[pos++] = '\\';
  for (size_t i = 0; i < llen; i++) {
    full[pos++] = (rel_path[i] == '/') ? '\\' : rel_path[i];
  }
  full[pos] = '\0';
  wchar_t *wfull = bi_wide(full);
  free(full);
  if (!wfull) {
    free(root_final);
    return INVALID_HANDLE_VALUE;
  }

  HANDLE h = CreateFileW(
      wfull, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wfull);
  if (h == INVALID_HANDLE_VALUE) {
    DWORD e = GetLastError();
    free(root_final);
    if (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) *out_err = 1;
    else if (e == ERROR_ACCESS_DENIED) *out_err = 2;
    return INVALID_HANDLE_VALUE;
  }

  BY_HANDLE_FILE_INFORMATION info;
  if (GetFileType(h) != FILE_TYPE_DISK || !GetFileInformationByHandle(h, &info) ||
      (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
    CloseHandle(h);
    free(root_final);
    *out_err = 3;
    return INVALID_HANDLE_VALUE;
  }

  wchar_t *file_final = bi_win_final_path(h);
  int inside = file_final && bi_win_path_under_root(root_final, file_final);
  free(file_final);
  free(root_final);
  if (!inside) {
    CloseHandle(h);
    *out_err = 3;
    return INVALID_HANDLE_VALUE;
  }

  *out_err = 0;
  return h;
}
#else
/* Opens a regular file strictly under `root` by walking each segment with `openat(..., O_NOFOLLOW)`.
 * Rejects any symlink below `root` and any non-regular file (FIFO, socket, device, directory). */
static int bi_open_under_root_posix(const char *root, const char *rel_path, int32_t *out_err) {
  *out_err = 3;
  if (!root || !*root || !bi_valid_rel_path(rel_path)) {
    *out_err = 1;
    return -1;
  }
  int dirfd = open(root, O_RDONLY | O_DIRECTORY);
  if (dirfd < 0) {
    if (errno == ENOENT || errno == ENOTDIR) *out_err = 1;
    else if (errno == EACCES || errno == EPERM) *out_err = 2;
    return -1;
  }

  const char *p = rel_path;
  while (*p) {
    const char *seg = p;
    while (*p && *p != '/' && *p != '\\') p++;
    size_t len = (size_t)(p - seg);
    int is_last = (*p == '\0');
    char *name = (char *)malloc(len + 1);
    if (!name) {
      close(dirfd);
      return -1;
    }
    memcpy(name, seg, len);
    name[len] = '\0';

    int flags = is_last ? (O_RDONLY | O_NOFOLLOW | O_NONBLOCK) : (O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    int next = openat(dirfd, name, flags);
    free(name);
    close(dirfd);
    if (next < 0) {
      if (errno == ENOENT || errno == ENOTDIR) *out_err = 1;
      else if (errno == EACCES || errno == EPERM) *out_err = 2;
      else *out_err = 3; /* includes ELOOP on symlink */
      return -1;
    }
    if (is_last) {
      struct stat st;
      if (fstat(next, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(next);
        *out_err = 3;
        return -1;
      }
      *out_err = 0;
      return next;
    }
    dirfd = next;
    p++; /* skip '/' */
  }

  close(dirfd);
  *out_err = 3;
  return -1;
}
#endif

/* Probes `rel_path` strictly under `root`.
 * Returns: 0 = readable regular file, 1 = not found, 2 = permission denied, 3 = symlink/non-regular/other failure. */
int32_t comma_browser_probe_file_under(const char *root, const char *rel_path) {
  int32_t err = 3;
#ifdef _WIN32
  HANDLE h = bi_open_under_root_win(root, rel_path, &err);
  if (h != INVALID_HANDLE_VALUE) CloseHandle(h);
  return err;
#else
  int fd = bi_open_under_root_posix(root, rel_path, &err);
  if (fd >= 0) close(fd);
  return err;
#endif
}

/* Reads up to 64 MiB from `rel_path` strictly under `root` without following symlinks/reparse points.
 * Sets *out_err: 0 ok, 1 not-found, 2 permission-denied, 3 symlink/non-regular/failed. */
void *comma_browser_read_file_under(
    const char *root, const char *rel_path, int64_t *out_len, int32_t *out_err) {
  *out_len = -1;
  *out_err = 3;
#ifdef _WIN32
  HANDLE h = bi_open_under_root_win(root, rel_path, out_err);
  if (h == INVALID_HANDLE_VALUE) return NULL;
  LARGE_INTEGER sz;
  if (!GetFileSizeEx(h, &sz) || sz.QuadPart < 0 || sz.QuadPart > BI_MAX_FILE_BYTES) {
    CloseHandle(h);
    *out_err = 3;
    return NULL;
  }
  DWORD n = (DWORD)sz.QuadPart;
  unsigned char *buf = (unsigned char *)malloc(n > 0 ? (size_t)n : 1);
  if (!buf) {
    CloseHandle(h);
    *out_err = 3;
    return NULL;
  }
  DWORD got = 0;
  while (got < n) {
    DWORD r = 0;
    if (!ReadFile(h, buf + got, n - got, &r, NULL)) {
      free(buf);
      CloseHandle(h);
      *out_err = 3;
      return NULL;
    }
    if (r == 0) break;
    got += r;
  }
  CloseHandle(h);
  *out_len = (int64_t)got;
  *out_err = 0;
  return buf;
#else
  int fd = bi_open_under_root_posix(root, rel_path, out_err);
  if (fd < 0) return NULL;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || st.st_size > BI_MAX_FILE_BYTES) {
    close(fd);
    *out_err = 3;
    return NULL;
  }
  size_t cap = (size_t)st.st_size;
  unsigned char *buf = (unsigned char *)malloc(cap > 0 ? cap : 1);
  if (!buf) {
    close(fd);
    *out_err = 3;
    return NULL;
  }
  size_t got = 0;
  while (got < cap) {
    ssize_t r = read(fd, buf + got, cap - got);
    if (r < 0) {
      if (errno == EINTR) continue;
      free(buf);
      close(fd);
      *out_err = 3;
      return NULL;
    }
    if (r == 0) break;
    got += (size_t)r;
  }
  close(fd);
  *out_len = (int64_t)got;
  *out_err = 0;
  return buf;
#endif
}

/* Exclusively creates a new owner-only directory (`0700` on POSIX, current-user protected DACL on Windows).
 * Returns: 0 created, -3 already exists (caller must retry with a new random name), -1/-2 other failure. */
int32_t comma_browser_mkdir_exclusive(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    free(wp);
    return -2;
  }
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  BOOL ok = CreateDirectoryW(wp, &sa);
  DWORD e = ok ? 0 : GetLastError();
  LocalFree(sd);
  free(wp);
  if (ok) return 0;
  return (e == ERROR_ALREADY_EXISTS) ? -3 : -2;
#else
  if (mkdir(path, 0700) == 0) {
    struct stat st;
    if (lstat(path, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid()) {
      return 0;
    }
    return -2;
  }
  return (errno == EEXIST) ? -3 : -2;
#endif
}

/* Exclusively creates an empty owner-only regular file (`O_CREAT|O_EXCL|O_NOFOLLOW` 0600 on POSIX;
 * `CREATE_NEW` + restricted current-user DACL on Windows). Returns 0 on success. */
int32_t comma_browser_create_exclusive_file(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    free(wp);
    return -2;
  }
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  HANDLE h = CreateFileW(
      wp, GENERIC_READ | GENERIC_WRITE, 0, &sa, CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  LocalFree(sd);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return -2;
  CloseHandle(h);
  return 0;
#else
  int fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
  if (fd < 0) return -2;
  close(fd);
  return 0;
#endif
}

#ifndef _WIN32
int32_t comma_call_delivery_open_exclusive(const char *p) {
  return (!p || !*p) ? -1 : (int32_t)open(p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
}
int32_t comma_call_delivery_write_all(int32_t fd, const uint8_t *d, int64_t n) {
  if (fd < 0 || n < 0 || (n > 0 && !d)) return -1;
  for (int64_t off = 0; off < n; ) {
    ssize_t w = write(fd, d + off, (size_t)(n - off));
    if (w < 0) { if (errno == EINTR) continue; return -1; }
    off += (int64_t)w;
  }
  return 0;
}
void comma_call_delivery_close(int32_t fd) { if (fd >= 0) close(fd); }
int32_t comma_call_delivery_mark_motw(const char *p) { (void)p; return 0; }
int32_t comma_call_delivery_copy_file_to_clipboard(const char *p) { (void)p; return 0; }
int32_t comma_call_delivery_delete_file(const char *p) { (void)p; return 0; }
int32_t comma_call_delivery_cleanup_path(const char *p) { (void)p; return 0; }
int32_t comma_call_delivery_cleanup_expired(const char *r, int64_t m) { (void)r; (void)m; return -1; }
#endif

/* Single-handle atomic exclusive create + write (`O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW` on POSIX;
 * `CREATE_NEW|FILE_FLAG_OPEN_REPARSE_POINT` on Windows).
 * Returns:
 *   0 = created exclusively and wrote all `len` bytes
 *   1 = target already exists (regular file, directory, or symlink) -> caller may try `name (N)`
 *  -1 = invalid arguments
 *  -2 = open/create failed for another OS reason
 *  -3 = write/close failed (partial file unlinked before returning) */
int32_t comma_fs_write_exclusive_file(const char *path, const uint8_t *data, int64_t len) {
  if (!path || !*path || len < 0 || (len > 0 && !data)) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  HANDLE h = CreateFileW(
      wp, GENERIC_WRITE, 0, NULL, CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  if (h == INVALID_HANDLE_VALUE) {
    DWORD e = GetLastError();
    free(wp);
    if (e == ERROR_FILE_EXISTS || e == ERROR_ALREADY_EXISTS) return 1;
    return -2;
  }
  int64_t off = 0;
  while (off < len) {
    int64_t rem = len - off;
    DWORD chunk = rem > (int64_t)0x40000000 ? (DWORD)0x40000000 : (DWORD)rem;
    DWORD wrote = 0;
    if (!WriteFile(h, data + off, chunk, &wrote, NULL) || wrote == 0) {
      CloseHandle(h);
      DeleteFileW(wp);
      free(wp);
      return -3;
    }
    off += (int64_t)wrote;
  }
  BOOL closed = CloseHandle(h);
  if (!closed) {
    DeleteFileW(wp);
    free(wp);
    return -3;
  }
  free(wp);
  return 0;
#else
  int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
  if (fd < 0) {
    if (errno == EEXIST || errno == EISDIR) return 1;
    return -2;
  }
  int64_t off = 0;
  while (off < len) {
    ssize_t n = write(fd, data + off, (size_t)(len - off));
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      unlink(path);
      return -3;
    }
    if (n == 0) {
      close(fd);
      unlink(path);
      return -3;
    }
    off += (int64_t)n;
  }
  if (close(fd) != 0) {
    unlink(path);
    return -3;
  }
  return 0;
#endif
}

/* Ensures a parent directory exists for test fixtures (`mkdir -p` single step). */
int32_t comma_browser_mkdir_private(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    free(wp);
    return -2;
  }
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  BOOL ok = CreateDirectoryW(wp, &sa);
  DWORD e = ok ? 0 : GetLastError();
  LocalFree(sd);
  free(wp);
  return (ok || e == ERROR_ALREADY_EXISTS) ? 0 : -2;
#else
  if (mkdir(path, 0700) == 0) return 0;
  return errno == EEXIST ? 0 : -2;
#endif
}

/* Writes a file with owner-only permissions (supports up to 512 MiB for local-file snapshots). */
int32_t comma_browser_write_private(const char *path, const uint8_t *data, int64_t len) {
  if (!path || !*path || len < 0 || len > COMMA_MAX_SNAPSHOT_BYTES) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    free(wp);
    return -2;
  }
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  HANDLE h = CreateFileW(
      wp, GENERIC_WRITE, 0, &sa, CREATE_ALWAYS,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  LocalFree(sd);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return -2;
  int64_t off = 0;
  int32_t rc = 0;
  while (off < len) {
    DWORD chunk = (len - off) > (16LL * 1024LL * 1024LL) ? (DWORD)(16U * 1024U * 1024U) : (DWORD)(len - off);
    DWORD w = 0;
    if (!WriteFile(h, data + off, chunk, &w, NULL) || w == 0) {
      rc = -3;
      break;
    }
    off += (int64_t)w;
  }
  CloseHandle(h);
  return rc;
#else
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (fd < 0) return -2;
  int64_t off = 0;
  int32_t rc = 0;
  while (off < len) {
    size_t chunk = (len - off) > (16LL * 1024LL * 1024LL) ? (16U * 1024U * 1024U) : (size_t)(len - off);
    ssize_t w = write(fd, data + off, chunk);
    if (w < 0) {
      if (errno == EINTR) continue;
      rc = -3;
      break;
    }
    if (w == 0) {
      rc = -3;
      break;
    }
    off += (int64_t)w;
  }
  (void)fchmod(fd, 0600);
  close(fd);
  return rc;
#endif
}

int32_t comma_browser_unlink(const char *path) {
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  BOOL ok = DeleteFileW(wp);
  DWORD e = ok ? 0 : GetLastError();
  free(wp);
  return (ok || e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -2;
#else
  if (unlink(path) == 0 || errno == ENOENT) return 0;
  return -2;
#endif
}

int32_t comma_browser_rmdir(const char *path) {
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  BOOL ok = RemoveDirectoryW(wp);
  DWORD e = ok ? 0 : GetLastError();
  free(wp);
  return (ok || e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -2;
#else
  if (rmdir(path) == 0 || errno == ENOENT) return 0;
  return -2;
#endif
}

/* A fresh owner-only directory for a UNIX socket: `<base>/<prefix>XXXXXX` made by `mkdtemp` (exclusive, `0700`, never an
 * existing directory or symbolic link), then checked with `lstat` to be a directory owned by this effective user with
 * mode `0700` (else removed, and -1). `<base>` is this user's own temporary directory (`_CS_DARWIN_USER_TEMP_DIR` on
 * macOS, else `$TMPDIR` when absolute), or `/tmp` when that would leave `<dir>/s.sock` at 96 bytes or more (macOS
 * `sun_path` holds 104). The path is written NUL-terminated to `out_buf`; returns its length, or -1. Windows: -1. */
#define BI_SOCK_DIR_MAX 96
#define BI_SOCK_NAME_LEN 7 /* "/s.sock" */
int32_t comma_fs_mkdtemp_private(const char *prefix, char *out_buf, int64_t out_cap) {
#ifdef _WIN32
  (void)prefix;
  (void)out_buf;
  (void)out_cap;
  return -1;
#else
  if (!prefix || !*prefix || strchr(prefix, '/') || !out_buf || out_cap <= 0) return -1;
  char base[PATH_MAX];
  base[0] = '\0';
#ifdef __APPLE__
  {
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, base, sizeof base);
    struct stat st;
    if (n == 0 || n > sizeof base || base[0] != '/' || lstat(base, &st) != 0 || !S_ISDIR(st.st_mode)) base[0] = '\0';
  }
#endif
  if (base[0] == '\0') {
    const char *t = getenv("TMPDIR");
    if (t && t[0] == '/' && strlen(t) < sizeof base) memcpy(base, t, strlen(t) + 1);
  }
  char tmpl[PATH_MAX];
  for (int pass = 0; pass < 2; pass++) {
    const char *b = (pass == 0 && base[0] != '\0') ? base : "/tmp";
    size_t bl = strlen(b);
    while (bl > 1 && b[bl - 1] == '/') bl--;
    int n = snprintf(tmpl, sizeof tmpl, "%.*s/%sXXXXXX", (int)bl, b, prefix);
    if (n > 0 && (size_t)n + BI_SOCK_NAME_LEN < BI_SOCK_DIR_MAX) break;
    if (pass == 1 || strcmp(b, "/tmp") == 0) return -1;
  }
  size_t tl = strlen(tmpl);
  if ((int64_t)tl + 1 > out_cap) return -1;
  if (!mkdtemp(tmpl)) return -1;
  struct stat st;
  if (lstat(tmpl, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 0777) != 0700) {
    (void)rmdir(tmpl);
    return -1;
  }
  memcpy(out_buf, tmpl, tl + 1);
  return (int32_t)tl;
#endif
}

int32_t comma_browser_chmod_path(const char *path, int32_t mode) {
#ifdef _WIN32
  (void)path;
  (void)mode;
  return 0;
#else
  if (!path || !*path) return -1;
  return chmod(path, (mode_t)mode) == 0 ? 0 : -1;
#endif
}

/* For tests: this process and what it starts give up Windows' backup and restore rights for good, so an access list holds
 * for them as for a person's app. An administrator's process started from Git's shell has both turned on, and listing,
 * opening or removing a file then passes any list. 0 when they are gone; elsewhere nothing to do. */
int32_t comma_test_drop_backup_rights(void) {
#ifdef _WIN32
  HANDLE tok = NULL;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &tok)) return -1;
  const wchar_t *names[2] = {L"SeBackupPrivilege", L"SeRestorePrivilege"};
  int32_t rc = 0;
  for (int i = 0; i < 2; i++) {
    TOKEN_PRIVILEGES tp;
    tp.PrivilegeCount = 1;
    tp.Privileges[0].Attributes = SE_PRIVILEGE_REMOVED;
    /* (one it never had is said by GetLastError alone: gone all the same) */
    if (!LookupPrivilegeValueW(NULL, names[i], &tp.Privileges[0].Luid) ||
        !AdjustTokenPrivileges(tok, FALSE, &tp, 0, NULL, NULL)) rc = -1;
  }
  CloseHandle(tok);
  return rc;
#else
  return 0;
#endif
}

/* Windows DPAPI unprotect (NULL entropy, matching Chromium os_crypt_win.cc). */
void *comma_browser_dpapi_unprotect(const uint8_t *data, int64_t len, int64_t *out_len) {
  *out_len = -1;
#ifdef _WIN32
  if (!data || len <= 0 || len > BI_MAX_FILE_BYTES) return NULL;
  DATA_BLOB in = {(DWORD)len, (BYTE *)(uintptr_t)data};
  DATA_BLOB out = {0, NULL};
  if (!CryptUnprotectData(&in, NULL, NULL, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out)) {
    return NULL;
  }
  void *buf = malloc(out.cbData > 0 ? (size_t)out.cbData : 1);
  if (buf) {
    if (out.cbData > 0) memcpy(buf, out.pbData, (size_t)out.cbData);
    *out_len = (int64_t)out.cbData;
  }
  SecureZeroMemory(out.pbData, out.cbData);
  LocalFree(out.pbData);
  return buf;
#else
  (void)data;
  (void)len;
  return NULL;
#endif
}

/* Windows DPAPI protect (NULL entropy, used by Windows CI regression & smoke tests). */
void *comma_browser_dpapi_protect(const uint8_t *data, int64_t len, int64_t *out_len) {
  *out_len = -1;
#ifdef _WIN32
  if (!data || len <= 0 || len > BI_MAX_FILE_BYTES) return NULL;
  DATA_BLOB in = {(DWORD)len, (BYTE *)(uintptr_t)data};
  DATA_BLOB out = {0, NULL};
  if (!CryptProtectData(&in, L"Chrome", NULL, NULL, NULL, CRYPTPROTECT_UI_FORBIDDEN, &out)) {
    return NULL;
  }
  void *buf = malloc(out.cbData > 0 ? (size_t)out.cbData : 1);
  if (buf) {
    if (out.cbData > 0) memcpy(buf, out.pbData, (size_t)out.cbData);
    *out_len = (int64_t)out.cbData;
  }
  SecureZeroMemory(out.pbData, out.cbData);
  LocalFree(out.pbData);
  return buf;
#else
  (void)data;
  (void)len;
  return NULL;
#endif
}

/* macOS: extracts a 64x64 PNG from an installed `.app` bundle's `.icns` icon resource using CoreFoundation/ImageIO. */
void *comma_browser_macos_app_icon_png(const char *bundle_path, int64_t *out_len) {
  *out_len = 0;
#ifdef __APPLE__
  if (!bundle_path || !*bundle_path) return NULL;
  CFURLRef url = CFURLCreateFromFileSystemRepresentation(
      NULL, (const UInt8 *)bundle_path, (CFIndex)strlen(bundle_path), true);
  if (!url) return NULL;
  CFBundleRef bundle = CFBundleCreate(NULL, url);
  CFRelease(url);
  if (!bundle) return NULL;

  CFTypeRef icon_val = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundleIconFile"));
  if (!icon_val || CFGetTypeID(icon_val) != CFStringGetTypeID()) {
    icon_val = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundleIconName"));
  }
  if (!icon_val || CFGetTypeID(icon_val) != CFStringGetTypeID()) {
    CFRelease(bundle);
    return NULL;
  }
  CFStringRef icon_name = (CFStringRef)icon_val;
  CFURLRef icns_url = CFBundleCopyResourceURL(bundle, icon_name, NULL, NULL);
  if (!icns_url) {
    icns_url = CFBundleCopyResourceURL(bundle, icon_name, CFSTR("icns"), NULL);
  }
  CFRelease(bundle);
  if (!icns_url) return NULL;

  CGImageSourceRef src = CGImageSourceCreateWithURL(icns_url, NULL);
  CFRelease(icns_url);
  if (!src) return NULL;
  size_t count = CGImageSourceGetCount(src);
  if (count == 0) {
    CFRelease(src);
    return NULL;
  }

  size_t best_idx = 0;
  size_t best_w = 0;
  for (size_t i = 0; i < count; i++) {
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
    if (!props) continue;
    CFNumberRef wnum = (CFNumberRef)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
    int w = 0;
    if (wnum && CFNumberGetValue(wnum, kCFNumberIntType, &w) && w > 0) {
      size_t uw = (size_t)w;
      if ((uw >= 64 && (best_w < 64 || uw < best_w)) || (best_w < 64 && uw > best_w)) {
        best_w = uw;
        best_idx = i;
      }
    }
    CFRelease(props);
  }

  CGImageRef img = CGImageSourceCreateImageAtIndex(src, best_idx, NULL);
  CFRelease(src);
  if (!img) return NULL;

  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef ctx = CGBitmapContextCreate(
      NULL, 64, 64, 8, 64 * 4, cs, (uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(cs);
  if (!ctx) {
    CGImageRelease(img);
    return NULL;
  }
  CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
  CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, 64.0, 64.0), img);
  CGImageRelease(img);
  CGImageRef scaled = CGBitmapContextCreateImage(ctx);
  CGContextRelease(ctx);
  if (!scaled) return NULL;

  CFMutableDataRef png = CFDataCreateMutable(NULL, 0);
  if (!png) {
    CGImageRelease(scaled);
    return NULL;
  }
  CGImageDestinationRef dest = CGImageDestinationCreateWithData(png, CFSTR("public.png"), 1, NULL);
  void *out = NULL;
  if (dest) {
    CGImageDestinationAddImage(dest, scaled, NULL);
    if (CGImageDestinationFinalize(dest)) {
      CFIndex n = CFDataGetLength(png);
      if (n > 0 && n <= BI_MAX_FILE_BYTES) {
        out = malloc((size_t)n);
        if (out) {
          memcpy(out, CFDataGetBytePtr(png), (size_t)n);
          *out_len = (int64_t)n;
        }
      }
    }
    CFRelease(dest);
  }
  CFRelease(png);
  CGImageRelease(scaled);
  return out;
#else
  (void)bundle_path;
  return NULL;
#endif
}

int32_t comma_browser_symlink_test(const char *target, const char *link_path) {
#ifdef _WIN32
  (void)target;
  (void)link_path;
  return -1;
#else
  if (!target || !link_path) return -1;
  return symlink(target, link_path) == 0 ? 0 : -1;
#endif
}

#ifndef _WIN32
/* Create a pipe with FD_CLOEXEC set on BOTH read and write ends so concurrent child processes cannot inherit the
 * write end and block parent EOF detection. Uses atomic pipe2(..., O_CLOEXEC) on Linux and fcntl on other POSIX. */
static int bi_pipe_cloexec(int fds[2]) {
#if defined(__linux__) && defined(O_CLOEXEC)
  return pipe2(fds, O_CLOEXEC);
#else
  if (pipe(fds) != 0) return -1;
  if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) != 0 ||
      fcntl(fds[1], F_SETFD, FD_CLOEXEC) != 0) {
    close(fds[0]);
    close(fds[1]);
    fds[0] = -1;
    fds[1] = -1;
    return -1;
  }
  return 0;
#endif
}
#endif

/* Executes `argc` NUL-terminated arguments packed in `args_nul[0..args_len)` directly via execvp (no shell),
 * capturing stdout and stderr separately (drained to EOF so the child never blocks). Returns child exit code (>= 0;
 * 127 on ENOENT, 126 on other exec errors) or negative on setup/fork error. */
int32_t comma_browser_exec_capture_posix(
    const uint8_t *args_nul,
    int64_t args_len,
    int32_t argc,
    uint8_t *out_buf,
    int64_t out_cap,
    int64_t *out_len,
    uint8_t *err_buf,
    int64_t err_cap,
    int64_t *err_len) {
  if (out_len) *out_len = 0;
  if (err_len) *err_len = 0;
#ifdef _WIN32
  (void)args_nul;
  (void)args_len;
  (void)argc;
  (void)out_buf;
  (void)out_cap;
  (void)err_buf;
  (void)err_cap;
  return -1;
#else
  if (!args_nul || args_len <= 0 || argc <= 0 || argc > 16) return -1;
  char *copy = (char *)malloc((size_t)args_len);
  if (!copy) return -1;
  memcpy(copy, args_nul, (size_t)args_len);
  char *argv[17];
  int64_t pos = 0;
  for (int32_t i = 0; i < argc; i++) {
    if (pos >= args_len) {
      free(copy);
      return -1;
    }
    argv[i] = copy + pos;
    while (pos < args_len && copy[pos] != '\0') pos++;
    if (pos >= args_len) {
      free(copy);
      return -1;
    }
    pos++;
  }
  argv[argc] = NULL;

  int out_p[2] = {-1, -1};
  int err_p[2] = {-1, -1};
  if (bi_pipe_cloexec(out_p) != 0) {
    free(copy);
    return -1;
  }
  if (bi_pipe_cloexec(err_p) != 0) {
    close(out_p[0]);
    close(out_p[1]);
    free(copy);
    return -1;
  }

  pid_t pid = fork();
  if (pid < 0) {
    close(out_p[0]);
    close(out_p[1]);
    close(err_p[0]);
    close(err_p[1]);
    free(copy);
    return -1;
  }
  if (pid == 0) {
    int out_w = out_p[1];
    int err_w = err_p[1];
    if (out_w <= 2) {
      int moved = fcntl(out_w, F_DUPFD_CLOEXEC, 3);
      if (moved < 0) _exit(126);
      out_w = moved;
    }
    if (err_w <= 2) {
      int moved = fcntl(err_w, F_DUPFD_CLOEXEC, 3);
      if (moved < 0) _exit(126);
      err_w = moved;
    }
    int devnull = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (devnull >= 0) {
      if (devnull == STDIN_FILENO) {
        (void)fcntl(STDIN_FILENO, F_SETFD, 0);
      } else {
        (void)dup2(devnull, STDIN_FILENO);
        close(devnull);
      }
    }
    if (dup2(out_w, STDOUT_FILENO) < 0 || dup2(err_w, STDERR_FILENO) < 0) {
      _exit(126);
    }
    if (out_p[0] > 2) close(out_p[0]);
    if (err_p[0] > 2) close(err_p[0]);
    if (out_w > 2) close(out_w);
    if (err_w > 2) close(err_w);
    execvp(argv[0], argv);
    _exit(errno == ENOENT ? 127 : 126);
  }

  close(out_p[1]);
  close(err_p[1]);
  int open_fds = 2;
  struct pollfd fds[2];
  fds[0].fd = out_p[0];
  fds[0].events = POLLIN;
  fds[1].fd = err_p[0];
  fds[1].events = POLLIN;
  int64_t o_n = 0;
  int64_t e_n = 0;
  uint8_t drain[1024];

  while (open_fds > 0) {
    int pr = poll(fds, 2, -1);
    if (pr < 0) {
      if (errno == EINTR) continue;
      break;
    }
    for (int i = 0; i < 2; i++) {
      if (fds[i].fd < 0) continue;
      if (fds[i].revents & (POLLIN | POLLHUP | POLLERR)) {
        ssize_t r = read(fds[i].fd, drain, sizeof(drain));
        if (r > 0) {
          if (i == 0 && out_buf && o_n < out_cap) {
            int64_t take = (int64_t)r;
            if (take > out_cap - o_n) take = out_cap - o_n;
            memcpy(out_buf + o_n, drain, (size_t)take);
            o_n += take;
          } else if (i == 1 && err_buf && e_n < err_cap) {
            int64_t take = (int64_t)r;
            if (take > err_cap - e_n) take = err_cap - e_n;
            memcpy(err_buf + e_n, drain, (size_t)take);
            e_n += take;
          }
        } else if (r == 0 || (r < 0 && errno != EINTR)) {
          close(fds[i].fd);
          fds[i].fd = -1;
          open_fds--;
        }
      }
    }
  }
  if (fds[0].fd >= 0) close(fds[0].fd);
  if (fds[1].fd >= 0) close(fds[1].fd);

  int status = 0;
  while (waitpid(pid, &status, 0) < 0) {
    if (errno != EINTR) {
      status = -1;
      break;
    }
  }
  free(copy);
  if (out_len) *out_len = o_n;
  if (err_len) *err_len = e_n;
  if (status < 0) return -2;
  if (WIFEXITED(status)) return (int32_t)WEXITSTATUS(status);
  return -2;
#endif
}

/* Test-only POSIX verification: checks that `bi_pipe_cloexec` marks BOTH read and write ends FD_CLOEXEC so an
 * unrelated long-lived child process spawned via fork+exec without manual fd closing cannot inherit the write end,
 * and verifies that `comma_browser_exec_capture_posix` exits promptly while that unrelated child remains alive.
 * Returns 0 on success, negative error code on failure (returns 0 on Windows). */
int32_t comma_browser_test_pipe_cloexec_unrelated_child(void) {
#ifdef _WIN32
  return 0;
#else
  int p[2] = {-1, -1};
  if (bi_pipe_cloexec(p) != 0) return -1;
  int f0 = fcntl(p[0], F_GETFD);
  int f1 = fcntl(p[1], F_GETFD);
  if (f0 < 0 || f1 < 0 || !(f0 & FD_CLOEXEC) || !(f1 & FD_CLOEXEC)) {
    close(p[0]);
    close(p[1]);
    return -2;
  }

  /* Spawn an unrelated long-lived child WITHOUT closing p[0]/p[1] before exec, relying strictly on CLOEXEC. */
  pid_t bg = fork();
  if (bg < 0) {
    close(p[0]);
    close(p[1]);
    return -3;
  }
  if (bg == 0) {
    int dn = open("/dev/null", O_RDWR);
    if (dn >= 0) {
      (void)dup2(dn, STDIN_FILENO);
      (void)dup2(dn, STDOUT_FILENO);
      (void)dup2(dn, STDERR_FILENO);
      if (dn > 2) close(dn);
    }
    char *const sargv[3] = {"sleep", "30", NULL};
    execvp("sleep", sargv);
    _exit(127);
  }

  /* Close parent write end: read end MUST hit EOF promptly even while `bg` (`sleep 30`) is still alive! */
  close(p[1]);
  struct pollfd pfd;
  pfd.fd = p[0];
  pfd.events = POLLIN;
  int pr = -1;
  do {
    pr = poll(&pfd, 1, 2000);
  } while (pr < 0 && errno == EINTR);
  uint8_t byte_buf = 0;
  ssize_t rd = (pr > 0) ? read(p[0], &byte_buf, 1) : -1;
  close(p[0]);

  int rc = 0;
  int st = 0;
  if (pr <= 0 || rd != 0) {
    rc = -4;
  } else if (waitpid(bg, &st, WNOHANG) != 0) {
    rc = -5;
  } else {
    /* While unrelated child is still alive, verify exec_capture returns stdout, stderr, and exit code promptly. */
    const uint8_t args_nul[] = "/bin/sh\0-c\0printf ok; printf err >&2; exit 7\0";
    uint8_t ob[32] = {0};
    uint8_t eb[32] = {0};
    int64_t ol = 0;
    int64_t el = 0;
    int32_t ex = comma_browser_exec_capture_posix(
        args_nul, (int64_t)(sizeof(args_nul) - 1), 3, ob, (int64_t)sizeof(ob), &ol, eb, (int64_t)sizeof(eb), &el);
    if (ex != 7 || ol != 2 || memcmp(ob, "ok", 2) != 0 || el != 3 || memcmp(eb, "err", 3) != 0) {
      rc = -6;
    } else if (waitpid(bg, &st, WNOHANG) != 0) {
      rc = -7;
    }
  }

  (void)kill(bg, SIGKILL);
  while (waitpid(bg, &st, 0) < 0 && errno == EINTR) {}
  return rc;
#endif
}

void comma_browser_free(void *p) { free(p); }

/* --- Cross-platform child process lifecycle & private atomic filesystem helpers (LocalStation / Connector / Snapshots) --- */

#define COMMA_PROC_MAX 64

#ifdef _WIN32
static HANDLE comma_proc_slots[COMMA_PROC_MAX + 1];
static INIT_ONCE comma_proc_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION comma_proc_cs;

static BOOL CALLBACK comma_proc_cs_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once; (void)param; (void)ctx;
  InitializeCriticalSection(&comma_proc_cs);
  return TRUE;
}

static void comma_proc_lock(void) {
  InitOnceExecuteOnce(&comma_proc_once, comma_proc_cs_init, NULL, NULL);
  EnterCriticalSection(&comma_proc_cs);
}

static void comma_proc_unlock(void) { LeaveCriticalSection(&comma_proc_cs); }

int32_t comma_proc_pid(void) { return (int32_t)GetCurrentProcessId(); }
int32_t comma_proc_uid(void) { return -1; }

static void comma_win_append_quoted(wchar_t **buf, size_t *len, size_t *cap, const wchar_t *arg) {
  size_t alen = wcslen(arg);
  int need_quote = (alen == 0);
  for (size_t i = 0; i < alen; i++) {
    if (arg[i] == L' ' || arg[i] == L'\t' || arg[i] == L'"') {
      need_quote = 1;
      break;
    }
  }
  size_t need = *len + alen * 2 + 8;
  if (need > *cap) {
    size_t ncap = *cap ? *cap : 256;
    while (ncap < need) ncap *= 2;
    wchar_t *nb = (wchar_t *)realloc(*buf, ncap * sizeof(wchar_t));
    if (!nb) return;
    *buf = nb;
    *cap = ncap;
  }
  if (*len > 0) (*buf)[(*len)++] = L' ';
  if (need_quote) (*buf)[(*len)++] = L'"';
  size_t bs = 0;
  for (size_t i = 0; i < alen; i++) {
    if (arg[i] == L'\\') {
      bs++;
    } else if (arg[i] == L'"') {
      for (size_t j = 0; j < bs * 2 + 1; j++) (*buf)[(*len)++] = L'\\';
      (*buf)[(*len)++] = L'"';
      bs = 0;
    } else {
      for (size_t j = 0; j < bs; j++) (*buf)[(*len)++] = L'\\';
      bs = 0;
      (*buf)[(*len)++] = arg[i];
    }
  }
  for (size_t j = 0; j < bs * (need_quote ? 2 : 1); j++) (*buf)[(*len)++] = L'\\';
  if (need_quote) (*buf)[(*len)++] = L'"';
  (*buf)[*len] = L'\0';
}

int32_t comma_proc_spawn(
    const char *exe, const char *argv_nul, int32_t argc, const char *env_nul, int32_t envc, const char *cwd,
    const char *out_log) {
  if (!exe || !*exe || argc < 0 || envc < 0) return -1;
  wchar_t *wexe = bi_wide(exe);
  if (!wexe) return -1;
  wchar_t *cmdline = NULL;
  size_t clen = 0, ccap = 0;
  comma_win_append_quoted(&cmdline, &clen, &ccap, wexe);
  const char *p = argv_nul;
  for (int32_t i = 0; i < argc && p; i++) {
    wchar_t *wa = bi_wide(p);
    if (wa) {
      comma_win_append_quoted(&cmdline, &clen, &ccap, wa);
      free(wa);
    }
    p += strlen(p) + 1;
  }
  wchar_t *wcwd = (cwd && *cwd) ? bi_wide(cwd) : NULL;

  /* Build merged Unicode environment block if overrides are provided. */
  wchar_t *env_block = NULL;
  if (envc > 0 && env_nul) {
    LPWCH cur = GetEnvironmentStringsW();
    size_t ecap = 4096, elen = 0;
    env_block = (wchar_t *)malloc(ecap * sizeof(wchar_t));
    if (env_block) {
      /* Collect override keys for dedup. */
      const char **ov_ptrs = (const char **)calloc((size_t)envc, sizeof(const char *));
      const char *ep = env_nul;
      for (int32_t i = 0; i < envc; i++) {
        ov_ptrs[i] = ep;
        ep += strlen(ep) + 1;
      }
      if (cur) {
        for (const wchar_t *q = cur; *q; q += wcslen(q) + 1) {
          const wchar_t *eq = wcschr(q, L'=');
          int skip = 0;
          if (eq && eq > q) {
            for (int32_t i = 0; i < envc; i++) {
              const char *oeq = strchr(ov_ptrs[i], '=');
              if (!oeq) continue;
              wchar_t *wov = bi_wide(ov_ptrs[i]);
              if (wov) {
                wchar_t *woeq = wcschr(wov, L'=');
                if (woeq && (size_t)(eq - q) == (size_t)(woeq - wov) &&
                    _wcsnicmp(q, wov, (size_t)(eq - q)) == 0) {
                  skip = 1;
                }
                free(wov);
              }
              if (skip) break;
            }
          }
          if (!skip) {
            size_t sl = wcslen(q) + 1;
            if (elen + sl + 2 > ecap) {
              ecap = (elen + sl + 2) * 2;
              wchar_t *nb = (wchar_t *)realloc(env_block, ecap * sizeof(wchar_t));
              if (!nb) break;
              env_block = nb;
            }
            memcpy(env_block + elen, q, sl * sizeof(wchar_t));
            elen += sl;
          }
        }
        FreeEnvironmentStringsW(cur);
      }
      for (int32_t i = 0; i < envc; i++) {
        wchar_t *wov = bi_wide(ov_ptrs[i]);
        if (!wov) continue;
        size_t sl = wcslen(wov) + 1;
        if (elen + sl + 2 > ecap) {
          ecap = (elen + sl + 2) * 2;
          wchar_t *nb = (wchar_t *)realloc(env_block, ecap * sizeof(wchar_t));
          if (!nb) {
            free(wov);
            break;
          }
          env_block = nb;
        }
        memcpy(env_block + elen, wov, sl * sizeof(wchar_t));
        elen += sl;
        free(wov);
      }
      free(ov_ptrs);
      env_block[elen++] = L'\0';
    }
  }

  STARTUPINFOEXW si;
  PROCESS_INFORMATION pi;
  memset(&si, 0, sizeof si);
  si.StartupInfo.cb = sizeof si;
  memset(&pi, 0, sizeof pi);
  DWORD flags = CREATE_NO_WINDOW | (env_block ? CREATE_UNICODE_ENVIRONMENT : 0);
  /* (the child's output, appended to out_log when given, as Electron's station.ts keeps station.log; the log handle is
   * the only one the child inherits: PROC_THREAD_ATTRIBUTE_HANDLE_LIST) */
  HANDLE lh = INVALID_HANDLE_VALUE;
  LPPROC_THREAD_ATTRIBUTE_LIST attrs = NULL;
  if (out_log && *out_log) {
    wchar_t *wlog = bi_wide(out_log);
    if (wlog) {
      SECURITY_ATTRIBUTES sa = {sizeof sa, NULL, TRUE};
      lh = CreateFileW(wlog, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, &sa, OPEN_ALWAYS,
                       FILE_ATTRIBUTE_NORMAL, NULL);
      free(wlog);
    }
    SIZE_T asz = 0;
    if (lh != INVALID_HANDLE_VALUE) {
      (void)InitializeProcThreadAttributeList(NULL, 1, 0, &asz);
      attrs = (LPPROC_THREAD_ATTRIBUTE_LIST)malloc(asz);
      if (attrs && InitializeProcThreadAttributeList(attrs, 1, 0, &asz) &&
          UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &lh, sizeof lh, NULL, NULL)) {
        si.lpAttributeList = attrs;
        si.StartupInfo.dwFlags |= STARTF_USESTDHANDLES;
        si.StartupInfo.hStdInput = NULL;
        si.StartupInfo.hStdOutput = lh;
        si.StartupInfo.hStdError = lh;
        flags |= EXTENDED_STARTUPINFO_PRESENT;
      } else if (attrs) {
        free(attrs);
        attrs = NULL;
      }
    }
  }
  BOOL ok = CreateProcessW(wexe, cmdline, NULL, NULL, attrs ? TRUE : FALSE, flags, env_block, wcwd, &si.StartupInfo, &pi);
  if (attrs) {
    DeleteProcThreadAttributeList(attrs);
    free(attrs);
  }
  if (lh != INVALID_HANDLE_VALUE) CloseHandle(lh);
  free(wexe);
  free(cmdline);
  free(wcwd);
  free(env_block);
  if (!ok) return -1;
  CloseHandle(pi.hThread);
  comma_proc_lock();
  int32_t h = -1;
  for (int32_t i = 1; i <= COMMA_PROC_MAX; i++) {
    if (!comma_proc_slots[i]) {
      comma_proc_slots[i] = pi.hProcess;
      h = i;
      break;
    }
  }
  comma_proc_unlock();
  if (h < 0) {
    TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hProcess);
  }
  return h;
}

int32_t comma_proc_poll(int32_t h, int32_t *out_exit_code) {
  if (h <= 0 || h > COMMA_PROC_MAX) return -1;
  comma_proc_lock();
  HANDLE hp = comma_proc_slots[h];
  comma_proc_unlock();
  if (!hp) return -1;
  DWORD w = WaitForSingleObject(hp, 0);
  if (w == WAIT_TIMEOUT) return 0;
  if (w == WAIT_OBJECT_0) {
    DWORD code = 0;
    GetExitCodeProcess(hp, &code);
    if (out_exit_code) *out_exit_code = (int32_t)code;
    return 1;
  }
  return -1;
}

/* The launcher reads one JSON line per request. Only the child we started may receive it:
 * another process can create a pipe with the same name. */
static int comma_win_stop_launcher(HANDLE hp) {
  DWORD pid = GetProcessId(hp);
  if (!pid) return 0;
  wchar_t pipe_name[64];
  size_t cap = sizeof(pipe_name) / sizeof(pipe_name[0]);
  int n = swprintf(pipe_name, cap, L"\\\\.\\pipe\\comma-station-launcher-%lu", (unsigned long)pid);
  if (n < 0 || (size_t)n >= cap) return 0;

  HANDLE pipe;
  for (int retry = 0; ; ++retry) {
    pipe = CreateFileW(pipe_name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                       SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, NULL);
    if (pipe != INVALID_HANDLE_VALUE) break;
    if (GetLastError() != ERROR_PIPE_BUSY || retry == 2) return 0;
    if (!WaitNamedPipeW(pipe_name, 500) && GetLastError() != ERROR_SEM_TIMEOUT) return 0;
  }

  static const char stop_msg[] = "{\"op\":\"stop\"}\n";
  ULONG server_pid = 0;
  DWORD written = 0;
  int sent = GetNamedPipeServerProcessId(pipe, &server_pid) && server_pid == pid &&
             WriteFile(pipe, stop_msg, sizeof(stop_msg) - 1, &written, NULL) && written == sizeof(stop_msg) - 1;
  CloseHandle(pipe);
  return sent;
}

int32_t comma_proc_signal(int32_t h, int32_t force) {
  if (h <= 0 || h > COMMA_PROC_MAX) return -1;
  comma_proc_lock();
  HANDLE hp = comma_proc_slots[h];
  comma_proc_unlock();
  if (!hp) return -1;
  if (WaitForSingleObject(hp, 0) == WAIT_OBJECT_0) return 0;
  if (!force) {
    /* LocalStation::stop waits for the launcher and escalates when its grace period ends. */
    if (comma_win_stop_launcher(hp)) return 0;
    if (WaitForSingleObject(hp, 0) == WAIT_OBJECT_0) return 0;
  }
  if (TerminateProcess(hp, 1)) return 0;
  return WaitForSingleObject(hp, 0) == WAIT_OBJECT_0 ? 0 : -1;
}

void comma_proc_close(int32_t h) {
  if (h <= 0 || h > COMMA_PROC_MAX) return;
  comma_proc_lock();
  HANDLE hp = comma_proc_slots[h];
  comma_proc_slots[h] = NULL;
  comma_proc_unlock();
  if (hp) CloseHandle(hp);
}

static int32_t cd_win_mkdir_private_impl(const char *path);

int32_t comma_fs_mkdir_private(const char *path) {
  return cd_win_mkdir_private_impl(path);
}

/* (the last failure of comma_fs_write_atomic / comma_fs_write_journal on this thread: its stage, 1 the temporary file
 * made, 2 written, 3 put in place, and the system's error code; 0 none) */
static _Thread_local int32_t comma_fs_err_stage = 0;
static _Thread_local int32_t comma_fs_err_code = 0;
int32_t comma_fs_last_error_stage(void) { return comma_fs_err_stage; }
int32_t comma_fs_last_error_code(void) { return comma_fs_err_code; }

static int32_t comma_fs_write_atomic_impl(const char *path, const uint8_t *data, int32_t len, int32_t mode_0600, int32_t retries) {
  comma_fs_err_stage = 0;
  comma_fs_err_code = 0;
  if (!path || !*path || len < 0) return -1;
  static volatile LONG tmp_seq = 0;
  LONG seq = InterlockedIncrement(&tmp_seq);
  size_t plen = strlen(path);
  char *tmp = (char *)malloc(plen + 48);
  if (!tmp) return -1;
  snprintf(tmp, plen + 48, "%s.tmp.%lu.%ld", path, (unsigned long)GetCurrentProcessId(), (long)seq);
  wchar_t *wtmp = bi_wide(tmp);
  wchar_t *wdst = bi_wide(path);
  free(tmp);
  if (!wtmp || !wdst) {
    free(wtmp);
    free(wdst);
    return -1;
  }
  PSECURITY_DESCRIPTOR sd = NULL;
  SECURITY_ATTRIBUTES sa;
  SECURITY_ATTRIBUTES *psa = NULL;
  if (mode_0600) {
    if (!bi_win_owner_sd(&sd)) {
      comma_fs_err_stage = 1;
      comma_fs_err_code = (int32_t)GetLastError();
      free(wtmp);
      free(wdst);
      return -1;
    }
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = sd;
    sa.bInheritHandle = FALSE;
    psa = &sa;
  }
  HANDLE hf = CreateFileW(
      wtmp, GENERIC_WRITE, 0, psa, CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  if (sd) LocalFree(sd);
  if (hf == INVALID_HANDLE_VALUE) {
    comma_fs_err_stage = 1;
    comma_fs_err_code = (int32_t)GetLastError();
    free(wtmp);
    free(wdst);
    return -1;
  }
  int ok = 1;
  DWORD off = 0;
  while (off < (DWORD)len) {
    DWORD wr = 0;
    if (!WriteFile(hf, data + off, (DWORD)len - off, &wr, NULL) || wr == 0) {
      ok = 0;
      break;
    }
    off += wr;
  }
  if (!ok) {
    comma_fs_err_stage = 2;
    comma_fs_err_code = (int32_t)GetLastError();
  }
  CloseHandle(hf);
  /* (put in place; a reader that opened the file without FILE_SHARE_DELETE (an antivirus, an indexer) refuses it for a
   * moment: `retries` more tries, 200 ms apart, for those refusals only) */
  int placed = 0;
  if (ok) {
    for (int32_t i = 0;; i++) {
      if (MoveFileExW(wtmp, wdst, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        placed = 1;
        break;
      }
      DWORD e = GetLastError();
      comma_fs_err_stage = 3;
      comma_fs_err_code = (int32_t)e;
      if (i >= retries || (e != ERROR_SHARING_VIOLATION && e != ERROR_ACCESS_DENIED && e != ERROR_LOCK_VIOLATION)) break;
      Sleep(200);
    }
  }
  if (!placed) {
    DeleteFileW(wtmp);
    free(wtmp);
    free(wdst);
    return -1;
  }
  free(wtmp);
  free(wdst);
  comma_fs_err_stage = 0;
  comma_fs_err_code = 0;
  return 0;
}
int32_t comma_fs_write_atomic(const char *path, const uint8_t *data, int32_t len, int32_t mode_0600) {
  return comma_fs_write_atomic_impl(path, data, len, mode_0600, 0);
}
int32_t comma_fs_write_journal(const char *path, const uint8_t *data, int32_t len, int32_t mode_0600, int32_t retries) {
  return comma_fs_write_atomic_impl(path, data, len, mode_0600, retries < 0 ? 0 : retries);
}
#else
#include <pthread.h>
extern char **environ;

typedef struct {
  pid_t pid;
  int exited;
  int exit_code;
} comma_proc_t;

static pthread_mutex_t comma_proc_mu = PTHREAD_MUTEX_INITIALIZER;
static comma_proc_t *comma_proc_slots[COMMA_PROC_MAX + 1];

int32_t comma_proc_pid(void) { return (int32_t)getpid(); }
int32_t comma_proc_uid(void) { return (int32_t)getuid(); }

int32_t comma_proc_spawn(
    const char *exe, const char *argv_nul, int32_t argc, const char *env_nul, int32_t envc, const char *cwd,
    const char *out_log) {
  if (!exe || !*exe || argc < 0 || envc < 0) return -1;
  char **argv = (char **)calloc((size_t)argc + 2, sizeof(char *));
  if (!argv) return -1;
  argv[0] = (char *)exe;
  const char *p = argv_nul;
  for (int32_t i = 0; i < argc && p; i++) {
    argv[i + 1] = (char *)p;
    p += strlen(p) + 1;
  }
  argv[argc + 1] = NULL;

  /* Build merged envp in parent before fork() for async-signal safety. */
  size_t base_count = 0;
  if (environ) {
    while (environ[base_count]) base_count++;
  }
  const char **ov_ptrs = (envc > 0 && env_nul) ? (const char **)calloc((size_t)envc, sizeof(const char *)) : NULL;
  if (ov_ptrs) {
    const char *ep = env_nul;
    for (int32_t i = 0; i < envc; i++) {
      ov_ptrs[i] = ep;
      ep += strlen(ep) + 1;
    }
  }
  char **envp = (char **)calloc(base_count + (size_t)envc + 2, sizeof(char *));
  if (!envp) {
    free(ov_ptrs);
    free(argv);
    return -1;
  }
  size_t out_n = 0;
  for (size_t i = 0; i < base_count; i++) {
    const char *entry = environ[i];
    const char *eq = strchr(entry, '=');
    int replaced = 0;
    if (eq && ov_ptrs) {
      size_t klen = (size_t)(eq - entry);
      for (int32_t j = 0; j < envc; j++) {
        const char *oeq = strchr(ov_ptrs[j], '=');
        if (oeq && (size_t)(oeq - ov_ptrs[j]) == klen && memcmp(entry, ov_ptrs[j], klen) == 0) {
          replaced = 1;
          break;
        }
      }
    }
    if (!replaced) envp[out_n++] = (char *)entry;
  }
  if (ov_ptrs) {
    for (int32_t j = 0; j < envc; j++) {
      envp[out_n++] = (char *)ov_ptrs[j];
    }
  }
  envp[out_n] = NULL;

  /* (the child's output, appended to out_log when given, as Electron's station.ts keeps station.log: opened before
   * fork() so the child only dup2()s) */
  int lf = (out_log && *out_log) ? open(out_log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600) : -1;
  pid_t pid = fork();
  if (pid < 0) {
    if (lf >= 0) close(lf);
    free(envp);
    free(ov_ptrs);
    free(argv);
    return -1;
  }
  if (pid == 0) {
    int dn = open("/dev/null", O_RDWR);
    if (dn >= 0) {
      (void)dup2(dn, STDIN_FILENO);
      (void)dup2(lf >= 0 ? lf : dn, STDOUT_FILENO);
      (void)dup2(lf >= 0 ? lf : dn, STDERR_FILENO);
      if (dn > 2) close(dn);
    }
    if (cwd && *cwd) {
      (void)chdir(cwd);
    }
    execve(exe, argv, envp);
    _exit(127);
  }
  if (lf >= 0) close(lf);
  free(envp);
  free(ov_ptrs);
  free(argv);

  comma_proc_t *pr = (comma_proc_t *)calloc(1, sizeof *pr);
  if (!pr) {
    (void)kill(pid, SIGKILL);
    return -1;
  }
  pr->pid = pid;
  pthread_mutex_lock(&comma_proc_mu);
  int32_t h = -1;
  for (int32_t i = 1; i <= COMMA_PROC_MAX; i++) {
    if (!comma_proc_slots[i]) {
      comma_proc_slots[i] = pr;
      h = i;
      break;
    }
  }
  pthread_mutex_unlock(&comma_proc_mu);
  if (h < 0) {
    (void)kill(pid, SIGKILL);
    free(pr);
  }
  return h;
}

int32_t comma_proc_poll(int32_t h, int32_t *out_exit_code) {
  if (h <= 0 || h > COMMA_PROC_MAX) return -1;
  pthread_mutex_lock(&comma_proc_mu);
  comma_proc_t *pr = comma_proc_slots[h];
  if (!pr) {
    pthread_mutex_unlock(&comma_proc_mu);
    return -1;
  }
  if (pr->exited) {
    if (out_exit_code) *out_exit_code = pr->exit_code;
    pthread_mutex_unlock(&comma_proc_mu);
    return 1;
  }
  int st = 0;
  pid_t r = waitpid(pr->pid, &st, WNOHANG);
  if (r == 0) {
    pthread_mutex_unlock(&comma_proc_mu);
    return 0;
  }
  if (r > 0) {
    pr->exited = 1;
    pr->exit_code = WIFEXITED(st) ? WEXITSTATUS(st) : (WIFSIGNALED(st) ? (128 + WTERMSIG(st)) : 1);
    if (out_exit_code) *out_exit_code = pr->exit_code;
    pthread_mutex_unlock(&comma_proc_mu);
    return 1;
  }
  pthread_mutex_unlock(&comma_proc_mu);
  return -1;
}

int32_t comma_proc_signal(int32_t h, int32_t force) {
  if (h <= 0 || h > COMMA_PROC_MAX) return -1;
  pthread_mutex_lock(&comma_proc_mu);
  comma_proc_t *pr = comma_proc_slots[h];
  pid_t pid = (pr && !pr->exited) ? pr->pid : -1;
  pthread_mutex_unlock(&comma_proc_mu);
  if (pid <= 0) return 0;
  int rc = kill(pid, force ? SIGKILL : SIGTERM);
  return (rc == 0 || errno == ESRCH) ? 0 : -1;
}

void comma_proc_close(int32_t h) {
  if (h <= 0 || h > COMMA_PROC_MAX) return;
  pthread_mutex_lock(&comma_proc_mu);
  comma_proc_t *pr = comma_proc_slots[h];
  comma_proc_slots[h] = NULL;
  pthread_mutex_unlock(&comma_proc_mu);
  if (pr) {
    if (!pr->exited) {
      int st = 0;
      (void)waitpid(pr->pid, &st, WNOHANG);
    }
    free(pr);
  }
}

int32_t comma_fs_mkdir_private(const char *path) {
  if (!path || !*path) return -1;
  size_t n = strlen(path);
  char *buf = (char *)malloc(n + 1);
  if (!buf) return -1;
  memcpy(buf, path, n + 1);
  for (size_t i = 1; i <= n; i++) {
    if (buf[i] == '/' || buf[i] == '\0') {
      char saved = buf[i];
      buf[i] = '\0';
      if (buf[0] != '\0') {
        (void)mkdir(buf, 0700);
      }
      buf[i] = saved;
    }
  }
  (void)chmod(path, 0700);
  free(buf);
  return 0;
}

static _Thread_local int32_t comma_fs_err_stage = 0;
static _Thread_local int32_t comma_fs_err_code = 0;
int32_t comma_fs_last_error_stage(void) { return comma_fs_err_stage; }
int32_t comma_fs_last_error_code(void) { return comma_fs_err_code; }

int32_t comma_fs_write_atomic(const char *path, const uint8_t *data, int32_t len, int32_t mode_0600) {
  comma_fs_err_stage = 0;
  comma_fs_err_code = 0;
  if (!path || !*path || len < 0) return -1;
  static uint64_t tmp_seq = 0;
  uint64_t seq = __sync_add_and_fetch(&tmp_seq, 1);
  size_t plen = strlen(path);
  char *tmp = (char *)malloc(plen + 64);
  if (!tmp) return -1;
  snprintf(tmp, plen + 64, "%s.tmp.%ld.%llu", path, (long)getpid(), (unsigned long long)seq);
  mode_t mode = mode_0600 ? 0600 : 0644;
  int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
  if (fd < 0) {
    comma_fs_err_stage = 1;
    comma_fs_err_code = errno;
    free(tmp);
    return -1;
  }
  int32_t off = 0;
  int ok = 1;
  while (off < len) {
    ssize_t wr = write(fd, data + off, (size_t)(len - off));
    if (wr < 0 && errno == EINTR) continue;
    if (wr <= 0) {
      ok = 0;
      break;
    }
    off += (int32_t)wr;
  }
  if (!ok) {
    comma_fs_err_stage = 2;
    comma_fs_err_code = errno;
  }
  if (ok && mode_0600) (void)fchmod(fd, 0600);
  close(fd);
  if (ok && rename(tmp, path) != 0) {
    comma_fs_err_stage = 3;
    comma_fs_err_code = errno;
    ok = 0;
  }
  if (!ok) {
    (void)unlink(tmp);
    free(tmp);
    return -1;
  }
  free(tmp);
  return 0;
}
/* (a rename here is refused only for what a retry does not change) */
int32_t comma_fs_write_journal(const char *path, const uint8_t *data, int32_t len, int32_t mode_0600, int32_t retries) {
  (void)retries;
  return comma_fs_write_atomic(path, data, len, mode_0600);
}
#endif

/* --- Cross-platform local-station filesystem & clock helpers --- */
#ifndef _WIN32
#include <dirent.h>
#include <time.h>
#endif

int32_t comma_fs_exists(const char *path) {
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return 0;
  DWORD attrs = GetFileAttributesW(wpath);
  free(wpath);
  return attrs != INVALID_FILE_ATTRIBUTES ? 1 : 0;
#else
  struct stat st;
  return stat(path, &st) == 0 ? 1 : 0;
#endif
}

int64_t comma_fs_size(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return -1;
  WIN32_FILE_ATTRIBUTE_DATA fad;
  BOOL ok = GetFileAttributesExW(wpath, GetFileExInfoStandard, &fad);
  free(wpath);
  if (!ok) return -1;
  return ((int64_t)fad.nFileSizeHigh << 32) | (int64_t)fad.nFileSizeLow;
#else
  struct stat st;
  if (stat(path, &st) != 0) return -1;
  return (int64_t)st.st_size;
#endif
}

int64_t comma_fs_allocated_bytes(const char *path) {
  if (!path || !*path) return 0;
#ifdef _WIN32
  // The local sandbox is available only on macOS.
  return 0;
#else
  struct stat st;
  if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_blocks < 0) return 0;
  return (int64_t)st.st_blocks * 512;
#endif
}

// What the program was packed as, as NAME=VALUE lines (src/release.pion `packed_identity`): on Windows its own settings,
// RCDATA "INVAR_ENV" (a program packed before the rename: "MBUI_ENV"), which Invar's host takes its AppUserModelID,
// single run and shader folder from (win_life.h own_env_load); on macOS its bundle's identifier as INVAR_APP_ID (what
// the system knows the app by), when it runs from an `.app`; nothing elsewhere. Malloc'd, *out_len its length.
uint8_t *comma_packed_identity(int64_t *out_len) {
  *out_len = 0;
#if defined(_WIN32)
  HRSRC r = FindResourceW(NULL, L"INVAR_ENV", MAKEINTRESOURCEW(10));  // RT_RCDATA
  if (!r) r = FindResourceW(NULL, L"MBUI_ENV", MAKEINTRESOURCEW(10));
  HGLOBAL g = r ? LoadResource(NULL, r) : NULL;
  const char *p = g ? (const char *)LockResource(g) : NULL;
  DWORD n = r ? SizeofResource(NULL, r) : 0;
  uint8_t *out = (uint8_t *)malloc((size_t)n + 1);
  if (!out) return NULL;
  if (p && n > 0) memcpy(out, p, n);
  else n = 0;
  *out_len = (int64_t)n;
  return out;
#elif defined(__APPLE__)
  char id[512] = {0};
  CFBundleRef b = CFBundleGetMainBundle();
  CFURLRef url = b ? CFBundleCopyBundleURL(b) : NULL;
  CFStringRef ext = url ? CFURLCopyPathExtension(url) : NULL;
  CFStringRef bid = b ? CFBundleGetIdentifier(b) : NULL;
  if (ext && CFStringCompare(ext, CFSTR("app"), 0) == kCFCompareEqualTo && bid)
    CFStringGetCString(bid, id, sizeof id, kCFStringEncodingUTF8);
  if (ext) CFRelease(ext);
  if (url) CFRelease(url);
  size_t n = id[0] ? strlen("INVAR_APP_ID=") + strlen(id) + 1 : 0;
  uint8_t *out = (uint8_t *)malloc(n + 1);
  if (!out) return NULL;
  if (n) snprintf((char *)out, n + 1, "INVAR_APP_ID=%s\n", id);
  *out_len = (int64_t)n;
  return out;
#else
  uint8_t *out = (uint8_t *)malloc(1);
  return out;
#endif
}

// An exclusive lock on the file at `path` (made if missing), as the station's launcher takes `run/station.lock`
// (systems/station/native/launcher/src/data.rs `lock`: flock, or LockFileEx on the whole file): > 0 a handle this
// process holds until comma_fs_unlock (or it ends), 0 another holds it, < 0 the file does not open.
int64_t comma_fs_try_lock(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return -1;
  HANDLE h = CreateFileW(wpath, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                         OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) return -1;
  OVERLAPPED ov;
  memset(&ov, 0, sizeof ov);
  if (!LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, MAXDWORD, MAXDWORD, &ov)) {
    DWORD e = GetLastError();
    CloseHandle(h);
    return (e == ERROR_LOCK_VIOLATION || e == ERROR_IO_PENDING) ? 0 : -1;
  }
  return (int64_t)(intptr_t)h;
#else
  int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
    int e = errno;
    close(fd);
    return e == EWOULDBLOCK ? 0 : -1;
  }
  return (int64_t)fd + 1;
#endif
}

void comma_fs_unlock(int64_t h) {
  if (h <= 0) return;
#ifdef _WIN32
  CloseHandle((HANDLE)(intptr_t)h);
#else
  close((int)(h - 1));
#endif
}

// Gives the file at `to` the modification time of the one at `from` (tests: a replacement that keeps its size and time).
int comma_fs_copy_mtime(const char *from, const char *to) {
  if (!from || !to) return -1;
#ifdef _WIN32
  wchar_t *wf = bi_wide(from);
  wchar_t *wt = bi_wide(to);
  int rc = -1;
  if (wf && wt) {
    WIN32_FILE_ATTRIBUTE_DATA fad;
    if (GetFileAttributesExW(wf, GetFileExInfoStandard, &fad)) {
      HANDLE h = CreateFileW(wt, FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, 0, NULL);
      if (h != INVALID_HANDLE_VALUE) {
        rc = SetFileTime(h, NULL, NULL, &fad.ftLastWriteTime) ? 0 : -1;
        CloseHandle(h);
      }
    }
  }
  free(wf);
  free(wt);
  return rc;
#else
  struct stat st;
  if (stat(from, &st) != 0) return -1;
  struct timespec ts[2];
#if defined(__APPLE__)
  ts[0] = st.st_atimespec;
  ts[1] = st.st_mtimespec;
#else
  ts[0] = st.st_atim;
  ts[1] = st.st_mtim;
#endif
  return utimensat(AT_FDCWD, to, ts, 0) == 0 ? 0 : -1;
#endif
}

// Removes the directory at `path` only if it is empty (rmdir, RemoveDirectoryW: both refuse one with anything in it):
// 0 removed, -1 not.
int comma_fs_rmdir_empty(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return -1;
  BOOL ok = RemoveDirectoryW(wpath);
  free(wpath);
  return ok ? 0 : -1;
#else
  return rmdir(path) == 0 ? 0 : -1;
#endif
}

uint8_t *comma_fs_read_file(const char *path, int64_t *out_len) {
  if (out_len) *out_len = -1;
  if (!path || !*path) return NULL;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return NULL;
  HANDLE h = CreateFileW(
      wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) return NULL;
  BY_HANDLE_FILE_INFORMATION fi;
  if (!GetFileInformationByHandle(h, &fi) ||
      (fi.dwFileAttributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY)) != 0) {
    CloseHandle(h);
    return NULL;
  }
  LARGE_INTEGER sz;
  if (!GetFileSizeEx(h, &sz) || sz.QuadPart < 0 || sz.QuadPart > COMMA_MAX_SNAPSHOT_BYTES) {
    CloseHandle(h);
    return NULL;
  }
  size_t total = (size_t)sz.QuadPart;
  uint8_t *buf = (uint8_t *)malloc(total + 1);
  if (!buf) {
    CloseHandle(h);
    return NULL;
  }
  size_t off = 0;
  while (off < total) {
    DWORD chunk = (total - off) > (1U << 24) ? (1U << 24) : (DWORD)(total - off);
    DWORD got = 0;
    if (!ReadFile(h, buf + off, chunk, &got, NULL) || got == 0) {
      free(buf);
      CloseHandle(h);
      return NULL;
    }
    off += got;
  }
  CloseHandle(h);
  buf[total] = 0;
  if (out_len) *out_len = (int64_t)total;
  return buf;
#else
  int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return NULL;
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || (int64_t)st.st_size > COMMA_MAX_SNAPSHOT_BYTES) {
    close(fd);
    return NULL;
  }
  size_t total = (size_t)st.st_size;
  uint8_t *buf = (uint8_t *)malloc(total + 1);
  if (!buf) {
    close(fd);
    return NULL;
  }
  size_t off = 0;
  while (off < total) {
    ssize_t r = read(fd, buf + off, total - off);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) {
      free(buf);
      close(fd);
      return NULL;
    }
    off += (size_t)r;
  }
  close(fd);
  buf[total] = 0;
  if (out_len) *out_len = (int64_t)total;
  return buf;
#endif
}

int32_t comma_fs_rename(const char *src, const char *dst) {
  if (!src || !*src || !dst || !*dst) return -1;
#ifdef _WIN32
  wchar_t *wsrc = bi_wide(src);
  wchar_t *wdst = bi_wide(dst);
  if (!wsrc || !wdst) {
    free(wsrc);
    free(wdst);
    return -1;
  }
  BOOL ok = MoveFileExW(wsrc, wdst, MOVEFILE_REPLACE_EXISTING);
  free(wsrc);
  free(wdst);
  return ok ? 0 : -1;
#else
  return rename(src, dst) == 0 ? 0 : -1;
#endif
}

/* A folder moved to `dst` only where nothing is there: 0 moved, else the system's error code (Windows GetLastError,
 * elsewhere errno; -1 a bad argument). Never replaces what is at `dst`. */
int32_t comma_fs_rename_dir(const char *src, const char *dst) {
  if (!src || !*src || !dst || !*dst) return -1;
#ifdef _WIN32
  wchar_t *wsrc = bi_wide(src);
  wchar_t *wdst = bi_wide(dst);
  if (!wsrc || !wdst) {
    free(wsrc);
    free(wdst);
    return -1;
  }
  BOOL ok = MoveFileExW(wsrc, wdst, 0);
  int32_t e = ok ? 0 : (int32_t)GetLastError();
  free(wsrc);
  free(wdst);
  return ok ? 0 : (e == 0 ? -1 : e);
#elif defined(__APPLE__)
  return renamex_np(src, dst, RENAME_EXCL) == 0 ? 0 : (errno == 0 ? -1 : errno);
#else
  /* (renameat2's RENAME_NOREPLACE; where the kernel or the file system has none (ENOSYS, EINVAL), that error: nothing
   * moved, both kept, never a look then a rename that something at the target in between would lose) */
  if (syscall(SYS_renameat2, AT_FDCWD, src, AT_FDCWD, dst, 1u) == 0) return 0;
  return errno == 0 ? -1 : errno;
#endif
}

char *comma_fs_list_dir(const char *dir, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!dir || !*dir) return NULL;
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) return NULL;
#ifdef _WIN32
  size_t dlen = strlen(dir);
  char *pat = (char *)malloc(dlen + 4);
  if (!pat) {
    free(buf);
    return NULL;
  }
  memcpy(pat, dir, dlen);
  pat[dlen] = '\\';
  pat[dlen + 1] = '*';
  pat[dlen + 2] = '\0';
  wchar_t *wpat = bi_wide(pat);
  free(pat);
  if (!wpat) {
    free(buf);
    return NULL;
  }
  WIN32_FIND_DATAW fd;
  HANDLE h = FindFirstFileW(wpat, &fd);
  free(wpat);
  if (h == INVALID_HANDLE_VALUE) {
    free(buf);
    return NULL;
  }
  do {
    if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
    int need = WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, NULL, 0, NULL, NULL);
    if (need <= 1) continue;
    if (len + (size_t)need + 2 > cap) {
      size_t ncap = (cap * 2) + (size_t)need + 64;
      char *nb = (char *)realloc(buf, ncap);
      if (!nb) break;
      buf = nb;
      cap = ncap;
    }
    WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, buf + len, need, NULL, NULL);
    len += (size_t)(need - 1);
    buf[len++] = '\n';
  } while (FindNextFileW(h, &fd));
  FindClose(h);
#else
  DIR *dp = opendir(dir);
  if (!dp) {
    free(buf);
    return NULL;
  }
  struct dirent *de;
  while ((de = readdir(dp)) != NULL) {
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
    size_t nlen = strlen(de->d_name);
    if (len + nlen + 2 > cap) {
      size_t ncap = (cap * 2) + nlen + 64;
      char *nb = (char *)realloc(buf, ncap);
      if (!nb) break;
      buf = nb;
      cap = ncap;
    }
    memcpy(buf + len, de->d_name, nlen);
    len += nlen;
    buf[len++] = '\n';
  }
  closedir(dp);
#endif
  buf[len] = '\0';
  if (out_len) *out_len = (int64_t)len;
  return buf;
}

// The names in `dir`, each followed by a NUL, all or nothing: NULL when the directory does not open, or any entry or
// the listing itself fails part way (never a partial list taken for the whole). *out_len the bytes; an empty directory
// gives a non-NULL buffer and 0.
char *comma_fs_list_dir_whole(const char *dir, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!dir || !*dir) return NULL;
  size_t cap = 4096;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) return NULL;
#ifdef _WIN32
  size_t dlen = strlen(dir);
  char *pat = (char *)malloc(dlen + 4);
  if (!pat) { free(buf); return NULL; }
  memcpy(pat, dir, dlen);
  pat[dlen] = '\\';
  pat[dlen + 1] = '*';
  pat[dlen + 2] = '\0';
  wchar_t *wpat = bi_wide(pat);
  free(pat);
  if (!wpat) { free(buf); return NULL; }
  WIN32_FIND_DATAW fd;
  HANDLE h = FindFirstFileW(wpat, &fd);
  free(wpat);
  if (h == INVALID_HANDLE_VALUE) { free(buf); return NULL; }
  int ok = 1;
  do {
    if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
    int need = WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, NULL, 0, NULL, NULL);
    if (need <= 1) { ok = 0; break; }
    if (len + (size_t)need + 1 > cap) {
      size_t ncap = (cap * 2) + (size_t)need + 64;
      char *nb = (char *)realloc(buf, ncap);
      if (!nb) { ok = 0; break; }
      buf = nb;
      cap = ncap;
    }
    WideCharToMultiByte(CP_UTF8, 0, fd.cFileName, -1, buf + len, need, NULL, NULL);
    len += (size_t)need;  // (its NUL kept)
  } while (FindNextFileW(h, &fd));
  if (ok && GetLastError() != ERROR_NO_MORE_FILES) ok = 0;
  FindClose(h);
  if (!ok) { free(buf); return NULL; }
#else
  DIR *dp = opendir(dir);
  if (!dp) { free(buf); return NULL; }
  struct dirent *de;
  int ok = 1;
  for (;;) {
    errno = 0;
    de = readdir(dp);
    if (!de) { if (errno != 0) ok = 0; break; }
    if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
    size_t nlen = strlen(de->d_name);
    if (len + nlen + 1 > cap) {
      size_t ncap = (cap * 2) + nlen + 64;
      char *nb = (char *)realloc(buf, ncap);
      if (!nb) { ok = 0; break; }
      buf = nb;
      cap = ncap;
    }
    memcpy(buf + len, de->d_name, nlen + 1);
    len += nlen + 1;
  }
  closedir(dp);
  if (!ok) { free(buf); return NULL; }
#endif
  if (out_len) *out_len = (int64_t)len;
  return buf;
}

int32_t comma_fs_chmod_exec(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  return 0;
#else
  return chmod(path, 0700) == 0 ? 0 : -1;
#endif
}

int64_t comma_clock_now_ms(void) {
#ifdef _WIN32
  FILETIME ft;
  GetSystemTimeAsFileTime(&ft);
  ULARGE_INTEGER ui;
  ui.LowPart = ft.dwLowDateTime;
  ui.HighPart = ft.dwHighDateTime;
  return (int64_t)((ui.QuadPart - 116444736000000000ULL) / 10000ULL);
#else
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
#endif
}

void comma_sleep_ms(int32_t ms) {
  if (ms <= 0) return;
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  struct timespec req;
  req.tv_sec = ms / 1000;
  req.tv_nsec = (long)(ms % 1000) * 1000000L;
  while (nanosleep(&req, &req) != 0 && errno == EINTR) {}
#endif
}

// What is at `path`, the link itself never followed: 0 nothing, 1 a plain file, 2 a directory, 3 anything else (a
// link, a junction, a device), -1 it could not be told (a lookup that failed other than for a missing path). For a plain
// file *out_vol and *out_id are its identity: the volume and the file's number on it (POSIX st_dev and st_ino; Windows
// the volume serial and the NTFS file index), which a rename keeps and a new file by the same name does not have.
int comma_fs_kind(const char *path, int64_t *out_vol, int64_t *out_id) {
  if (out_vol) *out_vol = -1;
  if (out_id) *out_id = -1;
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return -1;
  WIN32_FILE_ATTRIBUTE_DATA fad;
  if (!GetFileAttributesExW(wpath, GetFileExInfoStandard, &fad)) {
    DWORD e = GetLastError();
    free(wpath);
    return (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND) ? 0 : -1;
  }
  if (fad.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) { free(wpath); return 3; }
  int is_dir = (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
  HANDLE h = CreateFileW(wpath, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                         FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, NULL);
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) return -1;
  BY_HANDLE_FILE_INFORMATION info;
  BOOL ok = GetFileInformationByHandle(h, &info);
  CloseHandle(h);
  if (!ok) return -1;
  if (out_vol) *out_vol = (int64_t)info.dwVolumeSerialNumber;
  if (out_id) *out_id = ((int64_t)info.nFileIndexHigh << 32) | (int64_t)info.nFileIndexLow;
  return is_dir ? 2 : 1;
#else
  struct stat st;
  if (lstat(path, &st) != 0) return (errno == ENOENT || errno == ENOTDIR) ? 0 : -1;
  if (S_ISDIR(st.st_mode)) {
    if (out_vol) *out_vol = (int64_t)st.st_dev;
    if (out_id) *out_id = (int64_t)st.st_ino;
    return 2;
  }
  if (!S_ISREG(st.st_mode)) return 3;
  if (out_vol) *out_vol = (int64_t)st.st_dev;
  if (out_id) *out_id = (int64_t)st.st_ino;
  return 1;
#endif
}

// Opens `path` without following symlinks and stats the open handle (`snapshot-store.ts:317-340`):
// 1 = opened regular file (*out_kind = 1, *out_size = byte size),
// 2 = non-regular / symlink / reparse point (*out_kind = 2, *out_size = -1),
// 0 = cannot open (*out_kind = 0, *out_size = -1).
int comma_fs_open_check(const char *path, int *out_kind, int64_t *out_size) {
  if (out_kind) *out_kind = 0;
  if (out_size) *out_size = -1;
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return 0;
  HANDLE h = CreateFileW(
      wpath,
      GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL,
      OPEN_EXISTING,
      FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
      NULL);
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) return 0;
  BY_HANDLE_FILE_INFORMATION info;
  BOOL ok = GetFileInformationByHandle(h, &info);
  CloseHandle(h);
  if (!ok) return 0;
  if ((info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0) {
    if (out_kind) *out_kind = 2;
    return 2;
  }
  if (out_kind) *out_kind = 1;
  if (out_size) *out_size = ((int64_t)info.nFileSizeHigh << 32) | (int64_t)info.nFileSizeLow;
  return 1;
#else
  int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) {
    if (errno == ELOOP) {
      if (out_kind) *out_kind = 2;
      return 2;
    }
    return 0;
  }
  struct stat st;
  int rc = fstat(fd, &st);
  close(fd);
  if (rc != 0) return 0;
  if (!S_ISREG(st.st_mode)) {
    if (out_kind) *out_kind = 2;
    return 2;
  }
  if (out_kind) *out_kind = 1;
  if (out_size) *out_size = (int64_t)st.st_size;
  return 1;
#endif
}

// A file copied a chunk at a time (snapshot-store.ts `snapshot`): `src` open for reading and its metadata as it was
// opened, and `dst`, made by this copy (O_EXCL) and private to its owner, open for writing. comma_fs_copy_open gives
// the copy, or 0 with *out_err 1 (source refused), 2 (destination creation failed) or 3 (source missing). *out_size is
// the source's size as opened.
typedef struct {
#ifdef _WIN32
  HANDLE src, dst;
  BY_HANDLE_FILE_INFORMATION id;
  FILE_BASIC_INFO times;
#else
  int src, dst;
  struct stat st;
#endif
} comma_fs_copy_t;

#ifdef _WIN32
static int cd_win_is_ascii_alpha_w(wchar_t c);

// Split off just the drive or UNC share. No part below it may be resolved by a full-path open.
static wchar_t *comma_copy_relative(wchar_t *path) {
  for (wchar_t *p = path; *p; p++) if (*p == L'/') *p = L'\\';
  if (path[0] == L'\\' && path[1] != L'\\') return path + 1; // current drive
  int extended = wcsncmp(path, L"\\\\?\\", 4) == 0;
  wchar_t *p = extended ? path + 4 : path;
  if (cd_win_is_ascii_alpha_w(*p) && p[1] == L':' && p[2] == L'\\') return p + 3;
  if (extended && _wcsnicmp(p, L"UNC\\", 4) == 0) p += 4;
  else if (!extended && wcsncmp(p, L"\\\\", 2) == 0 && wcsncmp(p, L"\\\\.\\", 4) != 0) p += 2;
  else return NULL;
  for (int i = 0; i < 2; i++) {
    wchar_t *end = wcschr(p, L'\\');
    if (!end || end == p) return NULL;
    p = end + 1;
  }
  return p;
}

// CreateFileW's OPEN_REPARSE_POINT covers the last component only. Open each child relative to
// the directory handle just checked, never re-resolving a checked prefix. A non-null owner means
// exclusive creation of the private destination. The desktop and standalone tests link no ntdll.lib.
static HANDLE comma_copy_open_win(wchar_t *path, PSECURITY_DESCRIPTOR owner, int32_t *err) {
  HMODULE nt = GetModuleHandleW(L"ntdll.dll");
  if (!nt) return INVALID_HANDLE_VALUE;
  __typeof__(&NtCreateFile) open_at = (void *)GetProcAddress(nt, "NtCreateFile");
  __typeof__(&RtlNtStatusToDosError) dos_error = (void *)GetProcAddress(nt, "RtlNtStatusToDosError");
  wchar_t *part = comma_copy_relative(path);
  if (!open_at || !dos_error || !part || !*part) return INVALID_HANDLE_VALUE;
  const DWORD share = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
  const DWORD traverse = FILE_TRAVERSE | FILE_READ_ATTRIBUTES;
  wchar_t first = *part;
  *part = 0;
  HANDLE dir = CreateFileW(path, traverse, share, NULL, OPEN_EXISTING,
                           FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  *part = first;
  if (dir == INVALID_HANDLE_VALUE) return INVALID_HANDLE_VALUE;
  for (;;) {
    BY_HANDLE_FILE_INFORMATION info;
    if (GetFileType(dir) != FILE_TYPE_DISK || !GetFileInformationByHandle(dir, &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != FILE_ATTRIBUTE_DIRECTORY) break;
    while (*part == L'\\') part++;
    wchar_t *end = wcschr(part, L'\\');
    size_t len = end ? (size_t)(end - part) : wcslen(part);
    if (!len || len > UINT16_MAX / sizeof(wchar_t) || (len == 2 && part[0] == L'.' && part[1] == L'.')) break;
    if (end && len == 1 && *part == L'.') { part = end + 1; continue; }
    if (wmemchr(part, L':', len)) break; // no alternate data streams
    USHORT bytes = (USHORT)(len * sizeof(wchar_t));
    UNICODE_STRING name = {bytes, bytes, part};
    int create = !end && owner;
    OBJECT_ATTRIBUTES attrs = {.Length = sizeof attrs, .RootDirectory = dir, .ObjectName = &name,
                               .Attributes = OBJ_CASE_INSENSITIVE | OBJ_DONT_REPARSE,
                               .SecurityDescriptor = create ? owner : NULL};
    IO_STATUS_BLOCK io;
    HANDLE next;
    DWORD access = end ? traverse : create ? (GENERIC_WRITE | FILE_READ_ATTRIBUTES | DELETE) : GENERIC_READ;
    DWORD options = FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT |
                    (end ? FILE_DIRECTORY_FILE : FILE_NON_DIRECTORY_FILE | FILE_SEQUENTIAL_ONLY);
    NTSTATUS status = open_at(&next, access | SYNCHRONIZE, &attrs, &io, NULL, FILE_ATTRIBUTE_NORMAL,
                              create ? 0 : share, create ? FILE_CREATE : FILE_OPEN, options, NULL, 0);
    CloseHandle(dir);
    if (status < 0) {
      DWORD e = dos_error(status);
      if (!owner && (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND)) *err = 3;
      return INVALID_HANDLE_VALUE;
    }
    if (!end) {
      if (!create || (GetFileInformationByHandle(next, &info) && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)))
        return next;
      FILE_DISPOSITION_INFO discard = {TRUE};
      SetFileInformationByHandle(next, FileDispositionInfo, &discard, sizeof discard);
      CloseHandle(next);
      return INVALID_HANDLE_VALUE;
    }
    dir = next;
    part = end + 1;
  }
  CloseHandle(dir);
  return INVALID_HANDLE_VALUE;
}

static int comma_fs_copy_stat(HANDLE h, BY_HANDLE_FILE_INFORMATION *id, FILE_BASIC_INFO *times) {
  // (first: a pipe or a device is no plain file, and may not answer what is asked of one)
  return GetFileType(h) == FILE_TYPE_DISK && GetFileInformationByHandle(h, id) && GetFileInformationByHandleEx(h, FileBasicInfo, times, sizeof *times) &&
         (id->dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) == 0;
}
#else
// Anchor both paths at the filesystem root. Each openat sees a single name under an already
// opened directory, even if that directory gets renamed while the walk is in progress.
static int comma_copy_open_posix(const char *path, int flags, int32_t *err) {
  if (*path != '/') return -1;
  const char *root = "/";
#ifdef __APPLE__
  // Electron's throughMacosPrivateAlias: map only these system temporary paths, never realpath a selection.
  if (!strncmp(path, "/var/", 5) || !strncmp(path, "/tmp/", 5)) root = "/private";
#endif
  int dirs = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
#ifdef O_PATH
  dirs |= O_PATH; // require search permission, not a directory listing
#elif defined(O_SEARCH)
  dirs |= O_SEARCH;
#else
  dirs |= O_RDONLY;
#endif
  char *parts = strdup(path + 1);
  if (!parts) return -1;
  int fd = open(root, dirs);
  char *part = parts;
  while (fd >= 0) {
    while (*part == '/') part++;
    char *end = strchr(part, '/');
    if (end) *end = '\0';
    if (!*part || strcmp(part, "..") == 0) {
      close(fd);
      fd = -1;
      break;
    }
    int next = openat(fd, part, end ? dirs : flags | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (next < 0 && errno == ENOENT && !(flags & O_CREAT)) *err = 3;
    close(fd);
    fd = next;
    if (!end) break;
    part = end + 1;
  }
  free(parts);
  return fd;
}
#endif

int64_t comma_fs_copy_open(const char *src, const char *dst, int64_t *out_size, int32_t *out_err) {
  *out_size = -1;
  *out_err = 1;
  if (!src || !*src) return 0;
  if (!dst || !*dst) { *out_err = 2; return 0; }
  comma_fs_copy_t *c = (comma_fs_copy_t *)calloc(1, sizeof *c);
  if (!c) return 0;
#ifdef _WIN32
  wchar_t *ws = bi_wide(src);
  wchar_t *wd = bi_wide(dst);
  if (!ws || !wd) {
    if (ws) *out_err = 2;
    free(ws);
    free(wd);
    free(c);
    return 0;
  }
  c->src = comma_copy_open_win(ws, NULL, out_err);
  free(ws);
  if (c->src == INVALID_HANDLE_VALUE || !comma_fs_copy_stat(c->src, &c->id, &c->times)) {
    if (c->src != INVALID_HANDLE_VALUE) CloseHandle(c->src);
    free(wd);
    free(c);
    return 0;
  }
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    CloseHandle(c->src);
    free(wd);
    free(c);
    *out_err = 2;
    return 0;
  }
  c->dst = comma_copy_open_win(wd, sd, out_err);
  LocalFree(sd);
  free(wd);
  if (c->dst == INVALID_HANDLE_VALUE) {
    CloseHandle(c->src);
    free(c);
    *out_err = 2;
    return 0;
  }
  *out_size = ((int64_t)c->id.nFileSizeHigh << 32) | (int64_t)c->id.nFileSizeLow;
#else
  // (O_NONBLOCK: a pipe at the path is told as not a plain file, never waited on)
  c->src = comma_copy_open_posix(src, O_RDONLY | O_NONBLOCK, out_err);
  if (c->src < 0 || fstat(c->src, &c->st) != 0 || !S_ISREG(c->st.st_mode)) {
    if (c->src >= 0) close(c->src);
    free(c);
    return 0;
  }
  c->dst = comma_copy_open_posix(dst, O_WRONLY | O_CREAT | O_EXCL, out_err);
  if (c->dst < 0) {
    close(c->src);
    free(c);
    *out_err = 2;
    return 0;
  }
  *out_size = (int64_t)c->st.st_size;
#endif
  *out_err = 0;
  return (int64_t)(intptr_t)c;
}

// The next chunk, at most `cap` bytes, read into `buf`: how many (0: the file's end), or -1 where it does not read.
int32_t comma_fs_copy_read(int64_t h, uint8_t *buf, int32_t cap) {
  // (room for none is no file's end)
  if (!h || !buf || cap <= 0) return -1;
  comma_fs_copy_t *c = (comma_fs_copy_t *)(intptr_t)h;
#ifdef _WIN32
  DWORD n = 0;
  return ReadFile(c->src, buf, (DWORD)cap, &n, NULL) ? (int32_t)n : -1;
#else
  ssize_t n;
  do n = read(c->src, buf, (size_t)cap);
  while (n < 0 && errno == EINTR);
  return (int32_t)n;
#endif
}

// `len` bytes of `buf` written after what the copy holds: 0 once all are, else -1.
int32_t comma_fs_copy_write(int64_t h, const uint8_t *buf, int32_t len) {
  if (!h || len < 0 || (!buf && len > 0)) return -1;
  comma_fs_copy_t *c = (comma_fs_copy_t *)(intptr_t)h;
  int32_t off = 0;
  while (off < len) {
#ifdef _WIN32
    DWORD n = 0;
    if (!WriteFile(c->dst, buf + off, (DWORD)(len - off), &n, NULL) || n == 0) return -1;
#else
    ssize_t n = write(c->dst, buf + off, (size_t)(len - off));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return -1;
#endif
    off += (int32_t)n;
  }
  return 0;
}

// Whether the source is still as it was opened (snapshot-store.ts `sameSourceSnapshot`): the same plain file, its mode,
// its times of change and its size, which is the `total` bytes read of it.
int32_t comma_fs_copy_same(int64_t h, int64_t total) {
  if (!h) return 0;
  comma_fs_copy_t *c = (comma_fs_copy_t *)(intptr_t)h;
#ifdef _WIN32
  BY_HANDLE_FILE_INFORMATION id;
  FILE_BASIC_INFO times;
  if (!comma_fs_copy_stat(c->src, &id, &times)) return 0;
  return id.dwVolumeSerialNumber == c->id.dwVolumeSerialNumber && id.nFileIndexHigh == c->id.nFileIndexHigh &&
         id.nFileIndexLow == c->id.nFileIndexLow && id.nFileSizeHigh == c->id.nFileSizeHigh &&
         id.nFileSizeLow == c->id.nFileSizeLow && (((int64_t)id.nFileSizeHigh << 32) | (int64_t)id.nFileSizeLow) == total &&
         times.LastWriteTime.QuadPart == c->times.LastWriteTime.QuadPart &&
         times.ChangeTime.QuadPart == c->times.ChangeTime.QuadPart;
#else
  struct stat st;
  if (fstat(c->src, &st) != 0) return 0;
#ifdef __APPLE__
  int times = st.st_mtimespec.tv_sec == c->st.st_mtimespec.tv_sec && st.st_mtimespec.tv_nsec == c->st.st_mtimespec.tv_nsec &&
              st.st_ctimespec.tv_sec == c->st.st_ctimespec.tv_sec && st.st_ctimespec.tv_nsec == c->st.st_ctimespec.tv_nsec;
#else
  int times = st.st_mtim.tv_sec == c->st.st_mtim.tv_sec && st.st_mtim.tv_nsec == c->st.st_mtim.tv_nsec &&
              st.st_ctim.tv_sec == c->st.st_ctim.tv_sec && st.st_ctim.tv_nsec == c->st.st_ctim.tv_nsec;
#endif
  return times && st.st_dev == c->st.st_dev && st.st_ino == c->st.st_ino && st.st_mode == c->st.st_mode &&
         st.st_size == c->st.st_size && (int64_t)st.st_size == total;
#endif
}

// Ends the copy: `keep` puts what was written on the disk first. 0, or -1 where that (or closing it) failed.
int32_t comma_fs_copy_close(int64_t h, int32_t keep) {
  if (!h) return -1;
  comma_fs_copy_t *c = (comma_fs_copy_t *)(intptr_t)h;
#ifdef _WIN32
  int ok = !keep || FlushFileBuffers(c->dst);
  if (!CloseHandle(c->dst)) ok = 0;
  CloseHandle(c->src);
#else
  int ok = !keep || fsync(c->dst) == 0;
  if (close(c->dst) != 0) ok = 0;
  close(c->src);
#endif
  free(c);
  return ok ? 0 : -1;
}

/* --- A path asked as Node asks it (the Electron app's `fs.access` and `fs.readFile`: links followed), for what the
 * Electron app counted (analytics_launch.pion) ---
 * Missing is what Node calls ENOENT (on Windows libuv's uv_translate_sys_error: a file or path not found, an invalid
 * name, path or drive); anything else is an error, never missing. */
#ifdef _WIN32
static int bi_win_missing(DWORD e) {
  return e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND || e == ERROR_INVALID_NAME || e == ERROR_BAD_PATHNAME ||
         e == ERROR_INVALID_DRIVE || e == ERROR_INVALID_REPARSE_DATA;
}
#endif

/* `fs.access(path)`: 1 there, 0 missing, -1 any other error (POSIX access(2) follows a link and fails ENOTDIR through a
 * file; Windows libuv asks GetFileAttributesW, which answers for a link itself). */
int comma_fs_access(const char *path) {
  if (!path || !*path) return 0;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return -1;
  DWORD attr = GetFileAttributesW(wpath);
  DWORD e = attr == INVALID_FILE_ATTRIBUTES ? GetLastError() : 0;
  free(wpath);
  if (attr != INVALID_FILE_ATTRIBUTES) return 1;
  return bi_win_missing(e) ? 0 : -1;
#else
  if (access(path, F_OK) == 0) return 1;
  return errno == ENOENT ? 0 : -1;
#endif
}

/* `fs.readFile(path)`: the file's bytes (malloc'ed, comma_browser_free), a link followed; NULL with *out_len -2 when it
 * is missing, -1 for any other error (a directory, a named pipe or other file that is not a plain one, a path through a
 * file on POSIX, more than 1 MiB: where Node reads any size, a record that large counts nothing here). */
uint8_t *comma_fs_read_follow(const char *path, int64_t *out_len) {
  if (out_len) *out_len = -1;
  if (!path || !*path) return NULL;
  const int64_t cap = 1024 * 1024;
  uint8_t *buf = NULL;
  size_t total = 0;
#ifdef _WIN32
  wchar_t *wpath = bi_wide(path);
  if (!wpath) return NULL;
  HANDLE h = CreateFileW(wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                         FILE_ATTRIBUTE_NORMAL, NULL);
  DWORD e = h == INVALID_HANDLE_VALUE ? GetLastError() : 0;
  free(wpath);
  if (h == INVALID_HANDLE_VALUE) {
    if (out_len && bi_win_missing(e)) *out_len = -2;
    return NULL;
  }
  LARGE_INTEGER sz;
  if (!GetFileSizeEx(h, &sz) || sz.QuadPart < 0 || sz.QuadPart > cap) {
    CloseHandle(h);
    return NULL;
  }
  total = (size_t)sz.QuadPart;
  buf = (uint8_t *)malloc(total + 1);
  size_t off = 0;
  while (buf && off < total) {
    DWORD got = 0;
    if (!ReadFile(h, buf + off, (DWORD)(total - off), &got, NULL) || got == 0) {
      free(buf);
      buf = NULL;
      break;
    }
    off += got;
  }
  CloseHandle(h);
#else
  /* (O_NONBLOCK: a named pipe with no writer is opened at once, then refused as no plain file, never waited on) */
  int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
  if (fd < 0) {
    if (out_len && errno == ENOENT) *out_len = -2;
    return NULL;
  }
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || (int64_t)st.st_size > cap) {
    close(fd);
    return NULL;
  }
  total = (size_t)st.st_size;
  buf = (uint8_t *)malloc(total + 1);
  size_t off = 0;
  while (buf && off < total) {
    ssize_t r = read(fd, buf + off, total - off);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) {
      free(buf);
      buf = NULL;
      break;
    }
    off += (size_t)r;
  }
  close(fd);
#endif
  if (!buf) return NULL;
  buf[total] = 0;
  if (out_len) *out_len = (int64_t)total;
  return buf;
}

/* One file written through its own handle (proactivity_preview_host.pion's save of a draft, AtomicFs): `how` 1 a new
 * owner-only file (`O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC`, 0600: never an existing file, never through a
 * link), 2 a directory read-only (its fsync after a rename). The handle (>= 0), or -2 the disk or the quota is full
 * (ENOSPC, EDQUOT), -1 anything else. Write, fsync and close answer 0 or the same codes. Windows answers -1: the
 * preview is macOS-only. */
#ifndef _WIN32
static int32_t comma_fs_fd_err(void) {
#ifdef EDQUOT
  if (errno == EDQUOT) return -2;
#endif
  return errno == ENOSPC ? -2 : -1;
}
#endif

int64_t comma_fs_fd_open(const char *path, int32_t how) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  (void)how;
  return -1;
#else
  int fd;
  if (how == 1) {
    do {
      fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    } while (fd < 0 && errno == EINTR);
  } else if (how == 2) {
    do {
      fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
  } else {
    return -1;
  }
  return fd < 0 ? (int64_t)comma_fs_fd_err() : (int64_t)fd;
#endif
}

int32_t comma_fs_fd_write(int64_t fd, const uint8_t *data, int64_t len) {
  if (fd < 0 || len < 0 || (len > 0 && !data)) return -1;
#ifdef _WIN32
  return -1;
#else
  int64_t off = 0;
  while (off < len) {
    ssize_t w = write((int)fd, data + off, (size_t)(len - off));
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return w < 0 ? comma_fs_fd_err() : -1;
    off += (int64_t)w;
  }
  return 0;
#endif
}

int32_t comma_fs_fd_fsync(int64_t fd) {
  if (fd < 0) return -1;
#ifdef _WIN32
  return -1;
#else
  int rc;
  do {
    rc = fsync((int)fd);
  } while (rc != 0 && errno == EINTR);
  return rc == 0 ? 0 : comma_fs_fd_err();
#endif
}

int32_t comma_fs_fd_close(int64_t fd) {
  if (fd < 0) return -1;
#ifdef _WIN32
  return -1;
#else
  /* (never retried: on EINTR the descriptor is already gone on both macOS and Linux) */
  return close((int)fd) == 0 ? 0 : comma_fs_fd_err();
#endif
}

#ifndef _WIN32
int32_t comma_proactivity_stat(const char *path, int64_t *out_dev, int64_t *out_ino, int64_t *out_mtime_ms, int64_t *out_size) {
  if (!path || !path[0] || !out_dev || !out_ino || !out_mtime_ms || !out_size) return 0;
  struct stat st;
  if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || access(path, R_OK) != 0) return 0;
  *out_dev = (int64_t)st.st_dev; *out_ino = (int64_t)st.st_ino; *out_size = (int64_t)st.st_size;
#ifdef __APPLE__
  *out_mtime_ms = (int64_t)st.st_mtimespec.tv_sec * 1000LL + (int64_t)(st.st_mtimespec.tv_nsec / 1000000L);
#else
  *out_mtime_ms = (int64_t)st.st_mtim.tv_sec * 1000LL + (int64_t)(st.st_mtim.tv_nsec / 1000000L);
#endif
  return 1;
}
#endif

/* Lane R's companion documents (companion-context.ts `collectAuthorizedLocalDocs`): a path's own lstat, its realpath,
 * and its bytes read through a descriptor that never follows a link. A stat is 8 int64s: kind (1 file, 2 folder,
 * 3 other), nlink, blocks, size, mtime ms, dev, ino, ctime ns. */
#ifndef _WIN32
static void pd_fill(const struct stat *st, int64_t *o) {
  o[0] = S_ISREG(st->st_mode) ? 1 : S_ISDIR(st->st_mode) ? 2 : 3;
  o[1] = (int64_t)st->st_nlink; o[2] = (int64_t)st->st_blocks; o[3] = (int64_t)st->st_size;
#ifdef __APPLE__
  o[4] = (int64_t)st->st_mtimespec.tv_sec * 1000LL + (int64_t)(st->st_mtimespec.tv_nsec / 1000000L);
  o[7] = (int64_t)st->st_ctimespec.tv_sec * 1000000000LL + (int64_t)st->st_ctimespec.tv_nsec;
#else
  o[4] = (int64_t)st->st_mtim.tv_sec * 1000LL + (int64_t)(st->st_mtim.tv_nsec / 1000000L);
  o[7] = (int64_t)st->st_ctim.tv_sec * 1000000000LL + (int64_t)st->st_ctim.tv_nsec;
#endif
  o[5] = (int64_t)st->st_dev; o[6] = (int64_t)st->st_ino;
}

/* Strict UTF-8 (`new TextDecoder("utf-8", { fatal: true })`): no overlong form, surrogate or code point past U+10FFFF. */
static int pd_utf8_ok(const uint8_t *s, size_t n) {
  size_t i = 0;
  while (i < n) {
    uint8_t c = s[i];
    if (c < 0x80) { i++; continue; }
    size_t len = (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 0;
    if (!len || i + len > n) return 0;
    uint32_t cp = c & (len == 2 ? 0x1F : len == 3 ? 0x0F : 0x07);
    for (size_t k = 1; k < len; k++) {
      if ((s[i + k] & 0xC0) != 0x80) return 0;
      cp = (cp << 6) | (s[i + k] & 0x3F);
    }
    if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000) || cp > 0x10FFFF ||
        (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
    i += len;
  }
  return 1;
}

int32_t comma_proactivity_doc_lstat(const char *path, int64_t *out) {
  struct stat st;
  if (!path || !path[0] || !out || lstat(path, &st) != 0) return 0;
  pd_fill(&st, out);
  return 1;
}

char *comma_proactivity_realpath(const char *path, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!path || !path[0]) return NULL;
  char *r = realpath(path, NULL);
  if (r && out_len) *out_len = (int64_t)strlen(r);
  return r;
}
#endif

/* The file's `size` bytes as strict UTF-8 (O_RDONLY | O_NONBLOCK | O_NOFOLLOW; `out` the open file's stat), NULL when
 * it is no regular file, holds any other count of bytes or is not UTF-8. */
uint8_t *comma_proactivity_doc_read(const char *path, int64_t size, int64_t *out, int64_t *out_len) {
  if (out_len) *out_len = 0;
#ifdef _WIN32
  (void)path; (void)size; (void)out; return NULL;
#else
  if (!path || !path[0] || !out || size <= 0 || size > 1024 * 1024) return NULL;
  int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0) return NULL;
  struct stat st;
  uint8_t *buf = NULL;
  if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && (buf = (uint8_t *)malloc((size_t)size + 1))) {
    pd_fill(&st, out);
    size_t got = 0;
    while (got < (size_t)size + 1) {
      ssize_t n = read(fd, buf + got, (size_t)size + 1 - got);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      got += (size_t)n;
    }
    if (got != (size_t)size || !pd_utf8_ok(buf, got)) { free(buf); buf = NULL; }
  }
  close(fd);
  if (buf && out_len) *out_len = size;
  return buf;
#endif
}

#ifdef __APPLE__
#define PW_RING_CAP 256
typedef struct { char kind; char name[NAME_MAX + 1]; } pw_entry_t;
static pthread_mutex_t g_pw_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_pw_ctrl_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pw_cv = PTHREAD_COND_INITIALIZER;
static dispatch_queue_t g_pw_q = NULL;
static FSEventStreamRef g_pw_stream = NULL;
static char g_pw_dl[PATH_MAX], g_pw_ss[PATH_MAX];
static pw_entry_t g_pw_ring[PW_RING_CAP];
static int g_pw_head = 0, g_pw_count = 0, g_pw_wake = 0, g_pw_shutdown = 0;
static _Atomic int g_pw_has_events = 0;

static void pw_norm_dir(const char *src, char out[PATH_MAX]) {
  out[0] = '\0';
  if (!src || !src[0]) return;
  char resolved[PATH_MAX]; const char *p = realpath(src, resolved) ? resolved : src;
  size_t n = strlen(p); while (n > 1 && p[n - 1] == '/') n--;
  if (n < PATH_MAX) { memcpy(out, p, n); out[n] = '\0'; }
}
static void pw_match_locked(const char *prefix, const char *ev_path, char kind) {
  if (!prefix[0]) return;
  size_t plen = strlen(prefix);
  if (strncmp(ev_path, prefix, plen) != 0 || ev_path[plen] != '/') return;
  const char *name = ev_path + plen + 1;
  if (!name[0] || name[0] == '.' || strlen(name) > NAME_MAX) return;
  for (const char *c = name; *c; c++) { if (*c == '/' || *c == '\n' || *c == '\t') return; }
  for (int i = 0; i < g_pw_count; i++) { pw_entry_t *e = &g_pw_ring[(g_pw_head + i) % PW_RING_CAP]; if (e->kind == kind && strcmp(e->name, name) == 0) return; }
  if (g_pw_count == PW_RING_CAP) { g_pw_head = (g_pw_head + 1) % PW_RING_CAP; g_pw_count--; }
  pw_entry_t *dst = &g_pw_ring[(g_pw_head + g_pw_count++) % PW_RING_CAP];
  dst->kind = kind; strncpy(dst->name, name, NAME_MAX); dst->name[NAME_MAX] = '\0';
  atomic_store_explicit(&g_pw_has_events, 1, memory_order_release);
  g_pw_wake = 1; pthread_cond_signal(&g_pw_cv);
}
static void pw_cb(ConstFSEventStreamRef s, void *i, size_t n, void *p, const FSEventStreamEventFlags fl[], const FSEventStreamEventId ids[]) {
  (void)s; (void)i; (void)ids; const char **paths = (const char **)p;
  const FSEventStreamEventFlags want = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed;
  pthread_mutex_lock(&g_pw_mu);
  for (size_t k = 0; k < n; k++) { if (!(fl[k] & kFSEventStreamEventFlagItemIsDir) && (fl[k] & want) && paths[k]) { pw_match_locked(g_pw_dl, paths[k], 'D'); pw_match_locked(g_pw_ss, paths[k], 'S'); } }
  pthread_mutex_unlock(&g_pw_mu);
}
static void pw_stop_ctrl_locked(void) {
  FSEventStreamRef s = g_pw_stream; g_pw_stream = NULL;
  if (s) { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); if (g_pw_q) dispatch_sync(g_pw_q, ^{}); }
  pthread_mutex_lock(&g_pw_mu);
  g_pw_dl[0] = '\0'; g_pw_ss[0] = '\0'; g_pw_head = 0; g_pw_count = 0;
  atomic_store_explicit(&g_pw_has_events, 0, memory_order_release);
  pthread_mutex_unlock(&g_pw_mu);
}
void comma_proactivity_watch_stop(void) { pthread_mutex_lock(&g_pw_ctrl_mu); pw_stop_ctrl_locked(); pthread_mutex_unlock(&g_pw_ctrl_mu); }
int32_t comma_proactivity_watch_start(const char *dl_dir, const char *ss_dir) {
  comma_proactivity_watch_stop();
  /* (resolved before the lock is taken: the quit's comma_proactivity_watch_shutdown never waits for a volume) */
  char dl[PATH_MAX], ss[PATH_MAX]; pw_norm_dir(dl_dir, dl); pw_norm_dir(ss_dir, ss);
  pthread_mutex_lock(&g_pw_ctrl_mu);
  /* (another start may have come in meanwhile: its stream is let go, never written over) */
  pw_stop_ctrl_locked();
  if ((!dl[0] && !ss[0]) || (!g_pw_q && !(g_pw_q = dispatch_queue_create("surf.comma.proactivity.fs", DISPATCH_QUEUE_SERIAL)))) { pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  pthread_mutex_lock(&g_pw_mu);
  if (g_pw_shutdown) { pthread_mutex_unlock(&g_pw_mu); pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  memcpy(g_pw_dl, dl, PATH_MAX); memcpy(g_pw_ss, ss, PATH_MAX);
  pthread_mutex_unlock(&g_pw_mu);
  CFMutableArrayRef arr = CFArrayCreateMutable(NULL, 2, &kCFTypeArrayCallBacks);
  if (!arr) { pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  if (dl[0]) { CFStringRef cs = CFStringCreateWithCString(NULL, dl, kCFStringEncodingUTF8); if (cs) { CFArrayAppendValue(arr, cs); CFRelease(cs); } }
  if (ss[0] && strcmp(ss, dl) != 0) { CFStringRef cs = CFStringCreateWithCString(NULL, ss, kCFStringEncodingUTF8); if (cs) { CFArrayAppendValue(arr, cs); CFRelease(cs); } }
  if (CFArrayGetCount(arr) == 0) { CFRelease(arr); pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  FSEventStreamRef s = FSEventStreamCreate(NULL, pw_cb, NULL, arr, kFSEventStreamEventIdSinceNow, 0.05, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
  CFRelease(arr);
  if (!s) { pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  FSEventStreamSetDispatchQueue(s, g_pw_q);
  if (!FSEventStreamStart(s)) { FSEventStreamInvalidate(s); FSEventStreamRelease(s); pthread_mutex_unlock(&g_pw_ctrl_mu); return 0; }
  g_pw_stream = s; pthread_mutex_unlock(&g_pw_ctrl_mu); return 1;
}
int32_t comma_proactivity_watch_has_events(void) { return atomic_load_explicit(&g_pw_has_events, memory_order_acquire); }
char *comma_proactivity_watch_drain(int64_t *out_len) {
  if (out_len) *out_len = 0;
  pthread_mutex_lock(&g_pw_mu);
  if (g_pw_count == 0) { atomic_store_explicit(&g_pw_has_events, 0, memory_order_release); pthread_mutex_unlock(&g_pw_mu); return NULL; }
  size_t total = 0, off = 0;
  for (int i = 0; i < g_pw_count; i++) total += 3 + strlen(g_pw_ring[(g_pw_head + i) % PW_RING_CAP].name);
  char *buf = (char *)malloc(total + 1); if (!buf) { pthread_mutex_unlock(&g_pw_mu); return NULL; }
  for (int i = 0; i < g_pw_count; i++) { pw_entry_t *e = &g_pw_ring[(g_pw_head + i) % PW_RING_CAP]; size_t nl = strlen(e->name); buf[off++] = e->kind; buf[off++] = '\t'; memcpy(buf + off, e->name, nl); off += nl; buf[off++] = '\n'; }
  buf[off] = '\0'; g_pw_head = 0; g_pw_count = 0; atomic_store_explicit(&g_pw_has_events, 0, memory_order_release);
  pthread_mutex_unlock(&g_pw_mu); if (out_len) *out_len = (int64_t)off; return buf;
}
int32_t comma_proactivity_watch_wait(void) {
  pthread_mutex_lock(&g_pw_mu); while (!g_pw_wake && !g_pw_shutdown) pthread_cond_wait(&g_pw_cv, &g_pw_mu);
  int ok = !g_pw_shutdown; g_pw_wake = 0; pthread_mutex_unlock(&g_pw_mu); return ok;
}
void comma_proactivity_watch_shutdown(void) { pthread_mutex_lock(&g_pw_ctrl_mu); pw_stop_ctrl_locked(); pthread_mutex_lock(&g_pw_mu); g_pw_shutdown = 1; pthread_cond_broadcast(&g_pw_cv); pthread_mutex_unlock(&g_pw_mu); pthread_mutex_unlock(&g_pw_ctrl_mu); }
uint8_t *comma_proactivity_thumbnail_png(const char *path, int32_t max_px, int64_t *out_len) {
  if (out_len) *out_len = 0;
  struct stat st;
  if (!path || !path[0] || max_px <= 0 || lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 20 * 1024 * 1024 || st.st_blocks == 0) return NULL;
  CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
  CGImageSourceRef src = url ? CGImageSourceCreateWithURL(url, NULL) : NULL;
  if (url) CFRelease(url);
  if (!src) return NULL;
  CFNumberRef mn = CFNumberCreate(NULL, kCFNumberSInt32Type, &max_px);
  const void *k[3] = { kCGImageSourceThumbnailMaxPixelSize, kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceCreateThumbnailWithTransform }, *v[3] = { mn, kCFBooleanTrue, kCFBooleanTrue };
  CFDictionaryRef o = mn ? CFDictionaryCreate(NULL, k, v, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) : NULL;
  CGImageRef t = o ? CGImageSourceCreateThumbnailAtIndex(src, 0, o) : NULL;
  if (o) CFRelease(o); if (mn) CFRelease(mn); CFRelease(src);
  if (!t) return NULL;
  CFMutableDataRef png = CFDataCreateMutable(NULL, 0);
  CGImageDestinationRef d = png ? CGImageDestinationCreateWithData(png, CFSTR("public.png"), 1, NULL) : NULL;
  uint8_t *buf = NULL;
  if (d) { CGImageDestinationAddImage(d, t, NULL); CFIndex n = CGImageDestinationFinalize(d) ? CFDataGetLength(png) : 0; if (n > 0 && (buf = (uint8_t *)malloc((size_t)n))) { memcpy(buf, CFDataGetBytePtr(png), (size_t)n); if (out_len) *out_len = (int64_t)n; } CFRelease(d); }
  if (png) CFRelease(png); CGImageRelease(t); return buf;
}
#else
int32_t comma_proactivity_watch_start(const char *d, const char *s) { (void)d; (void)s; return 0; }
void comma_proactivity_watch_stop(void) {}
int32_t comma_proactivity_watch_has_events(void) { return 0; }
char *comma_proactivity_watch_drain(int64_t *l) { if (l) *l = 0; return NULL; }
int32_t comma_proactivity_watch_wait(void) { return 0; }
void comma_proactivity_watch_shutdown(void) {}
#ifndef _WIN32
uint8_t *comma_proactivity_thumbnail_png(const char *p, int32_t m, int64_t *l) { (void)p; (void)m; if (l) *l = 0; return NULL; }
#endif
#endif
#endif /* !COMMA_CALL_DELIVERY_WIN_TEST && !COMMA_BROWSER_WIN_ICON_TEST && !COMMA_WIN_SHELL_IMAGE_TEST */

/* --- Windows Call Delivery & Proactivity Native Layer (_WIN32 and host-tested COMMA_CALL_DELIVERY_WIN_TEST) --- */
#if defined(_WIN32) || defined(COMMA_CALL_DELIVERY_WIN_TEST)

#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x00000080
#endif
#ifndef FILE_ATTRIBUTE_RECALL_ON_OPEN
#define FILE_ATTRIBUTE_RECALL_ON_OPEN 0x00040000U
#endif
#ifndef FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS
#define FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS 0x00400000U
#endif

#define CD_WIN_FD_MAX 64
#define CD_WIN_CLEANUP_MAX_DEPTH 64
#define CD_WIN_THUMB_MAX_FILE_BYTES (25LL * 1024LL * 1024LL)
#define CD_WIN_THUMB_MAX_OUT_BYTES (8U * 1024U * 1024U)
#define CD_WIN_EPOCH_DIFF_100NS 116444736000000000ULL

static int64_t cd_win_filetime_to_unix_ms(FILETIME ft) {
  uint64_t t = (((uint64_t)ft.dwHighDateTime) << 32) | (uint64_t)ft.dwLowDateTime;
  if (t < CD_WIN_EPOCH_DIFF_100NS) return 0;
  return (int64_t)((t - CD_WIN_EPOCH_DIFF_100NS) / 10000ULL);
}

static int64_t cd_win_ticks_to_unix_ns(uint64_t t) {
  if (t < CD_WIN_EPOCH_DIFF_100NS) return 0;
  uint64_t ticks = t - CD_WIN_EPOCH_DIFF_100NS;
  if (ticks > ((uint64_t)INT64_MAX) / 100ULL) return INT64_MAX;
  return (int64_t)(ticks * 100ULL);
}

static int64_t cd_win_filetime_to_unix_ns(FILETIME ft) {
  uint64_t t = (((uint64_t)ft.dwHighDateTime) << 32) | (uint64_t)ft.dwLowDateTime;
  return cd_win_ticks_to_unix_ns(t);
}

static int cd_win_is_ascii_alpha_w(wchar_t c) {
  return (c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z');
}

static int cd_win_wcsnicmp_ascii(const wchar_t *a, const wchar_t *b, size_t n) {
  for (size_t i = 0; i < n; i++) {
    wchar_t ca = a[i];
    wchar_t cb = b[i];
    if (ca >= L'A' && ca <= L'Z') ca = (wchar_t)(ca + (L'a' - L'A'));
    if (cb >= L'A' && cb <= L'Z') cb = (wchar_t)(cb + (L'a' - L'A'));
    if (ca != cb) return (ca < cb) ? -1 : 1;
    if (ca == L'\0') return 0;
  }
  return 0;
}

static int cd_win_has_ads_colon(const wchar_t *wp) {
  if (!wp || !wp[0]) return 1;
  size_t start = 0;
  if (wp[0] == L'\\' && wp[1] == L'\\' && (wp[2] == L'?' || wp[2] == L'.') && wp[3] == L'\\') {
    if (cd_win_is_ascii_alpha_w(wp[4]) && wp[5] == L':') start = 6;
    else start = 4;
  } else if (cd_win_is_ascii_alpha_w(wp[0]) && wp[1] == L':') {
    start = 2;
  }
  for (size_t i = start; wp[i] != L'\0'; i++) {
    if (wp[i] == L':') return 1;
  }
  return 0;
}

/* Converts a Win32 path to an extended-length `\\?\` or `\\?\UNC\` path when `len + extra_chars`
 * approaches/exceeds legacy `MAX_PATH` (248-char dir/margin threshold), preserving already-prefixed
 * paths verbatim and normalizing `/` -> `\` (collapsing redundant separators). */
static wchar_t *cd_win_io_path(const wchar_t *wp, size_t extra_chars) {
  if (!wp || !wp[0]) return NULL;
  size_t len = wcslen(wp);
  if (len >= 4 && wp[0] == L'\\' && wp[1] == L'\\' &&
      (wp[2] == L'?' || wp[2] == L'.') && wp[3] == L'\\') {
    wchar_t *dup = (wchar_t *)malloc((len + 1) * sizeof(wchar_t));
    if (!dup) return NULL;
    memcpy(dup, wp, (len + 1) * sizeof(wchar_t));
    return dup;
  }
  if (len + extra_chars < 248) {
    wchar_t *dup = (wchar_t *)malloc((len + 1) * sizeof(wchar_t));
    if (!dup) return NULL;
    memcpy(dup, wp, (len + 1) * sizeof(wchar_t));
    return dup;
  }

  wchar_t *norm = NULL;
  const wchar_t *src = wp;
  size_t slen = len;
  int is_drive = (len >= 3 && cd_win_is_ascii_alpha_w(wp[0]) && wp[1] == L':' &&
                  (wp[2] == L'\\' || wp[2] == L'/'));
  int is_unc = (len >= 3 && (wp[0] == L'\\' || wp[0] == L'/') &&
                (wp[1] == L'\\' || wp[1] == L'/') && wp[2] != L'\\' && wp[2] != L'/');
  if (!is_drive && !is_unc) {
    DWORD need = GetFullPathNameW(wp, 0, NULL, NULL);
    if (need > 1 && need <= 32768) {
      norm = (wchar_t *)malloc((size_t)need * sizeof(wchar_t));
      if (!norm) return NULL;
      DWORD got = GetFullPathNameW(wp, need, norm, NULL);
      if (got > 0 && got < need) {
        src = norm;
        slen = (size_t)got;
        is_drive = (slen >= 3 && cd_win_is_ascii_alpha_w(src[0]) && src[1] == L':' &&
                    (src[2] == L'\\' || src[2] == L'/'));
        is_unc = (slen >= 3 && (src[0] == L'\\' || src[0] == L'/') &&
                  (src[1] == L'\\' || src[1] == L'/') && src[2] != L'\\' && src[2] != L'/');
      } else {
        free(norm);
        norm = NULL;
      }
    }
  }

  if (is_drive) {
    wchar_t *out = (wchar_t *)malloc((4 + slen + 1) * sizeof(wchar_t));
    if (!out) { free(norm); return NULL; }
    memcpy(out, L"\\\\?\\", 4 * sizeof(wchar_t));
    size_t dst = 4;
    for (size_t i = 0; i < slen; i++) {
      wchar_t ch = (src[i] == L'/') ? L'\\' : src[i];
      if (ch == L'\\' && dst > 4 && out[dst - 1] == L'\\') continue;
      out[dst++] = ch;
    }
    out[dst] = L'\0';
    free(norm);
    return out;
  }
  if (is_unc) {
    wchar_t *out = (wchar_t *)malloc((8 + (slen - 2) + 1) * sizeof(wchar_t));
    if (!out) { free(norm); return NULL; }
    memcpy(out, L"\\\\?\\UNC\\", 8 * sizeof(wchar_t));
    size_t dst = 8;
    for (size_t i = 2; i < slen; i++) {
      wchar_t ch = (src[i] == L'/') ? L'\\' : src[i];
      if (ch == L'\\' && dst > 8 && out[dst - 1] == L'\\') continue;
      out[dst++] = ch;
    }
    out[dst] = L'\0';
    free(norm);
    return out;
  }

  wchar_t *dup = (wchar_t *)malloc((slen + 1) * sizeof(wchar_t));
  if (!dup) { free(norm); return NULL; }
  memcpy(dup, src, (slen + 1) * sizeof(wchar_t));
  free(norm);
  return dup;
}

static char *cd_win_utf8_from_wide(const wchar_t *ws, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!ws) return NULL;
  int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, ws, -1, NULL, 0, NULL, NULL);
  if (n <= 0) return NULL;
  char *out = (char *)malloc((size_t)n);
  if (!out) return NULL;
  if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, ws, -1, out, n, NULL, NULL) != n) {
    free(out);
    return NULL;
  }
  if (out_len) *out_len = (int64_t)(n - 1);
  return out;
}

/* 1. Bounded thread-safe handle table for exclusive call-delivery streaming writes. */
typedef struct {
  HANDLE h;
  int32_t refs;
  int32_t closing;
} cd_win_fd_slot;

static cd_win_fd_slot g_cd_win_fds[CD_WIN_FD_MAX + 1];
static INIT_ONCE g_cd_win_fd_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_cd_win_fd_cs;

static BOOL CALLBACK cd_win_fd_cs_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once; (void)param; (void)ctx;
  InitializeCriticalSection(&g_cd_win_fd_cs);
  return TRUE;
}

static void cd_win_fd_lock(void) {
  InitOnceExecuteOnce(&g_cd_win_fd_once, cd_win_fd_cs_init, NULL, NULL);
  EnterCriticalSection(&g_cd_win_fd_cs);
}

static void cd_win_fd_unlock(void) {
  LeaveCriticalSection(&g_cd_win_fd_cs);
}

int32_t comma_call_delivery_open_exclusive(const char *path) {
  if (!path || !*path) return -1;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return -1;
  if (cd_win_has_ads_colon(wp_raw)) {
    free(wp_raw);
    return -1;
  }
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  if (!bi_win_owner_sd(&sd)) {
    free(wp);
    return -1;
  }
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  HANDLE h = CreateFileW(
      wp, GENERIC_WRITE, 0, &sa, CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  LocalFree(sd);
  if (h == INVALID_HANDLE_VALUE || h == NULL) {
    free(wp);
    return -1;
  }
  if (GetFileType(h) != FILE_TYPE_DISK) {
    CloseHandle(h);
    DeleteFileW(wp);
    free(wp);
    return -1;
  }

  int32_t slot = -1;
  cd_win_fd_lock();
  for (int32_t i = 1; i <= CD_WIN_FD_MAX; i++) {
    if (g_cd_win_fds[i].h == NULL && g_cd_win_fds[i].refs == 0 && !g_cd_win_fds[i].closing) {
      g_cd_win_fds[i].h = h;
      g_cd_win_fds[i].refs = 0;
      g_cd_win_fds[i].closing = 0;
      slot = i;
      break;
    }
  }
  cd_win_fd_unlock();

  if (slot < 0) {
    CloseHandle(h);
    DeleteFileW(wp);
  }
  free(wp);
  return slot;
}

int32_t comma_call_delivery_write_all(int32_t fd, const uint8_t *data, int64_t len) {
  if (fd < 1 || fd > CD_WIN_FD_MAX || len < 0 || (len > 0 && !data)) return -1;

  HANDLE h = NULL;
  cd_win_fd_lock();
  if (g_cd_win_fds[fd].h != NULL && !g_cd_win_fds[fd].closing) {
    h = g_cd_win_fds[fd].h;
    g_cd_win_fds[fd].refs++;
  }
  cd_win_fd_unlock();
  if (h == NULL) return -1;

  int32_t rc = 0;
  for (int64_t off = 0; off < len; ) {
    int64_t rem = len - off;
    DWORD chunk = rem > (int64_t)0x40000000 ? (DWORD)0x40000000 : (DWORD)rem;
    DWORD wrote = 0;
    if (!WriteFile(h, data + off, chunk, &wrote, NULL) || wrote == 0) {
      rc = -1;
      break;
    }
    off += (int64_t)wrote;
  }

  HANDLE to_close = NULL;
  cd_win_fd_lock();
  if (g_cd_win_fds[fd].refs > 0) g_cd_win_fds[fd].refs--;
  if (g_cd_win_fds[fd].closing && g_cd_win_fds[fd].refs == 0) {
    to_close = g_cd_win_fds[fd].h;
    g_cd_win_fds[fd].h = NULL;
    g_cd_win_fds[fd].closing = 0;
  }
  cd_win_fd_unlock();
  if (to_close != NULL) CloseHandle(to_close);
  return rc;
}

void comma_call_delivery_close(int32_t fd) {
  if (fd < 1 || fd > CD_WIN_FD_MAX) return;
  HANDLE to_close = NULL;
  cd_win_fd_lock();
  if (g_cd_win_fds[fd].h != NULL && !g_cd_win_fds[fd].closing) {
    g_cd_win_fds[fd].closing = 1;
    if (g_cd_win_fds[fd].refs == 0) {
      to_close = g_cd_win_fds[fd].h;
      g_cd_win_fds[fd].h = NULL;
      g_cd_win_fds[fd].closing = 0;
    }
  }
  cd_win_fd_unlock();
  if (to_close != NULL) CloseHandle(to_close);
}

/* 2. Windows Mark-of-the-Web (NTFS Zone.Identifier ADS, ZoneId=3 Internet).
 * Fails closed (returns 0) on reparse points, non-regular files, ADS-spoofed paths, or filesystems
 * without ADS support (e.g. FAT32/exFAT), matching macOS xattr fail-closed semantics. */
int32_t comma_call_delivery_mark_motw(const char *path) {
  if (!path || !*path) return 0;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return 0;
  if (cd_win_has_ads_colon(wp_raw)) {
    free(wp_raw);
    return 0;
  }
  static const wchar_t suffix[] = L":Zone.Identifier";
  size_t slen = (sizeof(suffix) / sizeof(suffix[0])) - 1;
  wchar_t *wp = cd_win_io_path(wp_raw, slen);
  free(wp_raw);
  if (!wp) return 0;

  /* Pin the base file without FILE_SHARE_DELETE so it cannot be swapped for a symlink before ADS write. */
  HANDLE hbase = CreateFileW(
      wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
      OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  if (hbase == INVALID_HANDLE_VALUE) {
    free(wp);
    return 0;
  }

  BY_HANDLE_FILE_INFORMATION base_info;
  memset(&base_info, 0, sizeof(base_info));
  int base_ok = GetFileType(hbase) == FILE_TYPE_DISK &&
                GetFileInformationByHandle(hbase, &base_info) &&
                (base_info.dwFileAttributes &
                 (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) == 0;
  if (!base_ok) {
    CloseHandle(hbase);
    free(wp);
    return 0;
  }

  size_t wlen = wcslen(wp);
  wchar_t *wads = (wchar_t *)malloc((wlen + slen + 1) * sizeof(wchar_t));
  if (!wads) {
    CloseHandle(hbase);
    free(wp);
    return 0;
  }
  memcpy(wads, wp, wlen * sizeof(wchar_t));
  memcpy(wads + wlen, suffix, (slen + 1) * sizeof(wchar_t));
  free(wp);

  HANDLE hads = CreateFileW(
      wads, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
      CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wads);
  if (hads == INVALID_HANDLE_VALUE) {
    CloseHandle(hbase);
    return 0;
  }

  BY_HANDLE_FILE_INFORMATION ads_info;
  memset(&ads_info, 0, sizeof(ads_info));
  int same_file = GetFileInformationByHandle(hads, &ads_info) &&
                  (ads_info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0 &&
                  ads_info.dwVolumeSerialNumber == base_info.dwVolumeSerialNumber &&
                  ads_info.nFileIndexHigh == base_info.nFileIndexHigh &&
                  ads_info.nFileIndexLow == base_info.nFileIndexLow;

  static const char payload[] = "[ZoneTransfer]\r\nZoneId=3\r\n";
  size_t total = sizeof(payload) - 1;
  size_t off = 0;
  int write_ok = same_file;
  while (write_ok && off < total) {
    DWORD wrote = 0;
    if (!WriteFile(hads, payload + off, (DWORD)(total - off), &wrote, NULL) || wrote == 0) {
      write_ok = 0;
      break;
    }
    off += (size_t)wrote;
  }
  BOOL closed = CloseHandle(hads);
  CloseHandle(hbase);
  return (write_ok && closed) ? 1 : 0;
}

/* 3. Windows proactivity stat, doc_lstat (pd_fill 8x i64), and canonical realpath. */
int32_t comma_proactivity_stat(const char *path, int64_t *out_dev, int64_t *out_ino,
                               int64_t *out_mtime_ms, int64_t *out_size) {
  if (!path || !path[0] || !out_dev || !out_ino || !out_mtime_ms || !out_size) return 0;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return 0;
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return 0;
  WIN32_FILE_ATTRIBUTE_DATA fad;
  if (!GetFileAttributesExW(wp, GetFileExInfoStandard, &fad) ||
      (fad.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) != 0) {
    free(wp);
    return 0;
  }
  HANDLE h = CreateFileW(
      wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return 0;
  BY_HANDLE_FILE_INFORMATION fi;
  memset(&fi, 0, sizeof(fi));
  BOOL ok = (GetFileType(h) == FILE_TYPE_DISK) && GetFileInformationByHandle(h, &fi);
  CloseHandle(h);
  if (!ok || (fi.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) != 0) {
    return 0;
  }
  *out_dev = (int64_t)fi.dwVolumeSerialNumber;
  *out_ino = (int64_t)((((uint64_t)fi.nFileIndexHigh) << 32) | (uint64_t)fi.nFileIndexLow);
  *out_mtime_ms = cd_win_filetime_to_unix_ms(fi.ftLastWriteTime);
  *out_size = (int64_t)((((uint64_t)fi.nFileSizeHigh) << 32) | (uint64_t)fi.nFileSizeLow);
  return 1;
}

int32_t comma_proactivity_doc_lstat(const char *path, int64_t *out) {
  if (!path || !path[0] || !out) return 0;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return 0;
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return 0;
  HANDLE h = CreateFileW(
      wp, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return 0;
  DWORD ftype = GetFileType(h);
  BY_HANDLE_FILE_INFORMATION fi;
  memset(&fi, 0, sizeof(fi));
  FILE_BASIC_INFO basic;
  memset(&basic, 0, sizeof(basic));
  BOOL ok = GetFileInformationByHandle(h, &fi);
  BOOL has_basic = ok && GetFileInformationByHandleEx(h, FileBasicInfo, &basic, sizeof(basic));
  CloseHandle(h);
  if (!ok) return 0;

  int is_reparse = (fi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
  int is_dir = !is_reparse && (fi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
  int is_reg = !is_reparse && !is_dir && ftype == FILE_TYPE_DISK &&
               (fi.dwFileAttributes & FILE_ATTRIBUTE_DEVICE) == 0;
  int is_dataless = (fi.dwFileAttributes &
                     (FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS)) != 0;
  int64_t sz = is_reg ? (int64_t)((((uint64_t)fi.nFileSizeHigh) << 32) | (uint64_t)fi.nFileSizeLow) : 0LL;

  out[0] = is_reg ? 1LL : (is_dir ? 2LL : 3LL);
  out[1] = (int64_t)fi.nNumberOfLinks;
  out[2] = (is_reg && !is_dataless && sz > 0) ? ((sz + 511LL) / 512LL) : 0LL;
  out[3] = sz;
  out[4] = cd_win_filetime_to_unix_ms(fi.ftLastWriteTime);
  out[5] = (int64_t)fi.dwVolumeSerialNumber;
  out[6] = (int64_t)((((uint64_t)fi.nFileIndexHigh) << 32) | (uint64_t)fi.nFileIndexLow);
  out[7] = (has_basic && basic.ChangeTime.QuadPart > 0)
               ? cd_win_ticks_to_unix_ns((uint64_t)basic.ChangeTime.QuadPart)
               : cd_win_filetime_to_unix_ns(fi.ftLastWriteTime);
  return 1;
}

char *comma_proactivity_realpath(const char *path, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!path || !path[0]) return NULL;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return NULL;
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return NULL;
  HANDLE h = CreateFileW(
      wp, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return NULL;

  DWORD flags = VOLUME_NAME_DOS | FILE_NAME_NORMALIZED;
  DWORD need = GetFinalPathNameByHandleW(h, NULL, 0, flags);
  if (need == 0 || need > 32768) {
    CloseHandle(h);
    return NULL;
  }
  wchar_t *wbuf = (wchar_t *)malloc((size_t)(need + 1) * sizeof(wchar_t));
  if (!wbuf) {
    CloseHandle(h);
    return NULL;
  }
  DWORD got = GetFinalPathNameByHandleW(h, wbuf, need + 1, flags);
  CloseHandle(h);
  if (got == 0 || got > need) {
    free(wbuf);
    return NULL;
  }
  wbuf[got] = L'\0';

  const wchar_t *clean = wbuf;
  wchar_t *unc_buf = NULL;
  if (got >= 8 && wcsncmp(wbuf, L"\\\\?\\", 4) == 0 && cd_win_wcsnicmp_ascii(wbuf + 4, L"UNC\\", 4) == 0) {
    size_t tail = (size_t)(got - 8);
    unc_buf = (wchar_t *)malloc((2 + tail + 1) * sizeof(wchar_t));
    if (!unc_buf) {
      free(wbuf);
      return NULL;
    }
    unc_buf[0] = L'\\';
    unc_buf[1] = L'\\';
    memcpy(unc_buf + 2, wbuf + 8, (tail + 1) * sizeof(wchar_t));
    clean = unc_buf;
  } else if (got >= 6 && wcsncmp(wbuf, L"\\\\?\\", 4) == 0 && cd_win_is_ascii_alpha_w(wbuf[4]) && wbuf[5] == L':') {
    clean = wbuf + 4;
  }

  char *utf8 = cd_win_utf8_from_wide(clean, out_len);
  free(unc_buf);
  free(wbuf);
  return utf8;
}

/* 4. Windows image thumbnail generation via shared win_wic.h (EXIF/HEIF orientation, aspect-preserving
 * downscale with no upscaling, header/output caps, COM MTA + RPC_E_CHANGED_MODE guard). */
static int cd_win_wic_query_u16(IWICMetadataQueryReader *meta, const wchar_t *query, uint16_t *out_val) {
  if (!meta || !query || !out_val) return 0;
  PROPVARIANT pv;
  PropVariantInit(&pv);
  int ok = 0;
  if (SUCCEEDED(IWICMetadataQueryReader_GetMetadataByName(meta, query, &pv))) {
    int64_t v = 0;
    if (pv.vt == VT_UI2) v = (int64_t)pv.uiVal;
    else if (pv.vt == VT_UI4) v = (int64_t)pv.ulVal;
    else if (pv.vt == VT_I2) v = (int64_t)pv.iVal;
    else if (pv.vt == VT_I4) v = (int64_t)pv.lVal;
    else if (pv.vt == VT_UI1) v = (int64_t)pv.bVal;
    if (v >= 1 && v <= 8) {
      *out_val = (uint16_t)v;
      ok = 1;
    }
  }
  PropVariantClear(&pv);
  return ok;
}

static uint16_t cd_win_wic_orientation(IWICBitmapDecoder *decoder, IWICBitmapFrameDecode *frame) {
  if (!decoder || !frame) return 1;
  GUID container;
  memset(&container, 0, sizeof(container));
  HRESULT hr_fmt = IWICBitmapDecoder_GetContainerFormat(decoder, &container);
  int is_heif = SUCCEEDED(hr_fmt) && memcmp(&container, &GUID_ContainerFormatHeif, sizeof(GUID)) == 0;
  int is_jpeg = SUCCEEDED(hr_fmt) && memcmp(&container, &GUID_ContainerFormatJpeg, sizeof(GUID)) == 0;
  int is_tiff = SUCCEEDED(hr_fmt) && memcmp(&container, &GUID_ContainerFormatTiff, sizeof(GUID)) == 0;

  IWICMetadataQueryReader *meta = NULL;
  if (FAILED(IWICBitmapFrameDecode_GetMetadataQueryReader(frame, &meta)) || !meta) return 1;

  uint16_t orient = 1;
  if (is_heif) {
    if (!cd_win_wic_query_u16(meta, L"/heifProps/Orientation", &orient)) {
      (void)cd_win_wic_query_u16(meta, L"System.Photo.Orientation", &orient);
    }
  } else if (!cd_win_wic_query_u16(meta, L"System.Photo.Orientation", &orient)) {
    if (is_jpeg) {
      (void)cd_win_wic_query_u16(meta, L"/app1/ifd/{ushort=274}", &orient);
    } else if (is_tiff) {
      (void)cd_win_wic_query_u16(meta, L"/ifd/{ushort=274}", &orient);
    }
  }
  IWICMetadataQueryReader_Release(meta);
  return orient;
}

static WICBitmapTransformOptions cd_win_wic_exif_transform(uint16_t orient) {
  switch (orient) {
    case 2: return WICBitmapTransformFlipHorizontal;
    case 3: return WICBitmapTransformRotate180;
    case 4: return WICBitmapTransformFlipVertical;
    case 5: return (WICBitmapTransformOptions)(WICBitmapTransformFlipHorizontal | WICBitmapTransformRotate270);
    case 6: return WICBitmapTransformRotate90;
    case 7: return (WICBitmapTransformOptions)(WICBitmapTransformFlipHorizontal | WICBitmapTransformRotate90);
    case 8: return WICBitmapTransformRotate270;
    default: return WICBitmapTransformRotate0;
  }
}

static void cd_win_thumb_fit_dims(uint32_t w, uint32_t h, int32_t max_px, uint32_t *out_w, uint32_t *out_h) {
  if ((int64_t)w <= (int64_t)max_px && (int64_t)h <= (int64_t)max_px) {
    *out_w = w;
    *out_h = h;
    return;
  }
  if (w >= h) {
    int64_t sh = ((int64_t)h * (int64_t)max_px + (int64_t)w / 2) / (int64_t)w;
    if (sh < 1) sh = 1;
    *out_w = (uint32_t)max_px;
    *out_h = (uint32_t)sh;
  } else {
    int64_t sw = ((int64_t)w * (int64_t)max_px + (int64_t)h / 2) / (int64_t)h;
    if (sw < 1) sw = 1;
    *out_w = (uint32_t)sw;
    *out_h = (uint32_t)max_px;
  }
}

uint8_t *comma_proactivity_thumbnail_png(const char *path, int32_t max_px, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!path || !path[0] || max_px <= 0) return NULL;
  if (max_px > COMMA_WIC_DECODE_EDGE_MAX) max_px = COMMA_WIC_DECODE_EDGE_MAX;

  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return NULL;
  if (cd_win_has_ads_colon(wp_raw)) {
    free(wp_raw);
    return NULL;
  }
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return NULL;

  HANDLE h = CreateFileW(
      wp, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return NULL;

  BY_HANDLE_FILE_INFORMATION fi;
  memset(&fi, 0, sizeof(fi));
  int file_ok = GetFileType(h) == FILE_TYPE_DISK &&
                GetFileInformationByHandle(h, &fi) &&
                (fi.dwFileAttributes &
                 (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE |
                  FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_RECALL_ON_OPEN | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS)) == 0;
  int64_t fsize = file_ok ? (int64_t)((((uint64_t)fi.nFileSizeHigh) << 32) | (uint64_t)fi.nFileSizeLow) : 0LL;
  if (!file_ok || fsize <= 0 || fsize > CD_WIN_THUMB_MAX_FILE_BYTES) {
    CloseHandle(h);
    return NULL;
  }

  uint8_t *file_buf = (uint8_t *)malloc((size_t)fsize);
  if (!file_buf) {
    CloseHandle(h);
    return NULL;
  }
  size_t got_total = 0;
  while (got_total < (size_t)fsize) {
    DWORD chunk = (DWORD)(((size_t)fsize - got_total) > 0x40000000U ? 0x40000000U : ((size_t)fsize - got_total));
    DWORD got = 0;
    if (!ReadFile(h, file_buf + got_total, chunk, &got, NULL) || got == 0) {
      free(file_buf);
      CloseHandle(h);
      return NULL;
    }
    got_total += (size_t)got;
  }
  CloseHandle(h);

  comma_win_com_guard com;
  if (!comma_win_com_enter(&com)) {
    free(file_buf);
    return NULL;
  }

  IWICImagingFactory *factory = NULL;
  IStream *in_stream = NULL;
  IWICBitmapDecoder *decoder = NULL;
  IWICBitmapFrameDecode *frame = NULL;
  IWICBitmapSource *frame_src = NULL;
  IWICBitmap *cached_bmp = NULL;
  IWICBitmapSource *cached_src = NULL;
  IWICBitmapFlipRotator *rotator = NULL;
  IWICBitmapSource *oriented = NULL;
  IWICBitmapScaler *scaler = NULL;
  IWICBitmapSource *scaled_src = NULL;
  void *png_out = NULL;
  int64_t png_len = 0;

  if (FAILED(comma_win_wic_create_factory(&factory)) || !factory) goto cleanup;
  if (FAILED(comma_win_wic_mem_stream_read(file_buf, got_total, &in_stream)) || !in_stream) goto cleanup;
  if (FAILED(IWICImagingFactory_CreateDecoderFromStream(factory, in_stream, NULL, WICDecodeMetadataCacheOnDemand,
                                                        &decoder)) || !decoder) {
    goto cleanup;
  }

  UINT frame_count = 0;
  if (FAILED(IWICBitmapDecoder_GetFrameCount(decoder, &frame_count)) || frame_count == 0) goto cleanup;
  if (FAILED(IWICBitmapDecoder_GetFrame(decoder, 0, &frame)) || !frame) goto cleanup;

  UINT raw_w = 0, raw_h = 0;
  if (FAILED(IWICBitmapFrameDecode_GetSize(frame, &raw_w, &raw_h))) goto cleanup;
  if (!comma_win_wic_dims_within(raw_w, raw_h, COMMA_WIC_DECODE_EDGE_MAX, COMMA_WIC_DECODE_PIXELS_MAX)) {
    goto cleanup;
  }

  if (FAILED(IWICBitmapFrameDecode_QueryInterface(frame, &IID_IWICBitmapSource, (void **)&frame_src)) || !frame_src) {
    goto cleanup;
  }

  uint16_t orient = cd_win_wic_orientation(decoder, frame);
  WICBitmapTransformOptions xform = cd_win_wic_exif_transform(orient);
  if (xform == WICBitmapTransformRotate0) {
    IWICBitmapSource_AddRef(frame_src);
    oriented = frame_src;
  } else {
    if (FAILED(IWICImagingFactory_CreateBitmapFromSource(factory, frame_src, WICBitmapCacheOnLoad, &cached_bmp)) ||
        !cached_bmp) {
      goto cleanup;
    }
    if (FAILED(IWICBitmap_QueryInterface(cached_bmp, &IID_IWICBitmapSource, (void **)&cached_src)) || !cached_src) {
      goto cleanup;
    }
    if (FAILED(IWICImagingFactory_CreateBitmapFlipRotator(factory, &rotator)) || !rotator) goto cleanup;
    if (FAILED(IWICBitmapFlipRotator_Initialize(rotator, cached_src, xform))) goto cleanup;
    if (FAILED(IWICBitmapFlipRotator_QueryInterface(rotator, &IID_IWICBitmapSource, (void **)&oriented)) || !oriented) {
      goto cleanup;
    }
  }

  UINT ow = 0, oh = 0;
  if (FAILED(IWICBitmapSource_GetSize(oriented, &ow, &oh))) goto cleanup;
  if (!comma_win_wic_dims_within(ow, oh, COMMA_WIC_DECODE_EDGE_MAX, COMMA_WIC_DECODE_PIXELS_MAX)) goto cleanup;

  uint32_t tw = 0, th = 0;
  cd_win_thumb_fit_dims(ow, oh, max_px, &tw, &th);
  IWICBitmapSource *encode_src = oriented;
  if (tw != ow || th != oh) {
    if (FAILED(IWICImagingFactory_CreateBitmapScaler(factory, &scaler)) || !scaler) goto cleanup;
    if (FAILED(IWICBitmapScaler_Initialize(scaler, oriented, tw, th, WICBitmapInterpolationModeFant))) goto cleanup;
    if (FAILED(IWICBitmapScaler_QueryInterface(scaler, &IID_IWICBitmapSource, (void **)&scaled_src)) || !scaled_src) {
      goto cleanup;
    }
    encode_src = scaled_src;
  }

  if (!comma_win_wic_encode_png(factory, encode_src, CD_WIN_THUMB_MAX_OUT_BYTES, &png_out, &png_len)) {
    free(png_out);
    png_out = NULL;
    png_len = 0;
  }

cleanup:
  if (scaled_src) IWICBitmapSource_Release(scaled_src);
  if (scaler) IWICBitmapScaler_Release(scaler);
  if (oriented) IWICBitmapSource_Release(oriented);
  if (rotator) IWICBitmapFlipRotator_Release(rotator);
  if (cached_src) IWICBitmapSource_Release(cached_src);
  if (cached_bmp) IWICBitmap_Release(cached_bmp);
  if (frame_src) IWICBitmapSource_Release(frame_src);
  if (frame) IWICBitmapFrameDecode_Release(frame);
  if (decoder) IWICBitmapDecoder_Release(decoder);
  if (in_stream) IStream_Release(in_stream);
  if (factory) IWICImagingFactory_Release(factory);
  comma_win_com_leave(&com);
  free(file_buf);

  if (png_out && png_len > 0) {
    if (out_len) *out_len = png_len;
    return (uint8_t *)png_out;
  }
  free(png_out);
  if (out_len) *out_len = 0;
  return NULL;
}

/* 5a. Windows CF_HDROP clipboard file copy (worker-thread safe, owns a temporary HWND_MESSAGE window
 * so EmptyClipboard + SetClipboardData satisfies the Win32 clipboard owner contract, and normalizes
 * absolute drive/UNC paths via cd_win_io_path BEFORE calling Win32 path APIs so >260-unit paths never
 * fail under LongPathsEnabled=0). */
int32_t comma_call_delivery_copy_file_to_clipboard(const char *path) {
  if (!path || !*path) return 0;
  wchar_t *wp = bi_wide(path);
  if (!wp) return 0;
  if (cd_win_has_ads_colon(wp)) {
    free(wp);
    return 0;
  }

  size_t wlen = wcslen(wp);
  int is_ext = (wlen >= 4 && wp[0] == L'\\' && wp[1] == L'\\' &&
                (wp[2] == L'?' || wp[2] == L'.') && wp[3] == L'\\');
  int is_drive = (wlen >= 3 && cd_win_is_ascii_alpha_w(wp[0]) && wp[1] == L':' &&
                  (wp[2] == L'\\' || wp[2] == L'/'));
  int is_unc = (wlen >= 3 && (wp[0] == L'\\' || wp[0] == L'/') &&
                (wp[1] == L'\\' || wp[1] == L'/') && wp[2] != L'\\' && wp[2] != L'/');

  if (is_ext && wp[2] == L'.') {
    free(wp);
    return 0;
  }

  wchar_t *io = NULL;
  if (is_ext || is_drive || is_unc) {
    io = cd_win_io_path(wp, 0);
    free(wp);
    if (!io) return 0;
    if (!(wcslen(io) >= 4 && wcsncmp(io, L"\\\\?\\", 4) == 0)) {
      for (size_t i = 0; io[i] != L'\0'; i++) {
        if (io[i] == L'/') io[i] = L'\\';
      }
    }
  } else {
    DWORD need = GetFullPathNameW(wp, 0, NULL, NULL);
    if (need <= 1 || need > 32768) {
      free(wp);
      return 0;
    }
    wchar_t *full = (wchar_t *)malloc((size_t)need * sizeof(wchar_t));
    if (!full) {
      free(wp);
      return 0;
    }
    DWORD got = GetFullPathNameW(wp, need, full, NULL);
    free(wp);
    if (got == 0 || got >= need || wcsncmp(full, L"\\\\.\\", 4) == 0) {
      free(full);
      return 0;
    }
    io = cd_win_io_path(full, 0);
    free(full);
    if (!io) return 0;
  }

  HANDLE h = CreateFileW(
      io, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  if (h == INVALID_HANDLE_VALUE) {
    free(io);
    return 0;
  }
  BY_HANDLE_FILE_INFORMATION fi;
  memset(&fi, 0, sizeof(fi));
  int regular = GetFileType(h) == FILE_TYPE_DISK &&
                GetFileInformationByHandle(h, &fi) &&
                (fi.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE | FILE_ATTRIBUTE_REPARSE_POINT)) == 0;
  CloseHandle(h);
  if (!regular) {
    free(io);
    return 0;
  }

  /* Strip `\\?\` / convert `\\?\UNC\` for CF_HDROP shell consumers while keeping long-path CreateFileW above. */
  size_t io_len = wcslen(io);
  const wchar_t *drop_path = io;
  wchar_t *unc_buf = NULL;
  if (io_len >= 8 && wcsncmp(io, L"\\\\?\\", 4) == 0 && cd_win_wcsnicmp_ascii(io + 4, L"UNC\\", 4) == 0) {
    size_t tail = io_len - 8;
    unc_buf = (wchar_t *)malloc((2 + tail + 1) * sizeof(wchar_t));
    if (!unc_buf) {
      free(io);
      return 0;
    }
    unc_buf[0] = L'\\';
    unc_buf[1] = L'\\';
    memcpy(unc_buf + 2, io + 8, (tail + 1) * sizeof(wchar_t));
    drop_path = unc_buf;
  } else if (io_len >= 6 && wcsncmp(io, L"\\\\?\\", 4) == 0 && cd_win_is_ascii_alpha_w(io[4]) && io[5] == L':') {
    drop_path = io + 4;
  }

  size_t chars = wcslen(drop_path);
  if (chars == 0 || chars > (SIZE_MAX - sizeof(DROPFILES)) / sizeof(wchar_t) - 2) {
    free(unc_buf);
    free(io);
    return 0;
  }
  size_t bytes = sizeof(DROPFILES) + (chars + 2) * sizeof(wchar_t);
  HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, bytes);
  if (!hmem) {
    free(unc_buf);
    free(io);
    return 0;
  }
  DROPFILES *df = (DROPFILES *)GlobalLock(hmem);
  if (!df) {
    GlobalFree(hmem);
    free(unc_buf);
    free(io);
    return 0;
  }
  df->pFiles = (DWORD)sizeof(DROPFILES);
  df->fWide = TRUE;
  wchar_t *dst = (wchar_t *)((uint8_t *)df + sizeof(DROPFILES));
  memcpy(dst, drop_path, chars * sizeof(wchar_t));
  dst[chars] = L'\0';
  dst[chars + 1] = L'\0';
  GlobalUnlock(hmem);
  free(unc_buf);
  free(io);

  HWND hwnd = CreateWindowExW(0, L"STATIC", NULL, 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, NULL, NULL);
  if (!hwnd) {
    GlobalFree(hmem);
    return 0;
  }
  int opened = 0;
  for (int attempt = 0; attempt < 5; attempt++) {
    if (OpenClipboard(hwnd)) {
      opened = 1;
      break;
    }
    Sleep(10);
  }
  if (!opened) {
    DestroyWindow(hwnd);
    GlobalFree(hmem);
    return 0;
  }
  BOOL ok = EmptyClipboard() && (SetClipboardData(CF_HDROP, hmem) != NULL);
  CloseClipboard();
  DestroyWindow(hwnd);
  if (!ok) {
    GlobalFree(hmem);
    return 0;
  }
  return 1;
}

/* 5a2. Windows long-path recursive mkdir & single-file delete helpers (shared by comma_fs_mkdir_private
 * and call_delivery_finish_file / Download abort cleanup so >260-unit paths never leave residue). */
static int32_t cd_win_mkdir_private_impl(const char *path) {
  if (!path || !*path) return -1;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return -1;
  wchar_t *wp = cd_win_io_path(wp_raw, 12);
  free(wp_raw);
  if (!wp) return -1;

  size_t len = wcslen(wp);
  size_t root_end = 0;
  if (len >= 8 && wcsncmp(wp, L"\\\\?\\", 4) == 0 && cd_win_wcsnicmp_ascii(wp + 4, L"UNC\\", 4) == 0) {
    /* Skip `\\?\UNC\server\share`. */
    size_t i = 8;
    int segs = 0;
    while (i < len && segs < 2) {
      while (i < len && (wp[i] == L'\\' || wp[i] == L'/')) i++;
      if (i < len) {
        segs++;
        while (i < len && wp[i] != L'\\' && wp[i] != L'/') i++;
      }
    }
    root_end = i;
  } else if (len >= 6 && wp[0] == L'\\' && wp[1] == L'\\' && (wp[2] == L'?' || wp[2] == L'.') && wp[3] == L'\\' &&
             cd_win_is_ascii_alpha_w(wp[4]) && wp[5] == L':') {
    root_end = 6;
  } else if (len >= 2 && cd_win_is_ascii_alpha_w(wp[0]) && wp[1] == L':') {
    root_end = 2;
  } else if (len >= 2 && (wp[0] == L'\\' || wp[0] == L'/') && (wp[1] == L'\\' || wp[1] == L'/')) {
    /* Skip `\\server\share`. */
    size_t i = 2;
    int segs = 0;
    while (i < len && segs < 2) {
      while (i < len && (wp[i] == L'\\' || wp[i] == L'/')) i++;
      if (i < len) {
        segs++;
        while (i < len && wp[i] != L'\\' && wp[i] != L'/') i++;
      }
    }
    root_end = i;
  }

  while (len > root_end && (wp[len - 1] == L'\\' || wp[len - 1] == L'/')) {
    wp[--len] = L'\0';
  }

  size_t i = root_end;
  while (i < len && (wp[i] == L'\\' || wp[i] == L'/')) i++;
  if (i >= len) {
    /* Bare root (e.g. `C:\` or `\\?\C:\`): ensure it exists as a directory. */
    DWORD a = GetFileAttributesW(wp);
    free(wp);
    return (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY) != 0) ? 0 : -1;
  }

  for (; i <= len; i++) {
    if (wp[i] == L'\\' || wp[i] == L'/' || wp[i] == L'\0') {
      if (i > root_end && wp[i - 1] != L'\\' && wp[i - 1] != L'/') {
        wchar_t saved = wp[i];
        wp[i] = L'\0';
        if (!CreateDirectoryW(wp, NULL)) {
          DWORD err = GetLastError();
          if (err != ERROR_ALREADY_EXISTS) {
            free(wp);
            return -1;
          }
          DWORD a = GetFileAttributesW(wp);
          if (a == INVALID_FILE_ATTRIBUTES || (a & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            free(wp);
            return -1;
          }
        }
        wp[i] = saved;
      }
    }
  }
  free(wp);
  return 0;
}

int32_t comma_call_delivery_delete_file(const char *path) {
  if (!path || !*path) return 0;
  wchar_t *wp_raw = bi_wide(path);
  if (!wp_raw) return 0;
  if (cd_win_has_ads_colon(wp_raw)) {
    free(wp_raw);
    return 0;
  }
  wchar_t *wp = cd_win_io_path(wp_raw, 0);
  free(wp_raw);
  if (!wp) return 0;
  DWORD attrs = GetFileAttributesW(wp);
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    DWORD err = GetLastError();
    free(wp);
    return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
  }
  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 && (attrs & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
    free(wp);
    return 0;
  }
  if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
    SetFileAttributesW(wp, attrs & ~(DWORD)FILE_ATTRIBUTE_READONLY);
  }
  BOOL ok = DeleteFileW(wp);
  if (!ok) {
    DWORD err = GetLastError();
    free(wp);
    return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
  }
  free(wp);
  return 1;
}

/* 5b. Windows native safe recursive delete & 24h expired cleanup (never follows reparse points/junctions). */
static int cd_win_is_dangerous_delete_target(const wchar_t *wp) {
  if (!wp || !wp[0]) return 1;
  /* Strip extended-length prefix before checking root/share safety. */
  if (wp[0] == L'\\' && wp[1] == L'\\' && (wp[2] == L'?' || wp[2] == L'.') && wp[3] == L'\\') {
    if (cd_win_wcsnicmp_ascii(wp + 4, L"UNC\\", 4) == 0) {
      const wchar_t *rest = wp + 8;
      size_t rlen = wcslen(rest);
      while (rlen > 0 && (rest[rlen - 1] == L'\\' || rest[rlen - 1] == L'/')) rlen--;
      size_t segs = 0, i = 0;
      while (i < rlen) {
        while (i < rlen && (rest[i] == L'\\' || rest[i] == L'/')) i++;
        if (i < rlen) {
          segs++;
          while (i < rlen && rest[i] != L'\\' && rest[i] != L'/') i++;
        }
      }
      return segs < 3 ? 1 : 0;
    }
    wp += 4;
  }
  size_t len = wcslen(wp);
  while (len > 0 && (wp[len - 1] == L'\\' || wp[len - 1] == L'/')) len--;
  if (len == 0) return 1;
  if (len == 1 && wp[0] == L'.') return 1;
  if (len == 2 && wp[0] == L'.' && wp[1] == L'.') return 1;
  if (len == 2 && cd_win_is_ascii_alpha_w(wp[0]) && wp[1] == L':') return 1;
  if (len >= 2 && (wp[0] == L'\\' || wp[0] == L'/') && (wp[1] == L'\\' || wp[1] == L'/')) {
    /* Refuse bare UNC server/share roots (`\\server` or `\\server\share`). */
    size_t segs = 0;
    size_t i = 2;
    while (i < len) {
      while (i < len && (wp[i] == L'\\' || wp[i] == L'/')) i++;
      if (i < len) {
        segs++;
        while (i < len && wp[i] != L'\\' && wp[i] != L'/') i++;
      }
    }
    if (segs < 3) return 1;
  }
  return 0;
}

static wchar_t *cd_win_join_w(const wchar_t *dir, const wchar_t *name) {
  size_t dlen = wcslen(dir);
  while (dlen > 0 && (dir[dlen - 1] == L'\\' || dir[dlen - 1] == L'/')) dlen--;
  size_t nlen = wcslen(name);
  wchar_t *out = (wchar_t *)malloc((dlen + 1 + nlen + 1) * sizeof(wchar_t));
  if (!out) return NULL;
  memcpy(out, dir, dlen * sizeof(wchar_t));
  out[dlen] = L'\\';
  memcpy(out + dlen + 1, name, (nlen + 1) * sizeof(wchar_t));
  return out;
}

static int cd_win_remove_tree_w(const wchar_t *wp_in, int depth) {
  if (!wp_in || !wp_in[0] || depth > CD_WIN_CLEANUP_MAX_DEPTH) return 0;
  wchar_t *wp = cd_win_io_path(wp_in, 2);
  if (!wp) return 0;
  DWORD attrs = GetFileAttributesW(wp);
  if (attrs == INVALID_FILE_ATTRIBUTES) {
    DWORD err = GetLastError();
    free(wp);
    return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
  }

  /* Never recurse into symlinks, junctions, or mount points: unlink the reparse point itself only. */
  if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
      SetFileAttributesW(wp, attrs & ~(DWORD)FILE_ATTRIBUTE_READONLY);
    }
    BOOL ok = (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 ? RemoveDirectoryW(wp) : DeleteFileW(wp);
    free(wp);
    if (!ok) {
      DWORD err = GetLastError();
      return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
    }
    return 1;
  }

  if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
      SetFileAttributesW(wp, attrs & ~(DWORD)FILE_ATTRIBUTE_READONLY);
    }
    BOOL ok = DeleteFileW(wp);
    free(wp);
    if (!ok) {
      DWORD err = GetLastError();
      return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
    }
    return 1;
  }

  wchar_t *pattern = cd_win_join_w(wp, L"*");
  if (!pattern) {
    free(wp);
    return 0;
  }
  WIN32_FIND_DATAW ffd;
  memset(&ffd, 0, sizeof(ffd));
  HANDLE hfind = FindFirstFileW(pattern, &ffd);
  free(pattern);
  int all_ok = 1;
  if (hfind != INVALID_HANDLE_VALUE) {
    do {
      if (wcscmp(ffd.cFileName, L".") == 0 || wcscmp(ffd.cFileName, L"..") == 0) continue;
      wchar_t *child_raw = cd_win_join_w(wp, ffd.cFileName);
      if (!child_raw) {
        all_ok = 0;
        continue;
      }
      wchar_t *child = cd_win_io_path(child_raw, 2);
      free(child_raw);
      if (!child) {
        all_ok = 0;
        continue;
      }
      if ((ffd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        if ((ffd.dwFileAttributes & FILE_ATTRIBUTE_READONLY) != 0) {
          SetFileAttributesW(child, ffd.dwFileAttributes & ~(DWORD)FILE_ATTRIBUTE_READONLY);
        }
        BOOL ok = (ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0
                      ? RemoveDirectoryW(child)
                      : DeleteFileW(child);
        if (!ok) {
          DWORD err = GetLastError();
          if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) all_ok = 0;
        }
      } else if ((ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        if (!cd_win_remove_tree_w(child, depth + 1)) all_ok = 0;
      } else {
        if ((ffd.dwFileAttributes & FILE_ATTRIBUTE_READONLY) != 0) {
          SetFileAttributesW(child, ffd.dwFileAttributes & ~(DWORD)FILE_ATTRIBUTE_READONLY);
        }
        if (!DeleteFileW(child)) {
          DWORD err = GetLastError();
          if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) all_ok = 0;
        }
      }
      free(child);
    } while (FindNextFileW(hfind, &ffd));
    FindClose(hfind);
  } else {
    DWORD err = GetLastError();
    if (err != ERROR_FILE_NOT_FOUND && err != ERROR_NO_MORE_FILES) all_ok = 0;
  }

  if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
    SetFileAttributesW(wp, attrs & ~(DWORD)FILE_ATTRIBUTE_READONLY);
  }
  if (!RemoveDirectoryW(wp)) {
    DWORD err = GetLastError();
    if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) all_ok = 0;
  }
  free(wp);
  return all_ok;
}

int32_t comma_call_delivery_cleanup_path(const char *path) {
  if (!path || !*path) return 0;
  wchar_t *wp = bi_wide(path);
  if (!wp) return 0;
  if (cd_win_is_dangerous_delete_target(wp)) {
    free(wp);
    return 0;
  }
  int ok = cd_win_remove_tree_w(wp, 0);
  free(wp);
  return ok ? 1 : 0;
}

/* Removes expired depth-2 entries (`<root>/<account>/<msg>`) whose mtime age exceeds `max_age_ms`,
 * mirroring POSIX `find <root> -mindepth 2 -maxdepth 2 -mmin +1440 -exec rm -rf -- {} +` without
 * spawning a shell or following reparse points/junctions. Returns count of removed entries, or -1 on error. */
int32_t comma_call_delivery_cleanup_expired(const char *root, int64_t max_age_ms) {
  if (!root || !*root || max_age_ms < 0) return -1;
  wchar_t *wroot_raw = bi_wide(root);
  if (!wroot_raw) return -1;
  if (cd_win_is_dangerous_delete_target(wroot_raw)) {
    free(wroot_raw);
    return -1;
  }
  wchar_t *wroot = cd_win_io_path(wroot_raw, 2);
  free(wroot_raw);
  if (!wroot) return -1;
  DWORD rattrs = GetFileAttributesW(wroot);
  if (rattrs == INVALID_FILE_ATTRIBUTES) {
    DWORD err = GetLastError();
    free(wroot);
    return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 0 : -1;
  }
  if ((rattrs & FILE_ATTRIBUTE_DIRECTORY) == 0 || (rattrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    free(wroot);
    return -1;
  }

  FILETIME now_ft;
  memset(&now_ft, 0, sizeof(now_ft));
  GetSystemTimeAsFileTime(&now_ft);
  int64_t now_ms = cd_win_filetime_to_unix_ms(now_ft);

  wchar_t *pat1 = cd_win_join_w(wroot, L"*");
  if (!pat1) {
    free(wroot);
    return -1;
  }
  WIN32_FIND_DATAW f1;
  memset(&f1, 0, sizeof(f1));
  HANDLE h1 = FindFirstFileW(pat1, &f1);
  free(pat1);
  if (h1 == INVALID_HANDLE_VALUE) {
    DWORD err = GetLastError();
    free(wroot);
    return (err == ERROR_FILE_NOT_FOUND || err == ERROR_NO_MORE_FILES) ? 0 : -1;
  }

  int32_t removed = 0;
  do {
    if (wcscmp(f1.cFileName, L".") == 0 || wcscmp(f1.cFileName, L"..") == 0) continue;
    /* Depth 1 (`<account>`): only descend into real directories, never junctions/reparse points. */
    if ((f1.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
        (f1.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      continue;
    }
    wchar_t *acct_raw = cd_win_join_w(wroot, f1.cFileName);
    if (!acct_raw) continue;
    wchar_t *acct_dir = cd_win_io_path(acct_raw, 2);
    free(acct_raw);
    if (!acct_dir) continue;
    wchar_t *pat2 = cd_win_join_w(acct_dir, L"*");
    if (!pat2) {
      free(acct_dir);
      continue;
    }
    WIN32_FIND_DATAW f2;
    memset(&f2, 0, sizeof(f2));
    HANDLE h2 = FindFirstFileW(pat2, &f2);
    free(pat2);
    if (h2 != INVALID_HANDLE_VALUE) {
      do {
        if (wcscmp(f2.cFileName, L".") == 0 || wcscmp(f2.cFileName, L"..") == 0) continue;
        int64_t mtime_ms = cd_win_filetime_to_unix_ms(f2.ftLastWriteTime);
        if (now_ms > mtime_ms && (now_ms - mtime_ms) > max_age_ms) {
          wchar_t *entry = cd_win_join_w(acct_dir, f2.cFileName);
          if (entry) {
            if (cd_win_remove_tree_w(entry, 0)) removed++;
            free(entry);
          }
        }
      } while (FindNextFileW(h2, &f2));
      FindClose(h2);
    }
    free(acct_dir);
  } while (FindNextFileW(h1, &f1));
  FindClose(h1);
  free(wroot);
  return removed;
}
#endif /* _WIN32 || COMMA_CALL_DELIVERY_WIN_TEST */

/* --- Windows Browser Application Icon & App Paths Native Layer --- */
#if defined(_WIN32) || defined(COMMA_BROWSER_WIN_ICON_TEST) || defined(COMMA_WIN_SHELL_IMAGE_TEST)

#if defined(COMMA_BROWSER_WIN_ICON_TEST) || defined(COMMA_WIN_SHELL_IMAGE_TEST)
#include "win_shell_image.h"
void comma_browser_free(void *p) { free(p); }
#endif

#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x00000080
#endif
#ifndef RRF_RT_REG_SZ
#define RRF_RT_REG_SZ 0x00000002
#endif
#ifndef RRF_RT_REG_EXPAND_SZ
#define RRF_RT_REG_EXPAND_SZ 0x00000004
#endif
#ifndef RRF_NOEXPAND
#define RRF_NOEXPAND 0x10000000
#endif

#define BI_WIN_ICON_MAX_UTF8 4096U
#define BI_WIN_APP_PATH_MAX_UTF8 4096U
#define BI_WIN_REG_MAX_CHARS 4096U
#define BI_WIN_EXE_NAME_MAX 128U
#ifndef MAX_PATH
#define MAX_PATH 260
#endif

static int bi_win_is_ext_path_w(const wchar_t *w) {
  return w && w[0] == L'\\' && w[1] == L'\\' && w[2] == L'?' && w[3] == L'\\';
}

static int bi_win_wcsnicmp_ascii(const wchar_t *a, const wchar_t *b, size_t n) {
  if (!a || !b) return 1;
  for (size_t i = 0; i < n; i++) {
    wchar_t ca = a[i];
    wchar_t cb = b[i];
    if (ca >= L'A' && ca <= L'Z') ca = (wchar_t)(ca - L'A' + L'a');
    if (cb >= L'A' && cb <= L'Z') cb = (wchar_t)(cb - L'A' + L'a');
    if (ca != cb) return (int)(ca - cb);
    if (ca == L'\0') return 0;
  }
  return 0;
}

static int bi_win_is_ascii_alpha_w(wchar_t c) {
  return (c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z');
}

static int bi_win_ends_with_exe_w(const wchar_t *s, size_t len) {
  if (!s || len < 5) return 0;
  return bi_win_wcsnicmp_ascii(s + (len - 4), L".exe", 4) == 0;
}

/* Accepts only `shell:AppsFolder\<non-empty-AUMID>` with no path separators, traversal, wildcards,
 * or control characters. Any other `shell:` URI is rejected. */
static int bi_win_is_apps_folder_uri(const wchar_t *w) {
  static const wchar_t prefix[] = L"shell:AppsFolder\\";
  const size_t plen = 17;
  if (!w) return 0;
  if (bi_win_wcsnicmp_ascii(w, prefix, plen) != 0) return 0;
  const wchar_t *tail = w + plen;
  size_t tlen = wcslen(tail);
  if (tlen == 0 || tlen > 512) return 0;
  if ((tlen == 1 && tail[0] == L'.') || (tlen == 2 && tail[0] == L'.' && tail[1] == L'.')) return 0;
  for (size_t i = 0; i < tlen; i++) {
    wchar_t c = tail[i];
    if (c < 0x20 || c == 0x7F || c == L'\\' || c == L'/' || c == L'*' ||
        c == L'?' || c == L'"' || c == L'<' || c == L'>' || c == L'|') {
      return 0;
    }
    if (c == L'.' && i + 1 < tlen && tail[i + 1] == L'.') return 0;
  }
  return 1;
}

/* Validates (and normalizes `/` -> `\` on non-extended paths) an absolute Windows drive path
 * (`X:\...` or `\\?\X:\...`). Rejects relative paths, UNC/device paths, `.`/`..` segments,
 * alternate data streams (`:`), wildcards, quotes, and control characters. */
static int bi_win_validate_abs_path_w(wchar_t *w, int require_exe) {
  if (!w || !w[0]) return 0;
  const wchar_t *rem = NULL;
  if (w[0] == L'\\' && w[1] == L'\\' && w[2] == L'?' && w[3] == L'\\') {
    if (!bi_win_is_ascii_alpha_w(w[4]) || w[5] != L':' || w[6] != L'\\' || w[7] == L'\0') return 0;
    rem = w + 7;
  } else {
    if ((w[0] == L'\\' || w[0] == L'/') && (w[1] == L'\\' || w[1] == L'/')) return 0;
    for (wchar_t *q = w; *q; q++) {
      if (*q == L'/') *q = L'\\';
    }
    if (!bi_win_is_ascii_alpha_w(w[0]) || w[1] != L':' || w[2] != L'\\' || w[3] == L'\0') return 0;
    rem = w + 3;
  }

  const wchar_t *p = rem;
  while (*p) {
    const wchar_t *seg = p;
    while (*p && *p != L'\\') {
      wchar_t c = *p;
      if (c < 0x20 || c == 0x7F || c == L':' || c == L'*' || c == L'?' ||
          c == L'"' || c == L'<' || c == L'>' || c == L'|' || c == L'/') {
        return 0;
      }
      p++;
    }
    size_t seg_len = (size_t)(p - seg);
    if (seg_len == 0) return 0;
    if (seg_len == 1 && seg[0] == L'.') return 0;
    if (seg_len == 2 && seg[0] == L'.' && seg[1] == L'.') return 0;
    if (*p == L'\\') {
      p++;
      if (*p == L'\0') return 0;
    }
  }
  if (require_exe && !bi_win_ends_with_exe_w(w, wcslen(w))) return 0;
  return 1;
}

static wchar_t *bi_win_make_ext_path_w(const wchar_t *w) {
  if (!w) return NULL;
  size_t len = wcslen(w);
  if (len >= 4 && w[0] == L'\\' && w[1] == L'\\' && w[2] == L'?' && w[3] == L'\\') {
    wchar_t *copy = (wchar_t *)malloc((len + 1) * sizeof(wchar_t));
    if (copy) memcpy(copy, w, (len + 1) * sizeof(wchar_t));
    return copy;
  }
  wchar_t *ext = (wchar_t *)malloc((len + 5) * sizeof(wchar_t));
  if (!ext) return NULL;
  ext[0] = L'\\';
  ext[1] = L'\\';
  ext[2] = L'?';
  ext[3] = L'\\';
  memcpy(ext + 4, w, (len + 1) * sizeof(wchar_t));
  return ext;
}

static int bi_win_file_exists_non_dir_w(const wchar_t *w) {
  if (!w || !w[0]) return 0;
  size_t len = wcslen(w);
  int is_ext = (len >= 4 && w[0] == L'\\' && w[1] == L'\\' && w[2] == L'?' && w[3] == L'\\');
  DWORD attrs = INVALID_FILE_ATTRIBUTES;
  if (len >= 248 && !is_ext) {
    wchar_t *ext = bi_win_make_ext_path_w(w);
    if (!ext) return 0;
    attrs = GetFileAttributesW(ext);
    free(ext);
    if (attrs == INVALID_FILE_ATTRIBUTES) {
      attrs = GetFileAttributesW(w);
    }
  } else {
    attrs = GetFileAttributesW(w);
  }
  return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static char *bi_win_utf8_from_wide(const wchar_t *w, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!w || !w[0]) return NULL;
  int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, NULL, 0, NULL, NULL);
  if (n <= 1) return NULL;
  char *u = (char *)malloc((size_t)n);
  if (!u) return NULL;
  if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, -1, u, n, NULL, NULL) != n) {
    free(u);
    return NULL;
  }
  if (out_len) *out_len = (int64_t)(n - 1);
  return u;
}

/* Extracts a Windows application's 48x48 BGRA PNG icon (max COMMA_WIN_ICON_MAX_BYTES = 32768)
 * from either an existing absolute executable path or a `shell:AppsFolder\<AUMID>` URI.
 * Reuses `win_shell_image.h` (`comma_win_sta_enter`/`leave`, `comma_win_file_icon_png`,
 * `comma_win_shell_item_icon_png`). Returns a malloc'd buffer freed by `comma_browser_free`, or
 * NULL with `*out_len = 0` on error/oversize so UI falls back to built-in vector brand icons. */
uint8_t *comma_browser_win_app_icon_png(const char *path_or_aumid_utf8, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!path_or_aumid_utf8 || !path_or_aumid_utf8[0]) return NULL;

  size_t utf8_len = 0;
  while (path_or_aumid_utf8[utf8_len] != '\0') {
    unsigned char ch = (unsigned char)path_or_aumid_utf8[utf8_len];
    if (ch < 0x20U || ch == 0x7FU) return NULL;
    utf8_len++;
    if (utf8_len > BI_WIN_ICON_MAX_UTF8) return NULL;
  }

  wchar_t *w = bi_wide(path_or_aumid_utf8);
  if (!w) return NULL;

  int is_shell = comma_win_shell_is_shell_uri(w);
  if (is_shell) {
    if (!bi_win_is_apps_folder_uri(w)) {
      free(w);
      return NULL;
    }
  } else {
    if (!bi_win_validate_abs_path_w(w, 0) || !bi_win_file_exists_non_dir_w(w)) {
      free(w);
      return NULL;
    }
  }

  comma_win_sta_guard sta;
  if (!comma_win_sta_enter(&sta)) {
    free(w);
    return NULL;
  }

  void *png_bytes = NULL;
  int64_t png_len = 0;
  int ok = 0;
  IWICImagingFactory *factory = NULL;
  if (SUCCEEDED(comma_win_wic_create_factory(&factory)) && factory) {
    if (is_shell) {
      ok = comma_win_shell_item_icon_png(factory, w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                         COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
    } else {
      size_t wlen = wcslen(w);
      int is_ext = bi_win_is_ext_path_w(w);
      if (!is_ext && wlen < (size_t)MAX_PATH) {
        ok = comma_win_file_icon_png(factory, w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                     COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        if (!ok && wlen >= 248) {
          /* Never pass \\?\ extended paths into MAX_PATH-bounded SHGetFileInfoW:
           * invoke Shell Item and icon-location extractors directly. */
          wchar_t *ext_w = bi_win_make_ext_path_w(w);
          if (ext_w) {
            ok = comma_win_shell_item_icon_png(factory, ext_w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                               COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
            if (!ok) {
              ok = comma_win_icon_location_png(factory, ext_w, 0, COMMA_WIN_ICON_DEFAULT_SIZE,
                                               COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
            }
            free(ext_w);
          }
        }
      } else if (is_ext) {
        /* Already \\?\-prefixed: never call SHGetFileInfoW; try Shell Item (prefixed, then
         * unprefixed in case Shell rejects \\?\) and then icon-location extraction. */
        ok = comma_win_shell_item_icon_png(factory, w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                           COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        if (!ok) {
          ok = comma_win_shell_item_icon_png(factory, w + 4, COMMA_WIN_ICON_DEFAULT_SIZE,
                                             COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        }
        if (!ok) {
          ok = comma_win_icon_location_png(factory, w, 0, COMMA_WIN_ICON_DEFAULT_SIZE,
                                           COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        }
        if (!ok) {
          ok = comma_win_icon_location_png(factory, w + 4, 0, COMMA_WIN_ICON_DEFAULT_SIZE,
                                           COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        }
      } else {
        /* wlen >= MAX_PATH without \\?\ prefix: skip MAX_PATH-bounded SHGetFileInfoW; try
         * Shell Item (unprefixed, then \\?\) and icon-location extraction (\\?\, then unprefixed). */
        ok = comma_win_shell_item_icon_png(factory, w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                           COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        if (!ok) {
          wchar_t *ext_w = bi_win_make_ext_path_w(w);
          if (ext_w) {
            ok = comma_win_shell_item_icon_png(factory, ext_w, COMMA_WIN_ICON_DEFAULT_SIZE,
                                               COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
            if (!ok) {
              ok = comma_win_icon_location_png(factory, ext_w, 0, COMMA_WIN_ICON_DEFAULT_SIZE,
                                               COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
            }
            free(ext_w);
          }
        }
        if (!ok) {
          ok = comma_win_icon_location_png(factory, w, 0, COMMA_WIN_ICON_DEFAULT_SIZE,
                                           COMMA_WIN_ICON_MAX_BYTES, &png_bytes, &png_len);
        }
      }
    }
  }

  if (factory) IWICImagingFactory_Release(factory);
  comma_win_sta_leave(&sta);
  free(w);

  if (!ok || !png_bytes || png_len <= 0 || (uint64_t)png_len > (uint64_t)COMMA_WIN_ICON_MAX_BYTES) {
    free(png_bytes);
    if (out_len) *out_len = 0;
    return NULL;
  }
  if (out_len) *out_len = png_len;
  return (uint8_t *)png_bytes;
}

static int bi_win_valid_exe_name_utf8(const char *s) {
  if (!s || !s[0]) return 0;
  size_t len = 0;
  while (s[len] != '\0') {
    unsigned char c = (unsigned char)s[len];
    if (c < 0x21U || c >= 0x7FU || c == '/' || c == '\\' || c == ':' ||
        c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|') {
      return 0;
    }
    if (c == '.' && s[len + 1] == '.') return 0;
    len++;
    if (len > BI_WIN_EXE_NAME_MAX) return 0;
  }
  if (len < 5) return 0;
  const char *ext = s + (len - 4);
  if (ext[0] != '.') return 0;
  char e1 = (ext[1] >= 'A' && ext[1] <= 'Z') ? (char)(ext[1] - 'A' + 'a') : ext[1];
  char e2 = (ext[2] >= 'A' && ext[2] <= 'Z') ? (char)(ext[2] - 'A' + 'a') : ext[2];
  char e3 = (ext[3] >= 'A' && ext[3] <= 'Z') ? (char)(ext[3] - 'A' + 'a') : ext[3];
  return e1 == 'e' && e2 == 'x' && e3 == 'e';
}

/* Queries HKCU then HKLM `SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\<exe_name>` via
 * `RegGetValueW` (`RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND`), expands environment
 * strings safely, rejects truncated/relative/UNC/quoted-with-args values, verifies the target
 * `.exe` exists and is not a directory, and returns a malloc'd UTF-8 path (freed by
 * `comma_browser_free`). Returns NULL with `*out_len = 0` when not found or invalid. */
char *comma_browser_win_app_path_reg(const char *exe_name_utf8, int64_t *out_len) {
  if (out_len) *out_len = 0;
  if (!bi_win_valid_exe_name_utf8(exe_name_utf8)) return NULL;

  wchar_t *exe_w = bi_wide(exe_name_utf8);
  if (!exe_w) return NULL;
  size_t exe_wlen = wcslen(exe_w);
  if (exe_wlen == 0 || exe_wlen > BI_WIN_EXE_NAME_MAX) {
    free(exe_w);
    return NULL;
  }

  static const wchar_t k_prefix[] = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\";
  const size_t prefix_len = (sizeof(k_prefix) / sizeof(k_prefix[0])) - 1;
  wchar_t subkey[256];
  if (prefix_len + exe_wlen + 1 > (sizeof(subkey) / sizeof(subkey[0]))) {
    free(exe_w);
    return NULL;
  }
  memcpy(subkey, k_prefix, prefix_len * sizeof(wchar_t));
  memcpy(subkey + prefix_len, exe_w, (exe_wlen + 1) * sizeof(wchar_t));
  free(exe_w);

  wchar_t *raw_buf = (wchar_t *)malloc(BI_WIN_REG_MAX_CHARS * sizeof(wchar_t));
  wchar_t *exp_buf = (wchar_t *)malloc(BI_WIN_REG_MAX_CHARS * sizeof(wchar_t));
  if (!raw_buf || !exp_buf) {
    free(raw_buf);
    free(exp_buf);
    return NULL;
  }

  HKEY roots[2] = { HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE };
  char *result = NULL;

  for (size_t ri = 0; ri < 2 && !result; ri++) {
    DWORD reg_type = 0;
    DWORD cb = (DWORD)((BI_WIN_REG_MAX_CHARS - 1) * sizeof(wchar_t));
    raw_buf[0] = L'\0';
    LSTATUS st = RegGetValueW(
        roots[ri], subkey, NULL,
        RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND,
        &reg_type, raw_buf, &cb);
    if (st != ERROR_SUCCESS) continue;
    if (reg_type != REG_SZ && reg_type != REG_EXPAND_SZ) continue;
    if (cb < sizeof(wchar_t) || (cb % sizeof(wchar_t)) != 0 ||
        cb > (DWORD)((BI_WIN_REG_MAX_CHARS - 1) * sizeof(wchar_t))) {
      continue;
    }

    size_t raw_chars = (size_t)(cb / sizeof(wchar_t));
    raw_buf[raw_chars] = L'\0';
    size_t actual_len = wcslen(raw_buf);
    if (actual_len == 0) continue;

    int embedded_nul = 0;
    for (size_t j = actual_len + 1; j < raw_chars; j++) {
      if (raw_buf[j] != L'\0') {
        embedded_nul = 1;
        break;
      }
    }
    if (embedded_nul) continue;

    wchar_t *src = raw_buf;
    if (reg_type == REG_EXPAND_SZ || wcschr(raw_buf, L'%') != NULL) {
      DWORD exp_n = ExpandEnvironmentStringsW(raw_buf, exp_buf, BI_WIN_REG_MAX_CHARS);
      if (exp_n == 0 || exp_n > BI_WIN_REG_MAX_CHARS) continue;
      exp_buf[BI_WIN_REG_MAX_CHARS - 1] = L'\0';
      src = exp_buf;
    }

    /* Trim leading/trailing spaces and tabs. */
    while (*src == L' ' || *src == L'\t') src++;
    size_t slen = wcslen(src);
    while (slen > 0 && (src[slen - 1] == L' ' || src[slen - 1] == L'\t')) {
      src[--slen] = L'\0';
    }
    if (slen == 0) continue;

    /* Strip matching outer quotes only when nothing follows the closing quote (rejects cmdline args). */
    if (src[0] == L'"') {
      wchar_t *close_q = wcschr(src + 1, L'"');
      if (!close_q) continue;
      const wchar_t *after = close_q + 1;
      while (*after == L' ' || *after == L'\t') after++;
      if (*after != L'\0') continue;
      *close_q = L'\0';
      src++;
      while (*src == L' ' || *src == L'\t') src++;
      slen = wcslen(src);
      while (slen > 0 && (src[slen - 1] == L' ' || src[slen - 1] == L'\t')) {
        src[--slen] = L'\0';
      }
      if (slen == 0) continue;
    } else if (wcschr(src, L'"') != NULL) {
      continue;
    }

    if (wcschr(src, L'%') != NULL) continue;
    if (!bi_win_validate_abs_path_w(src, 1)) continue;
    if (!bi_win_file_exists_non_dir_w(src)) continue;

    int64_t cand_len = 0;
    char *cand = bi_win_utf8_from_wide(src, &cand_len);
    if (!cand || cand_len <= 0 || (uint64_t)cand_len > (uint64_t)BI_WIN_APP_PATH_MAX_UTF8) {
      free(cand);
      continue;
    }
    if (out_len) *out_len = cand_len;
    result = cand;
  }

  free(raw_buf);
  free(exp_buf);
  return result;
}

#elif !defined(COMMA_CALL_DELIVERY_WIN_TEST)

uint8_t *comma_browser_win_app_icon_png(const char *path_or_aumid_utf8, int64_t *out_len) {
  (void)path_or_aumid_utf8;
  if (out_len) *out_len = 0;
  return NULL;
}

char *comma_browser_win_app_path_reg(const char *exe_name_utf8, int64_t *out_len) {
  (void)exe_name_utf8;
  if (out_len) *out_len = 0;
  return NULL;
}

#endif /* _WIN32 || COMMA_BROWSER_WIN_ICON_TEST || COMMA_WIN_SHELL_IMAGE_TEST */
