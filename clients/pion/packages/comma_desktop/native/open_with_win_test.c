/* Native regression test for Windows Open With application icons (open_with.c + win_shell_image.h).
 *
 * Dual-mode test:
 * 1) On non-Windows hosts (Linux/macOS), compiles open_with.c + win_shell_image.h + win_wic.h against
 *    a pthread-backed, pixel-accurate Windows Shell/GDI/COM/WIC stand-in with strict leak tracking
 *    (COM Release, DeleteObject, DestroyIcon, ReleaseDC, CoTaskMemFree, CoUninitialize pairing) and
 *    UI-thread non-blocking enforcement:
 *      cc -std=gnu11 -Wall -Wextra -Werror -pthread open_with_win_test.c -o <tmp>/open_with_win_test
 *      <tmp>/open_with_win_test
 * 2) On Windows (clang --target=x86_64-pc-windows-msvc + lld-link against comma_desktop/pion.toml's
 *    existing system libraries, or MinGW-w64), compiles and links against real Windows SDK Shell,
 *    GDI, and WIC APIs and runs live GDI/WIC/API smoke assertions:
 *      clang --target=x86_64-pc-windows-msvc -std=c11 -Wall -Wextra -Werror -c open_with.c
 *      clang --target=x86_64-pc-windows-msvc -std=c11 -Wall -Wextra -Werror -c open_with_win_test.c
 *      lld-link open_with.obj open_with_win_test.obj ole32.lib shell32.lib shlwapi.lib gdi32.lib \
 *               user32.lib windowscodecs.lib uuid.lib ...
 */

#include <assert.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#if !defined(_WIN32)
/* =========================================================================
 * Host-portable Windows Shell / GDI / COM / WIC stand-in for exercising
 * open_with.c's Windows icon path and win_shell_image.h on Linux/macOS.
 * ========================================================================= */
#define _POSIX_C_SOURCE 200809L
#define COMMA_OPEN_WITH_WIN_TEST
#define COMMA_WIN_SHELL_IMAGE_TEST
#define COMMA_WIN_WIC_TEST
#define OW_ICON_WORKER_IDLE_MS 80U

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

typedef int32_t HRESULT;
typedef uint8_t BYTE;
typedef uint16_t WORD;
typedef uint32_t UINT;
typedef uint32_t ULONG;
typedef uint32_t DWORD;
typedef uintptr_t DWORD_PTR;
typedef int32_t LONG;
typedef int64_t LONGLONG;
typedef uint64_t ULONGLONG;
typedef wchar_t *LPWSTR;
typedef const wchar_t *LPCWSTR;
typedef wchar_t *LPOLESTR;
typedef void *LPVOID;
typedef void *HANDLE;
typedef int BOOL;

#define WINAPI
#define TRUE 1
#define FALSE 0
#define MAX_PATH 260
#define S_OK ((HRESULT)0L)
#define S_FALSE ((HRESULT)1L)
#define E_FAIL ((HRESULT)0x80004005L)
#define E_POINTER ((HRESULT)0x80004003L)
#define E_INVALIDARG ((HRESULT)0x80070057L)
#define E_OUTOFMEMORY ((HRESULT)0x8007000EL)
#define E_NOINTERFACE ((HRESULT)0x80004002L)
#define RPC_E_CHANGED_MODE ((HRESULT)0x80010106L)
#define SUCCEEDED(hr) (((HRESULT)(hr)) >= 0)
#define FAILED(hr) (((HRESULT)(hr)) < 0)

#define COINIT_MULTITHREADED 0x0
#define COINIT_APARTMENTTHREADED 0x2
#define COINIT_DISABLE_OLE1DDE 0x4
#define CLSCTX_INPROC_SERVER 0x1
#define STGM_READ 0x00000000L
#define STGM_SHARE_DENY_NONE 0x00000040L
#define STATFLAG_NONAME 1
#define STREAM_SEEK_SET 0
#define CP_UTF8 65001
#define MB_ERR_INVALID_CHARS 0x00000008
#define INVALID_FILE_ATTRIBUTES ((DWORD)-1)
#define BI_RGB 0
#define DIB_RGB_COLORS 0
#define SHGFI_ICON 0x000000100
#define SHGFI_LARGEICON 0x000000000
#define ASSOCF_NONE 0
#define ASSOCSTR_EXECUTABLE 2
#define ASSOC_FILTER_RECOMMENDED 1
#define PM_REMOVE 0x0001
#define QS_ALLINPUT 0x04FF
#define MWMO_INPUTAVAILABLE 0x0004
#define WAIT_OBJECT_0 ((DWORD)0x00000000)
#define WAIT_TIMEOUT ((DWORD)0x00000102)
#define WAIT_FAILED ((DWORD)0xFFFFFFFF)
#define MAKELONG(a, b) ((LONG)(((WORD)(((DWORD_PTR)(a)) & 0xffff)) | ((DWORD)((WORD)(((DWORD_PTR)(b)) & 0xffff))) << 16))

typedef struct {
  uint32_t Data1;
  uint16_t Data2;
  uint16_t Data3;
  uint8_t Data4[8];
} GUID;
typedef GUID CLSID;
typedef GUID IID;
typedef GUID WICPixelFormatGUID;
typedef const GUID *REFGUID;
typedef const IID *REFIID;
typedef const CLSID *REFCLSID;

static const CLSID CLSID_WICImagingFactory = {0xcacaf262, 0x9370, 0x4615, {0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}};
static const IID IID_IWICImagingFactory = {0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}};
static const IID IID_IWICBitmapSource = {0x00000120, 0xa8f2, 0x4877, {0xba, 0x0a, 0xfd, 0x2b, 0x66, 0x45, 0xfb, 0x94}};
static const IID IID_IShellItemImageFactory = {0xbcc18b79, 0xba16, 0x442f, {0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b}};
static const IID IID_IShellItem = {0x43826d1e, 0xe718, 0x42ee, {0xbc, 0x55, 0xa1, 0xe2, 0x61, 0xc3, 0x7b, 0xfe}};
static const IID IID_IDataObject = {0x0000010e, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};
static const GUID BHID_DataObject = {0xb8c0bd9f, 0xed24, 0x455c, {0x83, 0xe6, 0xd5, 0x39, 0x0c, 0x4f, 0xe8, 0xc4}};
static const GUID GUID_ContainerFormatPng = {0x1b7cfaf4, 0x713f, 0x473c, {0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf}};
static const GUID GUID_ContainerFormatJpeg = {0x19e4a5aa, 0x5662, 0x4fc5, {0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57}};
static const WICPixelFormatGUID GUID_WICPixelFormat8bppGray = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x08}};
static const WICPixelFormatGUID GUID_WICPixelFormat24bppBGR = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c}};
static const WICPixelFormatGUID GUID_WICPixelFormat32bppBGRA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}};

typedef enum { WICDecodeMetadataCacheOnDemand = 0 } WICDecodeOptions;
typedef enum { WICBitmapEncoderNoCache = 2 } WICBitmapEncoderCacheOption;
typedef enum { WICBitmapInterpolationModeFant = 3 } WICBitmapInterpolationMode;
typedef enum { WICBitmapDitherTypeNone = 0 } WICBitmapDitherType;
typedef enum { WICBitmapPaletteTypeMedianCut = 1 } WICBitmapPaletteType;
typedef int SIIGBF;
#define SIIGBF_BIGGERSIZEOK 0x1
#define SIIGBF_ICONONLY 0x4

typedef struct { LONGLONG QuadPart; } LARGE_INTEGER;
typedef struct { ULONGLONG QuadPart; } ULARGE_INTEGER;
typedef struct { ULARGE_INTEGER cbSize; } STATSTG;
typedef struct { LONG cx; LONG cy; } SIZE;
typedef struct { int x, y, w, h; } WICRect;
typedef struct { int unused; } MSG;

#define VT_R4 4
typedef struct {
  uint16_t vt;
  float fltVal;
} VARIANT;
#define V_VT(v) ((v)->vt)
#define V_R4(v) ((v)->fltVal)

typedef struct { LPOLESTR pstrName; } PROPBAG2;

/* Synchronization primitives backed by pthreads */
typedef struct { pthread_mutex_t m; } SRWLOCK;
typedef struct { pthread_cond_t c; } CONDITION_VARIABLE;
#define SRWLOCK_INIT { PTHREAD_MUTEX_INITIALIZER }
#define CONDITION_VARIABLE_INIT { PTHREAD_COND_INITIALIZER }

static void AcquireSRWLockExclusive(SRWLOCK *l) { pthread_mutex_lock(&l->m); }
static void ReleaseSRWLockExclusive(SRWLOCK *l) { pthread_mutex_unlock(&l->m); }
static void WakeConditionVariable(CONDITION_VARIABLE *cv) { pthread_cond_signal(&cv->c); }
static void WakeAllConditionVariable(CONDITION_VARIABLE *cv) { pthread_cond_broadcast(&cv->c); }

static BOOL SleepConditionVariableSRW(CONDITION_VARIABLE *cv, SRWLOCK *l, DWORD ms, ULONG flags) {
  (void)flags;
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  ts.tv_sec += (time_t)(ms / 1000U);
  ts.tv_nsec += (long)((ms % 1000U) * 1000000UL);
  if (ts.tv_nsec >= 1000000000L) {
    ts.tv_sec++;
    ts.tv_nsec -= 1000000000L;
  }
  int rc = pthread_cond_timedwait(&cv->c, &l->m, &ts);
  return rc == 0 ? TRUE : FALSE;
}

typedef struct {
  DWORD (*fn)(LPVOID);
  LPVOID arg;
} mock_thread_start;

static void *mock_thread_trampoline(void *p) {
  mock_thread_start *s = (mock_thread_start *)p;
  DWORD (*fn)(LPVOID) = s->fn;
  LPVOID arg = s->arg;
  free(s);
  (void)fn(arg);
  return NULL;
}

typedef struct {
  int magic;
  pthread_mutex_t m;
  pthread_cond_t c;
  int manual_reset;
  int signaled;
} MockEvent;

#define MOCK_EVENT_MAGIC 0x45564E54

static atomic_int g_live_events = 0;
static atomic_int g_fail_create_thread_once = 0;
static atomic_int g_sta_msg_pending = 0;
static atomic_int g_sta_msg_dispatched = 0;
static atomic_int g_get_icon_loc_calls = 0;
static atomic_int g_extract_icon_ex_return_uint_max = 0;
static atomic_int g_expand_env_exact_len = 0;

static HANDLE CreateEventW(void *sa, BOOL manual_reset, BOOL initial, LPCWSTR name) {
  (void)sa; (void)name;
  MockEvent *ev = (MockEvent *)calloc(1, sizeof(*ev));
  if (!ev) return NULL;
  ev->magic = MOCK_EVENT_MAGIC;
  pthread_mutex_init(&ev->m, NULL);
  pthread_cond_init(&ev->c, NULL);
  ev->manual_reset = manual_reset ? 1 : 0;
  ev->signaled = initial ? 1 : 0;
  atomic_fetch_add(&g_live_events, 1);
  return (HANDLE)ev;
}

static BOOL SetEvent(HANDLE h) {
  if (!h || h == (HANDLE)(uintptr_t)1) return FALSE;
  MockEvent *ev = (MockEvent *)h;
  pthread_mutex_lock(&ev->m);
  ev->signaled = 1;
  if (ev->manual_reset) pthread_cond_broadcast(&ev->c);
  else pthread_cond_signal(&ev->c);
  pthread_mutex_unlock(&ev->m);
  return TRUE;
}

static BOOL ResetEvent(HANDLE h) {
  if (!h || h == (HANDLE)(uintptr_t)1) return FALSE;
  MockEvent *ev = (MockEvent *)h;
  pthread_mutex_lock(&ev->m);
  ev->signaled = 0;
  pthread_mutex_unlock(&ev->m);
  return TRUE;
}

static HANDLE CreateThread(void *sa, size_t stack, DWORD (*fn)(LPVOID), LPVOID arg, DWORD flags, DWORD *tid) {
  (void)sa; (void)stack; (void)flags; (void)tid;
  if (atomic_exchange(&g_fail_create_thread_once, 0)) {
    return NULL;
  }
  mock_thread_start *s = (mock_thread_start *)malloc(sizeof(*s));
  if (!s) return NULL;
  s->fn = fn;
  s->arg = arg;
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int rc = pthread_create(&t, &attr, mock_thread_trampoline, s);
  pthread_attr_destroy(&attr);
  if (rc != 0) {
    free(s);
    return NULL;
  }
  return (HANDLE)(uintptr_t)1;
}

static BOOL CloseHandle(HANDLE h) {
  if (!h || h == (HANDLE)(uintptr_t)1) return TRUE;
  MockEvent *ev = (MockEvent *)h;
  if (ev->magic == MOCK_EVENT_MAGIC) {
    pthread_cond_destroy(&ev->c);
    pthread_mutex_destroy(&ev->m);
    free(ev);
    atomic_fetch_sub(&g_live_events, 1);
  }
  return TRUE;
}
static ULONGLONG GetTickCount64(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (ULONGLONG)ts.tv_sec * 1000ULL + (ULONGLONG)(ts.tv_nsec / 1000000L);
}
static BOOL PeekMessageW(MSG *m, void *h, UINT min, UINT max, UINT rem) {
  (void)h; (void)min; (void)max; (void)rem;
  int cur = atomic_load(&g_sta_msg_pending);
  while (cur > 0) {
    if (atomic_compare_exchange_weak(&g_sta_msg_pending, &cur, cur - 1)) {
      if (m) m->unused = 1;
      return TRUE;
    }
  }
  return FALSE;
}
static BOOL TranslateMessage(const MSG *m) { (void)m; return TRUE; }
static LONG DispatchMessageW(const MSG *m) {
  (void)m;
  atomic_fetch_add(&g_sta_msg_dispatched, 1);
  return 0;
}
static DWORD MsgWaitForMultipleObjects(DWORD n, const HANDLE *handles, BOOL wait_all, DWORD ms, DWORD mask) {
  (void)wait_all; (void)mask;
  if (atomic_load(&g_sta_msg_pending) > 0) return WAIT_OBJECT_0 + n;
  if (n != 1 || !handles || !handles[0]) return WAIT_FAILED;
  MockEvent *ev = (MockEvent *)handles[0];
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  ts.tv_sec += (time_t)(ms / 1000U);
  ts.tv_nsec += (long)((ms % 1000U) * 1000000UL);
  if (ts.tv_nsec >= 1000000000L) {
    ts.tv_sec++;
    ts.tv_nsec -= 1000000000L;
  }
  pthread_mutex_lock(&ev->m);
  while (!ev->signaled && atomic_load(&g_sta_msg_pending) == 0) {
    int rc = pthread_cond_timedwait(&ev->c, &ev->m, &ts);
    if (rc == ETIMEDOUT) break;
  }
  DWORD res;
  if (ev->signaled) {
    if (!ev->manual_reset) ev->signaled = 0;
    res = WAIT_OBJECT_0;
  } else if (atomic_load(&g_sta_msg_pending) > 0) {
    res = WAIT_OBJECT_0 + n;
  } else {
    res = WAIT_TIMEOUT;
  }
  pthread_mutex_unlock(&ev->m);
  return res;
}
static DWORD MsgWaitForMultipleObjectsEx(DWORD n, const HANDLE *h, DWORD ms, DWORD mask, DWORD flags) {
  (void)n; (void)h; (void)ms; (void)mask; (void)flags; return WAIT_FAILED;
}

/* UTF-8 <-> UTF-16 helpers matching Windows MultiByteToWideChar / WideCharToMultiByte */
static int MultiByteToWideChar(UINT cp, DWORD flags, const char *src, int cb, wchar_t *dst, int cch) {
  (void)cp;
  if (!src) return 0;
  size_t len = (cb < 0) ? strlen(src) + 1 : (size_t)cb;
  int out = 0;
  for (size_t i = 0; i < len;) {
    unsigned char c = (unsigned char)src[i];
    uint32_t cp_val = 0;
    size_t adv = 1;
    if (c < 0x80) {
      cp_val = c;
    } else if ((c & 0xE0) == 0xC0 && i + 1 < len && ((unsigned char)src[i + 1] & 0xC0) == 0x80) {
      cp_val = ((uint32_t)(c & 0x1F) << 6) | (uint32_t)((unsigned char)src[i + 1] & 0x3F);
      adv = 2;
    } else if ((c & 0xF0) == 0xE0 && i + 2 < len && ((unsigned char)src[i + 1] & 0xC0) == 0x80 &&
               ((unsigned char)src[i + 2] & 0xC0) == 0x80) {
      cp_val = ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)((unsigned char)src[i + 1] & 0x3F) << 6) |
               (uint32_t)((unsigned char)src[i + 2] & 0x3F);
      adv = 3;
    } else {
      if (flags & MB_ERR_INVALID_CHARS) return 0;
      cp_val = 0xFFFD;
    }
    if (dst && out < cch) dst[out] = (wchar_t)cp_val;
    out++;
    i += adv;
  }
  return out;
}

static int WideCharToMultiByte(UINT cp, DWORD flags, const wchar_t *src, int cch, char *dst, int cb,
                               const char *def, BOOL *used) {
  (void)cp; (void)flags; (void)def; (void)used;
  if (!src) return 0;
  size_t len = (cch < 0) ? wcslen(src) + 1 : (size_t)cch;
  int out = 0;
  for (size_t i = 0; i < len; i++) {
    uint32_t v = (uint32_t)src[i];
    if (v < 0x80) {
      if (dst && out < cb) dst[out] = (char)v;
      out += 1;
    } else if (v < 0x800) {
      if (dst && out + 1 < cb) {
        dst[out] = (char)(0xC0 | (v >> 6));
        dst[out + 1] = (char)(0x80 | (v & 0x3F));
      }
      out += 2;
    } else {
      if (dst && out + 2 < cb) {
        dst[out] = (char)(0xE0 | (v >> 12));
        dst[out + 1] = (char)(0x80 | ((v >> 6) & 0x3F));
        dst[out + 2] = (char)(0x80 | (v & 0x3F));
      }
      out += 3;
    }
  }
  return out;
}

static int lstrcmpiW(const wchar_t *a, const wchar_t *b) {
  while (*a && *b) {
    wchar_t ca = *a++, cb = *b++;
    if (ca >= L'A' && ca <= L'Z') ca = (wchar_t)(ca - L'A' + L'a');
    if (cb >= L'A' && cb <= L'Z') cb = (wchar_t)(cb - L'A' + L'a');
    if (ca != cb) return (int)(ca - cb);
  }
  return (int)(*a - *b);
}

/* =========================================================================
 * Strict Leak & Concurrency Observability Counters
 * ========================================================================= */
static atomic_int g_live_com = 0;
static atomic_int g_live_hbm = 0;
static atomic_int g_live_hicon = 0;
static atomic_int g_live_hdc = 0;
static atomic_int g_live_cotaskmem = 0;
static atomic_int g_extract_calls = 0;
static atomic_int g_ui_thread_violation = 0;
static atomic_int g_com_uninit_underflow = 0;
static atomic_int g_com_sta_enters = 0;
static atomic_int g_com_sta_leaves = 0;
static pthread_t g_ui_thread;
static atomic_int g_enforce_worker_only = 0;

/* Fault injection & slow-worker barrier controls */
static atomic_int g_fail_coinit = 0;
static atomic_int g_com_changed_mode = 0;
static atomic_int g_fail_get_image = 0;
static atomic_int g_fail_get_dibits = 0;
static atomic_int g_fail_create_from_mem = 0;
static atomic_int g_fail_create_from_hicon = 0;
static atomic_int g_fail_create_scaler = 0;
static atomic_int g_fail_encode = 0;
static atomic_int g_png_extra_pad = 0;

static pthread_mutex_t g_slow_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_slow_cv = PTHREAD_COND_INITIALIZER;
static int g_slow_gate_enabled = 0;
static int g_slow_worker_entered = 0;
static int g_slow_worker_release = 0;

static void check_not_ui_thread(void) {
  if (atomic_load(&g_enforce_worker_only) && pthread_equal(pthread_self(), g_ui_thread)) {
    atomic_fetch_add(&g_ui_thread_violation, 1);
  }
}

/* Per-thread COM apartment simulation */
static _Thread_local int tls_com_mode = 0; /* 0=none, 1=MTA, 2=STA */
static _Thread_local int tls_com_ref = 0;

static HRESULT CoInitializeEx(void *reserved, DWORD coinit) {
  (void)reserved;
  if (atomic_exchange(&g_fail_coinit, 0)) return E_OUTOFMEMORY;
  if (atomic_load(&g_com_changed_mode) && tls_com_mode == 0) {
    return RPC_E_CHANGED_MODE;
  }
  int req = (coinit & COINIT_APARTMENTTHREADED) ? 2 : 1;
  if (tls_com_mode == 0) {
    tls_com_mode = req;
    tls_com_ref = 1;
    if (req == 2) atomic_fetch_add(&g_com_sta_enters, 1);
    return S_OK;
  }
  if (tls_com_mode == req) {
    tls_com_ref++;
    return S_FALSE;
  }
  return RPC_E_CHANGED_MODE;
}

static void CoUninitialize(void) {
  if (tls_com_ref <= 0) {
    atomic_fetch_add(&g_com_uninit_underflow, 1);
    return;
  }
  tls_com_ref--;
  if (tls_com_ref == 0) {
    if (tls_com_mode == 2) atomic_fetch_add(&g_com_sta_leaves, 1);
    tls_com_mode = 0;
  }
}

static wchar_t *mock_cotask_wcsdup(const wchar_t *s) {
  size_t n = wcslen(s) + 1;
  wchar_t *p = (wchar_t *)malloc(n * sizeof(wchar_t));
  if (p) {
    memcpy(p, s, n * sizeof(wchar_t));
    atomic_fetch_add(&g_live_cotaskmem, 1);
  }
  return p;
}

static void CoTaskMemFree(void *p) {
  if (p) {
    atomic_fetch_sub(&g_live_cotaskmem, 1);
    free(p);
  }
}

/* =========================================================================
 * Mock GDI: HBITMAP, HICON, HDC, BITMAP, BITMAPINFO
 * ========================================================================= */
typedef struct MockBitmap {
  int w;
  int h;
  int bpp;
  uint8_t *bgra; /* w * h * 4 */
} MockBitmap;
typedef MockBitmap *HBITMAP;

typedef struct MockIcon {
  int w;
  int h;
  uint8_t *bgra; /* w * h * 4 with alpha already resolved from mask */
} MockIcon;
typedef MockIcon *HICON;

typedef struct MockDC { int dummy; } MockDC;
typedef MockDC *HDC;

typedef struct {
  LONG bmType;
  LONG bmWidth;
  LONG bmHeight;
  LONG bmWidthBytes;
  WORD bmPlanes;
  WORD bmBitsPixel;
  void *bmBits;
} BITMAP;

typedef struct {
  DWORD biSize;
  LONG biWidth;
  LONG biHeight;
  WORD biPlanes;
  WORD biBitCount;
  DWORD biCompression;
  DWORD biSizeImage;
  LONG biXPelsPerMeter;
  LONG biYPelsPerMeter;
  DWORD biClrUsed;
  DWORD biClrImportant;
} BITMAPINFOHEADER;

typedef struct {
  BITMAPINFOHEADER bmiHeader;
  DWORD bmiColors[1];
} BITMAPINFO;

typedef struct {
  HICON hIcon;
  int iIcon;
  DWORD dwAttributes;
  wchar_t szDisplayName[MAX_PATH];
  wchar_t szTypeName[80];
} SHFILEINFOW;

static HBITMAP mock_hbm_create(int w, int h, int bpp, const uint8_t *bgra) {
  MockBitmap *b = (MockBitmap *)calloc(1, sizeof(*b));
  if (!b) return NULL;
  b->w = w;
  b->h = h;
  b->bpp = bpp;
  size_t sz = (size_t)w * (size_t)h * 4;
  b->bgra = (uint8_t *)malloc(sz);
  if (!b->bgra) {
    free(b);
    return NULL;
  }
  memcpy(b->bgra, bgra, sz);
  atomic_fetch_add(&g_live_hbm, 1);
  return b;
}

static BOOL DeleteObject(HBITMAP hbm) {
  if (!hbm) return FALSE;
  atomic_fetch_sub(&g_live_hbm, 1);
  free(hbm->bgra);
  free(hbm);
  return TRUE;
}

static HICON mock_hicon_create(int w, int h, const uint8_t *bgra) {
  MockIcon *ic = (MockIcon *)calloc(1, sizeof(*ic));
  if (!ic) return NULL;
  ic->w = w;
  ic->h = h;
  size_t sz = (size_t)w * (size_t)h * 4;
  ic->bgra = (uint8_t *)malloc(sz);
  if (!ic->bgra) {
    free(ic);
    return NULL;
  }
  memcpy(ic->bgra, bgra, sz);
  atomic_fetch_add(&g_live_hicon, 1);
  return ic;
}

static BOOL DestroyIcon(HICON hicon) {
  if (!hicon) return FALSE;
  atomic_fetch_sub(&g_live_hicon, 1);
  free(hicon->bgra);
  free(hicon);
  return TRUE;
}

static HDC GetDC(void *hwnd) {
  (void)hwnd;
  MockDC *dc = (MockDC *)calloc(1, sizeof(*dc));
  if (dc) atomic_fetch_add(&g_live_hdc, 1);
  return dc;
}

static int ReleaseDC(void *hwnd, HDC dc) {
  (void)hwnd;
  if (!dc) return 0;
  atomic_fetch_sub(&g_live_hdc, 1);
  free(dc);
  return 1;
}

static int GetObjectW(HBITMAP hbm, int cb, void *pv) {
  if (!hbm || cb < (int)sizeof(BITMAP) || !pv) return 0;
  BITMAP *bm = (BITMAP *)pv;
  memset(bm, 0, sizeof(*bm));
  bm->bmWidth = hbm->w;
  bm->bmHeight = hbm->h;
  bm->bmPlanes = 1;
  bm->bmBitsPixel = (WORD)hbm->bpp;
  bm->bmWidthBytes = hbm->w * (hbm->bpp / 8);
  return (int)sizeof(BITMAP);
}

static int GetDIBits(HDC hdc, HBITMAP hbm, UINT start, UINT lines, void *bits, BITMAPINFO *bi, UINT usage) {
  (void)start; (void)usage;
  if (!hdc || !hbm || !bits || !bi) return 0;
  if (atomic_load(&g_fail_get_dibits)) return 0;
  if ((int)lines != hbm->h) return 0;
  size_t sz = (size_t)hbm->w * (size_t)hbm->h * 4;
  memcpy(bits, hbm->bgra, sz);
  if (hbm->bpp < 32) {
    /* GDI GetDIBits zeroes the 4th byte when converting <32bpp to 32bpp BI_RGB. */
    uint8_t *p = (uint8_t *)bits;
    for (size_t i = 0; i < (size_t)hbm->w * (size_t)hbm->h; i++) {
      p[i * 4 + 3] = 0;
    }
  }
  return hbm->h;
}

/* =========================================================================
 * Mock COM & WIC (thread-safe refcounts, pixel-accurate scaling & PNG encoding)
 * ========================================================================= */
typedef struct IStream IStream;
typedef struct IPropertyBag2 IPropertyBag2;
typedef struct IWICPalette IWICPalette;
typedef struct IWICBitmapSource IWICBitmapSource;
typedef struct IWICBitmap IWICBitmap;
typedef struct IWICBitmapFrameDecode IWICBitmapFrameDecode;
typedef struct IWICBitmapDecoder IWICBitmapDecoder;
typedef struct IWICBitmapScaler IWICBitmapScaler;
typedef struct IWICFormatConverter IWICFormatConverter;
typedef struct IWICBitmapFrameEncode IWICBitmapFrameEncode;
typedef struct IWICBitmapEncoder IWICBitmapEncoder;
typedef struct IWICImagingFactory IWICImagingFactory;
typedef struct IShellItemImageFactory IShellItemImageFactory;
typedef struct IShellItem IShellItem;
typedef struct IDataObject IDataObject;
typedef struct IAssocHandler IAssocHandler;
typedef struct IEnumAssocHandlers IEnumAssocHandlers;

typedef struct IStreamVtbl {
  HRESULT (*QueryInterface)(IStream *, REFIID, void **);
  ULONG (*AddRef)(IStream *);
  ULONG (*Release)(IStream *);
  HRESULT (*Read)(IStream *, void *, ULONG, ULONG *);
  HRESULT (*Write)(IStream *, const void *, ULONG, ULONG *);
  HRESULT (*Seek)(IStream *, LARGE_INTEGER, DWORD, ULARGE_INTEGER *);
  HRESULT (*Stat)(IStream *, STATSTG *, DWORD);
} IStreamVtbl;

struct IStream {
  const IStreamVtbl *lpVtbl;
  atomic_int ref;
  uint8_t *data;
  size_t len;
  size_t cap;
  size_t pos;
};
#define IStream_Release(s) ((s)->lpVtbl->Release(s))

static HRESULT ms_qi(IStream *s, REFIID r, void **o) { (void)s; (void)r; *o = NULL; return E_NOINTERFACE; }
static ULONG ms_addref(IStream *s) { return (ULONG)(atomic_fetch_add(&s->ref, 1) + 1); }
static ULONG ms_release(IStream *s) {
  int r = atomic_fetch_sub(&s->ref, 1) - 1;
  if (r == 0) {
    free(s->data);
    free(s);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT ms_read(IStream *s, void *pv, ULONG cb, ULONG *pcb) {
  size_t avail = s->pos < s->len ? s->len - s->pos : 0;
  size_t take = cb < avail ? cb : avail;
  if (take > 0) memcpy(pv, s->data + s->pos, take);
  s->pos += take;
  if (pcb) *pcb = (ULONG)take;
  return S_OK;
}
static HRESULT ms_write(IStream *s, const void *pv, ULONG cb, ULONG *pcb) {
  if (s->pos + cb > s->cap) {
    size_t ncap = s->cap ? s->cap * 2 : 256;
    while (ncap < s->pos + cb) ncap *= 2;
    uint8_t *nb = (uint8_t *)realloc(s->data, ncap);
    if (!nb) return E_OUTOFMEMORY;
    s->data = nb;
    s->cap = ncap;
  }
  memcpy(s->data + s->pos, pv, cb);
  s->pos += cb;
  if (s->pos > s->len) s->len = s->pos;
  if (pcb) *pcb = cb;
  return S_OK;
}
static HRESULT ms_seek(IStream *s, LARGE_INTEGER move, DWORD origin, ULARGE_INTEGER *np) {
  if (origin != STREAM_SEEK_SET || move.QuadPart < 0) return E_INVALIDARG;
  s->pos = (size_t)move.QuadPart;
  if (np) np->QuadPart = (ULONGLONG)s->pos;
  return S_OK;
}
static HRESULT ms_stat(IStream *s, STATSTG *stg, DWORD flags) {
  (void)flags;
  memset(stg, 0, sizeof(*stg));
  stg->cbSize.QuadPart = (ULONGLONG)s->len;
  return S_OK;
}
static const IStreamVtbl g_stream_vtbl = {ms_qi, ms_addref, ms_release, ms_read, ms_write, ms_seek, ms_stat};

static IStream *SHCreateMemStream(const BYTE *init, UINT cb) {
  IStream *s = (IStream *)calloc(1, sizeof(*s));
  if (!s) return NULL;
  s->lpVtbl = &g_stream_vtbl;
  atomic_init(&s->ref, 1);
  atomic_fetch_add(&g_live_com, 1);
  if (init && cb > 0) {
    s->data = (uint8_t *)malloc(cb);
    if (!s->data) {
      free(s);
      atomic_fetch_sub(&g_live_com, 1);
      return NULL;
    }
    memcpy(s->data, init, cb);
    s->len = cb;
    s->cap = cb;
  }
  return s;
}

static HRESULT CreateStreamOnHGlobal(void *hg, BOOL del, IStream **out) {
  (void)hg; (void)del;
  IStream *s = SHCreateMemStream(NULL, 0);
  if (!s) return E_OUTOFMEMORY;
  *out = s;
  return S_OK;
}

typedef struct IPropertyBag2Vtbl {
  ULONG (*Release)(IPropertyBag2 *);
  HRESULT (*Write)(IPropertyBag2 *, ULONG, PROPBAG2 *, VARIANT *);
} IPropertyBag2Vtbl;
struct IPropertyBag2 { const IPropertyBag2Vtbl *lpVtbl; atomic_int ref; };
#define IPropertyBag2_Release(p) ((p)->lpVtbl->Release(p))
#define IPropertyBag2_Write(p, c, b, v) ((p)->lpVtbl->Write(p, c, b, v))

/* Mock WIC BitmapSource / Bitmap / FrameDecode / Scaler / FormatConverter */
typedef struct MockImg {
  const void *lpVtbl;
  atomic_int ref;
  UINT w;
  UINT h;
  WICPixelFormatGUID fmt;
  uint8_t *bgra; /* w * h * 4 */
} MockImg;

typedef struct ImgVtbl {
  HRESULT (*QueryInterface)(void *, REFIID, void **);
  ULONG (*AddRef)(void *);
  ULONG (*Release)(void *);
  HRESULT (*GetSize)(void *, UINT *, UINT *);
  HRESULT (*GetPixelFormat)(void *, WICPixelFormatGUID *);
  HRESULT (*InitScale)(void *, IWICBitmapSource *, UINT, UINT, WICBitmapInterpolationMode);
  HRESULT (*InitConv)(void *, IWICBitmapSource *, const WICPixelFormatGUID *, WICBitmapDitherType,
                      IWICPalette *, double, WICBitmapPaletteType);
} ImgVtbl;

static HRESULT img_qi(void *p, REFIID iid, void **out) {
  MockImg *m = (MockImg *)p;
  if (memcmp(iid, &IID_IWICBitmapSource, sizeof(GUID)) == 0) {
    atomic_fetch_add(&m->ref, 1);
    *out = m;
    return S_OK;
  }
  *out = NULL;
  return E_NOINTERFACE;
}
static ULONG img_addref(void *p) { MockImg *m = (MockImg *)p; return (ULONG)(atomic_fetch_add(&m->ref, 1) + 1); }
static ULONG img_release(void *p) {
  MockImg *m = (MockImg *)p;
  int r = atomic_fetch_sub(&m->ref, 1) - 1;
  if (r == 0) {
    free(m->bgra);
    free(m);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT img_getsize(void *p, UINT *w, UINT *h) {
  MockImg *m = (MockImg *)p;
  *w = m->w;
  *h = m->h;
  return S_OK;
}
static HRESULT img_getfmt(void *p, WICPixelFormatGUID *f) {
  MockImg *m = (MockImg *)p;
  *f = m->fmt;
  return S_OK;
}
static HRESULT img_init_scale(void *p, IWICBitmapSource *src_if, UINT nw, UINT nh, WICBitmapInterpolationMode mode) {
  (void)mode;
  MockImg *dst = (MockImg *)p;
  MockImg *src = (MockImg *)src_if;
  if (nw == 0 || nh == 0 || !src || !src->bgra) return E_INVALIDARG;
  dst->w = nw;
  dst->h = nh;
  dst->fmt = src->fmt;
  dst->bgra = (uint8_t *)malloc((size_t)nw * nh * 4);
  if (!dst->bgra) return E_OUTOFMEMORY;
  for (UINT y = 0; y < nh; y++) {
    UINT sy = (UINT)((uint64_t)y * src->h / nh);
    for (UINT x = 0; x < nw; x++) {
      UINT sx = (UINT)((uint64_t)x * src->w / nw);
      memcpy(dst->bgra + ((size_t)y * nw + x) * 4,
             src->bgra + ((size_t)sy * src->w + sx) * 4, 4);
    }
  }
  return S_OK;
}
static HRESULT img_init_conv(void *p, IWICBitmapSource *src_if, const WICPixelFormatGUID *fmt,
                             WICBitmapDitherType d, IWICPalette *pal, double thr, WICBitmapPaletteType pt) {
  (void)d; (void)pal; (void)thr; (void)pt;
  MockImg *dst = (MockImg *)p;
  MockImg *src = (MockImg *)src_if;
  dst->w = src->w;
  dst->h = src->h;
  dst->fmt = *fmt;
  size_t sz = (size_t)src->w * src->h * 4;
  dst->bgra = (uint8_t *)malloc(sz);
  if (!dst->bgra) return E_OUTOFMEMORY;
  memcpy(dst->bgra, src->bgra, sz);
  return S_OK;
}
static const ImgVtbl g_img_vtbl = {img_qi, img_addref, img_release, img_getsize, img_getfmt, img_init_scale, img_init_conv};

static MockImg *mock_img_new(UINT w, UINT h, const uint8_t *bgra) {
  MockImg *m = (MockImg *)calloc(1, sizeof(*m));
  if (!m) return NULL;
  m->lpVtbl = &g_img_vtbl;
  atomic_init(&m->ref, 1);
  m->w = w;
  m->h = h;
  m->fmt = GUID_WICPixelFormat32bppBGRA;
  if (bgra && w > 0 && h > 0) {
    size_t sz = (size_t)w * h * 4;
    m->bgra = (uint8_t *)malloc(sz);
    if (!m->bgra) {
      free(m);
      return NULL;
    }
    memcpy(m->bgra, bgra, sz);
  }
  atomic_fetch_add(&g_live_com, 1);
  return m;
}

#define IWICBitmapSource_AddRef(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->AddRef(x))
#define IWICBitmapSource_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapSource_GetSize(x, w, h) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetSize(x, w, h))
#define IWICBitmapSource_GetPixelFormat(x, f) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetPixelFormat(x, f))
#define IWICBitmap_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmap_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICBitmapFrameDecode_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapFrameDecode_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICBitmapScaler_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapScaler_Initialize(x, s, w, h, m) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->InitScale(x, s, w, h, m))
#define IWICBitmapScaler_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICFormatConverter_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICFormatConverter_Initialize(x, s, f, d, p, t, pt) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->InitConv(x, s, f, d, p, t, pt))
#define IWICFormatConverter_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))

/* Mock Decoder for UWP PNG files */
typedef struct IWICBitmapDecoderVtbl {
  ULONG (*Release)(IWICBitmapDecoder *);
  HRESULT (*GetFrameCount)(IWICBitmapDecoder *, UINT *);
  HRESULT (*GetFrame)(IWICBitmapDecoder *, UINT, IWICBitmapFrameDecode **);
} IWICBitmapDecoderVtbl;
struct IWICBitmapDecoder {
  const IWICBitmapDecoderVtbl *lpVtbl;
  atomic_int ref;
  MockImg *frame;
};
#define IWICBitmapDecoder_Release(d) ((d)->lpVtbl->Release(d))
#define IWICBitmapDecoder_GetFrameCount(d, c) ((d)->lpVtbl->GetFrameCount(d, c))
#define IWICBitmapDecoder_GetFrame(d, i, f) ((d)->lpVtbl->GetFrame(d, i, f))

static ULONG dec_release(IWICBitmapDecoder *d) {
  int r = atomic_fetch_sub(&d->ref, 1) - 1;
  if (r == 0) {
    if (d->frame) img_release(d->frame);
    free(d);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT dec_count(IWICBitmapDecoder *d, UINT *c) { *c = d->frame ? 1 : 0; return S_OK; }
static HRESULT dec_frame(IWICBitmapDecoder *d, UINT i, IWICBitmapFrameDecode **out) {
  if (i != 0 || !d->frame) return E_INVALIDARG;
  atomic_fetch_add(&d->frame->ref, 1);
  *out = (IWICBitmapFrameDecode *)d->frame;
  return S_OK;
}
static const IWICBitmapDecoderVtbl g_dec_vtbl = {dec_release, dec_count, dec_frame};

/* Mock Encoder: writes a valid PNG signature + IHDR(w,h,32bpp RGBA) + custom `cpIx` chunk carrying
 * top-left pixel (0,0) and center pixel (w/2,h/2) BGRA bytes so tests verify exact alpha handling! */
typedef struct IWICBitmapFrameEncodeVtbl {
  ULONG (*Release)(IWICBitmapFrameEncode *);
  HRESULT (*Initialize)(IWICBitmapFrameEncode *, IPropertyBag2 *);
  HRESULT (*SetSize)(IWICBitmapFrameEncode *, UINT, UINT);
  HRESULT (*SetPixelFormat)(IWICBitmapFrameEncode *, WICPixelFormatGUID *);
  HRESULT (*WriteSource)(IWICBitmapFrameEncode *, IWICBitmapSource *, const WICRect *);
  HRESULT (*Commit)(IWICBitmapFrameEncode *);
} IWICBitmapFrameEncodeVtbl;
struct IWICBitmapFrameEncode {
  const IWICBitmapFrameEncodeVtbl *lpVtbl;
  atomic_int ref;
  IStream *stream;
  UINT w, h;
  WICPixelFormatGUID fmt;
  uint8_t tl[4];
  uint8_t center[4];
  int has_pixels;
};
#define IWICBitmapFrameEncode_Release(f) ((f)->lpVtbl->Release(f))
#define IWICBitmapFrameEncode_Initialize(f, p) ((f)->lpVtbl->Initialize(f, p))
#define IWICBitmapFrameEncode_SetSize(f, w, h) ((f)->lpVtbl->SetSize(f, w, h))
#define IWICBitmapFrameEncode_SetPixelFormat(f, p) ((f)->lpVtbl->SetPixelFormat(f, p))
#define IWICBitmapFrameEncode_WriteSource(f, s, r) ((f)->lpVtbl->WriteSource(f, s, r))
#define IWICBitmapFrameEncode_Commit(f) ((f)->lpVtbl->Commit(f))

static ULONG fe_release(IWICBitmapFrameEncode *f) {
  int r = atomic_fetch_sub(&f->ref, 1) - 1;
  if (r == 0) {
    if (f->stream) IStream_Release(f->stream);
    free(f);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT fe_init(IWICBitmapFrameEncode *f, IPropertyBag2 *p) { (void)f; (void)p; return S_OK; }
static HRESULT fe_setsize(IWICBitmapFrameEncode *f, UINT w, UINT h) { f->w = w; f->h = h; return S_OK; }
static HRESULT fe_setfmt(IWICBitmapFrameEncode *f, WICPixelFormatGUID *p) { f->fmt = *p; return S_OK; }
static HRESULT fe_writesrc(IWICBitmapFrameEncode *f, IWICBitmapSource *s, const WICRect *r) {
  (void)r;
  MockImg *m = (MockImg *)s;
  f->w = m->w;
  f->h = m->h;
  if (m->bgra && m->w > 0 && m->h > 0) {
    memcpy(f->tl, m->bgra, 4);
    size_t cy = m->h / 2, cx = m->w / 2;
    memcpy(f->center, m->bgra + (cy * m->w + cx) * 4, 4);
    f->has_pixels = 1;
  }
  return S_OK;
}
static HRESULT fe_commit(IWICBitmapFrameEncode *f) {
  if (atomic_load(&g_fail_encode) || !f->stream || f->w == 0 || f->h == 0) return E_FAIL;
  uint8_t png[33 + 20] = {
    0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n',
    0, 0, 0, 13, 'I', 'H', 'D', 'R',
    (uint8_t)(f->w >> 24), (uint8_t)(f->w >> 16), (uint8_t)(f->w >> 8), (uint8_t)f->w,
    (uint8_t)(f->h >> 24), (uint8_t)(f->h >> 16), (uint8_t)(f->h >> 8), (uint8_t)f->h,
    8, 6, 0, 0, 0, 0, 0, 0, 0,
    /* Custom test metadata chunk carrying TL BGRA (offset 41..44) and Center BGRA (offset 45..48) */
    0, 0, 0, 8, 'c', 'p', 'I', 'x',
    f->tl[0], f->tl[1], f->tl[2], f->tl[3],
    f->center[0], f->center[1], f->center[2], f->center[3],
    0, 0, 0, 0
  };
  ULONG wr = 0;
  f->stream->lpVtbl->Write(f->stream, png, (ULONG)sizeof(png), &wr);
  int extra = atomic_load(&g_png_extra_pad);
  if (extra > 0) {
    uint8_t *pad = (uint8_t *)calloc(1, (size_t)extra);
    if (!pad) return E_OUTOFMEMORY;
    f->stream->lpVtbl->Write(f->stream, pad, (ULONG)extra, &wr);
    free(pad);
  }
  return S_OK;
}
static const IWICBitmapFrameEncodeVtbl g_fe_vtbl = {fe_release, fe_init, fe_setsize, fe_setfmt, fe_writesrc, fe_commit};

typedef struct IWICBitmapEncoderVtbl {
  ULONG (*Release)(IWICBitmapEncoder *);
  HRESULT (*Initialize)(IWICBitmapEncoder *, IStream *, WICBitmapEncoderCacheOption);
  HRESULT (*CreateNewFrame)(IWICBitmapEncoder *, IWICBitmapFrameEncode **, IPropertyBag2 **);
  HRESULT (*Commit)(IWICBitmapEncoder *);
} IWICBitmapEncoderVtbl;
struct IWICBitmapEncoder {
  const IWICBitmapEncoderVtbl *lpVtbl;
  atomic_int ref;
  IStream *stream;
};
#define IWICBitmapEncoder_Release(e) ((e)->lpVtbl->Release(e))
#define IWICBitmapEncoder_Initialize(e, s, o) ((e)->lpVtbl->Initialize(e, s, o))
#define IWICBitmapEncoder_CreateNewFrame(e, f, p) ((e)->lpVtbl->CreateNewFrame(e, f, p))
#define IWICBitmapEncoder_Commit(e) ((e)->lpVtbl->Commit(e))

static ULONG enc_release(IWICBitmapEncoder *e) {
  int r = atomic_fetch_sub(&e->ref, 1) - 1;
  if (r == 0) {
    if (e->stream) IStream_Release(e->stream);
    free(e);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT enc_init(IWICBitmapEncoder *e, IStream *s, WICBitmapEncoderCacheOption opt) {
  (void)opt;
  s->lpVtbl->AddRef(s);
  e->stream = s;
  return S_OK;
}
static HRESULT enc_newframe(IWICBitmapEncoder *e, IWICBitmapFrameEncode **out_f, IPropertyBag2 **out_p) {
  if (out_p) *out_p = NULL;
  IWICBitmapFrameEncode *f = (IWICBitmapFrameEncode *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->lpVtbl = &g_fe_vtbl;
  atomic_init(&f->ref, 1);
  if (e->stream) {
    e->stream->lpVtbl->AddRef(e->stream);
    f->stream = e->stream;
  }
  atomic_fetch_add(&g_live_com, 1);
  *out_f = f;
  return S_OK;
}
static HRESULT enc_commit(IWICBitmapEncoder *e) { (void)e; return S_OK; }
static const IWICBitmapEncoderVtbl g_enc_vtbl = {enc_release, enc_init, enc_newframe, enc_commit};

typedef struct IWICImagingFactoryVtbl {
  ULONG (*Release)(IWICImagingFactory *);
  HRESULT (*CreateDecoderFromStream)(IWICImagingFactory *, IStream *, const GUID *, WICDecodeOptions, IWICBitmapDecoder **);
  HRESULT (*CreateBitmapFromMemory)(IWICImagingFactory *, UINT, UINT, const WICPixelFormatGUID *, UINT, UINT, BYTE *, IWICBitmap **);
  HRESULT (*CreateBitmapFromHICON)(IWICImagingFactory *, HICON, IWICBitmap **);
  HRESULT (*CreateBitmapScaler)(IWICImagingFactory *, IWICBitmapScaler **);
  HRESULT (*CreateFormatConverter)(IWICImagingFactory *, IWICFormatConverter **);
  HRESULT (*CreateEncoder)(IWICImagingFactory *, const GUID *, const GUID *, IWICBitmapEncoder **);
} IWICImagingFactoryVtbl;
struct IWICImagingFactory {
  const IWICImagingFactoryVtbl *lpVtbl;
  atomic_int ref;
};
#define IWICImagingFactory_Release(f) ((f)->lpVtbl->Release(f))
#define IWICImagingFactory_CreateDecoderFromStream(f, s, v, o, d) ((f)->lpVtbl->CreateDecoderFromStream(f, s, v, o, d))
#define IWICImagingFactory_CreateBitmapFromMemory(f, w, h, p, st, sz, b, o) ((f)->lpVtbl->CreateBitmapFromMemory(f, w, h, p, st, sz, b, o))
#define IWICImagingFactory_CreateBitmapFromHICON(f, hi, o) ((f)->lpVtbl->CreateBitmapFromHICON(f, hi, o))
#define IWICImagingFactory_CreateBitmapScaler(f, o) ((f)->lpVtbl->CreateBitmapScaler(f, o))
#define IWICImagingFactory_CreateFormatConverter(f, o) ((f)->lpVtbl->CreateFormatConverter(f, o))
#define IWICImagingFactory_CreateEncoder(f, g, v, o) ((f)->lpVtbl->CreateEncoder(f, g, v, o))

static ULONG fac_release(IWICImagingFactory *f) {
  int r = atomic_fetch_sub(&f->ref, 1) - 1;
  if (r == 0) {
    free(f);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT fac_dec_stream(IWICImagingFactory *f, IStream *s, const GUID *v, WICDecodeOptions o, IWICBitmapDecoder **out) {
  (void)f; (void)v; (void)o;
  /* Expect mock raw image stream: 4-byte w, 4-byte h, followed by w*h*4 BGRA bytes. */
  if (!s || s->len < 8) return E_FAIL;
  uint32_t w = 0, h = 0;
  memcpy(&w, s->data, 4);
  memcpy(&h, s->data + 4, 4);
  if (w == 0 || h == 0 || s->len != 8 + (size_t)w * h * 4) return E_FAIL;
  MockImg *img = mock_img_new(w, h, s->data + 8);
  if (!img) return E_OUTOFMEMORY;
  IWICBitmapDecoder *d = (IWICBitmapDecoder *)calloc(1, sizeof(*d));
  if (!d) { img_release(img); return E_OUTOFMEMORY; }
  d->lpVtbl = &g_dec_vtbl;
  atomic_init(&d->ref, 1);
  d->frame = img;
  atomic_fetch_add(&g_live_com, 1);
  *out = d;
  return S_OK;
}
static HRESULT fac_from_mem(IWICImagingFactory *f, UINT w, UINT h, const WICPixelFormatGUID *fmt,
                            UINT stride, UINT buf_sz, BYTE *buf, IWICBitmap **out) {
  (void)f; (void)fmt;
  if (atomic_load(&g_fail_create_from_mem)) return E_FAIL;
  if (stride < w * 4 || buf_sz < stride * h || !buf) return E_INVALIDARG;
  MockImg *m = mock_img_new(w, h, buf);
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICBitmap *)m;
  return S_OK;
}
static HRESULT fac_from_hicon(IWICImagingFactory *f, HICON hicon, IWICBitmap **out) {
  (void)f;
  if (atomic_load(&g_fail_create_from_hicon) || !hicon) return E_FAIL;
  MockImg *m = mock_img_new((UINT)hicon->w, (UINT)hicon->h, hicon->bgra);
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICBitmap *)m;
  return S_OK;
}
static HRESULT fac_scaler(IWICImagingFactory *f, IWICBitmapScaler **out) {
  (void)f;
  if (atomic_load(&g_fail_create_scaler)) return E_FAIL;
  MockImg *m = mock_img_new(0, 0, NULL);
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICBitmapScaler *)m;
  return S_OK;
}
static HRESULT fac_conv(IWICImagingFactory *f, IWICFormatConverter **out) {
  (void)f;
  MockImg *m = mock_img_new(0, 0, NULL);
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICFormatConverter *)m;
  return S_OK;
}
static HRESULT fac_enc(IWICImagingFactory *f, const GUID *g, const GUID *v, IWICBitmapEncoder **out) {
  (void)f; (void)g; (void)v;
  IWICBitmapEncoder *e = (IWICBitmapEncoder *)calloc(1, sizeof(*e));
  if (!e) return E_OUTOFMEMORY;
  e->lpVtbl = &g_enc_vtbl;
  atomic_init(&e->ref, 1);
  atomic_fetch_add(&g_live_com, 1);
  *out = e;
  return S_OK;
}
static const IWICImagingFactoryVtbl g_fac_vtbl = {
  fac_release, fac_dec_stream, fac_from_mem, fac_from_hicon, fac_scaler, fac_conv, fac_enc
};

static HRESULT CoCreateInstance(REFCLSID clsid, void *outer, DWORD ctx, REFIID iid, void **out) {
  (void)outer; (void)ctx;
  if (memcmp(clsid, &CLSID_WICImagingFactory, sizeof(GUID)) == 0 &&
      memcmp(iid, &IID_IWICImagingFactory, sizeof(GUID)) == 0) {
    IWICImagingFactory *f = (IWICImagingFactory *)calloc(1, sizeof(*f));
    if (!f) return E_OUTOFMEMORY;
    f->lpVtbl = &g_fac_vtbl;
    atomic_init(&f->ref, 1);
    atomic_fetch_add(&g_live_com, 1);
    *out = f;
    return S_OK;
  }
  *out = NULL;
  return E_NOINTERFACE;
}

/* =========================================================================
 * Mock Windows Shell Registry (Files, Icons, UWP Assets, IAssocHandler)
 * ========================================================================= */
typedef struct {
  int kind; /* 0=none, 1=hbitmap(shell item), 2=hicon(SHDefExtractIcon/ExtractIconEx), 3=shgetfileinfo, 4=uwp_png */
  wchar_t path[256];
  int icon_idx;
  int w;
  int h;
  int bpp;
  uint8_t tl[4];     /* top-left BGRA */
  uint8_t center[4]; /* interior BGRA */
} MockAsset;

#define MAX_MOCK_ASSETS 256
static MockAsset g_assets[MAX_MOCK_ASSETS];
static int g_asset_count = 0;

static uint8_t *make_test_pixels(int w, int h, const uint8_t tl[4], const uint8_t center[4]) {
  size_t count = (size_t)w * (size_t)h;
  uint8_t *buf = (uint8_t *)malloc(count * 4);
  assert(buf != NULL);
  for (size_t i = 0; i < count; i++) {
    memcpy(buf + i * 4, center, 4);
  }
  memcpy(buf, tl, 4);
  return buf;
}

static const MockAsset *find_asset(const wchar_t *path, int kind, int idx, int match_idx) {
  for (int i = 0; i < g_asset_count; i++) {
    if (g_assets[i].kind == kind && lstrcmpiW(g_assets[i].path, path) == 0) {
      if (!match_idx || g_assets[i].icon_idx == idx) return &g_assets[i];
    }
  }
  return NULL;
}

static void maybe_wait_slow_gate(void) {
  pthread_mutex_lock(&g_slow_mu);
  if (g_slow_gate_enabled) {
    g_slow_worker_entered = 1;
    pthread_cond_broadcast(&g_slow_cv);
    while (!g_slow_worker_release) {
      pthread_cond_wait(&g_slow_cv, &g_slow_mu);
    }
  }
  pthread_mutex_unlock(&g_slow_mu);
}

/* Mock IShellItemImageFactory */
typedef struct IShellItemImageFactoryVtbl {
  ULONG (*Release)(IShellItemImageFactory *);
  HRESULT (*GetImage)(IShellItemImageFactory *, SIZE, SIIGBF, HBITMAP *);
} IShellItemImageFactoryVtbl;
struct IShellItemImageFactory {
  const IShellItemImageFactoryVtbl *lpVtbl;
  atomic_int ref;
  const MockAsset *asset;
};
#define IShellItemImageFactory_Release(x) ((x)->lpVtbl->Release(x))
#define IShellItemImageFactory_GetImage(x, s, f, b) ((x)->lpVtbl->GetImage(x, s, f, b))

static ULONG sif_release(IShellItemImageFactory *x) {
  int r = atomic_fetch_sub(&x->ref, 1) - 1;
  if (r == 0) {
    free(x);
    atomic_fetch_sub(&g_live_com, 1);
    return 0;
  }
  return (ULONG)r;
}
static HRESULT sif_get_image(IShellItemImageFactory *x, SIZE sz, SIIGBF flags, HBITMAP *out) {
  (void)sz;
  assert((flags & SIIGBF_ICONONLY) != 0);
  assert((flags & SIIGBF_BIGGERSIZEOK) != 0);
  if (atomic_load(&g_fail_get_image)) {
    *out = NULL;
    return E_FAIL;
  }
  uint8_t *px = make_test_pixels(x->asset->w, x->asset->h, x->asset->tl, x->asset->center);
  *out = mock_hbm_create(x->asset->w, x->asset->h, x->asset->bpp, px);
  free(px);
  return *out ? S_OK : E_OUTOFMEMORY;
}
static const IShellItemImageFactoryVtbl g_sif_vtbl = {sif_release, sif_get_image};

static HRESULT SHCreateItemFromParsingName(LPCWSTR path, void *bc, REFIID riid, void **out);

static HRESULT SHLoadIndirectString(LPCWSTR src, LPWSTR out, UINT cap, void **reserved) {
  (void)reserved;
  check_not_ui_thread();
  if (!src || !out || cap == 0) return E_INVALIDARG;
  if (wcscmp(src, L"@{Microsoft.Windows.Photos_1.0?ms-resource://Files/PhotosAppList.png}") == 0) {
    const wchar_t *resolved = L"C:\\WindowsApps\\Photos\\PhotosAppList.png";
    if (wcslen(resolved) + 1 > cap) return E_FAIL;
    wcscpy(out, resolved);
    return S_OK;
  }
  return E_FAIL;
}

static DWORD ExpandEnvironmentStringsW(LPCWSTR src, LPWSTR dst, DWORD cap) {
  if (!src || !dst || cap == 0) return 0;
  int forced = atomic_load(&g_expand_env_exact_len);
  if (forced > 0 && wcsncmp(src, L"%EXACT%", 7) == 0) {
    if ((DWORD)forced <= cap) {
      for (int i = 0; i < forced - 1; i++) dst[i] = L'x';
      dst[forced - 1] = L'\0';
      const wchar_t *prefix = L"C:\\Exact\\";
      if (forced > 16) memcpy(dst, prefix, wcslen(prefix) * sizeof(wchar_t));
    }
    return (DWORD)forced;
  }
  if (wcsncmp(src, L"%SystemRoot%", 12) == 0) {
    const wchar_t *prefix = L"C:\\Windows";
    size_t need = wcslen(prefix) + wcslen(src + 12) + 1;
    if (need > cap) return (DWORD)need;
    wcscpy(dst, prefix);
    wcscat(dst, src + 12);
    return (DWORD)need;
  }
  size_t need = wcslen(src) + 1;
  if (need <= cap) wcscpy(dst, src);
  return (DWORD)need;
}

static HRESULT SHCreateStreamOnFileEx(LPCWSTR path, DWORD mode, DWORD attrs, BOOL create, IStream *tmpl, IStream **out) {
  (void)mode; (void)attrs; (void)create; (void)tmpl;
  *out = NULL;
  check_not_ui_thread();
  const MockAsset *a = find_asset(path, 4, 0, 0);
  if (!a) return E_FAIL;
  atomic_fetch_add(&g_extract_calls, 1);
  uint8_t *px = make_test_pixels(a->w, a->h, a->tl, a->center);
  size_t total = 8 + (size_t)a->w * (size_t)a->h * 4;
  uint8_t *blob = (uint8_t *)malloc(total);
  if (!blob) { free(px); return E_OUTOFMEMORY; }
  uint32_t w = (uint32_t)a->w, h = (uint32_t)a->h;
  memcpy(blob, &w, 4);
  memcpy(blob + 4, &h, 4);
  memcpy(blob + 8, px, (size_t)w * h * 4);
  free(px);
  IStream *s = SHCreateMemStream(blob, (UINT)total);
  free(blob);
  if (!s) return E_OUTOFMEMORY;
  *out = s;
  return S_OK;
}

static HRESULT SHDefExtractIconW(LPCWSTR path, int idx, UINT flags, HICON *large, HICON *small, UINT sz) {
  (void)flags; (void)small; (void)sz;
  if (large) *large = NULL;
  check_not_ui_thread();
  const MockAsset *a = find_asset(path, 2, idx, 1);
  if (!a || !large) return S_FALSE;
  atomic_fetch_add(&g_extract_calls, 1);
  uint8_t *px = make_test_pixels(a->w, a->h, a->tl, a->center);
  *large = mock_hicon_create(a->w, a->h, px);
  free(px);
  return *large ? S_OK : E_OUTOFMEMORY;
}

static UINT ExtractIconExW(LPCWSTR path, int idx, HICON *large, HICON *small, UINT n) {
  (void)small; (void)n;
  if (large) *large = NULL;
  check_not_ui_thread();
  if (atomic_load(&g_extract_icon_ex_return_uint_max)) {
    /* Simulate Win32 UINT_MAX error return (even if a stale/bogus HICON pointer were present). */
    if (large) {
      uint8_t px[16] = {0};
      *large = mock_hicon_create(2, 2, px);
    }
    return UINT_MAX;
  }
  if (wcsncmp(path, L"C:\\Exact\\", 9) == 0) {
    /* Exact-4096 ExpandEnvironmentStringsW test asset. */
    uint8_t tl[4] = {0, 0, 0, 0};
    uint8_t mid[4] = {0xAA, 0xBB, 0xCC, 0xFF};
    uint8_t *px = make_test_pixels(32, 32, tl, mid);
    *large = mock_hicon_create(32, 32, px);
    free(px);
    return *large ? 1 : 0;
  }
  const MockAsset *a = find_asset(path, 2, idx, 1);
  if (!a || !large) return 0;
  uint8_t *px = make_test_pixels(a->w, a->h, a->tl, a->center);
  *large = mock_hicon_create(a->w, a->h, px);
  free(px);
  return *large ? 1 : 0;
}

static DWORD GetFileAttributesW(LPCWSTR path) {
  for (int i = 0; i < g_asset_count; i++) {
    if (lstrcmpiW(g_assets[i].path, path) == 0) return 0x20;
  }
  return INVALID_FILE_ATTRIBUTES;
}

static DWORD_PTR SHGetFileInfoW(LPCWSTR path, DWORD attr, SHFILEINFOW *sfi, UINT cb, UINT flags) {
  (void)attr; (void)cb; (void)flags;
  check_not_ui_thread();
  if (!sfi) return 0;
  memset(sfi, 0, sizeof(*sfi));
  const MockAsset *a = find_asset(path, 3, 0, 0);
  if (!a) return 0;
  atomic_fetch_add(&g_extract_calls, 1);
  uint8_t *px = make_test_pixels(a->w, a->h, a->tl, a->center);
  sfi->hIcon = mock_hicon_create(a->w, a->h, px);
  free(px);
  return sfi->hIcon ? 1 : 0;
}

/* Mock IAssocHandler & IEnumAssocHandlers for ow_list_any prewarm test */
typedef struct {
  wchar_t exe[256];
  wchar_t ui_name[128];
  wchar_t icon_path[256];
  int icon_idx;
  int has_icon_loc;
} MockHandlerDesc;

static MockHandlerDesc g_mock_handlers[8];
static int g_mock_handler_count = 0;

typedef struct IAssocHandlerVtbl {
  ULONG (*Release)(IAssocHandler *);
  HRESULT (*GetName)(IAssocHandler *, LPWSTR *);
  HRESULT (*GetUIName)(IAssocHandler *, LPWSTR *);
  HRESULT (*GetIconLocation)(IAssocHandler *, LPWSTR *, int *);
  HRESULT (*Invoke)(IAssocHandler *, IDataObject *);
} IAssocHandlerVtbl;
struct IAssocHandler {
  const IAssocHandlerVtbl *lpVtbl;
  atomic_int ref;
  const MockHandlerDesc *desc;
};
#define IAssocHandler_Release(h) ((h)->lpVtbl->Release(h))
#define IAssocHandler_GetName(h, p) ((h)->lpVtbl->GetName(h, p))
#define IAssocHandler_GetUIName(h, p) ((h)->lpVtbl->GetUIName(h, p))
#define IAssocHandler_GetIconLocation(h, p, i) ((h)->lpVtbl->GetIconLocation(h, p, i))
#define IAssocHandler_Invoke(h, d) ((h)->lpVtbl->Invoke(h, d))

static ULONG ah_release(IAssocHandler *h) {
  int r = atomic_fetch_sub(&h->ref, 1) - 1;
  if (r == 0) { free(h); atomic_fetch_sub(&g_live_com, 1); return 0; }
  return (ULONG)r;
}
static HRESULT ah_name(IAssocHandler *h, LPWSTR *out) { *out = mock_cotask_wcsdup(h->desc->exe); return *out ? S_OK : E_OUTOFMEMORY; }
static HRESULT ah_ui(IAssocHandler *h, LPWSTR *out) { *out = mock_cotask_wcsdup(h->desc->ui_name); return *out ? S_OK : E_OUTOFMEMORY; }
static HRESULT ah_icon(IAssocHandler *h, LPWSTR *out, int *idx) {
  /* P1-2 invariant: IAssocHandler::GetIconLocation must NEVER be called on the UI thread! */
  check_not_ui_thread();
  atomic_fetch_add(&g_get_icon_loc_calls, 1);
  if (!h->desc->has_icon_loc) { *out = NULL; *idx = 0; return E_FAIL; }
  *out = mock_cotask_wcsdup(h->desc->icon_path);
  *idx = h->desc->icon_idx;
  return *out ? S_OK : E_OUTOFMEMORY;
}
static wchar_t g_last_invoked_exe[256] = {0};
static atomic_int g_invoke_calls = 0;

static HRESULT ah_invoke(IAssocHandler *h, IDataObject *d) {
  (void)d;
  wcsncpy(g_last_invoked_exe, h->desc->exe, 255);
  g_last_invoked_exe[255] = L'\0';
  atomic_fetch_add(&g_invoke_calls, 1);
  return S_OK;
}
static const IAssocHandlerVtbl g_ah_vtbl = {ah_release, ah_name, ah_ui, ah_icon, ah_invoke};

typedef struct IEnumAssocHandlersVtbl {
  ULONG (*Release)(IEnumAssocHandlers *);
  HRESULT (*Next)(IEnumAssocHandlers *, ULONG, IAssocHandler **, ULONG *);
} IEnumAssocHandlersVtbl;
struct IEnumAssocHandlers {
  const IEnumAssocHandlersVtbl *lpVtbl;
  atomic_int ref;
  int cursor;
};
#define IEnumAssocHandlers_Release(e) ((e)->lpVtbl->Release(e))
#define IEnumAssocHandlers_Next(e, c, a, g) ((e)->lpVtbl->Next(e, c, a, g))

static ULONG eh_release(IEnumAssocHandlers *e) {
  int r = atomic_fetch_sub(&e->ref, 1) - 1;
  if (r == 0) { free(e); atomic_fetch_sub(&g_live_com, 1); return 0; }
  return (ULONG)r;
}
static HRESULT eh_next(IEnumAssocHandlers *e, ULONG celt, IAssocHandler **rgelt, ULONG *fetched) {
  (void)celt;
  if (e->cursor >= g_mock_handler_count) {
    if (fetched) *fetched = 0;
    return S_FALSE;
  }
  IAssocHandler *h = (IAssocHandler *)calloc(1, sizeof(*h));
  if (!h) return E_OUTOFMEMORY;
  h->lpVtbl = &g_ah_vtbl;
  atomic_init(&h->ref, 1);
  h->desc = &g_mock_handlers[e->cursor++];
  atomic_fetch_add(&g_live_com, 1);
  *rgelt = h;
  if (fetched) *fetched = 1;
  return S_OK;
}
static const IEnumAssocHandlersVtbl g_eh_vtbl = {eh_release, eh_next};

/* Minimal stubs for IShellItem / IDataObject referenced by ow_open */
typedef struct IShellItemVtbl {
  ULONG (*Release)(IShellItem *);
  HRESULT (*BindToHandler)(IShellItem *, void *, const GUID *, REFIID, void **);
} IShellItemVtbl;
struct IShellItem {
  const IShellItemVtbl *lpVtbl;
  atomic_int ref;
};
#define IShellItem_Release(i) ((i)->lpVtbl->Release(i))
#define IShellItem_BindToHandler(i, b, g, r, o) ((i)->lpVtbl->BindToHandler(i, b, g, r, o))
typedef struct IDataObjectVtbl { ULONG (*Release)(IDataObject *); } IDataObjectVtbl;
struct IDataObject {
  const IDataObjectVtbl *lpVtbl;
  atomic_int ref;
};
#define IDataObject_Release(d) ((d)->lpVtbl->Release(d))

static ULONG do_release(IDataObject *d) {
  int r = atomic_fetch_sub(&d->ref, 1) - 1;
  if (r == 0) { free(d); atomic_fetch_sub(&g_live_com, 1); return 0; }
  return (ULONG)r;
}
static const IDataObjectVtbl g_do_vtbl = {do_release};

static ULONG si_release(IShellItem *i) {
  int r = atomic_fetch_sub(&i->ref, 1) - 1;
  if (r == 0) { free(i); atomic_fetch_sub(&g_live_com, 1); return 0; }
  return (ULONG)r;
}
static HRESULT si_bind(IShellItem *i, void *bc, const GUID *bhid, REFIID riid, void **out) {
  (void)i; (void)bc; (void)bhid;
  if (memcmp(riid, &IID_IDataObject, sizeof(GUID)) != 0) return E_NOINTERFACE;
  IDataObject *d = (IDataObject *)calloc(1, sizeof(*d));
  if (!d) return E_OUTOFMEMORY;
  d->lpVtbl = &g_do_vtbl;
  atomic_init(&d->ref, 1);
  atomic_fetch_add(&g_live_com, 1);
  *out = d;
  return S_OK;
}
static const IShellItemVtbl g_si_vtbl = {si_release, si_bind};

static HRESULT SHCreateItemFromParsingName(LPCWSTR path, void *bc, REFIID riid, void **out) {
  (void)bc;
  *out = NULL;
  if (memcmp(riid, &IID_IShellItem, sizeof(GUID)) == 0) {
    IShellItem *item = (IShellItem *)calloc(1, sizeof(*item));
    if (!item) return E_OUTOFMEMORY;
    item->lpVtbl = &g_si_vtbl;
    atomic_init(&item->ref, 1);
    atomic_fetch_add(&g_live_com, 1);
    *out = item;
    return S_OK;
  }
  check_not_ui_thread();
  if (memcmp(riid, &IID_IShellItemImageFactory, sizeof(GUID)) != 0) return E_NOINTERFACE;
  atomic_fetch_add(&g_extract_calls, 1);
  maybe_wait_slow_gate();
  const MockAsset *a = find_asset(path, 1, 0, 0);
  if (!a) return E_FAIL;
  IShellItemImageFactory *f = (IShellItemImageFactory *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->lpVtbl = &g_sif_vtbl;
  atomic_init(&f->ref, 1);
  f->asset = a;
  atomic_fetch_add(&g_live_com, 1);
  *out = f;
  return S_OK;
}

static HRESULT AssocQueryStringW(DWORD f, DWORD s, LPCWSTR ext, LPCWSTR verb, LPWSTR out, DWORD *cap) {
  (void)f; (void)s; (void)ext; (void)verb; (void)out; (void)cap; return E_FAIL;
}
static HRESULT SHAssocEnumHandlers(LPCWSTR ext, DWORD filter, IEnumAssocHandlers **out) {
  (void)ext; (void)filter;
  IEnumAssocHandlers *e = (IEnumAssocHandlers *)calloc(1, sizeof(*e));
  if (!e) return E_OUTOFMEMORY;
  e->lpVtbl = &g_eh_vtbl;
  atomic_init(&e->ref, 1);
  atomic_fetch_add(&g_live_com, 1);
  *out = e;
  return S_OK;
}

/* Pull in the real open_with.c (which includes win_shell_image.h and win_wic.h)! */
#include "open_with.c"

/* =========================================================================
 * Test Helpers: Deterministic Drain, Reset, PNG Inspection, Zero-Leak Assert
 * ========================================================================= */
static void ow_test_drain_queue(void) {
  AcquireSRWLockExclusive(&ow_icon_lock);
  while (ow_icon_q_count > 0 || ow_icon_inflight > 0) {
    SleepConditionVariableSRW(&ow_icon_done_cv, &ow_icon_lock, 50, 0);
  }
  ReleaseSRWLockExclusive(&ow_icon_lock);
}

static void ow_test_stop_and_reset(void) {
  AcquireSRWLockExclusive(&ow_icon_lock);
  ow_icon_stopping = 1;
  if (ow_icon_wake_ev) SetEvent(ow_icon_wake_ev);
  WakeAllConditionVariable(&ow_icon_cv);
  while (ow_icon_workers > 0 || ow_icon_live_threads > 0) {
    SleepConditionVariableSRW(&ow_icon_done_cv, &ow_icon_lock, 50, 0);
  }
  for (int i = 0; i < OW_ICON_CACHE_CAP; i++) {
    free(ow_icon_cache[i].app_id);
    free(ow_icon_cache[i].png);
    memset(&ow_icon_cache[i], 0, sizeof(ow_icon_entry));
  }
  for (int i = 0; i < OW_ICON_LOC_CAP; i++) {
    free(ow_icon_locs[i].app_id);
    free(ow_icon_locs[i].icon_path);
    memset(&ow_icon_locs[i], 0, sizeof(ow_icon_loc));
  }
  for (int i = 0; i < OW_ICON_QUEUE_CAP; i++) {
    free(ow_icon_queue[i].app_id);
    free(ow_icon_queue[i].ext);
    free(ow_icon_queue[i].icon_path);
    memset(&ow_icon_queue[i], 0, sizeof(ow_icon_req));
  }
  if (ow_icon_wake_ev) {
    CloseHandle(ow_icon_wake_ev);
    ow_icon_wake_ev = NULL;
  }
  ow_icon_q_head = 0;
  ow_icon_q_count = 0;
  ow_icon_inflight = 0;
  ow_icon_stopping = 0;
  ow_icon_clock = 0;
  ow_icon_rev = 0;
  ReleaseSRWLockExclusive(&ow_icon_lock);

  g_asset_count = 0;
  g_mock_handler_count = 0;
  atomic_store(&g_extract_calls, 0);
  atomic_store(&g_get_icon_loc_calls, 0);
  atomic_store(&g_fail_coinit, 0);
  atomic_store(&g_fail_create_thread_once, 0);
  atomic_store(&g_com_changed_mode, 0);
  atomic_store(&g_fail_get_image, 0);
  atomic_store(&g_fail_get_dibits, 0);
  atomic_store(&g_fail_create_from_mem, 0);
  atomic_store(&g_fail_create_from_hicon, 0);
  atomic_store(&g_fail_create_scaler, 0);
  atomic_store(&g_fail_encode, 0);
  atomic_store(&g_png_extra_pad, 0);
  atomic_store(&g_sta_msg_pending, 0);
  atomic_store(&g_sta_msg_dispatched, 0);
  atomic_store(&g_extract_icon_ex_return_uint_max, 0);
  atomic_store(&g_expand_env_exact_len, 0);
  atomic_store(&g_invoke_calls, 0);
  g_last_invoked_exe[0] = L'\0';
}

static void assert_zero_leaks(const char *tag) {
  int com = atomic_load(&g_live_com);
  int hbm = atomic_load(&g_live_hbm);
  int hicon = atomic_load(&g_live_hicon);
  int hdc = atomic_load(&g_live_hdc);
  int cotask = atomic_load(&g_live_cotaskmem);
  int ev = atomic_load(&g_live_events);
  int uninit_err = atomic_load(&g_com_uninit_underflow);
  int ui_err = atomic_load(&g_ui_thread_violation);
  if (com || hbm || hicon || hdc || cotask || ev || uninit_err || ui_err) {
    fprintf(stderr, "LEAK/INVARIANT FAIL [%s]: com=%d hbm=%d hicon=%d hdc=%d cotask=%d ev=%d uninit_err=%d ui_err=%d\n",
            tag, com, hbm, hicon, hdc, cotask, ev, uninit_err, ui_err);
    abort();
  }
}

static uint32_t read_be32(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void assert_valid_png_48(const void *buf, int64_t len, const uint8_t expect_tl[4], const uint8_t expect_center[4]) {
  assert(buf != NULL && len >= 53);
  const uint8_t *b = (const uint8_t *)buf;
  assert(memcmp(b, "\x89PNG\r\n\x1a\n", 8) == 0);
  assert(read_be32(b + 16) == 48U);
  assert(read_be32(b + 20) == 48U);
  assert(memcmp(b + 37, "cpIx", 4) == 0);
  if (expect_tl) assert(memcmp(b + 41, expect_tl, 4) == 0);
  if (expect_center) assert(memcmp(b + 45, expect_center, 4) == 0);
}

static void add_asset(int kind, const wchar_t *path, int idx, int w, int h, int bpp,
                      const uint8_t tl[4], const uint8_t center[4]) {
  assert(g_asset_count < MAX_MOCK_ASSETS);
  MockAsset *a = &g_assets[g_asset_count++];
  a->kind = kind;
  wcscpy(a->path, path);
  a->icon_idx = idx;
  a->w = w;
  a->h = h;
  a->bpp = bpp;
  memcpy(a->tl, tl, 4);
  memcpy(a->center, center, 4);
}

/* =========================================================================
 * Unit Tests
 * ========================================================================= */

static void test_hbitmap_alpha_distinction_and_scaling(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 0);

  IWICImagingFactory *fac = NULL;
  assert(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL);

  /* 1) 32bpp DIB with valid alpha: transparent corner (A=0) preserved, opaque center (A=255) preserved. */
  uint8_t tl_trans[4] = {0x00, 0x00, 0x00, 0x00};
  uint8_t mid_alpha[4] = {0x10, 0x20, 0x30, 0x80};
  uint8_t *px1 = make_test_pixels(48, 48, tl_trans, mid_alpha);
  HBITMAP hbm1 = mock_hbm_create(48, 48, 32, px1);
  free(px1);
  void *png = NULL;
  int64_t len = 0;
  assert(comma_win_hbitmap_to_png(fac, hbm1, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, tl_trans, mid_alpha);
  free(png);
  DeleteObject(hbm1);

  /* 2) 32bpp opaque DIB where every pixel has A==0: promoted to A=0xFF (not invisible/transparent!). */
  uint8_t tl_zero_a[4] = {0x11, 0x22, 0x33, 0x00};
  uint8_t mid_zero_a[4] = {0x44, 0x55, 0x66, 0x00};
  uint8_t expect_tl_opaque[4] = {0x11, 0x22, 0x33, 0xFF};
  uint8_t expect_mid_opaque[4] = {0x44, 0x55, 0x66, 0xFF};
  uint8_t *px2 = make_test_pixels(48, 48, tl_zero_a, mid_zero_a);
  HBITMAP hbm2 = mock_hbm_create(48, 48, 32, px2);
  free(px2);
  assert(comma_win_hbitmap_to_png(fac, hbm2, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, expect_tl_opaque, expect_mid_opaque);
  free(png);
  DeleteObject(hbm2);

  /* 3) 24bpp opaque bitmap (<32bpp) non-48x48 (256x256 downscaled to 48x48): promoted to A=0xFF. */
  uint8_t *px3 = make_test_pixels(256, 256, tl_zero_a, mid_zero_a);
  HBITMAP hbm3 = mock_hbm_create(256, 256, 24, px3);
  free(px3);
  assert(comma_win_hbitmap_to_png(fac, hbm3, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, expect_tl_opaque, expect_mid_opaque);
  free(png);
  DeleteObject(hbm3);

  /* 4) Non-square 16x32 upscaled to 48x48 preserving alpha. */
  uint8_t *px4 = make_test_pixels(16, 32, tl_trans, mid_alpha);
  HBITMAP hbm4 = mock_hbm_create(16, 32, 32, px4);
  free(px4);
  assert(comma_win_hbitmap_to_png(fac, hbm4, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, tl_trans, mid_alpha);
  free(png);
  DeleteObject(hbm4);

  IWICImagingFactory_Release(fac);
  assert_zero_leaks("hbitmap_alpha_and_scaling");
}

static void test_hicon_scaling_and_byte_cap(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 0);

  IWICImagingFactory *fac = NULL;
  assert(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL);

  /* Non-48x48 (32x32) HICON with alpha mask -> scaled to 48x48 preserving alpha. */
  uint8_t tl[4] = {0x00, 0x00, 0x00, 0x00};
  uint8_t mid[4] = {0xAA, 0xBB, 0xCC, 0xFF};
  uint8_t *px = make_test_pixels(32, 32, tl, mid);
  HICON hi = mock_hicon_create(32, 32, px);
  free(px);
  void *png = NULL;
  int64_t len = 0;
  assert(comma_win_hicon_to_png(fac, hi, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, tl, mid);
  free(png);

  /* Oversized PNG (> 32768 bytes) rejected cleanly with NULL + 0 and zero leaks. */
  atomic_store(&g_png_extra_pad, 40000);
  len = 999;
  assert(comma_win_hicon_to_png(fac, hi, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  assert(png == NULL && len == 0);
  atomic_store(&g_png_extra_pad, 0);

  DestroyIcon(hi);
  IWICImagingFactory_Release(fac);
  assert_zero_leaks("hicon_scaling_and_cap");
}

static void test_failure_paths_zero_leaks(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 0);

  IWICImagingFactory *fac = NULL;
  assert(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid[4] = {1, 2, 3, 255};
  add_asset(1, L"C:\\Apps\\fail_shell.exe", 0, 64, 64, 32, tl, mid);
  add_asset(2, L"C:\\Apps\\fail_hicon.dll", -101, 32, 32, 32, tl, mid);

  void *png = NULL;
  int64_t len = 0;

  /* GetImage failure */
  atomic_store(&g_fail_get_image, 1);
  assert(comma_win_shell_item_icon_png(fac, L"C:\\Apps\\fail_shell.exe", 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  assert(png == NULL && len == 0);
  atomic_store(&g_fail_get_image, 0);

  /* GetDIBits failure */
  atomic_store(&g_fail_get_dibits, 1);
  assert(comma_win_shell_item_icon_png(fac, L"C:\\Apps\\fail_shell.exe", 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  atomic_store(&g_fail_get_dibits, 0);

  /* CreateBitmapFromMemory failure */
  atomic_store(&g_fail_create_from_mem, 1);
  assert(comma_win_shell_item_icon_png(fac, L"C:\\Apps\\fail_shell.exe", 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  atomic_store(&g_fail_create_from_mem, 0);

  /* CreateBitmapScaler failure */
  atomic_store(&g_fail_create_scaler, 1);
  assert(comma_win_shell_item_icon_png(fac, L"C:\\Apps\\fail_shell.exe", 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  atomic_store(&g_fail_create_scaler, 0);

  /* Encode failure */
  atomic_store(&g_fail_encode, 1);
  assert(comma_win_shell_item_icon_png(fac, L"C:\\Apps\\fail_shell.exe", 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  atomic_store(&g_fail_encode, 0);

  /* CreateBitmapFromHICON failure */
  atomic_store(&g_fail_create_from_hicon, 1);
  assert(comma_win_icon_location_png(fac, L"C:\\Apps\\fail_hicon.dll", -101, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  atomic_store(&g_fail_create_from_hicon, 0);

  /* COM STA guard with RPC_E_CHANGED_MODE must succeed without calling CoUninitialize */
  comma_win_sta_guard g;
  atomic_store(&g_com_changed_mode, 1);
  assert(comma_win_sta_enter(&g) == 1 && g.ready == 1 && g.initialized == 0);
  comma_win_sta_leave(&g);
  atomic_store(&g_com_changed_mode, 0);

  IWICImagingFactory_Release(fac);
  assert_zero_leaks("failure_paths");
}

static void test_ui_nonblocking_dedup_and_cache_hit(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid[4] = {0x20, 0x40, 0x60, 0xFF};
  add_asset(1, L"C:\\Apps\\Code.exe", 0, 64, 64, 32, tl, mid);

  /* Hold worker inside Shell COM extraction so we prove UI thread returns immediately without blocking! */
  pthread_mutex_lock(&g_slow_mu);
  g_slow_gate_enabled = 1;
  g_slow_worker_entered = 0;
  g_slow_worker_release = 0;
  pthread_mutex_unlock(&g_slow_mu);

  int64_t len = -1;
  /* First UI call: cache miss -> enqueues non-blockingly and returns NULL immediately. */
  void *p1 = comma_open_with_icon("C:\\Apps\\Code.exe", &len);
  assert(p1 == NULL && len == 0);

  /* Wait for background worker to enter slow extraction. */
  pthread_mutex_lock(&g_slow_mu);
  while (!g_slow_worker_entered) pthread_cond_wait(&g_slow_cv, &g_slow_mu);
  pthread_mutex_unlock(&g_slow_mu);

  /* Repeated UI calls while worker is in-flight (different ASCII casing too!) must return NULL
   * immediately and MUST NOT enqueue duplicates! */
  for (int i = 0; i < 8; i++) {
    void *p = comma_open_with_icon(i % 2 == 0 ? "C:\\Apps\\Code.exe" : "c:\\apps\\code.exe", &len);
    assert(p == NULL && len == 0);
  }

  /* Release worker and drain. */
  pthread_mutex_lock(&g_slow_mu);
  g_slow_worker_release = 1;
  g_slow_gate_enabled = 0;
  pthread_cond_broadcast(&g_slow_cv);
  pthread_mutex_unlock(&g_slow_mu);
  ow_test_drain_queue();

  /* Exactly ONE extraction happened despite 9 UI calls! */
  assert(atomic_load(&g_extract_calls) == 1);

  /* Subsequent UI calls hit positive memory cache (case-insensitive ASCII key). */
  void *hit = comma_open_with_icon("c:\\apps\\code.exe", &len);
  assert_valid_png_48(hit, len, tl, mid);
  comma_open_with_free(hit);
  assert(atomic_load(&g_extract_calls) == 1);

  ow_test_stop_and_reset();
  assert_zero_leaks("ui_nonblocking_dedup");
}

static void test_negative_cache_and_uwp_assoc_prewarm(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  /* Missing path: first lookup enqueues, worker fails -> negative cached; subsequent lookups do NOT re-extract. */
  int64_t len = -1;
  assert(comma_open_with_icon("C:\\Apps\\DoesNotExist.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();
  int calls_after_first = atomic_load(&g_extract_calls);
  assert(calls_after_first == 1);

  for (int i = 0; i < 5; i++) {
    assert(comma_open_with_icon("C:\\Apps\\DoesNotExist.exe", &len) == NULL && len == 0);
  }
  ow_test_drain_queue();
  assert(atomic_load(&g_extract_calls) == calls_after_first);

  /* UWP Photos app looked up BEFORE ow_list_any -> fails & negative-caches. Then ow_list_any runs,
   * discovers IAssocHandler::GetIconLocation -> @{Microsoft.Windows.Photos_1.0?...}, drops the stale
   * negative entry, and prewarms the real 48x48 PNG asset! */
  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid_uwp[4] = {0x99, 0x77, 0x55, 0xFF};
  uint8_t mid_dll[4] = {0x12, 0x34, 0x56, 0xFF};
  add_asset(4, L"C:\\WindowsApps\\Photos\\PhotosAppList.png", 0, 96, 96, 32, tl, mid_uwp);
  add_asset(2, L"C:\\Windows\\System32\\imageres.dll", -102, 32, 32, 32, tl, mid_dll);

  assert(comma_open_with_icon("Microsoft.Windows.Photos", &len) == NULL && len == 0);
  ow_test_drain_queue();
  assert(comma_open_with_icon("Microsoft.Windows.Photos", &len) == NULL && len == 0);

  g_mock_handler_count = 2;
  wcscpy(g_mock_handlers[0].exe, L"Microsoft.Windows.Photos");
  wcscpy(g_mock_handlers[0].ui_name, L"Photos");
  wcscpy(g_mock_handlers[0].icon_path, L"@{Microsoft.Windows.Photos_1.0?ms-resource://Files/PhotosAppList.png}");
  g_mock_handlers[0].icon_idx = 0;
  g_mock_handlers[0].has_icon_loc = 1;

  wcscpy(g_mock_handlers[1].exe, L"C:\\Apps\\LegacyViewer.exe");
  wcscpy(g_mock_handlers[1].ui_name, L"Legacy Viewer");
  wcscpy(g_mock_handlers[1].icon_path, L"%SystemRoot%\\System32\\imageres.dll");
  g_mock_handlers[1].icon_idx = -102;
  g_mock_handlers[1].has_icon_loc = 1;

  /* comma_open_with_apps enumerates handlers and submits non-blocking icon prewarm! */
  int64_t apps_len = 0;
  char *apps = comma_open_with_apps("photo.png", 0, &apps_len);
  assert(apps != NULL && apps_len > 0);
  assert(strstr(apps, "Microsoft.Windows.Photos\tPhotos\t0\n") != NULL);
  assert(strstr(apps, "C:\\Apps\\LegacyViewer.exe\tLegacy Viewer\t0\n") != NULL);
  comma_open_with_free(apps);

  ow_test_drain_queue();

  void *uwp_png = comma_open_with_icon("Microsoft.Windows.Photos", &len);
  assert_valid_png_48(uwp_png, len, tl, mid_uwp);
  comma_open_with_free(uwp_png);

  void *dll_png = comma_open_with_icon("C:\\Apps\\LegacyViewer.exe", &len);
  assert_valid_png_48(dll_png, len, tl, mid_dll);
  comma_open_with_free(dll_png);

  ow_test_stop_and_reset();
  assert_zero_leaks("negative_cache_and_uwp_prewarm");
}

static void test_bounded_cache_lru_eviction(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  int total = OW_ICON_CACHE_CAP + 20;
  for (int i = 0; i < total; i++) {
    wchar_t wpath[256];
    swprintf(wpath, 256, L"C:\\Apps\\App_%03d.exe", i);
    uint8_t mid[4] = {(uint8_t)(i & 0xFF), 0x80, 0x40, 0xFF};
    add_asset(1, wpath, 0, 48, 48, 32, tl, mid);
  }

  /* Workers can finish out of order. Cache App_001 first and App_000 second so both start out old. */
  int64_t len = 0;
  assert(comma_open_with_icon("C:\\Apps\\App_001.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();
  assert(comma_open_with_icon("C:\\Apps\\App_000.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();

  /* Fill the rest in batches smaller than the queue. */
  for (int i = 2; i < OW_ICON_CACHE_CAP; i++) {
    char path[256];
    snprintf(path, sizeof(path), "C:\\Apps\\App_%03d.exe", i);
    assert(comma_open_with_icon(path, &len) == NULL);
    if ((i + 1) % 32 == 0) ow_test_drain_queue();
  }
  ow_test_drain_queue();

  /* A cache hit moves App_000 out of the eviction set. App_001 stays the oldest. */
  void *keep0 = comma_open_with_icon("C:\\Apps\\App_000.exe", &len);
  assert(keep0 != NULL && len > 0);
  comma_open_with_free(keep0);

  /* Insert 20 more entries to force eviction. */
  for (int i = OW_ICON_CACHE_CAP; i < total; i++) {
    char path[256];
    snprintf(path, sizeof(path), "C:\\Apps\\App_%03d.exe", i);
    assert(comma_open_with_icon(path, &len) == NULL);
  }
  ow_test_drain_queue();
  assert(comma_open_with_icon_rev() == total);

  /* App_000 must still be in cache (immediate hit without re-extraction). */
  int calls_before = atomic_load(&g_extract_calls);
  void *still0 = comma_open_with_icon("C:\\Apps\\App_000.exe", &len);
  assert(still0 != NULL && len > 0);
  comma_open_with_free(still0);
  assert(atomic_load(&g_extract_calls) == calls_before);

  /* App_001 must have been evicted (immediate miss -> triggers re-extraction). */
  assert(comma_open_with_icon("C:\\Apps\\App_001.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();
  assert(atomic_load(&g_extract_calls) == calls_before + 1);

  ow_test_stop_and_reset();
  assert_zero_leaks("bounded_cache_lru");
}

static void test_invalid_inputs_and_worker_coinit_failure(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  int64_t len = 123;
  assert(comma_open_with_icon("C:\\Apps\\x.exe", NULL) == NULL);
  assert(comma_open_with_icon(NULL, &len) == NULL && len == 0);
  assert(comma_open_with_icon("", &len) == NULL && len == 0);

  /* Invalid UTF-8 sequences: stray continuation, overlong 2-byte, UTF-16 surrogate, > U+10FFFF, truncated */
  const char *bad_utf8[] = {
    "\x80",
    "\xC0\xAF",
    "\xED\xA0\x80",
    "\xF4\x90\x80\x80",
    "C:\\Apps\\\xE2\x82",
    "\xFF\xFE"
  };
  for (size_t i = 0; i < sizeof(bad_utf8) / sizeof(bad_utf8[0]); i++) {
    len = 99;
    assert(comma_open_with_icon(bad_utf8[i], &len) == NULL && len == 0);
  }

  /* Overlong key (> OW_ICON_KEY_MAX_LEN) rejected safely */
  char huge[OW_ICON_KEY_MAX_LEN + 32];
  memset(huge, 'a', sizeof(huge) - 1);
  huge[sizeof(huge) - 1] = 0;
  len = 99;
  assert(comma_open_with_icon(huge, &len) == NULL && len == 0);
  assert(atomic_load(&g_extract_calls) == 0);

  /* Worker CoInitializeEx failure drops queued items cleanly with zero leaks. */
  atomic_store(&g_fail_coinit, 1);
  assert(comma_open_with_icon("C:\\Apps\\transient_fail.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();

  ow_test_stop_and_reset();
  assert_zero_leaks("invalid_inputs_and_coinit_failure");
}

static void test_p1_2_no_ui_get_icon_location_and_ow_listed_no_prewarm(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid[4] = {0x33, 0x66, 0x99, 0xFF};
  add_asset(2, L"C:\\Windows\\System32\\imageres.dll", -55, 32, 32, 32, tl, mid);

  g_mock_handler_count = 1;
  wcscpy(g_mock_handlers[0].exe, L"C:\\Apps\\Reader.exe");
  wcscpy(g_mock_handlers[0].ui_name, L"Reader");
  wcscpy(g_mock_handlers[0].icon_path, L"%SystemRoot%\\System32\\imageres.dll");
  g_mock_handlers[0].icon_idx = -55;
  g_mock_handlers[0].has_icon_loc = 1;

  /* 1) comma_open_with_listed (validation path used by ow_open) must NOT prewarm or call GetIconLocation. */
  assert(comma_open_with_listed("C:\\Users\\lin\\Downloads\\doc.pdf", "C:\\Apps\\Reader.exe") == 1);
  ow_test_drain_queue();
  assert(atomic_load(&g_get_icon_loc_calls) == 0);
  assert(atomic_load(&g_extract_calls) == 0);
  assert(comma_open_with_icon_rev() == 0);
  assert(comma_open_with_icon_pending() == 0);

  /* 2) comma_open_with_apps lists handlers on UI thread with ZERO UI-thread GetIconLocation calls;
   *    background STA worker resolves GetIconLocation, decodes PNG, and advances icon_rev. */
  int64_t apps_len = 0;
  char *apps = comma_open_with_apps("doc.pdf", 0, &apps_len);
  assert(apps != NULL && apps_len > 0);
  comma_open_with_free(apps);
  ow_test_drain_queue();

  assert(atomic_load(&g_ui_thread_violation) == 0);
  assert(atomic_load(&g_get_icon_loc_calls) >= 1);
  assert(comma_open_with_icon_rev() == 1);
  assert(comma_open_with_icon_pending() == 0);

  int64_t len = 0;
  void *png = comma_open_with_icon("C:\\Apps\\Reader.exe", &len);
  assert_valid_png_48(png, len, tl, mid);
  comma_open_with_free(png);

  /* 3) Repeated comma_open_with_apps on hot cache triggers ZERO additional background extraction. */
  int loc_calls_before = atomic_load(&g_get_icon_loc_calls);
  int ext_calls_before = atomic_load(&g_extract_calls);
  apps = comma_open_with_apps("doc.pdf", 0, &apps_len);
  comma_open_with_free(apps);
  ow_test_drain_queue();
  assert(atomic_load(&g_get_icon_loc_calls) == loc_calls_before);
  assert(atomic_load(&g_extract_calls) == ext_calls_before);

  ow_test_stop_and_reset();
  assert_zero_leaks("p1_2_no_ui_get_icon_location_and_no_prewarm");
}

static void test_p2_1_create_thread_failure_recovery(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid[4] = {0x44, 0x88, 0xCC, 0xFF};
  add_asset(1, L"C:\\Apps\\RetryMe.exe", 0, 48, 48, 32, tl, mid);

  /* Inject single CreateThread failure: queue must drain cleanly (no stranded entry). */
  atomic_store(&g_fail_create_thread_once, 1);
  int64_t len = 0;
  assert(comma_open_with_icon("C:\\Apps\\RetryMe.exe", &len) == NULL && len == 0);
  assert(comma_open_with_icon_pending() == 0);
  assert(atomic_load(&g_extract_calls) == 0);

  /* Retrying ONLY the exact same app_id must spawn a worker and decode the icon! */
  assert(comma_open_with_icon("C:\\Apps\\RetryMe.exe", &len) == NULL && len == 0);
  ow_test_drain_queue();

  assert(comma_open_with_icon_rev() == 1);
  void *png = comma_open_with_icon("C:\\Apps\\RetryMe.exe", &len);
  assert_valid_png_48(png, len, tl, mid);
  comma_open_with_free(png);

  ow_test_stop_and_reset();
  assert_zero_leaks("p2_1_create_thread_failure_recovery");
}

static void test_p2_2_location_change_cached_and_inflight(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid_a[4] = {0x11, 0x22, 0x33, 0xFF};
  uint8_t mid_b[4] = {0xDD, 0xEE, 0xFF, 0xFF};
  add_asset(1, L"C:\\Icons\\IconA.exe", 0, 48, 48, 32, tl, mid_a);
  add_asset(1, L"C:\\Icons\\IconB.exe", 0, 48, 48, 32, tl, mid_b);

  /* Case A: Positive cache already holds IconA -> location changes A -> B -> positive cache evicted, B decoded. */
  ow_icon_prewarm("C:\\Apps\\Updatable.exe", L"C:\\Icons\\IconA.exe", 0);
  ow_test_drain_queue();
  int64_t len = 0;
  void *png_a = comma_open_with_icon("C:\\Apps\\Updatable.exe", &len);
  assert_valid_png_48(png_a, len, tl, mid_a);
  comma_open_with_free(png_a);
  int64_t rev_a = comma_open_with_icon_rev();
  assert(rev_a == 1);

  ow_icon_prewarm("C:\\Apps\\Updatable.exe", L"C:\\Icons\\IconB.exe", 0);
  ow_test_drain_queue();
  void *png_b = comma_open_with_icon("C:\\Apps\\Updatable.exe", &len);
  assert_valid_png_48(png_b, len, tl, mid_b);
  comma_open_with_free(png_b);
  assert(comma_open_with_icon_rev() == rev_a + 1);

  /* Case B: Extraction of IconA is IN-FLIGHT when location changes A -> B.
   * Worker must discard stale positive IconA result and re-extract IconB! */
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);
  add_asset(1, L"C:\\Icons\\IconA.exe", 0, 48, 48, 32, tl, mid_a);
  add_asset(1, L"C:\\Icons\\IconB.exe", 0, 48, 48, 32, tl, mid_b);

  pthread_mutex_lock(&g_slow_mu);
  g_slow_gate_enabled = 1;
  g_slow_worker_entered = 0;
  g_slow_worker_release = 0;
  pthread_mutex_unlock(&g_slow_mu);

  ow_icon_prewarm("C:\\Apps\\InFlight.exe", L"C:\\Icons\\IconA.exe", 0);

  pthread_mutex_lock(&g_slow_mu);
  while (!g_slow_worker_entered) pthread_cond_wait(&g_slow_cv, &g_slow_mu);
  pthread_mutex_unlock(&g_slow_mu);

  /* While worker is inside IconA extraction, update location to IconB. */
  ow_icon_prewarm("C:\\Apps\\InFlight.exe", L"C:\\Icons\\IconB.exe", 0);

  /* Release slow gate so IconA finishes; worker must drop stale IconA and re-extract IconB. */
  pthread_mutex_lock(&g_slow_mu);
  g_slow_worker_release = 1;
  g_slow_gate_enabled = 0;
  pthread_cond_broadcast(&g_slow_cv);
  pthread_mutex_unlock(&g_slow_mu);
  ow_test_drain_queue();

  void *final_png = comma_open_with_icon("C:\\Apps\\InFlight.exe", &len);
  assert_valid_png_48(final_png, len, tl, mid_b);
  comma_open_with_free(final_png);
  assert(comma_open_with_icon_rev() == 1); /* Only IconB was published (stale IconA discarded)! */

  ow_test_stop_and_reset();
  assert_zero_leaks("p2_2_location_change_cached_and_inflight");
}

static void test_p2_3_app_id_key_semantics(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid_fs[4] = {0x22, 0x44, 0x66, 0xFF};
  uint8_t mid_unc[4] = {0x77, 0x55, 0x33, 0xFF};
  uint8_t mid_uwp1[4] = {0xAA, 0x11, 0x22, 0xFF};
  uint8_t mid_uwp2[4] = {0xBB, 0x33, 0x44, 0xFF};

  add_asset(1, L"C:\\Apps\\PathNorm.exe", 0, 48, 48, 32, tl, mid_fs);
  add_asset(1, L"\\\\Server\\Share\\Tool.exe", 0, 48, 48, 32, tl, mid_unc);
  add_asset(1, L"C:\\Icons\\UwpUpper.exe", 0, 48, 48, 32, tl, mid_uwp1);
  add_asset(1, L"C:\\Icons\\UwpLower.exe", 0, 48, 48, 32, tl, mid_uwp2);

  /* Drive paths normalize case and forward/back slashes. */
  int64_t len = 0;
  assert(comma_open_with_icon("C:\\Apps\\PathNorm.exe", &len) == NULL);
  assert(comma_open_with_icon("\\\\Server\\Share\\Tool.exe", &len) == NULL);
  ow_test_drain_queue();

  int calls = atomic_load(&g_extract_calls);
  void *hit_fs = comma_open_with_icon("c:/apps/pathnorm.exe", &len);
  assert_valid_png_48(hit_fs, len, tl, mid_fs);
  comma_open_with_free(hit_fs);

  void *hit_unc = comma_open_with_icon("\\\\server/share/tool.exe", &len);
  assert_valid_png_48(hit_unc, len, tl, mid_unc);
  comma_open_with_free(hit_unc);
  assert(atomic_load(&g_extract_calls) == calls);

  /* Non-path opaque IDs (e.g. bare AUMIDs) are case-sensitive / opaque and NEVER collide. */
  ow_icon_prewarm("Vendor.Opaque.App", L"C:\\Icons\\UwpUpper.exe", 0);
  ow_icon_prewarm("vendor.opaque.app", L"C:\\Icons\\UwpLower.exe", 0);
  ow_test_drain_queue();

  void *u1 = comma_open_with_icon("Vendor.Opaque.App", &len);
  assert_valid_png_48(u1, len, tl, mid_uwp1);
  comma_open_with_free(u1);

  void *u2 = comma_open_with_icon("vendor.opaque.app", &len);
  assert_valid_png_48(u2, len, tl, mid_uwp2);
  comma_open_with_free(u2);

  ow_test_stop_and_reset();
  assert_zero_leaks("p2_3_app_id_key_semantics");
}

static void test_p2_4_queue_saturation_and_idle_exit_respawn(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  int submit_total = OW_ICON_QUEUE_CAP + 12;
  for (int i = 0; i < submit_total; i++) {
    wchar_t wpath[256];
    swprintf(wpath, 256, L"C:\\Sat\\App_%03d.exe", i);
    uint8_t mid[4] = {(uint8_t)(i & 0xFF), 0x50, 0x90, 0xFF};
    add_asset(1, wpath, 0, 48, 48, 32, tl, mid);
  }

  /* Park each worker before filling the queue so none can take an item just before the size check. */
  pthread_mutex_lock(&g_slow_mu);
  g_slow_gate_enabled = 1;
  g_slow_worker_entered = 0;
  g_slow_worker_release = 0;
  pthread_mutex_unlock(&g_slow_mu);

  int64_t len = 0;
  for (int i = 0; i < submit_total; i++) {
    char path[256];
    snprintf(path, sizeof(path), "C:\\Sat\\App_%03d.exe", i);
    assert(comma_open_with_icon(path, &len) == NULL);
    if (i < OW_ICON_WORKERS_MAX) {
      pthread_mutex_lock(&g_slow_mu);
      while (!g_slow_worker_entered) pthread_cond_wait(&g_slow_cv, &g_slow_mu);
      g_slow_worker_entered = 0;
      pthread_mutex_unlock(&g_slow_mu);
    }
  }

  AcquireSRWLockExclusive(&ow_icon_lock);
  assert(ow_icon_q_count == OW_ICON_QUEUE_CAP);
  ReleaseSRWLockExclusive(&ow_icon_lock);

  /* Queue an STA message to prove the worker pumps PeekMessageW/DispatchMessageW outside lock. */
  atomic_store(&g_sta_msg_pending, 2);

  pthread_mutex_lock(&g_slow_mu);
  g_slow_worker_release = 1;
  g_slow_gate_enabled = 0;
  pthread_cond_broadcast(&g_slow_cv);
  pthread_mutex_unlock(&g_slow_mu);
  ow_test_drain_queue();

  /* Wait for idle workers to exit automatically after OW_ICON_WORKER_IDLE_MS (80ms). */
  for (int tries = 0; tries < 60; tries++) {
    AcquireSRWLockExclusive(&ow_icon_lock);
    int alive = ow_icon_workers + ow_icon_live_threads;
    ReleaseSRWLockExclusive(&ow_icon_lock);
    if (alive == 0) break;
    usleep(20000);
  }
  AcquireSRWLockExclusive(&ow_icon_lock);
  assert(ow_icon_workers == 0 && ow_icon_live_threads == 0);
  ReleaseSRWLockExclusive(&ow_icon_lock);
  assert(atomic_load(&g_live_com) == 0);
  assert(atomic_load(&g_sta_msg_dispatched) >= 2);

  /* Enqueue a fresh app after idle shutdown: worker must respawn cleanly and decode! */
  uint8_t mid_new[4] = {0xFE, 0xDC, 0xBA, 0xFF};
  add_asset(1, L"C:\\Sat\\Respawn.exe", 0, 48, 48, 32, tl, mid_new);
  assert(comma_open_with_icon("C:\\Sat\\Respawn.exe", &len) == NULL);
  ow_test_drain_queue();

  void *respawned = comma_open_with_icon("C:\\Sat\\Respawn.exe", &len);
  assert_valid_png_48(respawned, len, tl, mid_new);
  comma_open_with_free(respawned);

  ow_test_stop_and_reset();
  assert_zero_leaks("p2_4_queue_saturation_and_idle_respawn");
}

static void test_p2_5_win32_boundary_fixes(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 0);

  comma_win_sta_guard com;
  assert(comma_win_sta_enter(&com) == 1);
  IWICImagingFactory *fac = NULL;
  assert(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL);

  void *png = NULL;
  int64_t len = 0;

  /* 1) ExpandEnvironmentStringsW returning exact 4096 (including NUL terminator) must succeed. */
  atomic_store(&g_expand_env_exact_len, 4096);
  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid_exact[4] = {0xAA, 0xBB, 0xCC, 0xFF};
  assert(comma_win_icon_location_png(fac, L"%EXACT%\\icon.dll", 0, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_valid_png_48(png, len, tl, mid_exact);
  free(png);

  /* Returning 4097 (buffer too small) must NOT use truncated expansion. */
  atomic_store(&g_expand_env_exact_len, 4097);
  assert(comma_win_icon_location_png(fac, L"%EXACT%\\icon.dll", 0, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  assert(png == NULL && len == 0);
  atomic_store(&g_expand_env_exact_len, 0);

  /* 2) ExtractIconExW returning UINT_MAX must be rejected (and any returned HICON destroyed cleanly). */
  atomic_store(&g_extract_icon_ex_return_uint_max, 1);
  assert(comma_win_icon_location_png(fac, L"C:\\Icons\\Broken.dll", 0, 48, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 0);
  assert(png == NULL && len == 0);
  atomic_store(&g_extract_icon_ex_return_uint_max, 0);

  IWICImagingFactory_Release(fac);
  comma_win_sta_leave(&com);
  assert_zero_leaks("p2_5_win32_boundary_fixes");
}

static void test_r3_p1_1_atomic_icon_state_snapshot(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  uint8_t tl[4] = {0, 0, 0, 0};
  uint8_t mid[4] = {0x55, 0xAA, 0x33, 0xFF};
  add_asset(1, L"C:\\Apps\\Atomic.exe", 0, 48, 48, 32, tl, mid);

  assert(comma_open_with_icon_state() == 0);

  pthread_mutex_lock(&g_slow_mu);
  g_slow_gate_enabled = 1;
  g_slow_worker_entered = 0;
  g_slow_worker_release = 0;
  pthread_mutex_unlock(&g_slow_mu);

  int64_t len = 0;
  assert(comma_open_with_icon("C:\\Apps\\Atomic.exe", &len) == NULL && len == 0);

  pthread_mutex_lock(&g_slow_mu);
  while (!g_slow_worker_entered) pthread_cond_wait(&g_slow_cv, &g_slow_mu);
  pthread_mutex_unlock(&g_slow_mu);

  /* While worker is in flight, atomic snapshot must report rev=0, pending=1. */
  int64_t s_busy = comma_open_with_icon_state();
  assert((s_busy >> 1) == 0 && (s_busy & 1) == 1);

  /* Release worker and spin-read atomic snapshot: NEVER observe (rev=0, pending=0)! */
  pthread_mutex_lock(&g_slow_mu);
  g_slow_worker_release = 1;
  g_slow_gate_enabled = 0;
  pthread_cond_broadcast(&g_slow_cv);
  pthread_mutex_unlock(&g_slow_mu);

  int64_t s_final = 0;
  for (int i = 0; i < 100000; i++) {
    int64_t s = comma_open_with_icon_state();
    int64_t rev = s >> 1;
    int pending = (int)(s & 1);
    assert(!(rev == 0 && pending == 0)); /* Impossible under single-lock snapshot! */
    if (!pending) {
      s_final = s;
      break;
    }
    usleep(50);
  }
  assert((s_final >> 1) == 1 && (s_final & 1) == 0);

  void *png = comma_open_with_icon("C:\\Apps\\Atomic.exe", &len);
  assert_valid_png_48(png, len, tl, mid);
  comma_open_with_free(png);

  ow_test_stop_and_reset();
  assert_zero_leaks("r3_p1_1_atomic_icon_state_snapshot");
}

static void test_r3_p2_3_ow_pick_and_listed_path_semantics(void) {
  ow_test_stop_and_reset();
  atomic_store(&g_enforce_worker_only, 1);

  g_mock_handler_count = 3;
  wcscpy(g_mock_handlers[0].exe, L"C:\\Apps\\Editor.exe");
  wcscpy(g_mock_handlers[0].ui_name, L"Editor");
  g_mock_handlers[0].has_icon_loc = 0;

  wcscpy(g_mock_handlers[1].exe, L"\\\\Server\\Share\\Viewer.exe");
  wcscpy(g_mock_handlers[1].ui_name, L"Viewer");
  g_mock_handlers[1].has_icon_loc = 0;

  wcscpy(g_mock_handlers[2].exe, L"Microsoft.Windows.Photos");
  wcscpy(g_mock_handlers[2].ui_name, L"Photos");
  g_mock_handlers[2].has_icon_loc = 0;

  /* comma_open_with_listed folds ASCII case & '/' <-> '\\' for explicit Windows drive/UNC paths. */
  assert(comma_open_with_listed("C:\\Users\\lin\\Downloads\\note.txt", "c:/apps/editor.exe") == 1);
  assert(comma_open_with_listed("C:\\Users\\lin\\Downloads\\note.txt", "\\\\server/share/viewer.exe") == 1);
  /* Opaque non-path AUMID stays exact byte-for-byte. */
  assert(comma_open_with_listed("C:\\Users\\lin\\Downloads\\note.txt", "Microsoft.Windows.Photos") == 1);
  assert(comma_open_with_listed("C:\\Users\\lin\\Downloads\\note.txt", "microsoft.windows.photos") == 0);

  /* ow_pick returns the exact original system-listed ID, not the caller's normalized spelling. */
  int64_t apps_len = 0;
  char *apps = ow_list_apps_internal("C:\\Users\\lin\\Downloads\\note.txt", 1, 0, &apps_len);
  assert(apps != NULL && apps_len > 0);
  char *picked_fs = ow_pick(apps, "c:/apps/editor.exe");
  assert(picked_fs != NULL && strcmp(picked_fs, "C:\\Apps\\Editor.exe") == 0);
  free(picked_fs);
  char *picked_unc = ow_pick(apps, "\\\\server/share/viewer.exe");
  assert(picked_unc != NULL && strcmp(picked_unc, "\\\\Server\\Share\\Viewer.exe") == 0);
  free(picked_unc);
  assert(ow_pick(apps, "microsoft.windows.photos") == NULL);
  free(apps);

  /* ow_run (full listed -> ow_pick -> ow_open path) succeeds for case/slash-folded drive path and
   * invokes the exact listed handler; refuses mismatched-case opaque AUMID; never prewarms icons. */
  ow_job job_fs = {1, "C:\\Users\\lin\\Downloads\\note.txt", "c:/apps/editor.exe"};
  assert(ow_run(&job_fs) == OW_TAKEN);
  assert(atomic_load(&g_invoke_calls) == 1);
  assert(wcscmp(g_last_invoked_exe, L"C:\\Apps\\Editor.exe") == 0);

  ow_job job_unc = {2, "C:\\Users\\lin\\Downloads\\note.txt", "\\\\server/share/viewer.exe"};
  assert(ow_run(&job_unc) == OW_TAKEN);
  assert(atomic_load(&g_invoke_calls) == 2);
  assert(wcscmp(g_last_invoked_exe, L"\\\\Server\\Share\\Viewer.exe") == 0);

  ow_job job_bad_aumid = {3, "C:\\Users\\lin\\Downloads\\note.txt", "microsoft.windows.photos"};
  assert(ow_run(&job_bad_aumid) == OW_REFUSED);
  assert(atomic_load(&g_invoke_calls) == 2);
  assert(atomic_load(&g_extract_calls) == 0);
  assert(atomic_load(&g_get_icon_loc_calls) == 0);

  ow_test_stop_and_reset();
  assert_zero_leaks("r3_p2_3_ow_pick_and_listed_path_semantics");
}

int main(void) {
  alarm(30);
  g_ui_thread = pthread_self();

  test_hbitmap_alpha_distinction_and_scaling();
  test_hicon_scaling_and_byte_cap();
  test_failure_paths_zero_leaks();
  test_ui_nonblocking_dedup_and_cache_hit();
  test_negative_cache_and_uwp_assoc_prewarm();
  test_bounded_cache_lru_eviction();
  test_invalid_inputs_and_worker_coinit_failure();
  test_p1_2_no_ui_get_icon_location_and_ow_listed_no_prewarm();
  test_p2_1_create_thread_failure_recovery();
  test_p2_2_location_change_cached_and_inflight();
  test_p2_3_app_id_key_semantics();
  test_p2_4_queue_saturation_and_idle_exit_respawn();
  test_p2_5_win32_boundary_fixes();
  test_r3_p1_1_atomic_icon_state_snapshot();
  test_r3_p2_3_ow_pick_and_listed_path_semantics();

  /* Verify every COM STA enter had an exact matching leave (zero unmatched CoUninitialize). */
  assert(atomic_load(&g_com_sta_enters) > 0);
  assert(atomic_load(&g_com_sta_enters) == atomic_load(&g_com_sta_leaves));
  assert_zero_leaks("final");

  puts("open_with_win_test: ok");
  return 0;
}

#else /* defined(_WIN32): real Windows SDK + MSVC / MinGW-w64 compile, link, and live smoke test */

#include "win_shell_image.h"

extern void *comma_open_with_icon(const char *app, int64_t *out_len);
extern int64_t comma_open_with_icon_state(void);
extern int64_t comma_open_with_icon_rev(void);
extern int comma_open_with_icon_pending(void);
extern char *comma_open_with_apps(const char *name_or_path, int is_path, int64_t *out_len);
extern void comma_open_with_free(void *p);

static uint32_t read_be32(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

/* Decodes a PNG byte buffer back via WIC into 32bpp BGRA and verifies dimensions & pixel alpha. */
static void assert_decoded_png_alpha(IWICImagingFactory *fac, const void *png, int64_t len,
                                     BYTE expect_tl_alpha, BYTE expect_center_alpha) {
  assert(png != NULL && len > 24 && memcmp(png, "\x89PNG\r\n\x1a\n", 8) == 0);
  assert(read_be32((const uint8_t *)png + 16) == 48U && read_be32((const uint8_t *)png + 20) == 48U);

  IStream *stream = SHCreateMemStream((const BYTE *)png, (UINT)len);
  assert(stream != NULL);
  IWICBitmapDecoder *dec = NULL;
  assert(SUCCEEDED(IWICImagingFactory_CreateDecoderFromStream(fac, stream, NULL, WICDecodeMetadataCacheOnDemand, &dec)) && dec != NULL);
  IWICBitmapFrameDecode *frame = NULL;
  assert(SUCCEEDED(IWICBitmapDecoder_GetFrame(dec, 0, &frame)) && frame != NULL);
  IWICFormatConverter *conv = NULL;
  assert(SUCCEEDED(IWICImagingFactory_CreateFormatConverter(fac, &conv)) && conv != NULL);
  IWICBitmapSource *frame_src = NULL;
  assert(SUCCEEDED(IWICBitmapFrameDecode_QueryInterface(frame, &IID_IWICBitmapSource, (void **)&frame_src)) && frame_src != NULL);
  assert(SUCCEEDED(IWICFormatConverter_Initialize(conv, frame_src, &GUID_WICPixelFormat32bppBGRA,
                                                  WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeMedianCut)));
  UINT w = 0, h = 0;
  assert(SUCCEEDED(IWICFormatConverter_GetSize(conv, &w, &h)) && w == 48 && h == 48);
  BYTE px[48 * 48 * 4];
  assert(SUCCEEDED(IWICFormatConverter_CopyPixels(conv, NULL, 48 * 4, (UINT)sizeof(px), px)));
  assert(px[3] == expect_tl_alpha);
  assert(px[(24 * 48 + 24) * 4 + 3] == expect_center_alpha);

  IWICBitmapSource_Release(frame_src);
  IWICFormatConverter_Release(conv);
  IWICBitmapFrameDecode_Release(frame);
  IWICBitmapDecoder_Release(dec);
  IStream_Release(stream);
}

static HBITMAP make_dib(int w, int h, int bpp, BYTE fill_a) {
  BITMAPINFO bi;
  memset(&bi, 0, sizeof(bi));
  bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth = w;
  bi.bmiHeader.biHeight = -h;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = (WORD)bpp;
  bi.bmiHeader.biCompression = BI_RGB;
  void *bits = NULL;
  HBITMAP hbm = CreateDIBSection(NULL, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
  assert(hbm != NULL && bits != NULL);
  if (bpp == 32) {
    BYTE *p = (BYTE *)bits;
    for (int i = 0; i < w * h; i++) {
      p[i * 4 + 0] = 0x20;
      p[i * 4 + 1] = 0x60;
      p[i * 4 + 2] = 0xC0;
      p[i * 4 + 3] = (i == 0) ? 0x00 : fill_a;
    }
  } else {
    memset(bits, 0x77, (size_t)(((w * bpp + 31) / 32) * 4) * (size_t)h);
  }
  return hbm;
}

int main(void) {
  comma_win_sta_guard com;
  assert(comma_win_sta_enter(&com) == 1);

  IWICImagingFactory *fac = NULL;
  assert(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL);

  /* 1) 32bpp alpha DIB -> 48x48 PNG: decode back via WIC and verify real alpha preservation! */
  HBITMAP hbm_alpha = make_dib(48, 48, 32, 0xFF);
  void *png = NULL;
  int64_t len = 0;
  assert(comma_win_hbitmap_to_png(fac, hbm_alpha, COMMA_WIN_ICON_DEFAULT_SIZE, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_decoded_png_alpha(fac, png, len, 0x00, 0xFF);
  free(png);
  DeleteObject(hbm_alpha);

  /* 2) 32bpp all-zero-alpha opaque DIB -> 48x48 PNG: verify alpha promoted to 0xFF across all pixels! */
  HBITMAP hbm_opaque = make_dib(32, 32, 32, 0x00);
  assert(comma_win_hbitmap_to_png(fac, hbm_opaque, COMMA_WIN_ICON_DEFAULT_SIZE, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert_decoded_png_alpha(fac, png, len, 0xFF, 0xFF);
  free(png);
  DeleteObject(hbm_opaque);

  /* 3) HICON -> 48x48 PNG */
  HBITMAP color = make_dib(32, 32, 32, 0xFF);
  HBITMAP mask = CreateBitmap(32, 32, 1, 1, NULL);
  ICONINFO ii;
  memset(&ii, 0, sizeof(ii));
  ii.fIcon = TRUE;
  ii.hbmMask = mask;
  ii.hbmColor = color;
  HICON hicon = CreateIconIndirect(&ii);
  assert(hicon != NULL);
  assert(comma_win_hicon_to_png(fac, hicon, COMMA_WIN_ICON_DEFAULT_SIZE, COMMA_WIN_ICON_MAX_BYTES, &png, &len) == 1);
  assert(png != NULL && len > 24 && read_be32((const uint8_t *)png + 16) == 48U);
  free(png);
  /* Cap overflow returns 0 + NULL + 0 */
  assert(comma_win_hicon_to_png(fac, hicon, COMMA_WIN_ICON_DEFAULT_SIZE, 16, &png, &len) == 0);
  assert(png == NULL && len == 0);
  DestroyIcon(hicon);
  DeleteObject(color);
  DeleteObject(mask);

  /* 4) Live Windows open_with list -> STA worker -> cache + rev flow */
  int64_t apps_len = 0;
  char *apps = comma_open_with_apps("notes.txt", 0, &apps_len);
  if (apps && apps_len > 0) {
    char *tab = strchr(apps, '\t');
    if (tab && tab > apps) {
      size_t id_len = (size_t)(tab - apps);
      char *first_id = (char *)malloc(id_len + 1);
      if (first_id) {
        memcpy(first_id, apps, id_len);
        first_id[id_len] = '\0';
        for (int tries = 0; tries < 50 && (comma_open_with_icon_state() & 1LL); tries++) {
          Sleep(20);
        }
        int64_t icon_len = 0;
        void *icon = comma_open_with_icon(first_id, &icon_len);
        if (icon) {
          assert(icon_len > 24 && icon_len <= (int64_t)COMMA_WIN_ICON_MAX_BYTES);
          assert(memcmp(icon, "\x89PNG\r\n\x1a\n", 8) == 0);
          assert(comma_open_with_icon_rev() >= 1);
          comma_open_with_free(icon);
        }
        free(first_id);
      }
    }
    comma_open_with_free(apps);
  }

  /* 5) open_with.c invalid inputs safety */
  len = 42;
  assert(comma_open_with_icon(NULL, &len) == NULL && len == 0);
  assert(comma_open_with_icon("", &len) == NULL && len == 0);
  assert(comma_open_with_icon("\xFF\xFE", &len) == NULL && len == 0);
  assert(comma_open_with_icon("C:\\Windows\\notepad.exe", NULL) == NULL);

  IWICImagingFactory_Release(fac);
  comma_win_sta_leave(&com);

  puts("open_with_win_test (win32): ok");
  return 0;
}

#endif
