/* Cross-platform native helpers for Chromium browser cookie import (browser_import.pion):
 * - Root-contained, symlink-rejecting (`O_NOFOLLOW` / `FILE_FLAG_OPEN_REPARSE_POINT`), regular-file-only probe & read.
 * - Exclusive owner-only temp directory & file creation (`0700`/`0600` + `O_EXCL` on POSIX; restricted current-user
 *   DACL + `CREATE_NEW` on Windows).
 * - Transactionally consistent SQLite Online Backup API (`sqlite3_backup_init`/`step`/`finish`) snapshotting live
 *   Chromium Cookies databases (including uncheckpointed WAL frames) into the private temp file, plus bounded reading
 *   with explicit truncation reporting via the system SQLite (`libsqlite3` / `winsqlite3`).
 * - Windows DPAPI `CryptUnprotectData`/`CryptProtectData` (NULL entropy, matching Chromium `os_crypt_win.cc`) via
 *   `crypt32`.
 * - macOS installed `.app` bundle icon PNG extraction via CoreFoundation / CoreGraphics / ImageIO.
 * - SQLite test fixture writers (including open uncheckpointed WAL handles) for cross-platform regression tests. */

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
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincrypt.h>
#include <sddl.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#endif

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#endif

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef struct sqlite3_backup sqlite3_backup;

extern int sqlite3_open_v2(const char *filename, sqlite3 **db, int flags, const char *vfs);
extern int sqlite3_close_v2(sqlite3 *db);
extern int sqlite3_busy_timeout(sqlite3 *db, int ms);
extern int sqlite3_errcode(sqlite3 *db);
extern int sqlite3_exec(sqlite3 *db, const char *sql, void *cb, void *arg, char **err);
extern int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **st, const char **tail);
extern int sqlite3_finalize(sqlite3_stmt *st);
extern int sqlite3_step(sqlite3_stmt *st);
extern int sqlite3_bind_text(sqlite3_stmt *st, int i, const char *v, int n, void (*d)(void *));
extern int sqlite3_bind_blob(sqlite3_stmt *st, int i, const void *v, int n, void (*d)(void *));
extern int sqlite3_bind_int64(sqlite3_stmt *st, int i, int64_t v);
extern const unsigned char *sqlite3_column_text(sqlite3_stmt *st, int i);
extern const void *sqlite3_column_blob(sqlite3_stmt *st, int i);
extern int sqlite3_column_bytes(sqlite3_stmt *st, int i);
extern int64_t sqlite3_column_int64(sqlite3_stmt *st, int i);
extern sqlite3_backup *sqlite3_backup_init(
    sqlite3 *pDest, const char *zDestName, sqlite3 *pSource, const char *zSourceName);
extern int sqlite3_backup_step(sqlite3_backup *p, int nPage);
extern int sqlite3_backup_finish(sqlite3_backup *p);

#define BI_TRANSIENT ((void (*)(void *))-1)
#define BI_SQLITE_OK 0
#define BI_SQLITE_PERM 3
#define BI_SQLITE_BUSY 5
#define BI_SQLITE_LOCKED 6
#define BI_SQLITE_READONLY 8
#define BI_SQLITE_CANTOPEN 14
#define BI_SQLITE_ROW 100
#define BI_SQLITE_DONE 101
#define BI_SQLITE_OPEN_READONLY 0x00000001
#define BI_SQLITE_OPEN_READWRITE 0x00000002
#define BI_SQLITE_OPEN_CREATE 0x00000004
#define BI_SQLITE_OPEN_FULLMUTEX 0x00010000

#define BI_MAX_FILE_BYTES (64 * 1024 * 1024)
#define BI_MAX_ROWS 100000
#define BI_MAX_STREAM_BYTES (32 * 1024 * 1024)

static void bi_sleep_ms(int ms) {
#ifdef _WIN32
  Sleep((DWORD)ms);
#else
  struct timespec ts;
  ts.tv_sec = ms / 1000;
  ts.tv_nsec = (long)(ms % 1000) * 1000000L;
  nanosleep(&ts, NULL);
#endif
}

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

#ifdef _WIN32
static wchar_t *bi_wide(const char *s) {
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (n <= 0) return NULL;
  wchar_t *w = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
  if (w && MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n) != n) {
    free(w);
    return NULL;
  }
  return w;
}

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

/* Ensures a parent directory exists for test fixtures (`mkdir -p` single step). */
int32_t comma_browser_mkdir_private(const char *path) {
  if (!path || !*path) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  int has_sd = bi_win_owner_sd(&sd);
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  BOOL ok = CreateDirectoryW(wp, has_sd ? &sa : NULL);
  DWORD e = ok ? 0 : GetLastError();
  if (sd) LocalFree(sd);
  free(wp);
  return (ok || e == ERROR_ALREADY_EXISTS) ? 0 : -2;
#else
  if (mkdir(path, 0700) == 0) return 0;
  return errno == EEXIST ? 0 : -2;
#endif
}

/* Writes a file with owner-only permissions (used by test fixtures). */
int32_t comma_browser_write_private(const char *path, const uint8_t *data, int64_t len) {
  if (!path || !*path || len < 0 || len > BI_MAX_FILE_BYTES) return -1;
#ifdef _WIN32
  wchar_t *wp = bi_wide(path);
  if (!wp) return -1;
  PSECURITY_DESCRIPTOR sd = NULL;
  int has_sd = bi_win_owner_sd(&sd);
  SECURITY_ATTRIBUTES sa;
  sa.nLength = sizeof(sa);
  sa.lpSecurityDescriptor = sd;
  sa.bInheritHandle = FALSE;
  HANDLE h = CreateFileW(
      wp, GENERIC_WRITE, 0, has_sd ? &sa : NULL, CREATE_ALWAYS,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  if (sd) LocalFree(sd);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return -2;
  DWORD off = 0;
  DWORD total = (DWORD)len;
  int32_t rc = 0;
  while (off < total) {
    DWORD w = 0;
    if (!WriteFile(h, data + off, total - off, &w, NULL)) {
      rc = -3;
      break;
    }
    off += w;
  }
  CloseHandle(h);
  return rc;
#else
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
  if (fd < 0) return -2;
  size_t off = 0;
  size_t total = (size_t)len;
  int32_t rc = 0;
  while (off < total) {
    ssize_t w = write(fd, data + off, total - off);
    if (w < 0) {
      if (errno == EINTR) continue;
      rc = -3;
      break;
    }
    off += (size_t)w;
  }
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

/* Creates a transactionally consistent snapshot of `rel_path` under `root` into an exclusively-created
 * private `dst_db_path` using SQLite's Online Backup API (`sqlite3_backup_init`/`step`/`finish`).
 * Captures live uncheckpointed WAL frames atomically; never silently yields an empty DB on lock/read errors.
 * Returns: 0 = ok, 1 = not found, 2 = permission denied, 3 = locked/corrupt/other failure. */
int32_t comma_browser_snapshot_sqlite(const char *root, const char *rel_path, const char *dst_db_path) {
  if (!root || !*root || !rel_path || !*rel_path || !dst_db_path || !*dst_db_path) return 3;
  int32_t probe = comma_browser_probe_file_under(root, rel_path);
  if (probe != 0) return probe;
  if (comma_browser_create_exclusive_file(dst_db_path) != 0) return 3;

  size_t rlen = strlen(root);
  size_t llen = strlen(rel_path);
  char *src_path = (char *)malloc(rlen + 1 + llen + 1);
  if (!src_path) {
    (void)comma_browser_unlink(dst_db_path);
    return 3;
  }
  memcpy(src_path, root, rlen);
  size_t pos = rlen;
  if (pos > 0 && src_path[pos - 1] != '/' && src_path[pos - 1] != '\\') src_path[pos++] = '/';
  memcpy(src_path + pos, rel_path, llen);
  src_path[pos + llen] = '\0';

  sqlite3 *src = NULL;
  int open_rc = sqlite3_open_v2(src_path, &src, BI_SQLITE_OPEN_READONLY | BI_SQLITE_OPEN_FULLMUTEX, NULL);
  free(src_path);
  if (open_rc != BI_SQLITE_OK || !src) {
    if (src) sqlite3_close_v2(src);
    (void)comma_browser_unlink(dst_db_path);
    return (open_rc == BI_SQLITE_PERM) ? 2 : 3;
  }
  sqlite3_busy_timeout(src, 2000);

  sqlite3 *dst = NULL;
  if (sqlite3_open_v2(dst_db_path, &dst, BI_SQLITE_OPEN_READWRITE | BI_SQLITE_OPEN_FULLMUTEX, NULL) != BI_SQLITE_OK ||
      !dst) {
    if (dst) sqlite3_close_v2(dst);
    sqlite3_close_v2(src);
    (void)comma_browser_unlink(dst_db_path);
    return 3;
  }
  sqlite3_busy_timeout(dst, 2000);

  sqlite3_backup *bk = sqlite3_backup_init(dst, "main", src, "main");
  if (!bk) {
    int err = sqlite3_errcode(dst);
    sqlite3_close_v2(dst);
    sqlite3_close_v2(src);
    (void)comma_browser_unlink(dst_db_path);
    return (err == BI_SQLITE_PERM) ? 2 : 3;
  }

  int step_rc = BI_SQLITE_OK;
  for (int attempt = 0; attempt < 40; attempt++) {
    step_rc = sqlite3_backup_step(bk, -1);
    if (step_rc == BI_SQLITE_DONE) break;
    if (step_rc == BI_SQLITE_BUSY || step_rc == BI_SQLITE_LOCKED) {
      bi_sleep_ms(50);
      continue;
    }
    break;
  }
  int fin_rc = sqlite3_backup_finish(bk);
  sqlite3_close_v2(dst);
  sqlite3_close_v2(src);

  if (step_rc != BI_SQLITE_DONE || fin_rc != BI_SQLITE_OK) {
    (void)comma_browser_unlink(dst_db_path);
    return (fin_rc == BI_SQLITE_PERM || step_rc == BI_SQLITE_PERM) ? 2 : 3;
  }
  return 0;
}

typedef struct {
  unsigned char *data;
  size_t len;
  size_t cap;
  int failed;
} bi_buf;

static int bi_grow(bi_buf *b, size_t need) {
  if (b->failed) return 0;
  if (need > BI_MAX_STREAM_BYTES || b->len > BI_MAX_STREAM_BYTES - need) {
    b->failed = 1;
    return 0;
  }
  if (b->len + need <= b->cap) return 1;
  size_t ncap = b->cap ? b->cap : 4096;
  while (ncap < b->len + need) {
    if (ncap > BI_MAX_STREAM_BYTES / 2) {
      ncap = b->len + need;
      break;
    }
    ncap *= 2;
  }
  unsigned char *nd = (unsigned char *)realloc(b->data, ncap);
  if (!nd) {
    b->failed = 1;
    return 0;
  }
  b->data = nd;
  b->cap = ncap;
  return 1;
}

static void bi_put_u32(bi_buf *b, uint32_t v) {
  if (!bi_grow(b, 4)) return;
  b->data[b->len++] = (unsigned char)(v & 0xffu);
  b->data[b->len++] = (unsigned char)((v >> 8) & 0xffu);
  b->data[b->len++] = (unsigned char)((v >> 16) & 0xffu);
  b->data[b->len++] = (unsigned char)((v >> 24) & 0xffu);
}

static void bi_put_i64(bi_buf *b, int64_t v) {
  if (!bi_grow(b, 8)) return;
  uint64_t u = (uint64_t)v;
  for (int i = 0; i < 8; i++) {
    b->data[b->len++] = (unsigned char)((u >> (i * 8)) & 0xffu);
  }
}

static void bi_put_bytes(bi_buf *b, const void *p, int n) {
  if (n < 0) n = 0;
  bi_put_u32(b, (uint32_t)n);
  if (n > 0 && p && bi_grow(b, (size_t)n)) {
    memcpy(b->data + b->len, p, (size_t)n);
    b->len += (size_t)n;
  }
}

/* Reads Chromium `meta.version` and `cookies` rows from our private snapshot SQLite DB.
 * Caps rows at `max_rows` (defaulting to BI_MAX_ROWS) and bytes at BI_MAX_STREAM_BYTES; sets `*out_truncated = 1`
 * whenever additional rows remain beyond the cap instead of silently returning a prefix. */
void *comma_browser_read_sqlite(
    const char *db_path, int32_t max_rows, int32_t *out_version, int32_t *out_truncated, int64_t *out_len) {
  *out_version = 0;
  *out_truncated = 0;
  *out_len = -1;
  if (!db_path || !*db_path) return NULL;
  uint32_t limit = (max_rows > 0 && max_rows <= BI_MAX_ROWS) ? (uint32_t)max_rows : (uint32_t)BI_MAX_ROWS;

  sqlite3 *db = NULL;
  if (sqlite3_open_v2(db_path, &db, BI_SQLITE_OPEN_READONLY | BI_SQLITE_OPEN_FULLMUTEX, NULL) != BI_SQLITE_OK || !db) {
    if (db) sqlite3_close_v2(db);
    return NULL;
  }
  sqlite3_busy_timeout(db, 2000);

  sqlite3_stmt *meta_st = NULL;
  if (sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &meta_st, NULL) == BI_SQLITE_OK) {
    if (sqlite3_step(meta_st) == BI_SQLITE_ROW) {
      const unsigned char *txt = sqlite3_column_text(meta_st, 0);
      if (txt) *out_version = (int32_t)atoi((const char *)txt);
    }
    sqlite3_finalize(meta_st);
  }

  int has_top_frame = 0;
  sqlite3_stmt *info_st = NULL;
  if (sqlite3_prepare_v2(db, "PRAGMA table_info(cookies)", -1, &info_st, NULL) == BI_SQLITE_OK) {
    while (sqlite3_step(info_st) == BI_SQLITE_ROW) {
      const unsigned char *col = sqlite3_column_text(info_st, 1);
      if (col && strcmp((const char *)col, "top_frame_site_key") == 0) {
        has_top_frame = 1;
      }
    }
    sqlite3_finalize(info_st);
  }

  const char *sql = has_top_frame
      ? "SELECT host_key, top_frame_site_key, name, value, encrypted_value, path, "
        "expires_utc, last_access_utc, is_secure, is_httponly, has_expires, is_persistent, samesite "
        "FROM cookies"
      : "SELECT host_key, '', name, value, encrypted_value, path, "
        "expires_utc, last_access_utc, is_secure, is_httponly, has_expires, is_persistent, samesite "
        "FROM cookies";

  sqlite3_stmt *st = NULL;
  if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != BI_SQLITE_OK) {
    sqlite3_close_v2(db);
    return NULL;
  }

  bi_buf buf = {NULL, 0, 0, 0};
  bi_put_u32(&buf, 0); /* placeholder for row count */
  uint32_t count = 0;
  int step_rc = BI_SQLITE_DONE;
  while (!buf.failed && (step_rc = sqlite3_step(st)) == BI_SQLITE_ROW) {
    if (count >= limit) {
      *out_truncated = 1;
      step_rc = BI_SQLITE_DONE;
      break;
    }
    size_t row_bytes = 6 * 4 + 7 * 8;
    const void *ptrs[6];
    int lens[6];
    for (int col = 0; col < 6; col++) {
      ptrs[col] = (col == 4) ? sqlite3_column_blob(st, col) : (const void *)sqlite3_column_text(st, col);
      int n = sqlite3_column_bytes(st, col);
      if (n < 0) n = 0;
      lens[col] = n;
      row_bytes += (size_t)n;
    }
    if (row_bytes > BI_MAX_STREAM_BYTES || buf.len > BI_MAX_STREAM_BYTES - row_bytes) {
      *out_truncated = 1;
      step_rc = BI_SQLITE_DONE;
      break;
    }
    for (int col = 0; col < 6; col++) {
      bi_put_bytes(&buf, ptrs[col], lens[col]);
    }
    for (int col = 6; col < 13; col++) {
      bi_put_i64(&buf, sqlite3_column_int64(st, col));
    }
    count++;
  }
  sqlite3_finalize(st);
  sqlite3_close_v2(db);

  if (buf.failed || step_rc != BI_SQLITE_DONE) {
    free(buf.data);
    return NULL;
  }
  buf.data[0] = (unsigned char)(count & 0xffu);
  buf.data[1] = (unsigned char)((count >> 8) & 0xffu);
  buf.data[2] = (unsigned char)((count >> 16) & 0xffu);
  buf.data[3] = (unsigned char)((count >> 24) & 0xffu);
  *out_len = (int64_t)buf.len;
  return buf.data;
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

/* Test fixture helpers: build real Chromium Cookies SQLite DBs on Linux/macOS/Windows without sqlite3 CLI. */
static const char *BI_TEST_DDL =
    "CREATE TABLE IF NOT EXISTS meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);"
    "CREATE TABLE IF NOT EXISTS cookies("
    "host_key TEXT NOT NULL, top_frame_site_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL, "
    "encrypted_value BLOB NOT NULL, path TEXT NOT NULL, expires_utc INTEGER NOT NULL, "
    "last_access_utc INTEGER NOT NULL, is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL, "
    "has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL, samesite INTEGER NOT NULL);";

int32_t comma_browser_sqlite_init_test_db(const char *db_path, int32_t version, int32_t wal_mode) {
  if (!db_path || !*db_path) return -1;
  sqlite3 *db = NULL;
  if (sqlite3_open_v2(
          db_path, &db, BI_SQLITE_OPEN_READWRITE | BI_SQLITE_OPEN_CREATE | BI_SQLITE_OPEN_FULLMUTEX, NULL) != 0) {
    if (db) sqlite3_close_v2(db);
    return -1;
  }
  if (wal_mode) {
    (void)sqlite3_exec(db, "PRAGMA journal_mode=WAL;", NULL, NULL, NULL);
  }
  if (sqlite3_exec(db, BI_TEST_DDL, NULL, NULL, NULL) != 0) {
    sqlite3_close_v2(db);
    return -2;
  }
  char ver_sql[128];
  snprintf(ver_sql, sizeof(ver_sql), "INSERT OR REPLACE INTO meta VALUES ('version', '%d');", (int)version);
  int rc = sqlite3_exec(db, ver_sql, NULL, NULL, NULL);
  sqlite3_close_v2(db);
  return rc == 0 ? 0 : -3;
}

static int32_t bi_insert_row_db(
    sqlite3 *db,
    const char *host_key,
    const char *top_frame_site_key,
    const char *name,
    const char *value,
    const uint8_t *encrypted_value,
    int64_t encrypted_len,
    const char *path,
    int64_t expires_utc,
    int64_t last_access_utc,
    int64_t is_secure,
    int64_t is_httponly,
    int64_t has_expires,
    int64_t is_persistent,
    int64_t samesite) {
  sqlite3_stmt *st = NULL;
  const char *sql =
      "INSERT INTO cookies VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)";
  if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != 0) return -2;
  sqlite3_bind_text(st, 1, host_key ? host_key : "", -1, BI_TRANSIENT);
  sqlite3_bind_text(st, 2, top_frame_site_key ? top_frame_site_key : "", -1, BI_TRANSIENT);
  sqlite3_bind_text(st, 3, name ? name : "", -1, BI_TRANSIENT);
  sqlite3_bind_text(st, 4, value ? value : "", -1, BI_TRANSIENT);
  sqlite3_bind_blob(
      st, 5, encrypted_value ? (const void *)encrypted_value : (const void *)"", (int)encrypted_len, BI_TRANSIENT);
  sqlite3_bind_text(st, 6, path ? path : "/", -1, BI_TRANSIENT);
  sqlite3_bind_int64(st, 7, expires_utc);
  sqlite3_bind_int64(st, 8, last_access_utc);
  sqlite3_bind_int64(st, 9, is_secure);
  sqlite3_bind_int64(st, 10, is_httponly);
  sqlite3_bind_int64(st, 11, has_expires);
  sqlite3_bind_int64(st, 12, is_persistent);
  sqlite3_bind_int64(st, 13, samesite);
  int rc = sqlite3_step(st);
  sqlite3_finalize(st);
  return rc == BI_SQLITE_DONE ? 0 : -3;
}

int32_t comma_browser_sqlite_insert_test_cookie(
    const char *db_path,
    const char *host_key,
    const char *top_frame_site_key,
    const char *name,
    const char *value,
    const uint8_t *encrypted_value,
    int64_t encrypted_len,
    const char *path,
    int64_t expires_utc,
    int64_t last_access_utc,
    int64_t is_secure,
    int64_t is_httponly,
    int64_t has_expires,
    int64_t is_persistent,
    int64_t samesite) {
  if (!db_path || !*db_path) return -1;
  sqlite3 *db = NULL;
  if (sqlite3_open_v2(db_path, &db, BI_SQLITE_OPEN_READWRITE | BI_SQLITE_OPEN_FULLMUTEX, NULL) != 0) {
    if (db) sqlite3_close_v2(db);
    return -1;
  }
  int32_t rc = bi_insert_row_db(
      db, host_key, top_frame_site_key, name, value, encrypted_value, encrypted_len,
      path, expires_utc, last_access_utc, is_secure, is_httponly, has_expires, is_persistent, samesite);
  sqlite3_close_v2(db);
  return rc;
}

/* Opens a live WAL test DB with autocheckpoint disabled and keeps the writer handle open so subsequent inserts
 * remain strictly inside the uncheckpointed `-wal` file until closed (tests Online Backup WAL consistency). */
void *comma_browser_sqlite_open_live_wal(const char *db_path, int32_t version) {
  if (!db_path || !*db_path) return NULL;
  sqlite3 *db = NULL;
  if (sqlite3_open_v2(
          db_path, &db, BI_SQLITE_OPEN_READWRITE | BI_SQLITE_OPEN_CREATE | BI_SQLITE_OPEN_FULLMUTEX, NULL) != 0) {
    if (db) sqlite3_close_v2(db);
    return NULL;
  }
  if (sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", NULL, NULL, NULL) != 0 ||
      sqlite3_exec(db, BI_TEST_DDL, NULL, NULL, NULL) != 0) {
    sqlite3_close_v2(db);
    return NULL;
  }
  char ver_sql[128];
  snprintf(ver_sql, sizeof(ver_sql), "INSERT OR REPLACE INTO meta VALUES ('version', '%d');", (int)version);
  if (sqlite3_exec(db, ver_sql, NULL, NULL, NULL) != 0) {
    sqlite3_close_v2(db);
    return NULL;
  }
  return (void *)db;
}

int32_t comma_browser_sqlite_insert_live_cookie(
    void *handle,
    const char *host_key,
    const char *top_frame_site_key,
    const char *name,
    const char *value,
    const uint8_t *encrypted_value,
    int64_t encrypted_len,
    const char *path,
    int64_t expires_utc,
    int64_t last_access_utc,
    int64_t is_secure,
    int64_t is_httponly,
    int64_t has_expires,
    int64_t is_persistent,
    int64_t samesite) {
  if (!handle) return -1;
  return bi_insert_row_db(
      (sqlite3 *)handle, host_key, top_frame_site_key, name, value, encrypted_value, encrypted_len,
      path, expires_utc, last_access_utc, is_secure, is_httponly, has_expires, is_persistent, samesite);
}

void comma_browser_sqlite_close_live_wal(void *handle) {
  if (handle) sqlite3_close_v2((sqlite3 *)handle);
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
