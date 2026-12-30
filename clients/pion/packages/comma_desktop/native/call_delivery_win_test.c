/* Native regression test for Windows Call Delivery & Proactivity helpers in browser_import_native.c.
 *
 * Dual-mode test:
 * 1) On non-Windows hosts (Linux/macOS), compiles browser_import_native.c's Windows call-delivery &
 *    proactivity code paths (COMMA_CALL_DELIVERY_WIN_TEST) against real-filesystem-backed Win32
 *    shims, in-process ADS / CF_HDROP clipboard / COM+WIC stand-ins with strict handle, memory, and
 *    COM refcount/release-order leak checks:
 *      cc -std=gnu11 -Wall -Wextra -Werror -pthread call_delivery_win_test.c -o /tmp/cd_win_test && /tmp/cd_win_test
 *      clang -std=gnu11 -Wall -Wextra -Werror -fsanitize=address,undefined -pthread call_delivery_win_test.c -o /tmp/cd_win_asan && /tmp/cd_win_asan
 * 2) On Windows (MSVC clang x86_64-pc-windows-msvc + lld-link, or MinGW-w64 UCRT64), compiles
 *    separately and links against browser_import_native.obj + comma_desktop/pion.toml system libs. */

#if !defined(_WIN32)
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#if !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static int g_failed = 0;
static void check(int cond, const char *msg) {
  if (!cond) {
    fprintf(stderr, "FAIL: %s\n", msg);
    g_failed = 1;
  }
}

#if !defined(_WIN32)
/* =========================================================================
 * Host-portable Win32 + COM/WIC + ADS + CF_HDROP shims executing the exact
 * Windows implementations in browser_import_native.c on Linux/macOS.
 * ========================================================================= */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define COMMA_CALL_DELIVERY_WIN_TEST
#define COMMA_WIN_WIC_TEST

typedef int32_t HRESULT;
typedef uint8_t BYTE;
typedef uint16_t USHORT;
typedef uint32_t UINT;
typedef uint32_t ULONG;
typedef uint32_t DWORD;
typedef int32_t LONG;
typedef int64_t LONGLONG;
typedef uint64_t ULONGLONG;
typedef int BOOL;
typedef void *HANDLE;
typedef void *HGLOBAL;
typedef void *HWND;
typedef void *PVOID;
typedef void *PSECURITY_DESCRIPTOR;
typedef wchar_t WCHAR;
typedef wchar_t *LPWSTR;
typedef wchar_t *LPOLESTR;
typedef const wchar_t *LPCWSTR;
typedef uint32_t *LPDWORD;

#define TRUE 1
#define FALSE 0
#define CALLBACK
#define INVALID_HANDLE_VALUE ((HANDLE)(intptr_t)-1)
#define INVALID_FILE_ATTRIBUTES ((DWORD)0xFFFFFFFFU)

#define S_OK ((HRESULT)0L)
#define S_FALSE ((HRESULT)1L)
#define E_FAIL ((HRESULT)0x80004005L)
#define E_POINTER ((HRESULT)0x80004003L)
#define E_INVALIDARG ((HRESULT)0x80070057L)
#define E_OUTOFMEMORY ((HRESULT)0x8007000EL)
#define E_NOINTERFACE ((HRESULT)0x80004002L)
#define RPC_E_CHANGED_MODE ((HRESULT)0x80010106L)
#define WINCODEC_ERR_PROPERTYNOTFOUND ((HRESULT)0x88982F40L)
#define SUCCEEDED(hr) (((HRESULT)(hr)) >= 0)
#define FAILED(hr) (((HRESULT)(hr)) < 0)

#define CP_UTF8 65001U
#define MB_ERR_INVALID_CHARS 0x00000008U
#define WC_ERR_INVALID_CHARS 0x00000080U
#define SDDL_REVISION_1 1U
#define TOKEN_QUERY 0x0008U

#define GENERIC_READ 0x80000000U
#define GENERIC_WRITE 0x40000000U
#define FILE_READ_ATTRIBUTES 0x0080U
#define FILE_SHARE_READ 0x00000001U
#define FILE_SHARE_WRITE 0x00000002U
#define FILE_SHARE_DELETE 0x00000004U
#define CREATE_NEW 1U
#define CREATE_ALWAYS 2U
#define OPEN_EXISTING 3U

#define FILE_ATTRIBUTE_READONLY 0x00000001U
#define FILE_ATTRIBUTE_DIRECTORY 0x00000010U
#define FILE_ATTRIBUTE_DEVICE 0x00000040U
#define FILE_ATTRIBUTE_NORMAL 0x00000080U
#define FILE_ATTRIBUTE_REPARSE_POINT 0x00000400U
#define FILE_ATTRIBUTE_OFFLINE 0x00001000U
#define FILE_FLAG_OPEN_REPARSE_POINT 0x00200000U
#define FILE_FLAG_BACKUP_SEMANTICS 0x02000000U

#define FILE_TYPE_DISK 0x0001U
#define FILE_TYPE_CHAR 0x0002U

#define VOLUME_NAME_DOS 0x0U
#define FILE_NAME_NORMALIZED 0x0U
#define GetFileExInfoStandard 0

#define ERROR_SUCCESS 0U
#define ERROR_FILE_NOT_FOUND 2U
#define ERROR_PATH_NOT_FOUND 3U
#define ERROR_ACCESS_DENIED 5U
#define ERROR_NO_MORE_FILES 18U
#define ERROR_NOT_SUPPORTED 50U
#define ERROR_FILE_EXISTS 80U
#define ERROR_INVALID_NAME 123U
#define ERROR_ALREADY_EXISTS 183U

#define GMEM_MOVEABLE 0x0002U
#define GMEM_ZEROINIT 0x0040U
#define CF_HDROP 15U
#define HWND_MESSAGE ((HWND)(intptr_t)-3)
#define FileBasicInfo 0

typedef union {
  int64_t QuadPart;
} LARGE_INTEGER;

typedef struct {
  LARGE_INTEGER CreationTime;
  LARGE_INTEGER LastAccessTime;
  LARGE_INTEGER LastWriteTime;
  LARGE_INTEGER ChangeTime;
  DWORD FileAttributes;
} FILE_BASIC_INFO;

#define COINIT_MULTITHREADED 0x0U
#define COINIT_APARTMENTTHREADED 0x2U
#define CLSCTX_INPROC_SERVER 0x1U
#define STGM_READ 0x00000000L
#define STGM_SHARE_DENY_NONE 0x00000040L
#define STATFLAG_NONAME 1U
#define STREAM_SEEK_SET 0U

typedef struct { DWORD dwLowDateTime; DWORD dwHighDateTime; } FILETIME;
typedef struct {
  DWORD nLength;
  PSECURITY_DESCRIPTOR lpSecurityDescriptor;
  BOOL bInheritHandle;
} SECURITY_ATTRIBUTES;

typedef struct {
  DWORD dwFileAttributes;
  FILETIME ftCreationTime;
  FILETIME ftLastAccessTime;
  FILETIME ftLastWriteTime;
  DWORD nFileSizeHigh;
  DWORD nFileSizeLow;
} WIN32_FILE_ATTRIBUTE_DATA;

typedef struct {
  DWORD dwFileAttributes;
  FILETIME ftCreationTime;
  FILETIME ftLastAccessTime;
  FILETIME ftLastWriteTime;
  DWORD dwVolumeSerialNumber;
  DWORD nFileSizeHigh;
  DWORD nFileSizeLow;
  DWORD nNumberOfLinks;
  DWORD nFileIndexHigh;
  DWORD nFileIndexLow;
} BY_HANDLE_FILE_INFORMATION;

typedef struct {
  DWORD dwFileAttributes;
  FILETIME ftCreationTime;
  FILETIME ftLastAccessTime;
  FILETIME ftLastWriteTime;
  DWORD nFileSizeHigh;
  DWORD nFileSizeLow;
  DWORD dwReserved0;
  DWORD dwReserved1;
  WCHAR cFileName[260];
  WCHAR cAlternateFileName[14];
} WIN32_FIND_DATAW;

typedef struct { LONG x; LONG y; } POINT;
typedef struct {
  DWORD pFiles;
  POINT pt;
  BOOL fNC;
  BOOL fWide;
} DROPFILES;

typedef struct { void *Sid; DWORD Attributes; } SID_AND_ATTRIBUTES;
typedef struct { SID_AND_ATTRIBUTES User; } TOKEN_USER;
typedef enum { TokenUser = 1 } TOKEN_INFORMATION_CLASS;

typedef struct { pthread_once_t once; } INIT_ONCE;
typedef INIT_ONCE *PINIT_ONCE;
#define INIT_ONCE_STATIC_INIT { PTHREAD_ONCE_INIT }
typedef BOOL (*PINIT_ONCE_FN)(PINIT_ONCE, PVOID, PVOID *);

typedef struct { pthread_mutex_t mu; } CRITICAL_SECTION;
static inline void InitializeCriticalSection(CRITICAL_SECTION *cs) { pthread_mutex_init(&cs->mu, NULL); }
static inline void EnterCriticalSection(CRITICAL_SECTION *cs) { pthread_mutex_lock(&cs->mu); }
static inline void LeaveCriticalSection(CRITICAL_SECTION *cs) { pthread_mutex_unlock(&cs->mu); }

static pthread_mutex_t g_init_once_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_init_once_done_count = 0;
static PINIT_ONCE g_init_once_seen[16];
static BOOL InitOnceExecuteOnce(PINIT_ONCE once, PINIT_ONCE_FN fn, PVOID param, PVOID *ctx) {
  pthread_mutex_lock(&g_init_once_mu);
  for (int i = 0; i < g_init_once_done_count; i++) {
    if (g_init_once_seen[i] == once) {
      pthread_mutex_unlock(&g_init_once_mu);
      return TRUE;
    }
  }
  BOOL ok = fn(once, param, ctx);
  if (ok && g_init_once_done_count < 16) g_init_once_seen[g_init_once_done_count++] = once;
  pthread_mutex_unlock(&g_init_once_mu);
  return ok;
}

static _Thread_local DWORD g_last_err = 0;
static DWORD GetLastError(void) { return g_last_err; }
static void SetLastError(DWORD e) { g_last_err = e; }
static void Sleep(DWORD ms) { (void)ms; }

/* ---- UTF-8 <-> UTF-16LE (strict MB_ERR_INVALID_CHARS / WC_ERR_INVALID_CHARS) ---- */
static int MultiByteToWideChar(UINT cp, DWORD flags, const char *s, int slen, wchar_t *out, int cap) {
  (void)cp;
  if (!s) { SetLastError(ERROR_INVALID_NAME); return 0; }
  size_t n = (slen < 0) ? (strlen(s) + 1) : (size_t)slen;
  int strict = (flags & MB_ERR_INVALID_CHARS) != 0;
  size_t i = 0, wcount = 0;
  while (i < n) {
    uint8_t b0 = (uint8_t)s[i];
    uint32_t cpv = 0;
    size_t step = 0;
    if (b0 < 0x80) {
      cpv = b0; step = 1;
    } else if ((b0 & 0xE0) == 0xC0 && i + 1 < n && ((uint8_t)s[i + 1] & 0xC0) == 0x80) {
      cpv = ((uint32_t)(b0 & 0x1F) << 6) | ((uint32_t)s[i + 1] & 0x3F);
      if (cpv < 0x80) { if (strict) return 0; cpv = 0xFFFD; }
      step = 2;
    } else if ((b0 & 0xF0) == 0xE0 && i + 2 < n &&
               ((uint8_t)s[i + 1] & 0xC0) == 0x80 && ((uint8_t)s[i + 2] & 0xC0) == 0x80) {
      cpv = ((uint32_t)(b0 & 0x0F) << 12) | (((uint32_t)s[i + 1] & 0x3F) << 6) | ((uint32_t)s[i + 2] & 0x3F);
      if (cpv < 0x800 || (cpv >= 0xD800 && cpv <= 0xDFFF)) { if (strict) return 0; cpv = 0xFFFD; }
      step = 3;
    } else if ((b0 & 0xF8) == 0xF0 && i + 3 < n &&
               ((uint8_t)s[i + 1] & 0xC0) == 0x80 && ((uint8_t)s[i + 2] & 0xC0) == 0x80 &&
               ((uint8_t)s[i + 3] & 0xC0) == 0x80) {
      cpv = ((uint32_t)(b0 & 0x07) << 18) | (((uint32_t)s[i + 1] & 0x3F) << 12) |
            (((uint32_t)s[i + 2] & 0x3F) << 6) | ((uint32_t)s[i + 3] & 0x3F);
      if (cpv < 0x10000 || cpv > 0x10FFFF) { if (strict) return 0; cpv = 0xFFFD; }
      step = 4;
    } else {
      if (strict) return 0;
      cpv = 0xFFFD; step = 1;
    }
    if (out) {
      if ((int)wcount >= cap) return 0;
      out[wcount] = (wchar_t)cpv;
    }
    wcount++;
    i += step;
  }
  return (int)wcount;
}

static int WideCharToMultiByte(UINT cp, DWORD flags, const wchar_t *ws, int wlen, char *out, int cap,
                               const char *def, BOOL *used_def) {
  (void)cp; (void)def; (void)used_def;
  if (!ws) return 0;
  int strict = (flags & WC_ERR_INVALID_CHARS) != 0;
  size_t n = (wlen < 0) ? (wcslen(ws) + 1) : (size_t)wlen;
  size_t bcount = 0;
  for (size_t i = 0; i < n; i++) {
    uint32_t c = (uint32_t)ws[i];
    if (c >= 0xD800 && c <= 0xDFFF) { if (strict) return 0; c = 0xFFFD; }
    if (c > 0x10FFFF) { if (strict) return 0; c = 0xFFFD; }
    uint8_t tmp[4];
    size_t k = 0;
    if (c < 0x80) { tmp[0] = (uint8_t)c; k = 1; }
    else if (c < 0x800) { tmp[0] = (uint8_t)(0xC0 | (c >> 6)); tmp[1] = (uint8_t)(0x80 | (c & 0x3F)); k = 2; }
    else if (c < 0x10000) {
      tmp[0] = (uint8_t)(0xE0 | (c >> 12));
      tmp[1] = (uint8_t)(0x80 | ((c >> 6) & 0x3F));
      tmp[2] = (uint8_t)(0x80 | (c & 0x3F));
      k = 3;
    } else {
      tmp[0] = (uint8_t)(0xF0 | (c >> 18));
      tmp[1] = (uint8_t)(0x80 | ((c >> 12) & 0x3F));
      tmp[2] = (uint8_t)(0x80 | ((c >> 6) & 0x3F));
      tmp[3] = (uint8_t)(0x80 | (c & 0x3F));
      k = 4;
    }
    if (out) {
      if ((int)(bcount + k) > cap) return 0;
      memcpy(out + bcount, tmp, k);
    }
    bcount += k;
  }
  return (int)bcount;
}

/* ---- Security descriptor mock ---- */
static int g_fail_owner_sd = 0;
static _Atomic int g_sd_allocs = 0;
static HANDLE GetCurrentProcess(void) { return (HANDLE)(uintptr_t)0x1001; }
static BOOL OpenProcessToken(HANDLE p, DWORD acc, HANDLE *tok) {
  (void)p; (void)acc;
  if (g_fail_owner_sd) return FALSE;
  *tok = (HANDLE)(uintptr_t)0x2002;
  return TRUE;
}
static BOOL GetTokenInformation(HANDLE tok, TOKEN_INFORMATION_CLASS cls, void *buf, DWORD len, DWORD *need) {
  (void)tok; (void)cls;
  *need = (DWORD)sizeof(TOKEN_USER);
  if (!buf || len < sizeof(TOKEN_USER)) return FALSE;
  TOKEN_USER *tu = (TOKEN_USER *)buf;
  tu->User.Sid = (void *)(uintptr_t)0x3003;
  tu->User.Attributes = 0;
  return TRUE;
}
static BOOL ConvertSidToStringSidW(void *sid, LPWSTR *out) {
  (void)sid;
  const wchar_t *s = L"S-1-5-21-1000";
  size_t n = wcslen(s) + 1;
  *out = (LPWSTR)malloc(n * sizeof(wchar_t));
  memcpy(*out, s, n * sizeof(wchar_t));
  atomic_fetch_add(&g_sd_allocs, 1);
  return TRUE;
}
static BOOL ConvertStringSecurityDescriptorToSecurityDescriptorW(LPCWSTR sddl, DWORD rev, PSECURITY_DESCRIPTOR *out,
                                                                 LPDWORD sz) {
  (void)sddl; (void)rev; (void)sz;
  *out = malloc(16);
  if (*out) atomic_fetch_add(&g_sd_allocs, 1);
  return *out != NULL;
}
static void *LocalFree(void *p) {
  if (p) { free(p); atomic_fetch_sub(&g_sd_allocs, 1); }
  return NULL;
}

/* ---- Mock Win32 filesystem handle table (high-bit 64-bit HANDLE values!) ---- */
typedef enum {
  MH_FILE = 1,
  MH_ADS = 2,
  MH_FIND = 3
} MockHandleKind;

typedef struct {
  int used;
  MockHandleKind kind;
  int fd;
  char path[PATH_MAX];
  int is_dir;
  int is_reparse;
  int is_offline;
  int force_non_disk;
  int force_wrong_ino;
  /* ADS capture */
  char ads_buf[256];
  size_t ads_len;
  /* FindFirstFileW state */
  DIR *dirp;
  char dir_path[PATH_MAX];
} MockHandle;

#define MH_CAP 256
static pthread_mutex_t g_mh_mu = PTHREAD_MUTEX_INITIALIZER;
static MockHandle g_mh[MH_CAP];
static int g_live_win_handles = 0;
static int g_short_write_cap = 0; /* >0 caps each WriteFile to N bytes */
static int g_ads_unsupported_err = 0; /* >0 simulates FAT32/exFAT rejecting ADS */
static int g_ads_spoof_wrong_ino = 0;
static int g_force_non_disk_next = 0;
static int g_force_offline_stat = 0;
static int64_t g_mock_change_time_offset_sec = 0;
static char g_last_ads_path[PATH_MAX];
static char g_last_ads_data[256];
static size_t g_last_ads_len = 0;
static char g_final_path_override[PATH_MAX]; /* non-empty overrides GetFinalPathNameByHandleW */
static char g_mock_drive_x_root[PATH_MAX];   /* non-empty maps X:\... / \\?\X:\... into this host dir */
static DWORD g_mock_mkdir_fail_err = 0;
static int g_full_path_name_calls = 0;

/* High-bit 64-bit HANDLE tag to prove 64-bit HANDLE values are NEVER truncated to 32-bit! */
#define MH_TAG 0x00007FF800000000ULL
static HANDLE mh_encode(int idx) { return (HANDLE)(uintptr_t)(MH_TAG | (uint64_t)(idx + 1)); }
static int mh_decode(HANDLE h) {
  uint64_t v = (uint64_t)(uintptr_t)h;
  if ((v & ~0xFFFFULL) != MH_TAG) return -1;
  int idx = (int)(v & 0xFFFFULL) - 1;
  if (idx < 0 || idx >= MH_CAP) return -1;
  return idx;
}

/* Emulates Windows LongPathsEnabled=0: unprefixed drive/UNC paths >= limit fail with ERROR_PATH_NOT_FOUND. */
static int win_long_path_blocked(LPCWSTR wp, size_t limit) {
  if (!wp || !wp[0]) return 0;
  if (wcsncmp(wp, L"\\\\?\\", 4) == 0 || wcsncmp(wp, L"\\\\.\\", 4) == 0) return 0;
  int is_win_abs = (((wp[0] >= L'A' && wp[0] <= L'Z') || (wp[0] >= L'a' && wp[0] <= L'z')) && wp[1] == L':') ||
                   (wp[0] == L'\\' && wp[1] == L'\\');
  if (is_win_abs && wcslen(wp) >= limit) {
    SetLastError(ERROR_PATH_NOT_FOUND);
    return 1;
  }
  return 0;
}

static void w_to_posix_path(const wchar_t *wp, char *out, size_t cap) {
  if (wp && wcsncmp(wp, L"\\\\?\\", 4) == 0) wp += 4;
  char raw[PATH_MAX];
  int n = WideCharToMultiByte(CP_UTF8, 0, wp, -1, raw, (int)sizeof(raw), NULL, NULL);
  if (n <= 0) { out[0] = '\0'; return; }
  for (size_t i = 0; raw[i]; i++) {
    if (raw[i] == '\\') raw[i] = '/';
  }
  if (g_mock_drive_x_root[0] && (raw[0] == 'X' || raw[0] == 'x') && raw[1] == ':') {
    const char *tail = raw + 2;
    size_t rlen = strlen(g_mock_drive_x_root);
    size_t tlen = strlen(tail);
    if (rlen + tlen + 1 > cap) { out[0] = '\0'; return; }
    memcpy(out, g_mock_drive_x_root, rlen);
    memcpy(out + rlen, tail, tlen + 1);
    return;
  }
  size_t len = strlen(raw);
  if (len + 1 > cap) { out[0] = '\0'; return; }
  memcpy(out, raw, len + 1);
}

static FILETIME unix_sec_to_ft(time_t sec, long nsec) {
  uint64_t t = (uint64_t)sec * 10000000ULL + (uint64_t)(nsec / 100L) + 116444736000000000ULL;
  FILETIME ft;
  ft.dwLowDateTime = (DWORD)(t & 0xFFFFFFFFULL);
  ft.dwHighDateTime = (DWORD)(t >> 32);
  return ft;
}

static void GetSystemTimeAsFileTime(FILETIME *ft) {
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  *ft = unix_sec_to_ft(ts.tv_sec, ts.tv_nsec);
}

static DWORD stat_to_win_attrs(const struct stat *st) {
  DWORD a = 0;
  if (S_ISLNK(st->st_mode)) {
    a |= FILE_ATTRIBUTE_REPARSE_POINT;
    /* Check if symlink points to a directory (simulating Windows directory junction/symlink). */
    char target_check = 0;
    (void)target_check;
  } else if (S_ISDIR(st->st_mode)) {
    a |= FILE_ATTRIBUTE_DIRECTORY;
  } else {
    a |= FILE_ATTRIBUTE_NORMAL;
  }
  if ((st->st_mode & 0200) == 0 && !S_ISLNK(st->st_mode)) a |= FILE_ATTRIBUTE_READONLY;
  if (g_force_offline_stat && S_ISREG(st->st_mode)) a |= FILE_ATTRIBUTE_OFFLINE;
  return a;
}

static DWORD path_to_win_attrs(const char *p) {
  struct stat lst;
  if (lstat(p, &lst) != 0) {
    SetLastError(errno == ENOENT || errno == ENOTDIR ? ERROR_FILE_NOT_FOUND : ERROR_ACCESS_DENIED);
    return INVALID_FILE_ATTRIBUTES;
  }
  DWORD a = stat_to_win_attrs(&lst);
  if (S_ISLNK(lst.st_mode)) {
    struct stat tst;
    if (stat(p, &tst) == 0 && S_ISDIR(tst.st_mode)) a |= FILE_ATTRIBUTE_DIRECTORY;
  }
  return a;
}

static DWORD GetFileAttributesW(LPCWSTR wp) {
  if (win_long_path_blocked(wp, 260)) return INVALID_FILE_ATTRIBUTES;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  return path_to_win_attrs(p);
}

static BOOL SetFileAttributesW(LPCWSTR wp, DWORD attrs) {
  if (win_long_path_blocked(wp, 260)) return FALSE;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  struct stat st;
  if (lstat(p, &st) != 0) return FALSE;
  if (S_ISLNK(st.st_mode)) return TRUE;
  mode_t m = st.st_mode;
  if (attrs & FILE_ATTRIBUTE_READONLY) m &= ~(mode_t)0222;
  else m |= 0200;
  return chmod(p, m) == 0 ? TRUE : FALSE;
}

static BOOL GetFileAttributesExW(LPCWSTR wp, int lvl, void *out) {
  (void)lvl;
  if (win_long_path_blocked(wp, 260)) return FALSE;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  struct stat st;
  if (lstat(p, &st) != 0) {
    SetLastError(ERROR_FILE_NOT_FOUND);
    return FALSE;
  }
  WIN32_FILE_ATTRIBUTE_DATA *d = (WIN32_FILE_ATTRIBUTE_DATA *)out;
  memset(d, 0, sizeof(*d));
  d->dwFileAttributes = path_to_win_attrs(p);
  d->ftLastWriteTime = unix_sec_to_ft(st.st_mtime, 0);
  d->nFileSizeHigh = (DWORD)((uint64_t)st.st_size >> 32);
  d->nFileSizeLow = (DWORD)((uint64_t)st.st_size & 0xFFFFFFFFULL);
  return TRUE;
}

static BOOL CreateDirectoryW(LPCWSTR wp, SECURITY_ATTRIBUTES *sa) {
  (void)sa;
  if (win_long_path_blocked(wp, 248)) return FALSE;
  if (g_mock_mkdir_fail_err != 0) {
    SetLastError(g_mock_mkdir_fail_err);
    return FALSE;
  }
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  if (mkdir(p, 0700) == 0) return TRUE;
  if (errno == EEXIST) SetLastError(ERROR_ALREADY_EXISTS);
  else if (errno == ENOENT || errno == ENOTDIR) SetLastError(ERROR_PATH_NOT_FOUND);
  else SetLastError(ERROR_ACCESS_DENIED);
  return FALSE;
}

static HANDLE CreateFileW(LPCWSTR wp, DWORD access, DWORD share, SECURITY_ATTRIBUTES *sa,
                          DWORD disp, DWORD flags, HANDLE tmpl) {
  (void)share; (void)sa; (void)tmpl;
  if (win_long_path_blocked(wp, 260)) return INVALID_HANDLE_VALUE;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));

  /* Detect NTFS ADS suffix `:Zone.Identifier` */
  const char *colon = strstr(p, ":Zone.Identifier");
  if (colon && colon[strlen(":Zone.Identifier")] == '\0') {
    if (g_ads_unsupported_err) {
      SetLastError((DWORD)g_ads_unsupported_err);
      return INVALID_HANDLE_VALUE;
    }
    char base[PATH_MAX];
    size_t blen = (size_t)(colon - p);
    if (blen >= sizeof(base)) return INVALID_HANDLE_VALUE;
    memcpy(base, p, blen);
    base[blen] = '\0';
    struct stat st;
    if (lstat(base, &st) != 0 || S_ISLNK(st.st_mode) || S_ISDIR(st.st_mode)) {
      SetLastError(ERROR_FILE_NOT_FOUND);
      return INVALID_HANDLE_VALUE;
    }
    pthread_mutex_lock(&g_mh_mu);
    for (int i = 0; i < MH_CAP; i++) {
      if (!g_mh[i].used) {
        memset(&g_mh[i], 0, sizeof(g_mh[i]));
        g_mh[i].used = 1;
        g_mh[i].kind = MH_ADS;
        g_mh[i].fd = -1;
        strncpy(g_mh[i].path, base, sizeof(g_mh[i].path) - 1);
        g_mh[i].force_wrong_ino = g_ads_spoof_wrong_ino;
        g_live_win_handles++;
        pthread_mutex_unlock(&g_mh_mu);
        return mh_encode(i);
      }
    }
    pthread_mutex_unlock(&g_mh_mu);
    return INVALID_HANDLE_VALUE;
  }

  int nofollow = (flags & FILE_FLAG_OPEN_REPARSE_POINT) != 0;
  int fd = -1;
  struct stat lst;
  int exists = (lstat(p, &lst) == 0);
  if (disp == CREATE_NEW) {
    if (exists) { SetLastError(ERROR_FILE_EXISTS); return INVALID_HANDLE_VALUE; }
    fd = open(p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) { SetLastError(errno == EEXIST ? ERROR_FILE_EXISTS : ERROR_PATH_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    lstat(p, &lst);
  } else if (disp == OPEN_EXISTING) {
    if (!exists) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
    if (nofollow && S_ISLNK(lst.st_mode)) {
      /* Open handle to the reparse point itself (no real fd needed). */
      fd = -1;
    } else {
      struct stat tst;
      if (stat(p, &tst) != 0) { SetLastError(ERROR_FILE_NOT_FOUND); return INVALID_HANDLE_VALUE; }
      if (S_ISDIR(tst.st_mode)) {
        if ((flags & FILE_FLAG_BACKUP_SEMANTICS) == 0) {
          SetLastError(ERROR_ACCESS_DENIED);
          return INVALID_HANDLE_VALUE;
        }
        fd = open(p, O_RDONLY | O_DIRECTORY);
      } else if ((access & GENERIC_READ) != 0) {
        fd = open(p, O_RDONLY | (nofollow ? O_NOFOLLOW : 0));
      } else {
        fd = open(p, O_RDONLY | (nofollow ? O_NOFOLLOW : 0));
      }
      if (fd < 0) { SetLastError(ERROR_ACCESS_DENIED); return INVALID_HANDLE_VALUE; }
      lst = tst;
    }
  } else {
    SetLastError(ERROR_INVALID_NAME);
    return INVALID_HANDLE_VALUE;
  }

  pthread_mutex_lock(&g_mh_mu);
  for (int i = 0; i < MH_CAP; i++) {
    if (!g_mh[i].used) {
      memset(&g_mh[i], 0, sizeof(g_mh[i]));
      g_mh[i].used = 1;
      g_mh[i].kind = MH_FILE;
      g_mh[i].fd = fd;
      strncpy(g_mh[i].path, p, sizeof(g_mh[i].path) - 1);
      g_mh[i].is_reparse = nofollow && S_ISLNK(lst.st_mode);
      g_mh[i].is_dir = S_ISDIR(lst.st_mode);
      g_mh[i].is_offline = g_force_offline_stat && S_ISREG(lst.st_mode);
      g_mh[i].force_non_disk = g_force_non_disk_next;
      g_force_non_disk_next = 0;
      g_live_win_handles++;
      pthread_mutex_unlock(&g_mh_mu);
      return mh_encode(i);
    }
  }
  pthread_mutex_unlock(&g_mh_mu);
  if (fd >= 0) close(fd);
  return INVALID_HANDLE_VALUE;
}

static DWORD GetFileType(HANDLE h) {
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  DWORD t = (idx >= 0 && g_mh[idx].used && !g_mh[idx].force_non_disk) ? FILE_TYPE_DISK : FILE_TYPE_CHAR;
  pthread_mutex_unlock(&g_mh_mu);
  return t;
}

static BOOL GetFileInformationByHandle(HANDLE h, BY_HANDLE_FILE_INFORMATION *fi) {
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  MockHandle mh = g_mh[idx];
  pthread_mutex_unlock(&g_mh_mu);
  memset(fi, 0, sizeof(*fi));
  struct stat st;
  if (mh.is_reparse) {
    if (lstat(mh.path, &st) != 0) return FALSE;
    fi->dwFileAttributes = path_to_win_attrs(mh.path);
  } else {
    if (stat(mh.path, &st) != 0) return FALSE;
    fi->dwFileAttributes = stat_to_win_attrs(&st);
    if (mh.is_offline) fi->dwFileAttributes |= FILE_ATTRIBUTE_OFFLINE;
  }
  fi->dwVolumeSerialNumber = (DWORD)st.st_dev;
  uint64_t ino = (uint64_t)st.st_ino + (mh.force_wrong_ino ? 1ULL : 0ULL);
  fi->nFileIndexHigh = (DWORD)(ino >> 32);
  fi->nFileIndexLow = (DWORD)(ino & 0xFFFFFFFFULL);
  fi->nNumberOfLinks = (DWORD)st.st_nlink;
  fi->nFileSizeHigh = (DWORD)((uint64_t)st.st_size >> 32);
  fi->nFileSizeLow = (DWORD)((uint64_t)st.st_size & 0xFFFFFFFFULL);
  fi->ftLastWriteTime = unix_sec_to_ft(st.st_mtime, 0);
  fi->ftCreationTime = fi->ftLastWriteTime;
  return TRUE;
}

static BOOL GetFileInformationByHandleEx(HANDLE h, int cls, void *buf, DWORD len) {
  if (cls != FileBasicInfo || !buf || len < sizeof(FILE_BASIC_INFO)) return FALSE;
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  MockHandle mh = g_mh[idx];
  pthread_mutex_unlock(&g_mh_mu);
  struct stat st;
  if (mh.is_reparse) {
    if (lstat(mh.path, &st) != 0) return FALSE;
  } else {
    if (stat(mh.path, &st) != 0) return FALSE;
  }
  FILE_BASIC_INFO *bi = (FILE_BASIC_INFO *)buf;
  memset(bi, 0, sizeof(*bi));
  FILETIME mft = unix_sec_to_ft(st.st_mtime, 0);
  FILETIME cft = unix_sec_to_ft(st.st_ctime + (time_t)g_mock_change_time_offset_sec, 0);
  bi->LastWriteTime.QuadPart = (int64_t)((((uint64_t)mft.dwHighDateTime) << 32) | (uint64_t)mft.dwLowDateTime);
  bi->ChangeTime.QuadPart = (int64_t)((((uint64_t)cft.dwHighDateTime) << 32) | (uint64_t)cft.dwLowDateTime);
  bi->CreationTime = bi->LastWriteTime;
  bi->LastAccessTime = bi->LastWriteTime;
  bi->FileAttributes = stat_to_win_attrs(&st);
  return TRUE;
}

static BOOL WriteFile(HANDLE h, const void *buf, DWORD len, DWORD *wrote, void *ov) {
  (void)ov;
  if (wrote) *wrote = 0;
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  DWORD step = len;
  if (g_short_write_cap > 0 && step > (DWORD)g_short_write_cap) step = (DWORD)g_short_write_cap;
  if (g_mh[idx].kind == MH_ADS) {
    if (g_mh[idx].ads_len + step > sizeof(g_mh[idx].ads_buf)) {
      pthread_mutex_unlock(&g_mh_mu);
      return FALSE;
    }
    memcpy(g_mh[idx].ads_buf + g_mh[idx].ads_len, buf, step);
    g_mh[idx].ads_len += step;
    if (wrote) *wrote = step;
    pthread_mutex_unlock(&g_mh_mu);
    return TRUE;
  }
  int fd = g_mh[idx].fd;
  pthread_mutex_unlock(&g_mh_mu);
  if (fd < 0) return FALSE;
  ssize_t w = write(fd, buf, step);
  if (w < 0) return FALSE;
  if (wrote) *wrote = (DWORD)w;
  return TRUE;
}

static BOOL ReadFile(HANDLE h, void *buf, DWORD len, DWORD *got, void *ov) {
  (void)ov;
  if (got) *got = 0;
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used || g_mh[idx].fd < 0) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  int fd = g_mh[idx].fd;
  pthread_mutex_unlock(&g_mh_mu);
  ssize_t r = read(fd, buf, len);
  if (r < 0) return FALSE;
  if (got) *got = (DWORD)r;
  return TRUE;
}

static BOOL CloseHandle(HANDLE h) {
  if (h == (HANDLE)(uintptr_t)0x2002) return TRUE; /* mock token */
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  if (g_mh[idx].kind == MH_ADS) {
    strncpy(g_last_ads_path, g_mh[idx].path, sizeof(g_last_ads_path) - 1);
    g_last_ads_len = g_mh[idx].ads_len;
    memcpy(g_last_ads_data, g_mh[idx].ads_buf, g_last_ads_len);
    g_last_ads_data[g_last_ads_len] = '\0';
  }
  int fd = g_mh[idx].fd;
  g_mh[idx].used = 0;
  g_mh[idx].fd = -1;
  g_live_win_handles--;
  pthread_mutex_unlock(&g_mh_mu);
  if (fd >= 0) close(fd);
  return TRUE;
}

static BOOL DeleteFileW(LPCWSTR wp) {
  if (win_long_path_blocked(wp, 260)) return FALSE;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  if (unlink(p) == 0) return TRUE;
  SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND : ERROR_ACCESS_DENIED);
  return FALSE;
}

static BOOL RemoveDirectoryW(LPCWSTR wp) {
  if (win_long_path_blocked(wp, 260)) return FALSE;
  char p[PATH_MAX];
  w_to_posix_path(wp, p, sizeof(p));
  struct stat lst;
  if (lstat(p, &lst) == 0 && S_ISLNK(lst.st_mode)) {
    /* On Windows RemoveDirectoryW unlinks a directory junction/symlink itself. */
    if (unlink(p) == 0) return TRUE;
    SetLastError(ERROR_ACCESS_DENIED);
    return FALSE;
  }
  if (rmdir(p) == 0) return TRUE;
  SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND : ERROR_ACCESS_DENIED);
  return FALSE;
}

static DWORD GetFinalPathNameByHandleW(HANDLE h, LPWSTR out, DWORD cap, DWORD flags) {
  (void)flags;
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used) { pthread_mutex_unlock(&g_mh_mu); return 0; }
  char p[PATH_MAX];
  strncpy(p, g_mh[idx].path, sizeof(p) - 1);
  p[sizeof(p) - 1] = '\0';
  pthread_mutex_unlock(&g_mh_mu);

  char resolved[PATH_MAX];
  const char *src = NULL;
  if (g_final_path_override[0]) {
    src = g_final_path_override;
  } else {
    if (!realpath(p, resolved)) return 0;
    /* Wrap resolved path as \\?\C:\... to exercise real prefix stripping too if desired, or return resolved. */
    src = resolved;
  }
  int need = MultiByteToWideChar(CP_UTF8, 0, src, -1, NULL, 0);
  if (need <= 0) return 0;
  if (!out || cap == 0) return (DWORD)(need - 1);
  if ((DWORD)need > cap) return (DWORD)need;
  MultiByteToWideChar(CP_UTF8, 0, src, -1, out, (int)cap);
  return (DWORD)(need - 1);
}

static DWORD GetFullPathNameW(LPCWSTR wp, DWORD cap, LPWSTR out, LPWSTR *part) {
  (void)part;
  g_full_path_name_calls++;
  if (!wp || win_long_path_blocked(wp, 260)) return 0;
  size_t len = wcslen(wp);
  if (cap == 0 || !out) return (DWORD)(len + 1);
  if (len + 1 > (size_t)cap) return (DWORD)(len + 1);
  memcpy(out, wp, (len + 1) * sizeof(wchar_t));
  return (DWORD)len;
}

static void fill_find_data(const char *dir, const char *name, WIN32_FIND_DATAW *ffd) {
  memset(ffd, 0, sizeof(*ffd));
  MultiByteToWideChar(CP_UTF8, 0, name, -1, ffd->cFileName, 260);
  char full[PATH_MAX];
  snprintf(full, sizeof(full), "%s/%s", dir, name);
  struct stat lst;
  if (lstat(full, &lst) == 0) {
    ffd->dwFileAttributes = path_to_win_attrs(full);
    ffd->ftLastWriteTime = unix_sec_to_ft(lst.st_mtime, 0);
    ffd->nFileSizeHigh = (DWORD)((uint64_t)lst.st_size >> 32);
    ffd->nFileSizeLow = (DWORD)((uint64_t)lst.st_size & 0xFFFFFFFFULL);
  }
}

static HANDLE FindFirstFileW(LPCWSTR pat, WIN32_FIND_DATAW *ffd) {
  if (win_long_path_blocked(pat, 260)) return INVALID_HANDLE_VALUE;
  char p[PATH_MAX];
  w_to_posix_path(pat, p, sizeof(p));
  size_t len = strlen(p);
  if (len >= 2 && p[len - 2] == '/' && p[len - 1] == '*') p[len - 2] = '\0';
  DIR *d = opendir(p);
  if (!d) { SetLastError(ERROR_PATH_NOT_FOUND); return INVALID_HANDLE_VALUE; }
  struct dirent *de = readdir(d);
  if (!de) { closedir(d); SetLastError(ERROR_NO_MORE_FILES); return INVALID_HANDLE_VALUE; }
  fill_find_data(p, de->d_name, ffd);
  pthread_mutex_lock(&g_mh_mu);
  for (int i = 0; i < MH_CAP; i++) {
    if (!g_mh[i].used) {
      memset(&g_mh[i], 0, sizeof(g_mh[i]));
      g_mh[i].used = 1;
      g_mh[i].kind = MH_FIND;
      g_mh[i].fd = -1;
      g_mh[i].dirp = d;
      strncpy(g_mh[i].dir_path, p, sizeof(g_mh[i].dir_path) - 1);
      g_live_win_handles++;
      pthread_mutex_unlock(&g_mh_mu);
      return mh_encode(i);
    }
  }
  pthread_mutex_unlock(&g_mh_mu);
  closedir(d);
  return INVALID_HANDLE_VALUE;
}

static BOOL FindNextFileW(HANDLE h, WIN32_FIND_DATAW *ffd) {
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used || g_mh[idx].kind != MH_FIND) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  DIR *d = g_mh[idx].dirp;
  char dirp[PATH_MAX];
  strncpy(dirp, g_mh[idx].dir_path, sizeof(dirp) - 1);
  dirp[sizeof(dirp) - 1] = '\0';
  pthread_mutex_unlock(&g_mh_mu);
  struct dirent *de = readdir(d);
  if (!de) { SetLastError(ERROR_NO_MORE_FILES); return FALSE; }
  fill_find_data(dirp, de->d_name, ffd);
  return TRUE;
}

static BOOL FindClose(HANDLE h) {
  pthread_mutex_lock(&g_mh_mu);
  int idx = mh_decode(h);
  if (idx < 0 || !g_mh[idx].used || g_mh[idx].kind != MH_FIND) { pthread_mutex_unlock(&g_mh_mu); return FALSE; }
  DIR *d = g_mh[idx].dirp;
  g_mh[idx].used = 0;
  g_mh[idx].dirp = NULL;
  g_live_win_handles--;
  pthread_mutex_unlock(&g_mh_mu);
  if (d) closedir(d);
  return TRUE;
}

/* ---- GlobalAlloc / Clipboard CF_HDROP mock ---- */
typedef struct {
  size_t size;
  uint8_t *data;
  int owned_by_clipboard;
} MockGlobal;

static int g_live_globals = 0;
static int g_live_hwnds = 0;
static int g_clip_open_fail_count = 0;
static int g_clip_set_fail = 0;
static int g_clip_is_open = 0;
static HWND g_clip_owner_hwnd = NULL;
static int g_clip_empty_with_null_owner = 0;
static MockGlobal *g_clip_hdrop = NULL;

static HWND CreateWindowExW(DWORD ex, LPCWSTR cls, LPCWSTR name, DWORD style, int x, int y, int w, int h,
                            HWND parent, HANDLE menu, HANDLE inst, void *param) {
  (void)ex; (void)name; (void)style; (void)x; (void)y; (void)w; (void)h; (void)menu; (void)inst; (void)param;
  if (!cls || parent != HWND_MESSAGE) return NULL;
  void *hw = malloc(8);
  if (!hw) return NULL;
  g_live_hwnds++;
  return (HWND)hw;
}
static BOOL DestroyWindow(HWND w) {
  if (!w) return FALSE;
  free(w);
  g_live_hwnds--;
  return TRUE;
}

static HGLOBAL GlobalAlloc(UINT flags, size_t bytes) {
  MockGlobal *mg = (MockGlobal *)calloc(1, sizeof(MockGlobal));
  if (!mg) return NULL;
  mg->data = (flags & GMEM_ZEROINIT) ? (uint8_t *)calloc(1, bytes) : (uint8_t *)malloc(bytes);
  if (!mg->data) { free(mg); return NULL; }
  mg->size = bytes;
  g_live_globals++;
  return (HGLOBAL)mg;
}
static void *GlobalLock(HGLOBAL h) { return h ? ((MockGlobal *)h)->data : NULL; }
static BOOL GlobalUnlock(HGLOBAL h) { (void)h; return TRUE; }
static HGLOBAL GlobalFree(HGLOBAL h) {
  if (!h) return NULL;
  MockGlobal *mg = (MockGlobal *)h;
  free(mg->data);
  free(mg);
  g_live_globals--;
  return NULL;
}
static BOOL OpenClipboard(HWND w) {
  if (g_clip_open_fail_count > 0) { g_clip_open_fail_count--; return FALSE; }
  g_clip_is_open = 1;
  g_clip_owner_hwnd = w;
  g_clip_empty_with_null_owner = 0;
  return TRUE;
}
static BOOL EmptyClipboard(void) {
  if (!g_clip_is_open) return FALSE;
  if (g_clip_hdrop) { GlobalFree((HGLOBAL)g_clip_hdrop); g_clip_hdrop = NULL; }
  if (g_clip_owner_hwnd == NULL) g_clip_empty_with_null_owner = 1;
  return TRUE;
}
static HANDLE SetClipboardData(UINT fmt, HANDLE mem) {
  /* Per Win32 contract, OpenClipboard(NULL) + EmptyClipboard() sets owner=NULL and SetClipboardData fails. */
  if (!g_clip_is_open || g_clip_owner_hwnd == NULL || g_clip_empty_with_null_owner ||
      fmt != CF_HDROP || !mem || g_clip_set_fail) {
    return NULL;
  }
  g_clip_hdrop = (MockGlobal *)mem;
  g_clip_hdrop->owned_by_clipboard = 1;
  return mem;
}
static BOOL CloseClipboard(void) {
  g_clip_is_open = 0;
  g_clip_owner_hwnd = NULL;
  g_clip_empty_with_null_owner = 0;
  return TRUE;
}

/* ---- COM / WIC stand-in with strict release-order & leak verification ---- */
typedef struct { uint32_t Data1; uint16_t Data2; uint16_t Data3; uint8_t Data4[8]; } GUID;
typedef GUID CLSID;
typedef GUID IID;
typedef GUID WICPixelFormatGUID;
typedef const GUID *REFGUID;
typedef const IID *REFIID;
typedef const CLSID *REFCLSID;

static const CLSID CLSID_WICImagingFactory = {0xcacaf262, 0x9370, 0x4615, {0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}};
static const IID IID_IWICImagingFactory = {0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}};
static const IID IID_IWICBitmapSource = {0x00000120, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}};
static const GUID GUID_ContainerFormatPng = {0x1b7cfaf4, 0x713f, 0x473c, {0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf}};
static const GUID GUID_ContainerFormatJpeg = {0x19e4a5aa, 0x5662, 0x4fc5, {0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57}};
static const GUID GUID_ContainerFormatTiff = {0x163bcc30, 0xe2e9, 0x4f0b, {0x96, 0x1d, 0xa3, 0xe9, 0xfd, 0xb7, 0x88, 0xa3}};
static const GUID GUID_ContainerFormatHeif = {0xe1e62521, 0x6787, 0x405b, {0xa3, 0x39, 0x50, 0x07, 0x15, 0xb5, 0x76, 0x3f}};
static const WICPixelFormatGUID GUID_WICPixelFormat8bppGray = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x08}};
static const WICPixelFormatGUID GUID_WICPixelFormat24bppBGR = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c}};
static const WICPixelFormatGUID GUID_WICPixelFormat32bppBGRA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}};

typedef enum { WICDecodeMetadataCacheOnDemand = 0 } WICDecodeOptions;
typedef enum { WICBitmapCacheOnLoad = 2 } WICBitmapCreateCacheOption;
typedef enum { WICBitmapEncoderNoCache = 2 } WICBitmapEncoderCacheOption;
typedef enum { WICBitmapInterpolationModeFant = 3 } WICBitmapInterpolationMode;
typedef enum { WICBitmapDitherTypeNone = 0 } WICBitmapDitherType;
typedef enum { WICBitmapPaletteTypeMedianCut = 1 } WICBitmapPaletteType;
typedef enum {
  WICBitmapTransformRotate0 = 0x0,
  WICBitmapTransformRotate90 = 0x1,
  WICBitmapTransformRotate180 = 0x2,
  WICBitmapTransformRotate270 = 0x3,
  WICBitmapTransformFlipHorizontal = 0x8,
  WICBitmapTransformFlipVertical = 0x10
} WICBitmapTransformOptions;

typedef struct { ULONGLONG QuadPart; } ULARGE_INTEGER;
typedef struct { ULARGE_INTEGER cbSize; } STATSTG;
typedef struct { int x, y, w, h; } WICRect;

#define VT_EMPTY 0
#define VT_I2 2
#define VT_I4 3
#define VT_R4 4
#define VT_UI1 17
#define VT_UI2 18
#define VT_UI4 19

typedef struct {
  uint16_t vt;
  union { uint8_t bVal; int16_t iVal; int32_t lVal; uint16_t uiVal; uint32_t ulVal; float fltVal; };
} PROPVARIANT;
typedef PROPVARIANT VARIANT;
#define V_VT(v) ((v)->vt)
#define V_R4(v) ((v)->fltVal)
static inline void PropVariantInit(PROPVARIANT *p) { memset(p, 0, sizeof(*p)); }
static inline HRESULT PropVariantClear(PROPVARIANT *p) { memset(p, 0, sizeof(*p)); return S_OK; }
typedef struct { LPOLESTR pstrName; } PROPBAG2;

typedef struct IStream IStream;
typedef struct IPropertyBag2 IPropertyBag2;
typedef struct IWICPalette IWICPalette;
typedef struct IWICBitmapSource IWICBitmapSource;
typedef struct IWICBitmap IWICBitmap;
typedef struct IWICMetadataQueryReader IWICMetadataQueryReader;
typedef struct IWICBitmapFrameDecode IWICBitmapFrameDecode;
typedef struct IWICBitmapDecoder IWICBitmapDecoder;
typedef struct IWICBitmapFlipRotator IWICBitmapFlipRotator;
typedef struct IWICBitmapScaler IWICBitmapScaler;
typedef struct IWICFormatConverter IWICFormatConverter;
typedef struct IWICBitmapFrameEncode IWICBitmapFrameEncode;
typedef struct IWICBitmapEncoder IWICBitmapEncoder;
typedef struct IWICImagingFactory IWICImagingFactory;

static int g_com_mode = 0; /* 0=uninit, 1=MTA, 2=STA */
static int g_com_ref = 0;
static int g_com_fail_next = 0;
static int g_com_uninit_calls = 0;
static int g_live_com = 0;
static int g_com_uninit_with_live_objects = 0;
static int g_scaler_calls = 0;
static int g_fail_cache_from_source = 0;
static UINT g_last_png_w = 0, g_last_png_h = 0;

static HRESULT CoInitializeEx(void *reserved, DWORD flags) {
  (void)reserved;
  if (g_com_fail_next) { g_com_fail_next = 0; return E_FAIL; }
  int want = (flags & COINIT_APARTMENTTHREADED) ? 2 : 1;
  if (g_com_mode == 0) { g_com_mode = want; g_com_ref = 1; return S_OK; }
  if (g_com_mode == want) { g_com_ref++; return S_FALSE; }
  return RPC_E_CHANGED_MODE;
}
static void CoUninitialize(void) {
  if (g_live_com > 0) g_com_uninit_with_live_objects++;
  g_com_uninit_calls++;
  if (g_com_ref > 0) {
    g_com_ref--;
    if (g_com_ref == 0) g_com_mode = 0;
  }
}

/* Mock image header format stored in test files:
 * "MOCKIMG" (7B) + kind (1B: 'P'=PNG, 'J'=JPEG, 'H'=HEIF) + u32 w + u32 h + u16 props_orient + u16 sys_orient */
typedef struct {
  uint8_t kind;
  uint32_t w;
  uint32_t h;
  uint16_t props_orient;
  uint16_t sys_orient;
} MockImgHeader;

/* ---- Minimal COM vtables for win_wic.h + comma_proactivity_thumbnail_png ---- */
struct IStreamVtbl {
  HRESULT (*QueryInterface)(IStream *, REFIID, void **);
  ULONG (*AddRef)(IStream *);
  ULONG (*Release)(IStream *);
  HRESULT (*Read)(IStream *, void *, ULONG, ULONG *);
  HRESULT (*Write)(IStream *, const void *, ULONG, ULONG *);
  HRESULT (*Seek)(IStream *, LARGE_INTEGER, DWORD, ULARGE_INTEGER *);
  HRESULT (*Stat)(IStream *, STATSTG *, DWORD);
};
struct IStream {
  const struct IStreamVtbl *lpVtbl;
  ULONG refs;
  uint8_t *buf;
  size_t len, cap, pos;
};
#define IStream_Release(s) ((s)->lpVtbl->Release(s))

static HRESULT ms_qi(IStream *s, REFIID r, void **p) { (void)s; (void)r; *p = NULL; return E_NOINTERFACE; }
static ULONG ms_add(IStream *s) { return ++s->refs; }
static ULONG ms_rel(IStream *s) {
  if (--s->refs == 0) { free(s->buf); free(s); g_live_com--; return 0; }
  return s->refs;
}
static HRESULT ms_read(IStream *s, void *dst, ULONG cb, ULONG *got) {
  size_t rem = s->pos < s->len ? s->len - s->pos : 0;
  ULONG n = cb < rem ? cb : (ULONG)rem;
  if (n > 0) memcpy(dst, s->buf + s->pos, n);
  s->pos += n;
  if (got) *got = n;
  return S_OK;
}
static HRESULT ms_write(IStream *s, const void *src, ULONG cb, ULONG *put) {
  if (s->pos + cb > s->cap) {
    size_t nc = s->cap ? s->cap * 2 : 256;
    while (nc < s->pos + cb) nc *= 2;
    uint8_t *nb = (uint8_t *)realloc(s->buf, nc);
    if (!nb) return E_OUTOFMEMORY;
    s->buf = nb; s->cap = nc;
  }
  memcpy(s->buf + s->pos, src, cb);
  s->pos += cb;
  if (s->pos > s->len) s->len = s->pos;
  if (put) *put = cb;
  return S_OK;
}
static HRESULT ms_seek(IStream *s, LARGE_INTEGER mv, DWORD org, ULARGE_INTEGER *np) {
  (void)org;
  if (mv.QuadPart < 0) return E_INVALIDARG;
  s->pos = (size_t)mv.QuadPart;
  if (np) np->QuadPart = s->pos;
  return S_OK;
}
static HRESULT ms_stat(IStream *s, STATSTG *stg, DWORD fl) {
  (void)fl;
  memset(stg, 0, sizeof(*stg));
  stg->cbSize.QuadPart = (ULONGLONG)s->len;
  return S_OK;
}
static const struct IStreamVtbl g_ms_vtbl = { ms_qi, ms_add, ms_rel, ms_read, ms_write, ms_seek, ms_stat };

static IStream *SHCreateMemStream(const BYTE *init, UINT len) {
  IStream *s = (IStream *)calloc(1, sizeof(IStream));
  if (!s) return NULL;
  s->lpVtbl = &g_ms_vtbl; s->refs = 1;
  if (init && len > 0) {
    s->buf = (uint8_t *)malloc(len);
    if (!s->buf) { free(s); return NULL; }
    memcpy(s->buf, init, len);
    s->len = s->cap = len;
  }
  g_live_com++;
  return s;
}
static HRESULT CreateStreamOnHGlobal(void *hg, BOOL del, IStream **out) {
  (void)hg; (void)del;
  *out = SHCreateMemStream(NULL, 0);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static HRESULT SHCreateStreamOnFileEx(const wchar_t *p, DWORD m, DWORD a, BOOL c, IStream *t, IStream **out) {
  (void)p; (void)m; (void)a; (void)c; (void)t; *out = NULL; return E_FAIL;
}

/* PropertyBag2 (unused by PNG encoder, needed by win_wic.h) */
struct IPropertyBag2Vtbl {
  HRESULT (*QueryInterface)(IPropertyBag2 *, REFIID, void **);
  ULONG (*AddRef)(IPropertyBag2 *);
  ULONG (*Release)(IPropertyBag2 *);
  HRESULT (*Write)(IPropertyBag2 *, ULONG, PROPBAG2 *, VARIANT *);
};
struct IPropertyBag2 { const struct IPropertyBag2Vtbl *lpVtbl; ULONG refs; };
#define IPropertyBag2_Release(p) ((p)->lpVtbl->Release(p))
#define IPropertyBag2_Write(p, c, o, v) ((p)->lpVtbl->Write((p), (c), (o), (v)))

/* MetadataQueryReader */
struct IWICMetadataQueryReaderVtbl {
  ULONG (*Release)(IWICMetadataQueryReader *);
  HRESULT (*GetMetadataByName)(IWICMetadataQueryReader *, LPCWSTR, PROPVARIANT *);
};
struct IWICMetadataQueryReader {
  const struct IWICMetadataQueryReaderVtbl *lpVtbl;
  ULONG refs;
  MockImgHeader hdr;
};
#define IWICMetadataQueryReader_Release(m) ((m)->lpVtbl->Release(m))
#define IWICMetadataQueryReader_GetMetadataByName(m, q, pv) ((m)->lpVtbl->GetMetadataByName((m), (q), (pv)))

static ULONG mqr_rel(IWICMetadataQueryReader *m) {
  if (--m->refs == 0) { free(m); g_live_com--; return 0; }
  return m->refs;
}
static HRESULT mqr_get(IWICMetadataQueryReader *m, LPCWSTR q, PROPVARIANT *pv) {
  if (wcscmp(q, L"/heifProps/Orientation") == 0 && m->hdr.kind == 'H' && m->hdr.props_orient != 0) {
    pv->vt = VT_UI2; pv->uiVal = m->hdr.props_orient; return S_OK;
  }
  if (wcscmp(q, L"System.Photo.Orientation") == 0 && m->hdr.sys_orient != 0) {
    pv->vt = VT_UI2; pv->uiVal = m->hdr.sys_orient; return S_OK;
  }
  return WINCODEC_ERR_PROPERTYNOTFOUND;
}
static const struct IWICMetadataQueryReaderVtbl g_mqr_vtbl = { mqr_rel, mqr_get };

/* BitmapSource / Bitmap / FlipRotator / Scaler / FormatConverter / FrameDecode */
struct IWICBitmapSourceVtbl {
  HRESULT (*QueryInterface)(IWICBitmapSource *, REFIID, void **);
  ULONG (*AddRef)(IWICBitmapSource *);
  ULONG (*Release)(IWICBitmapSource *);
  HRESULT (*GetSize)(IWICBitmapSource *, UINT *, UINT *);
  HRESULT (*GetPixelFormat)(IWICBitmapSource *, WICPixelFormatGUID *);
  HRESULT (*GetMetadataQueryReader)(IWICBitmapSource *, IWICMetadataQueryReader **);
  HRESULT (*InitRot)(IWICBitmapSource *, IWICBitmapSource *, WICBitmapTransformOptions);
  HRESULT (*InitScale)(IWICBitmapSource *, IWICBitmapSource *, UINT, UINT, WICBitmapInterpolationMode);
  HRESULT (*InitConv)(IWICBitmapSource *, IWICBitmapSource *, const WICPixelFormatGUID *, WICBitmapDitherType,
                      IWICPalette *, double, WICBitmapPaletteType);
};
struct IWICBitmapSource {
  const struct IWICBitmapSourceVtbl *lpVtbl;
  ULONG refs;
  UINT w, h;
  WICPixelFormatGUID fmt;
  MockImgHeader hdr;
};
#define IWICBitmapSource_QueryInterface(s, r, p) ((s)->lpVtbl->QueryInterface((s), (r), (p)))
#define IWICBitmapSource_AddRef(s) ((s)->lpVtbl->AddRef(s))
#define IWICBitmapSource_Release(s) ((s)->lpVtbl->Release(s))
#define IWICBitmapSource_GetSize(s, w, h) ((s)->lpVtbl->GetSize((s), (w), (h)))
#define IWICBitmapSource_GetPixelFormat(s, f) ((s)->lpVtbl->GetPixelFormat((s), (f)))
#define IWICBitmapFrameDecode_GetSize(s, w, h) IWICBitmapSource_GetSize((IWICBitmapSource *)(s), (w), (h))
#define IWICBitmapFrameDecode_QueryInterface(s, r, p) IWICBitmapSource_QueryInterface((IWICBitmapSource *)(s), (r), (p))
#define IWICBitmapFrameDecode_GetMetadataQueryReader(s, m) (((IWICBitmapSource *)(s))->lpVtbl->GetMetadataQueryReader((IWICBitmapSource *)(s), (m)))
#define IWICBitmapFrameDecode_Release(s) IWICBitmapSource_Release((IWICBitmapSource *)(s))
#define IWICBitmap_QueryInterface(s, r, p) IWICBitmapSource_QueryInterface((IWICBitmapSource *)(s), (r), (p))
#define IWICBitmap_Release(s) IWICBitmapSource_Release((IWICBitmapSource *)(s))
#define IWICBitmapFlipRotator_Initialize(s, src, xf) (((IWICBitmapSource *)(s))->lpVtbl->InitRot((IWICBitmapSource *)(s), (src), (xf)))
#define IWICBitmapFlipRotator_QueryInterface(s, r, p) IWICBitmapSource_QueryInterface((IWICBitmapSource *)(s), (r), (p))
#define IWICBitmapFlipRotator_Release(s) IWICBitmapSource_Release((IWICBitmapSource *)(s))
#define IWICBitmapScaler_Initialize(s, src, w, h, m) (((IWICBitmapSource *)(s))->lpVtbl->InitScale((IWICBitmapSource *)(s), (src), (w), (h), (m)))
#define IWICBitmapScaler_QueryInterface(s, r, p) IWICBitmapSource_QueryInterface((IWICBitmapSource *)(s), (r), (p))
#define IWICBitmapScaler_Release(s) IWICBitmapSource_Release((IWICBitmapSource *)(s))
#define IWICFormatConverter_Initialize(s, src, f, d, p, a, pt) (((IWICBitmapSource *)(s))->lpVtbl->InitConv((IWICBitmapSource *)(s), (src), (f), (d), (p), (a), (pt)))
#define IWICFormatConverter_QueryInterface(s, r, p) IWICBitmapSource_QueryInterface((IWICBitmapSource *)(s), (r), (p))
#define IWICFormatConverter_Release(s) IWICBitmapSource_Release((IWICBitmapSource *)(s))

static HRESULT bs_qi(IWICBitmapSource *s, REFIID r, void **p) {
  if (memcmp(r, &IID_IWICBitmapSource, sizeof(GUID)) == 0) { s->refs++; *p = s; return S_OK; }
  *p = NULL; return E_NOINTERFACE;
}
static ULONG bs_add(IWICBitmapSource *s) { return ++s->refs; }
static ULONG bs_rel(IWICBitmapSource *s) {
  if (--s->refs == 0) { free(s); g_live_com--; return 0; }
  return s->refs;
}
static HRESULT bs_size(IWICBitmapSource *s, UINT *w, UINT *h) { *w = s->w; *h = s->h; return S_OK; }
static HRESULT bs_fmt(IWICBitmapSource *s, WICPixelFormatGUID *f) { *f = s->fmt; return S_OK; }
static HRESULT bs_meta(IWICBitmapSource *s, IWICMetadataQueryReader **out) {
  IWICMetadataQueryReader *m = (IWICMetadataQueryReader *)calloc(1, sizeof(*m));
  if (!m) return E_OUTOFMEMORY;
  m->lpVtbl = &g_mqr_vtbl; m->refs = 1; m->hdr = s->hdr;
  g_live_com++;
  *out = m;
  return S_OK;
}
static HRESULT bs_rot(IWICBitmapSource *s, IWICBitmapSource *src, WICBitmapTransformOptions xf) {
  int swap = (xf & 0x3) == WICBitmapTransformRotate90 || (xf & 0x3) == WICBitmapTransformRotate270;
  s->w = swap ? src->h : src->w;
  s->h = swap ? src->w : src->h;
  s->fmt = src->fmt;
  return S_OK;
}
static HRESULT bs_scale(IWICBitmapSource *s, IWICBitmapSource *src, UINT w, UINT h, WICBitmapInterpolationMode m) {
  (void)m;
  g_scaler_calls++;
  s->w = w; s->h = h; s->fmt = src->fmt;
  return S_OK;
}
static HRESULT bs_conv(IWICBitmapSource *s, IWICBitmapSource *src, const WICPixelFormatGUID *f,
                       WICBitmapDitherType d, IWICPalette *p, double a, WICBitmapPaletteType pt) {
  (void)d; (void)p; (void)a; (void)pt;
  s->w = src->w; s->h = src->h; s->fmt = *f;
  return S_OK;
}
static const struct IWICBitmapSourceVtbl g_bs_vtbl = {
  bs_qi, bs_add, bs_rel, bs_size, bs_fmt, bs_meta, bs_rot, bs_scale, bs_conv
};
static IWICBitmapSource *bs_new(UINT w, UINT h, WICPixelFormatGUID fmt, MockImgHeader hdr) {
  IWICBitmapSource *s = (IWICBitmapSource *)calloc(1, sizeof(*s));
  if (!s) return NULL;
  s->lpVtbl = &g_bs_vtbl; s->refs = 1; s->w = w; s->h = h; s->fmt = fmt; s->hdr = hdr;
  g_live_com++;
  return s;
}

/* Decoder */
struct IWICBitmapDecoderVtbl {
  ULONG (*Release)(IWICBitmapDecoder *);
  HRESULT (*GetContainerFormat)(IWICBitmapDecoder *, GUID *);
  HRESULT (*GetFrameCount)(IWICBitmapDecoder *, UINT *);
  HRESULT (*GetFrame)(IWICBitmapDecoder *, UINT, IWICBitmapFrameDecode **);
};
struct IWICBitmapDecoder { const struct IWICBitmapDecoderVtbl *lpVtbl; ULONG refs; MockImgHeader hdr; };
#define IWICBitmapDecoder_Release(d) ((d)->lpVtbl->Release(d))
#define IWICBitmapDecoder_GetContainerFormat(d, g) ((d)->lpVtbl->GetContainerFormat((d), (g)))
#define IWICBitmapDecoder_GetFrameCount(d, c) ((d)->lpVtbl->GetFrameCount((d), (c)))
#define IWICBitmapDecoder_GetFrame(d, i, f) ((d)->lpVtbl->GetFrame((d), (i), (f)))

static ULONG dec_rel(IWICBitmapDecoder *d) { if (--d->refs == 0) { free(d); g_live_com--; return 0; } return d->refs; }
static HRESULT dec_fmt(IWICBitmapDecoder *d, GUID *g) {
  *g = d->hdr.kind == 'H' ? GUID_ContainerFormatHeif
     : d->hdr.kind == 'J' ? GUID_ContainerFormatJpeg
     : GUID_ContainerFormatPng;
  return S_OK;
}
static HRESULT dec_cnt(IWICBitmapDecoder *d, UINT *c) { (void)d; *c = 1; return S_OK; }
static HRESULT dec_frame(IWICBitmapDecoder *d, UINT i, IWICBitmapFrameDecode **f) {
  (void)i;
  *f = (IWICBitmapFrameDecode *)bs_new(d->hdr.w, d->hdr.h, GUID_WICPixelFormat24bppBGR, d->hdr);
  return *f ? S_OK : E_OUTOFMEMORY;
}
static const struct IWICBitmapDecoderVtbl g_dec_vtbl = { dec_rel, dec_fmt, dec_cnt, dec_frame };

/* FrameEncode & Encoder */
struct IWICBitmapFrameEncodeVtbl {
  ULONG (*Release)(IWICBitmapFrameEncode *);
  HRESULT (*Initialize)(IWICBitmapFrameEncode *, IPropertyBag2 *);
  HRESULT (*SetSize)(IWICBitmapFrameEncode *, UINT, UINT);
  HRESULT (*SetPixelFormat)(IWICBitmapFrameEncode *, WICPixelFormatGUID *);
  HRESULT (*WriteSource)(IWICBitmapFrameEncode *, IWICBitmapSource *, WICRect *);
  HRESULT (*Commit)(IWICBitmapFrameEncode *);
};
struct IWICBitmapFrameEncode {
  const struct IWICBitmapFrameEncodeVtbl *lpVtbl;
  ULONG refs;
  IStream *out;
  UINT w, h;
};
#define IWICBitmapFrameEncode_Release(f) ((f)->lpVtbl->Release(f))
#define IWICBitmapFrameEncode_Initialize(f, p) ((f)->lpVtbl->Initialize((f), (p)))
#define IWICBitmapFrameEncode_SetSize(f, w, h) ((f)->lpVtbl->SetSize((f), (w), (h)))
#define IWICBitmapFrameEncode_SetPixelFormat(f, fmt) ((f)->lpVtbl->SetPixelFormat((f), (fmt)))
#define IWICBitmapFrameEncode_WriteSource(f, s, r) ((f)->lpVtbl->WriteSource((f), (s), (r)))
#define IWICBitmapFrameEncode_Commit(f) ((f)->lpVtbl->Commit(f))

static ULONG fe_rel(IWICBitmapFrameEncode *f) {
  if (--f->refs == 0) { if (f->out) IStream_Release(f->out); free(f); g_live_com--; return 0; }
  return f->refs;
}
static HRESULT fe_init(IWICBitmapFrameEncode *f, IPropertyBag2 *p) { (void)f; (void)p; return S_OK; }
static HRESULT fe_size(IWICBitmapFrameEncode *f, UINT w, UINT h) { f->w = w; f->h = h; return S_OK; }
static HRESULT fe_fmt(IWICBitmapFrameEncode *f, WICPixelFormatGUID *g) { (void)f; (void)g; return S_OK; }
static HRESULT fe_write(IWICBitmapFrameEncode *f, IWICBitmapSource *s, WICRect *r) {
  (void)r;
  UINT sw = 0, sh = 0;
  IWICBitmapSource_GetSize(s, &sw, &sh);
  f->w = sw; f->h = sh;
  g_last_png_w = sw; g_last_png_h = sh;
  /* Emit valid PNG signature + IHDR chunk carrying exact dimensions. */
  uint8_t png[33] = {
    0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a,
    0, 0, 0, 13, 'I', 'H', 'D', 'R',
    (uint8_t)(sw >> 24), (uint8_t)(sw >> 16), (uint8_t)(sw >> 8), (uint8_t)sw,
    (uint8_t)(sh >> 24), (uint8_t)(sh >> 16), (uint8_t)(sh >> 8), (uint8_t)sh,
    8, 6, 0, 0, 0, 0, 0, 0, 0
  };
  ULONG put = 0;
  return f->out->lpVtbl->Write(f->out, png, (ULONG)sizeof(png), &put);
}
static HRESULT fe_commit(IWICBitmapFrameEncode *f) { (void)f; return S_OK; }
static const struct IWICBitmapFrameEncodeVtbl g_fe_vtbl = { fe_rel, fe_init, fe_size, fe_fmt, fe_write, fe_commit };

struct IWICBitmapEncoderVtbl {
  ULONG (*Release)(IWICBitmapEncoder *);
  HRESULT (*Initialize)(IWICBitmapEncoder *, IStream *, WICBitmapEncoderCacheOption);
  HRESULT (*CreateNewFrame)(IWICBitmapEncoder *, IWICBitmapFrameEncode **, IPropertyBag2 **);
  HRESULT (*Commit)(IWICBitmapEncoder *);
};
struct IWICBitmapEncoder { const struct IWICBitmapEncoderVtbl *lpVtbl; ULONG refs; IStream *out; };
#define IWICBitmapEncoder_Release(e) ((e)->lpVtbl->Release(e))
#define IWICBitmapEncoder_Initialize(e, s, o) ((e)->lpVtbl->Initialize((e), (s), (o)))
#define IWICBitmapEncoder_CreateNewFrame(e, f, p) ((e)->lpVtbl->CreateNewFrame((e), (f), (p)))
#define IWICBitmapEncoder_Commit(e) ((e)->lpVtbl->Commit(e))

static ULONG enc_rel(IWICBitmapEncoder *e) {
  if (--e->refs == 0) { if (e->out) IStream_Release(e->out); free(e); g_live_com--; return 0; }
  return e->refs;
}
static HRESULT enc_init(IWICBitmapEncoder *e, IStream *s, WICBitmapEncoderCacheOption o) {
  (void)o; e->out = s; s->refs++; return S_OK;
}
static HRESULT enc_frame(IWICBitmapEncoder *e, IWICBitmapFrameEncode **f, IPropertyBag2 **p) {
  if (p) *p = NULL;
  IWICBitmapFrameEncode *fe = (IWICBitmapFrameEncode *)calloc(1, sizeof(*fe));
  if (!fe) return E_OUTOFMEMORY;
  fe->lpVtbl = &g_fe_vtbl; fe->refs = 1; fe->out = e->out; if (fe->out) fe->out->refs++;
  g_live_com++;
  *f = fe;
  return S_OK;
}
static HRESULT enc_commit(IWICBitmapEncoder *e) { (void)e; return S_OK; }
static const struct IWICBitmapEncoderVtbl g_enc_vtbl = { enc_rel, enc_init, enc_frame, enc_commit };

/* ImagingFactory */
struct IWICImagingFactoryVtbl {
  ULONG (*Release)(IWICImagingFactory *);
  HRESULT (*CreateDecoderFromStream)(IWICImagingFactory *, IStream *, const GUID *, WICDecodeOptions, IWICBitmapDecoder **);
  HRESULT (*CreateEncoder)(IWICImagingFactory *, REFGUID, const GUID *, IWICBitmapEncoder **);
  HRESULT (*CreateFormatConverter)(IWICImagingFactory *, IWICFormatConverter **);
  HRESULT (*CreateBitmapScaler)(IWICImagingFactory *, IWICBitmapScaler **);
  HRESULT (*CreateBitmapFlipRotator)(IWICImagingFactory *, IWICBitmapFlipRotator **);
  HRESULT (*CreateBitmapFromSource)(IWICImagingFactory *, IWICBitmapSource *, WICBitmapCreateCacheOption, IWICBitmap **);
};
struct IWICImagingFactory { const struct IWICImagingFactoryVtbl *lpVtbl; ULONG refs; };
#define IWICImagingFactory_Release(f) ((f)->lpVtbl->Release(f))
#define IWICImagingFactory_CreateDecoderFromStream(f, s, v, o, d) ((f)->lpVtbl->CreateDecoderFromStream((f), (s), (v), (o), (d)))
#define IWICImagingFactory_CreateEncoder(f, g, v, e) ((f)->lpVtbl->CreateEncoder((f), (g), (v), (e)))
#define IWICImagingFactory_CreateFormatConverter(f, c) ((f)->lpVtbl->CreateFormatConverter((f), (c)))
#define IWICImagingFactory_CreateBitmapScaler(f, s) ((f)->lpVtbl->CreateBitmapScaler((f), (s)))
#define IWICImagingFactory_CreateBitmapFlipRotator(f, r) ((f)->lpVtbl->CreateBitmapFlipRotator((f), (r)))
#define IWICImagingFactory_CreateBitmapFromSource(f, s, o, b) ((f)->lpVtbl->CreateBitmapFromSource((f), (s), (o), (b)))

static ULONG fac_rel(IWICImagingFactory *f) { if (--f->refs == 0) { free(f); g_live_com--; return 0; } return f->refs; }
static HRESULT fac_dec(IWICImagingFactory *f, IStream *s, const GUID *v, WICDecodeOptions o, IWICBitmapDecoder **out) {
  (void)f; (void)v; (void)o;
  if (!s || s->len < 7 + sizeof(MockImgHeader) || memcmp(s->buf, "MOCKIMG", 7) != 0) return E_FAIL;
  IWICBitmapDecoder *d = (IWICBitmapDecoder *)calloc(1, sizeof(*d));
  if (!d) return E_OUTOFMEMORY;
  d->lpVtbl = &g_dec_vtbl; d->refs = 1;
  memcpy(&d->hdr, s->buf + 7, sizeof(MockImgHeader));
  g_live_com++;
  *out = d;
  return S_OK;
}
static HRESULT fac_enc(IWICImagingFactory *f, REFGUID g, const GUID *v, IWICBitmapEncoder **out) {
  (void)f; (void)g; (void)v;
  IWICBitmapEncoder *e = (IWICBitmapEncoder *)calloc(1, sizeof(*e));
  if (!e) return E_OUTOFMEMORY;
  e->lpVtbl = &g_enc_vtbl; e->refs = 1; g_live_com++;
  *out = e;
  return S_OK;
}
static HRESULT fac_conv(IWICImagingFactory *f, IWICFormatConverter **out) {
  (void)f; MockImgHeader z = {0}; *out = (IWICFormatConverter *)bs_new(0, 0, GUID_WICPixelFormat32bppBGRA, z);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static HRESULT fac_scale(IWICImagingFactory *f, IWICBitmapScaler **out) {
  (void)f; MockImgHeader z = {0}; *out = (IWICBitmapScaler *)bs_new(0, 0, GUID_WICPixelFormat32bppBGRA, z);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static HRESULT fac_rot(IWICImagingFactory *f, IWICBitmapFlipRotator **out) {
  (void)f; MockImgHeader z = {0}; *out = (IWICBitmapFlipRotator *)bs_new(0, 0, GUID_WICPixelFormat32bppBGRA, z);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static HRESULT fac_cache(IWICImagingFactory *f, IWICBitmapSource *src, WICBitmapCreateCacheOption o, IWICBitmap **out) {
  (void)f; (void)o;
  if (g_fail_cache_from_source) { *out = NULL; return E_OUTOFMEMORY; }
  *out = (IWICBitmap *)bs_new(src->w, src->h, src->fmt, src->hdr);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static const struct IWICImagingFactoryVtbl g_fac_vtbl = { fac_rel, fac_dec, fac_enc, fac_conv, fac_scale, fac_rot, fac_cache };

static HRESULT CoCreateInstance(REFCLSID clsid, void *unk, DWORD ctx, REFIID iid, void **out) {
  (void)unk; (void)ctx;
  if (memcmp(clsid, &CLSID_WICImagingFactory, sizeof(GUID)) != 0 ||
      memcmp(iid, &IID_IWICImagingFactory, sizeof(GUID)) != 0) return E_NOINTERFACE;
  IWICImagingFactory *f = (IWICImagingFactory *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->lpVtbl = &g_fac_vtbl; f->refs = 1; g_live_com++;
  *out = f;
  return S_OK;
}

#include "win_wic.h"
#include "browser_import_native.c"

/* ---- Concurrency worker ---- */
typedef struct {
  const char *dir;
  int tid;
  int ok;
} ThreadArg;

static void *concurrent_fd_worker(void *arg) {
  ThreadArg *ta = (ThreadArg *)arg;
  ta->ok = 1;
  for (int iter = 0; iter < 16; iter++) {
    char p[PATH_MAX];
    snprintf(p, sizeof(p), "%s/t%d_%d.bin", ta->dir, ta->tid, iter);
    int32_t fd = comma_call_delivery_open_exclusive(p);
    if (fd < 1 || fd > CD_WIN_FD_MAX) { ta->ok = 0; break; }
    uint8_t payload[19];
    for (int k = 0; k < 19; k++) payload[k] = (uint8_t)((ta->tid * 31 + iter * 7 + k) & 0xFF);
    if (comma_call_delivery_write_all(fd, payload, (int64_t)sizeof(payload)) != 0) {
      comma_call_delivery_close(fd);
      ta->ok = 0;
      break;
    }
    comma_call_delivery_close(fd);
    /* Verify exact written bytes */
    FILE *fp = fopen(p, "rb");
    uint8_t got[19] = {0};
    if (!fp || fread(got, 1, sizeof(got), fp) != sizeof(got) || memcmp(got, payload, sizeof(got)) != 0) {
      ta->ok = 0;
    }
    if (fp) fclose(fp);
    unlink(p);
  }
  return NULL;
}

static void join_p(char *dst, size_t cap, const char *base, const char *suffix) {
  size_t bl = strlen(base), sl = strlen(suffix);
  if (bl + sl + 1 > cap) { dst[0] = '\0'; return; }
  memcpy(dst, base, bl);
  memcpy(dst + bl, suffix, sl + 1);
}

static void write_mock_img(const char *path, uint8_t kind, uint32_t w, uint32_t h,
                           uint16_t props_orient, uint16_t sys_orient) {
  FILE *fp = fopen(path, "wb");
  check(fp != NULL, "create mock image file");
  if (!fp) return;
  fwrite("MOCKIMG", 1, 7, fp);
  MockImgHeader hdr = { kind, w, h, props_orient, sys_orient };
  fwrite(&hdr, 1, sizeof(hdr), fp);
  fclose(fp);
}

int main(void) {
  char tmpl[] = "/tmp/comma-cd-win-test-XXXXXX";
  char *root = mkdtemp(tmpl);
  check(root != NULL, "mkdtemp root");
  if (!root) return 1;

  char p[PATH_MAX], p2[PATH_MAX], outside[PATH_MAX];

  /* 1. Exclusive open, 64-bit HANDLE table, short-write loop, invalid inputs, bounds, concurrency */
  snprintf(p, sizeof(p), "%s/binary.bin", root);
  check(comma_call_delivery_open_exclusive(NULL) == -1, "open rejects NULL");
  check(comma_call_delivery_open_exclusive("") == -1, "open rejects empty");
  check(comma_call_delivery_open_exclusive("\xff\xfe/bad.bin") == -1, "open rejects invalid UTF-8");
  snprintf(p2, sizeof(p2), "%s/ads.bin:evil", root);
  check(comma_call_delivery_open_exclusive(p2) == -1, "open rejects ADS colon suffix");

  g_fail_owner_sd = 1;
  check(comma_call_delivery_open_exclusive(p) == -1, "open fails closed when owner SD fails");
  g_fail_owner_sd = 0;

  g_force_non_disk_next = 1;
  check(comma_call_delivery_open_exclusive(p) == -1, "open rejects non-disk handle and cleans up");
  check(access(p, F_OK) != 0, "non-disk rejection unlinks file");

  g_short_write_cap = 5;
  int32_t fd = comma_call_delivery_open_exclusive(p);
  check(fd >= 1 && fd <= CD_WIN_FD_MAX, "open_exclusive returns positive bounded slot");
  check(comma_call_delivery_open_exclusive(p) == -1, "open_exclusive rejects existing file (CREATE_NEW)");
  const uint8_t bin[] = { 0x00, 0x89, 0x50, 0x4e, 0x47, 0xff, 0x00, 0x0d, 0x0a, 0xfe, 0xca, 0x01, 0x02 };
  check(comma_call_delivery_write_all(fd, bin, 0) == 0, "zero-length write ok");
  check(comma_call_delivery_write_all(fd, bin, (int64_t)sizeof(bin)) == 0, "short-write loop writes all binary bytes");
  check(comma_call_delivery_write_all(fd, NULL, 4) == -1, "write rejects NULL data with len>0");
  check(comma_call_delivery_write_all(fd, bin, -1) == -1, "write rejects negative len");
  check(comma_call_delivery_write_all(0, bin, 1) == -1, "write rejects fd=0");
  check(comma_call_delivery_write_all(CD_WIN_FD_MAX + 1, bin, 1) == -1, "write rejects out-of-range fd");
  comma_call_delivery_close(fd);
  comma_call_delivery_close(fd); /* double close safe */
  check(comma_call_delivery_write_all(fd, bin, 1) == -1, "write after close fails");
  g_short_write_cap = 0;

  FILE *fp = fopen(p, "rb");
  uint8_t readback[sizeof(bin)] = {0};
  check(fp != NULL && fread(readback, 1, sizeof(readback), fp) == sizeof(bin) &&
        memcmp(readback, bin, sizeof(bin)) == 0, "exact binary bytes preserved on disk");
  if (fp) fclose(fp);

  /* Reparse point / symlink rejected by open_exclusive */
  snprintf(p2, sizeof(p2), "%s/link.bin", root);
  check(symlink(p, p2) == 0, "create symlink for open_exclusive test");
  check(comma_call_delivery_open_exclusive(p2) == -1, "open_exclusive rejects existing symlink");

  /* Bounded handle table exhaustion (64 open -> 65th fails and removes orphan file) */
  int32_t fds[CD_WIN_FD_MAX];
  char slot_paths[CD_WIN_FD_MAX][PATH_MAX];
  for (int i = 0; i < CD_WIN_FD_MAX; i++) {
    snprintf(slot_paths[i], sizeof(slot_paths[i]), "%s/slot_%d.bin", root, i);
    fds[i] = comma_call_delivery_open_exclusive(slot_paths[i]);
    check(fds[i] >= 1 && fds[i] <= CD_WIN_FD_MAX, "fill handle table slot");
  }
  char overflow_p[PATH_MAX];
  snprintf(overflow_p, sizeof(overflow_p), "%s/overflow.bin", root);
  check(comma_call_delivery_open_exclusive(overflow_p) == -1, "65th open fails on full handle table");
  check(access(overflow_p, F_OK) != 0, "65th open cleans up orphan file");
  comma_call_delivery_close(fds[0]);
  int32_t reused = comma_call_delivery_open_exclusive(overflow_p);
  check(reused == fds[0], "freed handle table slot reused");
  comma_call_delivery_close(reused);
  unlink(overflow_p);
  for (int i = 1; i < CD_WIN_FD_MAX; i++) {
    comma_call_delivery_close(fds[i]);
  }
  for (int i = 0; i < CD_WIN_FD_MAX; i++) unlink(slot_paths[i]);

  /* Concurrent handle table stress (8 threads x 16 iterations) */
  pthread_t threads[8];
  ThreadArg targs[8];
  for (int i = 0; i < 8; i++) {
    targs[i].dir = root;
    targs[i].tid = i;
    targs[i].ok = 0;
    check(pthread_create(&threads[i], NULL, concurrent_fd_worker, &targs[i]) == 0, "spawn thread");
  }
  for (int i = 0; i < 8; i++) {
    pthread_join(threads[i], NULL);
    check(targs[i].ok == 1, "concurrent fd worker succeeded");
  }

  /* 2. Windows MOTW (NTFS Zone.Identifier ADS) */
  g_short_write_cap = 7;
  g_last_ads_len = 0;
  check(comma_call_delivery_mark_motw(p) == 1, "mark_motw writes Zone.Identifier on regular file");
  check(g_last_ads_len == 26 && memcmp(g_last_ads_data, "[ZoneTransfer]\r\nZoneId=3\r\n", 26) == 0,
        "mark_motw payload is exact ZoneId=3");
  g_short_write_cap = 0;

  check(comma_call_delivery_mark_motw(p2) == 0, "mark_motw rejects symlink/reparse point");
  check(comma_call_delivery_mark_motw(root) == 0, "mark_motw rejects directory");
  join_p(overflow_p, sizeof(overflow_p), p, ":Zone.Identifier");
  check(comma_call_delivery_mark_motw(overflow_p) == 0, "mark_motw rejects pre-existing ADS colon");
  g_ads_unsupported_err = ERROR_NOT_SUPPORTED;
  check(comma_call_delivery_mark_motw(p) == 0, "mark_motw fails closed on non-NTFS (ERROR_NOT_SUPPORTED)");
  g_ads_unsupported_err = ERROR_INVALID_NAME;
  check(comma_call_delivery_mark_motw(p) == 0, "mark_motw fails closed on non-NTFS (ERROR_INVALID_NAME)");
  g_ads_unsupported_err = 0;
  g_ads_spoof_wrong_ino = 1;
  check(comma_call_delivery_mark_motw(p) == 0, "mark_motw rejects mismatched file index TOCTOU");
  g_ads_spoof_wrong_ino = 0;

  /* 3. proactivity_stat, doc_lstat, realpath */
  int64_t dev = 0, ino = 0, mtime_ms = 0, sz = 0;
  check(comma_proactivity_stat(p, &dev, &ino, &mtime_ms, &sz) == 1 && sz == (int64_t)sizeof(bin) && mtime_ms > 0,
        "proactivity_stat succeeds for regular file");
  check(comma_proactivity_stat(p2, &dev, &ino, &mtime_ms, &sz) == 0, "proactivity_stat rejects symlink");
  check(comma_proactivity_stat(root, &dev, &ino, &mtime_ms, &sz) == 0, "proactivity_stat rejects directory");
  check(comma_proactivity_stat("\xff\xfe", &dev, &ino, &mtime_ms, &sz) == 0, "proactivity_stat rejects invalid UTF-8");

  int64_t ds[8] = {0};
  g_mock_change_time_offset_sec = 37;
  check(comma_proactivity_doc_lstat(p, ds) == 1 && ds[0] == 1 && ds[2] == 1 && ds[3] == (int64_t)sizeof(bin) &&
        ds[4] > 0 && ds[7] > 0 && ds[7] != ds[4] * 1000000LL,
        "doc_lstat fills pd_fill fields and uses FileBasicInfo.ChangeTime distinct from LastWriteTime");
  g_mock_change_time_offset_sec = 0;
  g_force_offline_stat = 1;
  check(comma_proactivity_doc_lstat(p, ds) == 1 && ds[0] == 1 && ds[2] == 0, "doc_lstat offline file reports 0 blocks");
  g_force_offline_stat = 0;
  check(comma_proactivity_doc_lstat(root, ds) == 1 && ds[0] == 2 && ds[2] == 0 && ds[3] == 0, "doc_lstat dir kind=2");
  check(comma_proactivity_doc_lstat(p2, ds) == 1 && ds[0] == 3, "doc_lstat symlink kind=3 without following");

  int64_t rlen = 0;
  strncpy(g_final_path_override, "\\\\?\\C:\\Users\\Lin\\Desktop\\报告.docx", sizeof(g_final_path_override) - 1);
  char *rp = comma_proactivity_realpath(p, &rlen);
  check(rp != NULL && strcmp(rp, "C:\\Users\\Lin\\Desktop\\报告.docx") == 0 && rlen == (int64_t)strlen(rp),
        "realpath strips \\\\?\\ drive prefix and preserves UTF-8");
  free(rp);

  strncpy(g_final_path_override, "\\\\?\\UNC\\filesrv\\share\\doc.pdf", sizeof(g_final_path_override) - 1);
  rp = comma_proactivity_realpath(p, &rlen);
  check(rp != NULL && strcmp(rp, "\\\\filesrv\\share\\doc.pdf") == 0 && rlen == (int64_t)strlen(rp),
        "realpath converts \\\\?\\UNC\\ to \\\\");
  free(rp);

  strncpy(g_final_path_override, "\\\\?\\unc\\filesrv\\share\\doc.pdf", sizeof(g_final_path_override) - 1);
  rp = comma_proactivity_realpath(p, &rlen);
  check(rp != NULL && strcmp(rp, "\\\\filesrv\\share\\doc.pdf") == 0, "realpath handles lowercase \\\\?\\unc\\");
  free(rp);

  strncpy(g_final_path_override, "\\\\?\\Volume{01234567}\\a.txt", sizeof(g_final_path_override) - 1);
  rp = comma_proactivity_realpath(p, &rlen);
  check(rp != NULL && strcmp(rp, "\\\\?\\Volume{01234567}\\a.txt") == 0, "realpath preserves Volume GUID path");
  free(rp);

  g_final_path_override[0] = '\0';
  rp = comma_proactivity_realpath(p2, &rlen);
  check(rp != NULL && strstr(rp, "binary.bin") != NULL, "realpath follows symlink to canonical target");
  free(rp);
  check(comma_proactivity_realpath("/nonexistent/comma/path", &rlen) == NULL && rlen == 0,
        "realpath returns NULL for missing file");

  /* 4. WIC Thumbnail: downscale, no-upscale, EXIF 6 rotation, HEIF upright no-double-rot, caps, STA RPC_E_CHANGED_MODE */
  char imgp[PATH_MAX];
  snprintf(imgp, sizeof(imgp), "%s/wide.jpg", root);
  write_mock_img(imgp, 'J', 400, 200, 0, 1);
  int64_t tlen = 0;
  g_scaler_calls = 0;
  uint8_t *png = comma_proactivity_thumbnail_png(imgp, 144, &tlen);
  check(png != NULL && tlen >= 24 && memcmp(png, "\x89PNG", 4) == 0 &&
        g_last_png_w == 144 && g_last_png_h == 72 && g_scaler_calls == 1,
        "thumbnail downscales 400x200 to 144x72 PNG");
  free(png);

  /* No upscaling for images <= max_px */
  write_mock_img(imgp, 'P', 80, 60, 0, 1);
  g_scaler_calls = 0;
  png = comma_proactivity_thumbnail_png(imgp, 144, &tlen);
  check(png != NULL && g_last_png_w == 80 && g_last_png_h == 60 && g_scaler_calls == 0,
        "thumbnail never upscales 80x60 image");
  free(png);

  /* EXIF orientation 6: 320x160 -> rotated to 160x320 -> scaled to 72x144 */
  write_mock_img(imgp, 'J', 320, 160, 0, 6);
  png = comma_proactivity_thumbnail_png(imgp, 144, &tlen);
  check(png != NULL && g_last_png_w == 72 && g_last_png_h == 144,
        "thumbnail rotates EXIF 6 (320x160 -> 160x320) before scaling to 72x144");
  free(png);

  /* HEIF /heifProps/Orientation=1 stops before conflicting System.Photo.Orientation=6 */
  write_mock_img(imgp, 'H', 320, 160, 1, 6);
  png = comma_proactivity_thumbnail_png(imgp, 144, &tlen);
  check(png != NULL && g_last_png_w == 144 && g_last_png_h == 72,
        "HEIF /heifProps/Orientation=1 avoids double rotation");
  free(png);

  /* Dimension cap OOM guard (>32768 or >100M pixels) */
  write_mock_img(imgp, 'P', 40000, 100, 0, 1);
  check(comma_proactivity_thumbnail_png(imgp, 144, &tlen) == NULL && tlen == 0, "thumbnail rejects >32768 edge");
  write_mock_img(imgp, 'P', 20000, 20000, 0, 1);
  check(comma_proactivity_thumbnail_png(imgp, 144, &tlen) == NULL && tlen == 0, "thumbnail rejects >100M pixels");

  /* Rotation cache failure fails closed with zero COM leaks */
  write_mock_img(imgp, 'J', 320, 160, 0, 6);
  g_fail_cache_from_source = 1;
  check(comma_proactivity_thumbnail_png(imgp, 144, &tlen) == NULL && tlen == 0 && g_live_com == 0,
        "thumbnail rotation cache failure fails closed with 0 COM leaks");
  g_fail_cache_from_source = 0;

  /* Symlink / offline rejected by thumbnail */
  char img_link[PATH_MAX];
  snprintf(img_link, sizeof(img_link), "%s/img.link", root);
  check(symlink(imgp, img_link) == 0, "create image symlink");
  check(comma_proactivity_thumbnail_png(img_link, 144, &tlen) == NULL, "thumbnail rejects symlink");
  g_force_offline_stat = 1;
  check(comma_proactivity_thumbnail_png(imgp, 144, &tlen) == NULL, "thumbnail rejects offline/dataless file");
  g_force_offline_stat = 0;

  /* Long-path extended prefix helper (MAX_PATH + :Zone.Identifier overflow protection) */
  {
    wchar_t *s_short = cd_win_io_path(L"C:\\tmp\\a.txt", 0);
    check(s_short != NULL && wcscmp(s_short, L"C:\\tmp\\a.txt") == 0, "short path left unprefixed");
    free(s_short);

    wchar_t long_drive[300];
    wcscpy(long_drive, L"C:/Users/Lin/");
    for (int i = 0; i < 235; i++) wcscat(long_drive, L"a");
    /* 13 + 235 = 248 chars: crosses MAX_PATH margin directly and also with :Zone.Identifier (+16). */
    wchar_t *lp = cd_win_io_path(long_drive, 16);
    check(lp != NULL && wcsncmp(lp, L"\\\\?\\C:\\Users\\Lin\\", 17) == 0 && wcschr(lp, L'/') == NULL,
          "long drive path gets \\\\?\\ prefix and normalizes slashes");
    free(lp);

    /* Borderline 240-char path: short on its own, but 240 + 16 (:Zone.Identifier) >= 248 -> gets \\\\?\\! */
    wchar_t border[260];
    wcscpy(border, L"C:\\d\\");
    for (int i = 0; i < 235; i++) wcscat(border, L"b");
    wchar_t *b_plain = cd_win_io_path(border, 0);
    wchar_t *b_motw = cd_win_io_path(border, 16);
    check(b_plain != NULL && wcsncmp(b_plain, L"\\\\?\\", 4) != 0, "240-char plain path unprefixed");
    check(b_motw != NULL && wcsncmp(b_motw, L"\\\\?\\C:\\d\\", 9) == 0,
          "240-char path + :Zone.Identifier gets \\\\?\\ extended prefix");
    free(b_plain);
    free(b_motw);

    wchar_t long_unc[300];
    wcscpy(long_unc, L"\\\\srv\\share\\");
    for (int i = 0; i < 240; i++) wcscat(long_unc, L"c");
    wchar_t *lu = cd_win_io_path(long_unc, 0);
    check(lu != NULL && wcsncmp(lu, L"\\\\?\\UNC\\srv\\share\\", 18) == 0,
          "long UNC path gets \\\\?\\UNC\\ prefix");
    free(lu);

    wchar_t *already = cd_win_io_path(L"\\\\?\\C:\\already\\prefixed.bin", 16);
    check(already != NULL && wcscmp(already, L"\\\\?\\C:\\already\\prefixed.bin") == 0,
          "existing \\\\?\\ prefix preserved verbatim");
    free(already);

    check(cd_win_is_dangerous_delete_target(L"\\\\?\\C:\\") == 1, "cleanup refuses \\\\?\\C:\\");
    check(cd_win_is_dangerous_delete_target(L"\\\\?\\UNC\\srv\\share") == 1, "cleanup refuses \\\\?\\UNC\\srv\\share");
    check(cd_win_is_dangerous_delete_target(L"\\\\?\\UNC\\srv\\share\\sub") == 0, "cleanup allows \\\\?\\UNC\\srv\\share\\sub");
  }

  /* COM MTA release-order verification before resetting counters for STA test */
  check(g_com_uninit_calls > 0 && g_com_uninit_with_live_objects == 0 && g_live_com == 0,
        "MTA thumbnails released IWICImagingFactory before CoUninitialize");

  /* COM STA + RPC_E_CHANGED_MODE guard + factory released BEFORE CoUninitialize */
  g_com_uninit_calls = 0;
  g_com_uninit_with_live_objects = 0;
  check(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED) == S_OK, "pre-init STA");
  write_mock_img(imgp, 'P', 64, 64, 0, 1);
  png = comma_proactivity_thumbnail_png(imgp, 144, &tlen);
  check(png != NULL && g_com_uninit_calls == 0 && g_com_mode == 2 && g_com_ref == 1,
        "thumbnail succeeds under STA RPC_E_CHANGED_MODE without uninitializing caller STA");
  free(png);
  CoUninitialize();
  check(g_com_mode == 0 && g_com_ref == 0 && g_live_com == 0 && g_com_uninit_with_live_objects == 0,
        "zero COM leaks and factory released before CoUninitialize");

  g_com_fail_next = 1;
  g_com_uninit_calls = 0;
  check(comma_proactivity_thumbnail_png(imgp, 144, &tlen) == NULL && g_com_uninit_calls == 0,
        "CoInitializeEx failure returns NULL without CoUninitialize");

  /* 5. CF_HDROP Clipboard Copy (enforces Win32 owner HWND contract!) */
  {
    HGLOBAL probe = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, 16);
    check(OpenClipboard(NULL) && EmptyClipboard() && SetClipboardData(CF_HDROP, probe) == NULL,
          "mock enforces Win32 contract: OpenClipboard(NULL) + EmptyClipboard rejects SetClipboardData");
    CloseClipboard();
    GlobalFree(probe);
  }
  g_clip_open_fail_count = 2; /* succeeds on 3rd attempt */
  check(comma_call_delivery_copy_file_to_clipboard(p) == 1 && g_clip_hdrop != NULL && g_live_hwnds == 0,
        "copy_file_to_clipboard retries transient OpenClipboard contention with HWND_MESSAGE and destroys hwnd");
  if (g_clip_hdrop) {
    const DROPFILES *df = (const DROPFILES *)g_clip_hdrop->data;
    check(df->pFiles == sizeof(DROPFILES) && df->fWide == TRUE, "DROPFILES header valid wide");
    const wchar_t *wpath = (const wchar_t *)(g_clip_hdrop->data + df->pFiles);
    size_t wlen = wcslen(wpath);
    check(wlen > 0 && wpath[wlen] == L'\0' && wpath[wlen + 1] == L'\0', "DROPFILES double-NUL terminated");
    GlobalFree((HGLOBAL)g_clip_hdrop);
    g_clip_hdrop = NULL;
  }
  g_clip_set_fail = 1;
  check(comma_call_delivery_copy_file_to_clipboard(p) == 0 && g_live_globals == 0,
        "SetClipboardData failure frees HGLOBAL with zero leak");
  g_clip_set_fail = 0;
  check(comma_call_delivery_copy_file_to_clipboard(root) == 0, "copy_file rejects directory");
  check(comma_call_delivery_copy_file_to_clipboard(p2) == 0, "copy_file rejects symlink");

  /* 6. Safe recursive cleanup & 24h expired cleanup (NEVER follows junctions/reparse points!) */
  check(comma_call_delivery_cleanup_path("") == 0, "cleanup refuses empty");
  check(comma_call_delivery_cleanup_path("/") == 0, "cleanup refuses /");
  check(comma_call_delivery_cleanup_path("C:\\") == 0, "cleanup refuses drive root");
  check(comma_call_delivery_cleanup_path("\\\\srv\\share") == 0, "cleanup refuses UNC share root");
  check(comma_call_delivery_cleanup_path("..") == 0, "cleanup refuses ..");

  join_p(outside, sizeof(outside), root, "/outside_secret");
  check(mkdir(outside, 0700) == 0, "mkdir outside_secret");
  char secret_file[PATH_MAX];
  join_p(secret_file, sizeof(secret_file), outside, "/keep.txt");
  fp = fopen(secret_file, "wb");
  if (fp) { fputs("precious", fp); fclose(fp); }

  char victim[PATH_MAX], victim_sub[PATH_MAX], victim_ro[PATH_MAX], victim_junc[PATH_MAX];
  join_p(victim, sizeof(victim), root, "/victim");
  join_p(victim_sub, sizeof(victim_sub), victim, "/sub");
  join_p(victim_ro, sizeof(victim_ro), victim_sub, "/readonly.txt");
  join_p(victim_junc, sizeof(victim_junc), victim, "/junc_to_outside");
  check(mkdir(victim, 0700) == 0 && mkdir(victim_sub, 0700) == 0, "mkdir victim tree");
  fp = fopen(victim_ro, "wb");
  if (fp) { fputs("ro", fp); fclose(fp); }
  chmod(victim_ro, 0400);
  check(symlink(outside, victim_junc) == 0, "create directory junction symlink inside victim");
  check(comma_call_delivery_cleanup_path(victim) == 1, "cleanup_path removes tree including readonly & junction link");
  check(access(victim, F_OK) != 0, "victim tree completely removed");
  check(access(secret_file, F_OK) == 0, "outside secret file untouched (junction NOT followed!)");
  check(comma_call_delivery_cleanup_path(victim) == 1, "cleanup_path on already-absent path returns 1");

  /* CleanupExpired: 24h mtime check on depth-2 entries (<root>/<acct>/<msg>) */
  char exp_root[PATH_MAX], acct1[PATH_MAX], acct_junc[PATH_MAX];
  char old_msg[PATH_MAX], old_file[PATH_MAX], fresh_msg[PATH_MAX], fresh_file[PATH_MAX], old_junc[PATH_MAX];
  join_p(exp_root, sizeof(exp_root), root, "/call-deliveries");
  join_p(acct1, sizeof(acct1), exp_root, "/acct1");
  join_p(acct_junc, sizeof(acct_junc), exp_root, "/acct_junc");
  join_p(old_msg, sizeof(old_msg), acct1, "/msg_old");
  join_p(old_file, sizeof(old_file), old_msg, "/doc.pdf");
  join_p(fresh_msg, sizeof(fresh_msg), acct1, "/msg_fresh");
  join_p(fresh_file, sizeof(fresh_file), fresh_msg, "/new.pdf");
  join_p(old_junc, sizeof(old_junc), acct1, "/msg_old_junc");

  check(mkdir(exp_root, 0700) == 0 && mkdir(acct1, 0700) == 0 &&
        mkdir(old_msg, 0700) == 0 && mkdir(fresh_msg, 0700) == 0, "create expired test tree");
  fp = fopen(old_file, "wb"); if (fp) { fputs("old", fp); fclose(fp); }
  fp = fopen(fresh_file, "wb"); if (fp) { fputs("fresh", fp); fclose(fp); }
  check(symlink(outside, acct_junc) == 0, "create depth-1 junction");
  check(symlink(outside, old_junc) == 0, "create depth-2 junction");

  /* Backdate old_msg and old_junc by 25 hours (> 24h = 86,400,000 ms) */
  struct timespec old_ts[2];
  clock_gettime(CLOCK_REALTIME, &old_ts[0]);
  old_ts[0].tv_sec -= 25 * 3600;
  old_ts[1] = old_ts[0];
  check(utimensat(AT_FDCWD, old_msg, old_ts, 0) == 0, "backdate old_msg");
  check(utimensat(AT_FDCWD, old_junc, old_ts, AT_SYMLINK_NOFOLLOW) == 0, "backdate old_junc symlink");

  int32_t removed = comma_call_delivery_cleanup_expired(exp_root, 86400000LL);
  check(removed == 2, "cleanup_expired removed exactly 2 expired depth-2 entries (old_msg + old_junc)");
  check(access(old_msg, F_OK) != 0, "expired msg_old deleted");
  check(access(old_junc, F_OK) != 0, "expired depth-2 junction link deleted");
  check(access(fresh_file, F_OK) == 0, "fresh msg_fresh preserved");
  check(access(acct1, F_OK) == 0, "depth-1 acct1 directory preserved");
  check(access(secret_file, F_OK) == 0, "outside secret untouched after depth-1 and depth-2 junction handling");

  /* Root itself is a junction -> rejected (-1) */
  check(comma_call_delivery_cleanup_expired(acct_junc, 86400000LL) == -1, "cleanup_expired rejects junction root");

  /* 7. End-to-end Windows Long Path (>260 UTF-16 units) under simulated LongPathsEnabled=0:
   * mkdir_private, open_exclusive, write_all, mark_motw (289 units), copy_file_to_clipboard
   * (without calling GetFullPathNameW on absolute path), delete_file (no residue after abort),
   * and recursive cleanup_path. */
  {
    join_p(g_mock_drive_x_root, sizeof(g_mock_drive_x_root), root, "/drive_x");
    check(mkdir(g_mock_drive_x_root, 0700) == 0, "mkdir virtual drive X root");

    /* Build a realistic 113-char nested cache dir + 160-char filename = 273+ UTF-16 units (> MAX_PATH). */
    char seg60[61];
    memset(seg60, 'd', 60);
    seg60[60] = '\0';
    char long_dir[512];
    snprintf(long_dir, sizeof(long_dir), "X:\\Users\\Lin\\AppData\\Local\\Comma\\call-deliveries\\%s\\%s\\msg_1", seg60, seg60);
    char fname[161];
    memset(fname, 'a', 156);
    memcpy(fname + 156, ".pdf", 5);
    char long_file[768];
    snprintf(long_file, sizeof(long_file), "%s\\%s", long_dir, fname);
    check(strlen(long_dir) > 160 && strlen(long_file) > 260, "test long path exceeds MAX_PATH (260)");

    /* Create nested long directory (plus idempotent re-create, error check, and blocking-file check). */
    check(cd_win_mkdir_private_impl(long_dir) == 0, "mkdir_private creates >260-adjacent nested long dir");
    check(cd_win_mkdir_private_impl(long_dir) == 0, "mkdir_private succeeds when dir already exists");
    char fail_sub[600];
    snprintf(fail_sub, sizeof(fail_sub), "%s\\denied", long_dir);
    g_mock_mkdir_fail_err = ERROR_ACCESS_DENIED;
    check(cd_win_mkdir_private_impl(fail_sub) == -1, "mkdir_private fails on non-EEXIST Win32 error");
    g_mock_mkdir_fail_err = 0;

    /* Exclusive create, stream write, and MOTW ADS (289+ units) on >260 path. */
    int32_t lfd = comma_call_delivery_open_exclusive(long_file);
    check(lfd >= 1 && lfd <= CD_WIN_FD_MAX, "open_exclusive succeeds on >260-unit path");
    check(comma_call_delivery_write_all(lfd, bin, (int64_t)sizeof(bin)) == 0, "write_all succeeds on >260-unit path");
    comma_call_delivery_close(lfd);
    check(cd_win_mkdir_private_impl(long_file) == -1, "mkdir_private fails when regular file blocks path");

    g_last_ads_len = 0;
    check(comma_call_delivery_mark_motw(long_file) == 1 && g_last_ads_len == 26,
          "mark_motw succeeds on >260-unit path (+ :Zone.Identifier)");

    /* Clipboard copy on >260-unit absolute path must NOT hit GetFullPathNameW first and must strip \\?\ in CF_HDROP. */
    g_full_path_name_calls = 0;
    check(comma_call_delivery_copy_file_to_clipboard(long_file) == 1 && g_clip_hdrop != NULL && g_live_hwnds == 0,
          "copy_file_to_clipboard succeeds on >260-unit absolute path under LongPathsEnabled=0");
    check(g_full_path_name_calls == 0, "copy_file_to_clipboard does not call GetFullPathNameW on absolute drive path");
    if (g_clip_hdrop) {
      const DROPFILES *df = (const DROPFILES *)g_clip_hdrop->data;
      const wchar_t *wdrop = (const wchar_t *)(g_clip_hdrop->data + df->pFiles);
      char drop_u8[768];
      int dn = WideCharToMultiByte(CP_UTF8, 0, wdrop, -1, drop_u8, (int)sizeof(drop_u8), NULL, NULL);
      check(dn > 0 && strcmp(drop_u8, long_file) == 0 && strncmp(drop_u8, "\\\\?\\", 4) != 0,
            "CF_HDROP contains unprefixed >260-unit path");
      GlobalFree((HGLOBAL)g_clip_hdrop);
      g_clip_hdrop = NULL;
    }

    /* Delete long file (simulating download abort / quarantine failure cleanup) -> file MUST NOT exist on disk! */
    char posix_long_file[PATH_MAX + 512];
    int pn = snprintf(posix_long_file, sizeof(posix_long_file), "%s/Users/Lin/AppData/Local/Comma/call-deliveries/%s/%s/msg_1/%s",
                      g_mock_drive_x_root, seg60, seg60, fname);
    check(pn > 0 && (size_t)pn < sizeof(posix_long_file), "format posix_long_file");
    check(access(posix_long_file, F_OK) == 0, "long file exists on disk before delete");
    check(chmod(posix_long_file, 0400) == 0, "mark long file readonly before delete");
    check(comma_call_delivery_delete_file(long_file) == 1, "delete_file deletes readonly >260-unit file");
    check(access(posix_long_file, F_OK) != 0, "long file absent on disk after delete_file (no residue)");
    check(comma_call_delivery_delete_file(long_file) == 1, "delete_file is idempotent on absent >260-unit path");
    check(comma_call_delivery_delete_file(long_dir) == 0, "delete_file refuses directory");
    char long_ads[800];
    snprintf(long_ads, sizeof(long_ads), "%s:Zone.Identifier", long_file);
    check(comma_call_delivery_delete_file(long_ads) == 0, "delete_file refuses ADS colon path");

    /* Re-create file and remove entire long nested tree with cleanup_path. */
    lfd = comma_call_delivery_open_exclusive(long_file);
    check(lfd >= 1, "re-create >260-unit file for cleanup_path");
    if (lfd >= 1) comma_call_delivery_close(lfd);
    check(comma_call_delivery_cleanup_path("X:\\Users") == 1, "cleanup_path removes >260-unit nested tree");
    check(access(posix_long_file, F_OK) != 0, "long file gone after cleanup_path");
    g_mock_drive_x_root[0] = '\0';
  }

  /* Final cleanup & leak checks */
  check(comma_call_delivery_cleanup_path(root) == 1, "final cleanup of test root");
  check(g_live_win_handles == 0, "zero leaked Win32 handles");
  check(g_live_globals == 0, "zero leaked HGLOBAL allocations");
  check(g_live_hwnds == 0, "zero leaked temporary message HWNDs");
  check(atomic_load(&g_sd_allocs) == 0, "zero leaked SDDL/LocalAlloc allocations");
  check(g_live_com == 0, "zero leaked COM objects");

  puts(g_failed ? "call_delivery_win_test: FAILED" : "call_delivery_win_test: ok");
  return g_failed;
}

#else
/* =========================================================================
 * Real Windows build & link verification (MSVC 14.44 + SDK 10.0.26100 or
 * MinGW-w64 UCRT64), linking directly against browser_import_native.obj.
 * ========================================================================= */
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <objbase.h>
#include <shellapi.h>

extern int32_t comma_fs_mkdir_private(const char *path);
extern int32_t comma_call_delivery_open_exclusive(const char *path);
extern int32_t comma_call_delivery_write_all(int32_t fd, const uint8_t *data, int64_t len);
extern void comma_call_delivery_close(int32_t fd);
extern int32_t comma_call_delivery_mark_motw(const char *path);
extern int32_t comma_call_delivery_copy_file_to_clipboard(const char *path);
extern int32_t comma_call_delivery_delete_file(const char *path);
extern int32_t comma_call_delivery_cleanup_path(const char *path);
extern int32_t comma_call_delivery_cleanup_expired(const char *root, int64_t max_age_ms);
extern int32_t comma_proactivity_stat(const char *path, int64_t *out_dev, int64_t *out_ino,
                                      int64_t *out_mtime_ms, int64_t *out_size);
extern int32_t comma_proactivity_doc_lstat(const char *path, int64_t *out);
extern char *comma_proactivity_realpath(const char *path, int64_t *out_len);
extern uint8_t *comma_proactivity_thumbnail_png(const char *path, int32_t max_px, int64_t *out_len);
extern void comma_browser_free(void *p);

static void write_bmp_4x4(const char *path) {
  uint8_t bmp[54 + 4 * 12];
  memset(bmp, 0, sizeof(bmp));
  bmp[0] = 'B'; bmp[1] = 'M';
  uint32_t fsz = (uint32_t)sizeof(bmp);
  memcpy(bmp + 2, &fsz, 4);
  uint32_t off = 54; memcpy(bmp + 10, &off, 4);
  uint32_t ihdr = 40; memcpy(bmp + 14, &ihdr, 4);
  int32_t w = 4, h = 4; memcpy(bmp + 18, &w, 4); memcpy(bmp + 22, &h, 4);
  uint16_t pl = 1, bpp = 24; memcpy(bmp + 26, &pl, 2); memcpy(bmp + 28, &bpp, 2);
  int32_t fd = comma_call_delivery_open_exclusive(path);
  check(fd >= 1, "win open_exclusive bmp");
  if (fd >= 1) {
    check(comma_call_delivery_write_all(fd, bmp, (int64_t)sizeof(bmp)) == 0, "win write_all bmp");
    comma_call_delivery_close(fd);
  }
}

int main(void) {
  char tmp[MAX_PATH];
  DWORD n = GetTempPathA(sizeof(tmp), tmp);
  check(n > 0 && n < sizeof(tmp), "GetTempPathA");
  char root[MAX_PATH];
  snprintf(root, sizeof(root), "%scomma-cd-win-%lu", tmp, (unsigned long)GetCurrentProcessId());
  (void)comma_call_delivery_cleanup_path(root);
  check(CreateDirectoryA(root, NULL) != 0, "CreateDirectoryA root");

  char fpath[MAX_PATH];
  snprintf(fpath, sizeof(fpath), "%s\\sample.bin", root);
  int32_t fd = comma_call_delivery_open_exclusive(fpath);
  check(fd >= 1, "open_exclusive returns positive handle");
  check(comma_call_delivery_open_exclusive(fpath) == -1, "second open_exclusive fails");
  const uint8_t payload[6] = { 0, 1, 2, 0xff, 0, 0x0a };
  check(comma_call_delivery_write_all(fd, payload, 6) == 0, "write_all succeeds");
  comma_call_delivery_close(fd);

  check(comma_call_delivery_mark_motw(fpath) == 1, "mark_motw succeeds on NTFS");

  int64_t dev = 0, ino = 0, mtime = 0, sz = 0;
  check(comma_proactivity_stat(fpath, &dev, &ino, &mtime, &sz) == 1 && sz == 6, "proactivity_stat ok");
  int64_t ds[8] = {0};
  check(comma_proactivity_doc_lstat(fpath, ds) == 1 && ds[0] == 1 && ds[3] == 6, "doc_lstat ok");
  int64_t rlen = 0;
  char *rp = comma_proactivity_realpath(fpath, &rlen);
  check(rp != NULL && rlen > 0 && strncmp(rp, "\\\\?\\", 4) != 0, "realpath strips \\\\?\\");
  comma_browser_free(rp);

  char bmp_path[MAX_PATH];
  snprintf(bmp_path, sizeof(bmp_path), "%s\\tiny.bmp", root);
  write_bmp_4x4(bmp_path);
  int64_t png_len = 0;
  uint8_t *png = comma_proactivity_thumbnail_png(bmp_path, 144, &png_len);
  check(png != NULL && png_len >= 8 && memcmp(png, "\x89PNG", 4) == 0, "WIC thumbnail encodes PNG");
  comma_browser_free(png);

  check(comma_call_delivery_copy_file_to_clipboard(fpath) == 1, "copy_file_to_clipboard succeeds");
  if (OpenClipboard(NULL)) {
    HANDLE hdrop = GetClipboardData(CF_HDROP);
    check(hdrop != NULL, "clipboard holds CF_HDROP");
    if (hdrop) {
      wchar_t got_w[MAX_PATH * 2];
      UINT cnt = DragQueryFileW((HDROP)hdrop, 0xFFFFFFFFU, NULL, 0);
      UINT len = DragQueryFileW((HDROP)hdrop, 0, got_w, (UINT)(sizeof(got_w) / sizeof(got_w[0])));
      char got_u8[MAX_PATH * 4];
      int n8 = WideCharToMultiByte(CP_UTF8, 0, got_w, -1, got_u8, (int)sizeof(got_u8), NULL, NULL);
      check(cnt == 1 && len > 0 && n8 > 0 && _stricmp(got_u8, fpath) == 0,
            "clipboard CF_HDROP path matches copied file");
    }
    CloseClipboard();
  } else {
    check(0, "OpenClipboard readback succeeded");
  }
  /* Real Windows >260-unit long path test: mkdir_private, open_exclusive, mark_motw, copy_file_to_clipboard, delete_file */
  {
    char seg60[61];
    memset(seg60, 'd', 60);
    seg60[60] = '\0';
    char ldir[600];
    snprintf(ldir, sizeof(ldir), "%s\\%s\\%s\\msg_long", root, seg60, seg60);
    char lname[161];
    memset(lname, 'a', 156);
    memcpy(lname + 156, ".pdf", 5);
    char lfile[800];
    snprintf(lfile, sizeof(lfile), "%s\\%s", ldir, lname);
    check(strlen(lfile) > 260, "real win long path > 260");
    check(comma_fs_mkdir_private(ldir) == 0, "real win mkdir_private long dir");
    int32_t lfd = comma_call_delivery_open_exclusive(lfile);
    check(lfd >= 1, "real win open_exclusive long file");
    if (lfd >= 1) {
      check(comma_call_delivery_write_all(lfd, payload, 6) == 0, "real win write_all long file");
      comma_call_delivery_close(lfd);
    }
    check(comma_call_delivery_mark_motw(lfile) == 1, "real win mark_motw long file");
    check(comma_call_delivery_copy_file_to_clipboard(lfile) == 1, "real win copy_file_to_clipboard long file");
    if (OpenClipboard(NULL)) {
      HANDLE hdrop = GetClipboardData(CF_HDROP);
      check(hdrop != NULL, "real win long path CF_HDROP present");
      if (hdrop) {
        wchar_t got_w[1024];
        UINT cnt = DragQueryFileW((HDROP)hdrop, 0xFFFFFFFFU, NULL, 0);
        UINT len = DragQueryFileW((HDROP)hdrop, 0, got_w, (UINT)(sizeof(got_w) / sizeof(got_w[0])));
        char got_u8[2048];
        int n8 = WideCharToMultiByte(CP_UTF8, 0, got_w, -1, got_u8, (int)sizeof(got_u8), NULL, NULL);
        check(cnt == 1 && len > 260 && n8 > 0 && _stricmp(got_u8, lfile) == 0, "real win long path CF_HDROP matches");
      }
      CloseClipboard();
    } else {
      check(0, "real win OpenClipboard long path readback");
    }
    check(comma_call_delivery_delete_file(lfile) == 1, "real win delete_file removes long file");
    wchar_t ext_w[1024];
    int wn = MultiByteToWideChar(CP_UTF8, 0, lfile, -1, ext_w + 4, (int)(sizeof(ext_w) / sizeof(ext_w[0]) - 4));
    if (wn > 0) {
      memcpy(ext_w, L"\\\\?\\", 4 * sizeof(wchar_t));
      check(GetFileAttributesW(ext_w) == INVALID_FILE_ATTRIBUTES, "real win long file absent after delete_file");
    }
  }
  check(comma_call_delivery_cleanup_expired(root, 86400000LL) == 0, "cleanup_expired ok");
  check(comma_call_delivery_cleanup_path(root) == 1, "cleanup_path removes root");

  puts(g_failed ? "call_delivery_win_test: FAILED" : "call_delivery_win_test: ok");
  return g_failed;
}
#endif
