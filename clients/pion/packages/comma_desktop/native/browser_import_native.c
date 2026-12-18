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
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wincrypt.h>
#include <sddl.h>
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
#define COMMA_MAX_SNAPSHOT_BYTES (512LL * 1024LL * 1024LL)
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

#ifdef _WIN32
int32_t comma_call_delivery_open_exclusive(const char *p) { (void)p; return -1; }
int32_t comma_call_delivery_write_all(int32_t fd, const uint8_t *d, int64_t n) { (void)fd; (void)d; (void)n; return -1; }
void comma_call_delivery_close(int32_t fd) { (void)fd; }
#else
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

/* Writes a file with owner-only permissions (supports up to 512 MiB for local-file snapshots). */
int32_t comma_browser_write_private(const char *path, const uint8_t *data, int64_t len) {
  if (!path || !*path || len < 0 || len > COMMA_MAX_SNAPSHOT_BYTES) return -1;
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
  int jm_rc = BI_SQLITE_OK;
  if (step_rc == BI_SQLITE_DONE && fin_rc == BI_SQLITE_OK) {
    /* Convert the private snapshot out of WAL header mode (bytes 18-19 = 2,2 copied from a live WAL source)
     * so opening it with SQLITE_OPEN_READONLY works on macOS libsqlite3 without needing a writable -shm sidecar. */
    jm_rc = sqlite3_exec(dst, "PRAGMA journal_mode=DELETE;", NULL, NULL, NULL);
  }
  sqlite3_close_v2(dst);
  sqlite3_close_v2(src);

  if (step_rc != BI_SQLITE_DONE || fin_rc != BI_SQLITE_OK || jm_rc != BI_SQLITE_OK) {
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

int32_t comma_proc_signal(int32_t h, int32_t force) {
  (void)force;
  if (h <= 0 || h > COMMA_PROC_MAX) return -1;
  comma_proc_lock();
  HANDLE hp = comma_proc_slots[h];
  comma_proc_unlock();
  if (!hp) return -1;
  return TerminateProcess(hp, 1) ? 0 : -1;
}

void comma_proc_close(int32_t h) {
  if (h <= 0 || h > COMMA_PROC_MAX) return;
  comma_proc_lock();
  HANDLE hp = comma_proc_slots[h];
  comma_proc_slots[h] = NULL;
  comma_proc_unlock();
  if (hp) CloseHandle(hp);
}

int32_t comma_fs_mkdir_private(const char *path) {
  if (!path || !*path) return -1;
  size_t n = strlen(path);
  char *buf = (char *)malloc(n + 1);
  if (!buf) return -1;
  memcpy(buf, path, n + 1);
  for (size_t i = 1; i <= n; i++) {
    if (buf[i] == '/' || buf[i] == '\\' || buf[i] == '\0') {
      char saved = buf[i];
      buf[i] = '\0';
      if (i > 0 && buf[i - 1] != ':') {
        wchar_t *w = bi_wide(buf);
        if (w) {
          CreateDirectoryW(w, NULL);
          free(w);
        }
      }
      buf[i] = saved;
    }
  }
  free(buf);
  return 0;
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
  if (mode_0600 && bi_win_owner_sd(&sd)) {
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

// A SQLite write lock on the database at `path` (opened or made: read-write, create), as Electron's Host maintenance
// takes it (`BEGIN IMMEDIATE` with no busy wait), so Comma's processes and Electron's exclude each other: the
// connection while held (a handle > 0), 0 while another connection holds it (SQLITE_BUSY or SQLITE_LOCKED), -1 when
// the database does not open or the transaction fails otherwise (not a database, no permission): never a wait.
int64_t comma_sqlite_try_lock(const char *path) {
  sqlite3 *db = NULL;
  if (!path || !*path) return -1;
  if (sqlite3_open_v2(path, &db, BI_SQLITE_OPEN_READWRITE | BI_SQLITE_OPEN_CREATE, NULL) != BI_SQLITE_OK) {
    if (db) sqlite3_close_v2(db);
    return -1;
  }
  sqlite3_busy_timeout(db, 0);
  int rc = sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL);
  if (rc != BI_SQLITE_OK) {
    sqlite3_close_v2(db);
    return (rc & 0xff) == BI_SQLITE_BUSY || (rc & 0xff) == BI_SQLITE_LOCKED ? 0 : -1;
  }
  return (int64_t)(intptr_t)db;
}

// Lets the lock go: the transaction rolled back (nothing was written) and the connection closed.
void comma_sqlite_unlock(int64_t h) {
  if (h <= 0) return;
  sqlite3 *db = (sqlite3 *)(intptr_t)h;
  sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
  sqlite3_close_v2(db);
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

int32_t comma_proactivity_stat(const char *path, int64_t *out_dev, int64_t *out_ino, int64_t *out_mtime_ms, int64_t *out_size) {
  if (!path || !path[0] || !out_dev || !out_ino || !out_mtime_ms || !out_size) return 0;
#ifdef _WIN32
  int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
  if (wlen <= 0 || wlen > 32768) return 0;
  WCHAR *wp = (WCHAR *)malloc((size_t)wlen * sizeof(WCHAR));
  if (!wp) return 0;
  if (MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen) <= 0) { free(wp); return 0; }
  WIN32_FILE_ATTRIBUTE_DATA fad;
  if (!GetFileAttributesExW(wp, GetFileExInfoStandard, &fad) || (fad.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) { free(wp); return 0; }
  HANDLE h = CreateFileW(wp, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
  free(wp);
  if (h == INVALID_HANDLE_VALUE) return 0;
  BY_HANDLE_FILE_INFORMATION fi;
  BOOL ok = GetFileInformationByHandle(h, &fi);
  CloseHandle(h);
  if (!ok || (fi.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) return 0;
  *out_dev = (int64_t)fi.dwVolumeSerialNumber;
  *out_ino = (((int64_t)fi.nFileIndexHigh) << 32) | (int64_t)fi.nFileIndexLow;
  uint64_t ft = (((uint64_t)fi.ftLastWriteTime.dwHighDateTime) << 32) | (uint64_t)fi.ftLastWriteTime.dwLowDateTime;
  *out_mtime_ms = ft >= 116444736000000000ULL ? (int64_t)((ft - 116444736000000000ULL) / 10000ULL) : 0;
  *out_size = (((int64_t)fi.nFileSizeHigh) << 32) | (int64_t)fi.nFileSizeLow;
  return 1;
#else
  struct stat st;
  if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) || access(path, R_OK) != 0) return 0;
  *out_dev = (int64_t)st.st_dev; *out_ino = (int64_t)st.st_ino; *out_size = (int64_t)st.st_size;
#ifdef __APPLE__
  *out_mtime_ms = (int64_t)st.st_mtimespec.tv_sec * 1000LL + (int64_t)(st.st_mtimespec.tv_nsec / 1000000L);
#else
  *out_mtime_ms = (int64_t)st.st_mtim.tv_sec * 1000LL + (int64_t)(st.st_mtim.tv_nsec / 1000000L);
#endif
  return 1;
#endif
}

/* Lane R's companion documents (companion-context.ts `collectAuthorizedLocalDocs`): a path's own lstat, its realpath,
 * and its bytes read through a descriptor that never follows a link. A stat is 8 int64s: kind (1 file, 2 folder,
 * 3 other), nlink, blocks, size, mtime ms, dev, ino, ctime ns. None of it on Windows (no folder is ever allowed there). */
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
#endif

int32_t comma_proactivity_doc_lstat(const char *path, int64_t *out) {
#ifdef _WIN32
  (void)path; (void)out; return 0;
#else
  struct stat st;
  if (!path || !path[0] || !out || lstat(path, &st) != 0) return 0;
  pd_fill(&st, out);
  return 1;
#endif
}

char *comma_proactivity_realpath(const char *path, int64_t *out_len) {
  if (out_len) *out_len = 0;
#ifdef _WIN32
  (void)path; return NULL;
#else
  if (!path || !path[0]) return NULL;
  char *r = realpath(path, NULL);
  if (r && out_len) *out_len = (int64_t)strlen(r);
  return r;
#endif
}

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
  pthread_mutex_lock(&g_pw_ctrl_mu);
  pw_stop_ctrl_locked();
  char dl[PATH_MAX], ss[PATH_MAX]; pw_norm_dir(dl_dir, dl); pw_norm_dir(ss_dir, ss);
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
uint8_t *comma_proactivity_thumbnail_png(const char *p, int32_t m, int64_t *l) { (void)p; (void)m; if (l) *l = 0; return NULL; }
#endif
