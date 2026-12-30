/* Native regression test for Windows browser import OS icon extraction and App Paths lookup
 * (`browser_import_native.c` + `win_shell_image.h`).
 *
 * Dual-mode test:
 * 1) Non-Windows host (Linux/macOS): compiles `browser_import_native.c` with
 *    `COMMA_BROWSER_WIN_ICON_TEST` + `COMMA_WIN_SHELL_IMAGE_TEST` against deterministic Win32
 *    Registry / Filesystem / Shell / GDI / COM / WIC mocks with strict leak & STA pairing checks:
 *      cc -std=gnu11 -Wall -Wextra -Werror -fsanitize=address,undefined \
 *         browser_import_win_icon_test.c -o <tmp>/browser_import_win_icon_test
 *      <tmp>/browser_import_win_icon_test
 * 2) Windows target (MSVC-ABI Clang + lld-link or MinGW-w64): compiles and links against real
 *    Windows SDK headers and comma_desktop/pion.toml's existing libraries (advapi32, ole32,
 *    shell32, shlwapi, gdi32, user32, windowscodecs, uuid, crypt32):
 *      clang --target=x86_64-pc-windows-msvc -std=c11 -Wall -Wextra -Werror -c browser_import_native.c
 *      clang --target=x86_64-pc-windows-msvc -std=c11 -Wall -Wextra -Werror -c browser_import_win_icon_test.c
 *      lld-link browser_import_native.obj browser_import_win_icon_test.obj advapi32.lib ole32.lib \
 *               shell32.lib shlwapi.lib gdi32.lib user32.lib windowscodecs.lib uuid.lib crypt32.lib ...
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
 * Host-portable Windows Registry / FS / Shell / GDI / COM / WIC stand-in
 * ========================================================================= */
#define COMMA_BROWSER_WIN_ICON_TEST
#define COMMA_WIN_SHELL_IMAGE_TEST
#define COMMA_WIN_WIC_TEST

typedef int32_t HRESULT;
typedef int32_t LSTATUS;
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
typedef void *HKEY;
typedef int BOOL;

#define TRUE 1
#define FALSE 0
#define MAX_PATH 260
#define S_OK ((HRESULT)0L)
#define S_FALSE ((HRESULT)1L)
#define E_FAIL ((HRESULT)0x80004005L)
#define E_POINTER ((HRESULT)0x80004003L)
#define E_INVALIDARG ((HRESULT)0x80070057L)
#define E_OUTOFMEMORY ((HRESULT)0x8007000EL)
#define RPC_E_CHANGED_MODE ((HRESULT)0x80010106L)
#define SUCCEEDED(hr) (((HRESULT)(hr)) >= 0)
#define FAILED(hr) (((HRESULT)(hr)) < 0)

#define ERROR_SUCCESS 0L
#define ERROR_FILE_NOT_FOUND 2L
#define ERROR_MORE_DATA 234L
#define ERROR_INVALID_PARAMETER 87L

#define HKEY_CURRENT_USER ((HKEY)(uintptr_t)0x80000001U)
#define HKEY_LOCAL_MACHINE ((HKEY)(uintptr_t)0x80000002U)
#define REG_SZ 1U
#define REG_EXPAND_SZ 2U
#define REG_DWORD 4U
#define RRF_RT_REG_SZ 0x00000002U
#define RRF_RT_REG_EXPAND_SZ 0x00000004U
#define RRF_NOEXPAND 0x10000000U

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
#define WC_ERR_INVALID_CHARS 0x00000080
#define INVALID_FILE_ATTRIBUTES ((DWORD)-1)
#define FILE_ATTRIBUTE_NORMAL 0x00000080U
#define FILE_ATTRIBUTE_DIRECTORY 0x00000010U
#define BI_RGB 0
#define DIB_RGB_COLORS 0
#define SHGFI_ICON 0x000000100U
#define SHGFI_LARGEICON 0x000000000U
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

#define VT_R4 4
typedef struct {
  uint16_t vt;
  float fltVal;
} VARIANT;
#define V_VT(v) ((v)->vt)
#define V_R4(v) ((v)->fltVal)
typedef struct { LPOLESTR pstrName; } PROPBAG2;

/* ---- Strict resource & call counters ---- */
static int g_live_com = 0;
static int g_live_hbm = 0;
static int g_live_hicon = 0;
static int g_live_hdc = 0;
static int g_co_init_calls = 0;
static int g_co_uninit_calls = 0;
static int g_co_uninit_underflow = 0;
static int g_co_balance = 0;
static int g_shell_item_calls = 0;
static int g_get_file_attr_calls = 0;
static int g_shgfi_calls = 0;
static int g_shgfi_bad_path = 0;
static int g_shdef_icon_calls = 0;
static int g_extract_icon_calls = 0;
static int g_reg_get_value_calls = 0;
static int g_reg_bad_flags = 0;

/* Fault & fixture injection knobs */
static HRESULT g_co_init_hr = S_OK;
static HRESULT g_wic_factory_hr = S_OK;
static size_t g_mock_png_pad_bytes = 0;
static int g_shell_item_fail = 0;
static int g_shell_reject_ext_prefix = 0;
static int g_shgfi_fail = 0;
static int g_shdef_fail = 0;
static int g_long_path_requires_ext_prefix = 0;
static int g_expand_env_force_overflow = 0;
static int g_last_encoded_alpha = -1;
static wchar_t g_last_shell_parsing_name[1024];

/* ---- UTF-8 <-> UTF-16/wchar_t strict codecs (reject invalid UTF-8 and lone surrogates) ---- */
static int MultiByteToWideChar(UINT cp, DWORD flags, const char *src, int src_len, wchar_t *dst, int dst_len) {
  (void)cp;
  int strict = (flags & MB_ERR_INVALID_CHARS) != 0;
  if (!src) return 0;
  size_t slen = (src_len < 0) ? (strlen(src) + 1) : (size_t)src_len;
  size_t i = 0;
  int out = 0;
  while (i < slen) {
    unsigned char b0 = (unsigned char)src[i];
    uint32_t cp_val = 0;
    size_t step = 1;
    if (b0 < 0x80) {
      cp_val = b0;
    } else if ((b0 & 0xE0) == 0xC0) {
      if (i + 1 >= slen) return 0;
      unsigned char b1 = (unsigned char)src[i + 1];
      if ((b1 & 0xC0) != 0x80) return 0;
      cp_val = ((uint32_t)(b0 & 0x1F) << 6) | (uint32_t)(b1 & 0x3F);
      if (strict && cp_val < 0x80) return 0;
      step = 2;
    } else if ((b0 & 0xF0) == 0xE0) {
      if (i + 2 >= slen) return 0;
      unsigned char b1 = (unsigned char)src[i + 1];
      unsigned char b2 = (unsigned char)src[i + 2];
      if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return 0;
      cp_val = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(b1 & 0x3F) << 6) | (uint32_t)(b2 & 0x3F);
      if (strict && (cp_val < 0x800 || (cp_val >= 0xD800 && cp_val <= 0xDFFF))) return 0;
      step = 3;
    } else if ((b0 & 0xF8) == 0xF0) {
      if (i + 3 >= slen) return 0;
      unsigned char b1 = (unsigned char)src[i + 1];
      unsigned char b2 = (unsigned char)src[i + 2];
      unsigned char b3 = (unsigned char)src[i + 3];
      if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) return 0;
      cp_val = ((uint32_t)(b0 & 0x07) << 18) | ((uint32_t)(b1 & 0x3F) << 12) |
               ((uint32_t)(b2 & 0x3F) << 6) | (uint32_t)(b3 & 0x3F);
      if (strict && (cp_val < 0x10000 || cp_val > 0x10FFFF)) return 0;
      step = 4;
    } else {
      return 0;
    }
    if (dst && dst_len > 0) {
      if (out >= dst_len) return 0;
      dst[out] = (wchar_t)cp_val;
    }
    out++;
    i += step;
  }
  return out;
}

static int WideCharToMultiByte(UINT cp, DWORD flags, const wchar_t *src, int src_len,
                               char *dst, int dst_len, const char *def, BOOL *used_def) {
  (void)cp; (void)def; (void)used_def;
  int strict = (flags & WC_ERR_INVALID_CHARS) != 0;
  if (!src) return 0;
  size_t slen = (src_len < 0) ? (wcslen(src) + 1) : (size_t)src_len;
  int out = 0;
  for (size_t i = 0; i < slen; i++) {
    uint32_t c = (uint32_t)src[i];
    if (strict && ((c >= 0xD800 && c <= 0xDFFF) || c > 0x10FFFF)) return 0;
    char tmp[4];
    int n = 0;
    if (c < 0x80) {
      tmp[0] = (char)c;
      n = 1;
    } else if (c < 0x800) {
      tmp[0] = (char)(0xC0 | (c >> 6));
      tmp[1] = (char)(0x80 | (c & 0x3F));
      n = 2;
    } else if (c < 0x10000) {
      tmp[0] = (char)(0xE0 | (c >> 12));
      tmp[1] = (char)(0x80 | ((c >> 6) & 0x3F));
      tmp[2] = (char)(0x80 | (c & 0x3F));
      n = 3;
    } else {
      tmp[0] = (char)(0xF0 | (c >> 18));
      tmp[1] = (char)(0x80 | ((c >> 12) & 0x3F));
      tmp[2] = (char)(0x80 | ((c >> 6) & 0x3F));
      tmp[3] = (char)(0x80 | (c & 0x3F));
      n = 4;
    }
    if (dst && dst_len > 0) {
      if (out + n > dst_len) return 0;
      memcpy(dst + out, tmp, (size_t)n);
    }
    out += n;
  }
  return out;
}

/* ---- Virtual Filesystem & Registry Fixtures ---- */
typedef struct {
  const wchar_t *path;
  DWORD attrs;
  uint8_t pixel_r;
  uint8_t pixel_g;
  uint8_t pixel_b;
  uint8_t pixel_a;
  int bm_bpp;
} MockFileEntry;

#define MAX_MOCK_FILES 16
static MockFileEntry g_mock_files[MAX_MOCK_FILES];
static size_t g_mock_file_count = 0;

static void mock_fs_clear(void) { g_mock_file_count = 0; }
static void mock_fs_add(const wchar_t *path, DWORD attrs, uint8_t r, uint8_t g, uint8_t b, uint8_t a, int bpp) {
  assert(g_mock_file_count < MAX_MOCK_FILES);
  g_mock_files[g_mock_file_count++] = (MockFileEntry){ path, attrs, r, g, b, a, bpp };
}

static int mock_wcsicmp(const wchar_t *a, const wchar_t *b) {
  if (!a || !b) return 1;
  while (*a && *b) {
    wchar_t ca = *a++;
    wchar_t cb = *b++;
    if (ca >= L'A' && ca <= L'Z') ca = (wchar_t)(ca - L'A' + L'a');
    if (cb >= L'A' && cb <= L'Z') cb = (wchar_t)(cb - L'A' + L'a');
    if (ca != cb) return (int)(ca - cb);
  }
  return (int)(*a - *b);
}

static const MockFileEntry *mock_fs_find(const wchar_t *path) {
  if (!path) return NULL;
  const wchar_t *lookup = path;
  int has_ext = (wcsncmp(path, L"\\\\?\\", 4) == 0);
  if (has_ext) lookup = path + 4;
  if (g_long_path_requires_ext_prefix && wcslen(lookup) >= 248 && !has_ext) {
    return NULL;
  }
  for (size_t i = 0; i < g_mock_file_count; i++) {
    if (mock_wcsicmp(g_mock_files[i].path, lookup) == 0) return &g_mock_files[i];
  }
  return NULL;
}

static DWORD GetFileAttributesW(LPCWSTR path) {
  g_get_file_attr_calls++;
  const MockFileEntry *e = mock_fs_find(path);
  return e ? e->attrs : INVALID_FILE_ATTRIBUTES;
}

typedef struct {
  HKEY root;
  const wchar_t *subkey;
  DWORD type;
  const wchar_t *value;
  size_t raw_wchars_override; /* 0 = wcslen(value) + 1; >0 = explicit raw wchar count (for embedded NUL tests) */
  LSTATUS force_status;
} MockRegEntry;

#define MAX_MOCK_REGS 16
static MockRegEntry g_mock_regs[MAX_MOCK_REGS];
static size_t g_mock_reg_count = 0;

static void mock_reg_clear(void) { g_mock_reg_count = 0; }
static void mock_reg_add(HKEY root, const wchar_t *subkey, DWORD type, const wchar_t *value,
                         size_t raw_wchars_override, LSTATUS force_status) {
  assert(g_mock_reg_count < MAX_MOCK_REGS);
  g_mock_regs[g_mock_reg_count++] = (MockRegEntry){ root, subkey, type, value, raw_wchars_override, force_status };
}

static LSTATUS RegGetValueW(HKEY root, LPCWSTR subkey, LPCWSTR value_name, DWORD flags,
                            DWORD *out_type, void *data, DWORD *pcb_data) {
  g_reg_get_value_calls++;
  /* Enforce Windows-safe RegGetValueW contract: RRF_RT_REG_EXPAND_SZ requires RRF_NOEXPAND. */
  if ((flags & RRF_RT_REG_EXPAND_SZ) != 0 && (flags & RRF_NOEXPAND) == 0) {
    g_reg_bad_flags++;
    return ERROR_INVALID_PARAMETER;
  }
  if (value_name != NULL) return ERROR_FILE_NOT_FOUND;
  for (size_t i = 0; i < g_mock_reg_count; i++) {
    const MockRegEntry *e = &g_mock_regs[i];
    if (e->root != root || mock_wcsicmp(e->subkey, subkey) != 0) continue;
    if (e->force_status != ERROR_SUCCESS) return e->force_status;
    if (e->type == REG_SZ && (flags & RRF_RT_REG_SZ) == 0) return ERROR_INVALID_PARAMETER;
    if (e->type == REG_EXPAND_SZ && (flags & RRF_RT_REG_EXPAND_SZ) == 0) return ERROR_INVALID_PARAMETER;
    if (e->type != REG_SZ && e->type != REG_EXPAND_SZ) return ERROR_INVALID_PARAMETER;
    size_t n_wchars = e->raw_wchars_override ? e->raw_wchars_override : (wcslen(e->value) + 1);
    DWORD need = (DWORD)(n_wchars * sizeof(wchar_t));
    if (out_type) *out_type = e->type;
    if (!pcb_data) return ERROR_INVALID_PARAMETER;
    if (!data || *pcb_data < need) {
      *pcb_data = need;
      return ERROR_MORE_DATA;
    }
    memcpy(data, e->value, need);
    *pcb_data = need;
    return ERROR_SUCCESS;
  }
  return ERROR_FILE_NOT_FOUND;
}

static DWORD ExpandEnvironmentStringsW(LPCWSTR src, LPWSTR dst, DWORD size) {
  if (!src || !dst || size == 0) return 0;
  if (g_expand_env_force_overflow) {
    return size + 16U;
  }
  static const wchar_t k_tok[] = L"%LOCALAPPDATA%";
  static const wchar_t k_rep[] = L"C:\\Users\\\u5f20\u4f1f\\AppData\\Local";
  const size_t tok_len = (sizeof(k_tok) / sizeof(k_tok[0])) - 1;
  const size_t rep_len = (sizeof(k_rep) / sizeof(k_rep[0])) - 1;

  size_t out_i = 0;
  const wchar_t *p = src;
  while (*p) {
    if (wcsncmp(p, k_tok, tok_len) == 0) {
      if (out_i + rep_len >= (size_t)size) return (DWORD)(out_i + rep_len + 2);
      memcpy(dst + out_i, k_rep, rep_len * sizeof(wchar_t));
      out_i += rep_len;
      p += tok_len;
    } else {
      if (out_i + 1 >= (size_t)size) return (DWORD)(out_i + 2);
      dst[out_i++] = *p++;
    }
  }
  dst[out_i] = L'\0';
  return (DWORD)(out_i + 1);
}

/* ---- COM / GDI / Shell / WIC Mock Implementation ---- */
static HRESULT CoInitializeEx(void *reserved, DWORD coinit) {
  (void)reserved; (void)coinit;
  g_co_init_calls++;
  if (g_co_init_hr == S_OK || g_co_init_hr == S_FALSE) {
    g_co_balance++;
  }
  return g_co_init_hr;
}

static void CoUninitialize(void) {
  g_co_uninit_calls++;
  if (g_co_balance <= 0) {
    g_co_uninit_underflow++;
  } else {
    g_co_balance--;
  }
}

typedef struct {
  int ref;
  uint32_t w, h;
  int bpp;
  uint8_t *bgra; /* top-down 32bpp BGRA */
} MockBitmap;

typedef MockBitmap *HBITMAP;
typedef MockBitmap *HICON;
typedef struct { int dummy; } MockDC;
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
} BITMAPINFO;

typedef struct {
  HICON hIcon;
  int iIcon;
  DWORD dwAttributes;
  wchar_t szDisplayName[MAX_PATH];
  wchar_t szTypeName[80];
} SHFILEINFOW;

static MockBitmap *mock_bmp_create(uint32_t w, uint32_t h, int bpp,
                                   uint8_t r, uint8_t g, uint8_t b, uint8_t a, int is_icon) {
  MockBitmap *mb = (MockBitmap *)calloc(1, sizeof(*mb));
  assert(mb != NULL);
  mb->ref = 1;
  mb->w = w;
  mb->h = h;
  mb->bpp = bpp;
  mb->bgra = (uint8_t *)malloc((size_t)w * (size_t)h * 4U);
  assert(mb->bgra != NULL);
  for (size_t i = 0; i < (size_t)w * (size_t)h; i++) {
    mb->bgra[i * 4 + 0] = b;
    mb->bgra[i * 4 + 1] = g;
    mb->bgra[i * 4 + 2] = r;
    mb->bgra[i * 4 + 3] = a;
  }
  if (is_icon) g_live_hicon++;
  else g_live_hbm++;
  return mb;
}

static BOOL DeleteObject(HBITMAP hbm) {
  if (!hbm) return FALSE;
  g_live_hbm--;
  free(hbm->bgra);
  free(hbm);
  return TRUE;
}

static BOOL DestroyIcon(HICON hicon) {
  if (!hicon) return FALSE;
  g_live_hicon--;
  free(hicon->bgra);
  free(hicon);
  return TRUE;
}

static int GetObjectW(HBITMAP hbm, int cb, void *out) {
  if (!hbm || !out || cb != (int)sizeof(BITMAP)) return 0;
  BITMAP *bm = (BITMAP *)out;
  memset(bm, 0, sizeof(*bm));
  bm->bmWidth = (LONG)hbm->w;
  bm->bmHeight = (LONG)hbm->h;
  bm->bmPlanes = 1;
  bm->bmBitsPixel = (WORD)hbm->bpp;
  return cb;
}

static HDC GetDC(void *hwnd) {
  (void)hwnd;
  g_live_hdc++;
  return (HDC)calloc(1, sizeof(MockDC));
}

static int ReleaseDC(void *hwnd, HDC hdc) {
  (void)hwnd;
  if (!hdc) return 0;
  g_live_hdc--;
  free(hdc);
  return 1;
}

static int GetDIBits(HDC hdc, HBITMAP hbm, UINT start, UINT lines, void *bits, BITMAPINFO *bi, UINT usage) {
  (void)hdc; (void)start; (void)bi; (void)usage;
  if (!hbm || !bits || lines != hbm->h) return 0;
  memcpy(bits, hbm->bgra, (size_t)hbm->w * (size_t)hbm->h * 4U);
  return (int)hbm->h;
}

/* ---- COM IStream ---- */
typedef struct IStream IStream;
typedef struct {
  ULONG (*Release)(IStream *self);
  HRESULT (*Read)(IStream *self, void *pv, ULONG cb, ULONG *pcb_read);
  HRESULT (*Seek)(IStream *self, LARGE_INTEGER move, DWORD origin, ULARGE_INTEGER *new_pos);
  HRESULT (*Stat)(IStream *self, STATSTG *stg, DWORD flag);
} IStreamVtbl;

struct IStream {
  const IStreamVtbl *lpVtbl;
  int ref;
  uint8_t *data;
  size_t len;
  size_t pos;
};

static ULONG mock_stream_release(IStream *s) {
  if (--s->ref == 0) {
    g_live_com--;
    free(s->data);
    free(s);
    return 0;
  }
  return (ULONG)s->ref;
}

static HRESULT mock_stream_read(IStream *s, void *pv, ULONG cb, ULONG *pcb_read) {
  size_t rem = (s->pos < s->len) ? (s->len - s->pos) : 0;
  size_t take = ((size_t)cb < rem) ? (size_t)cb : rem;
  if (take > 0) memcpy(pv, s->data + s->pos, take);
  s->pos += take;
  if (pcb_read) *pcb_read = (ULONG)take;
  return S_OK;
}

static HRESULT mock_stream_seek(IStream *s, LARGE_INTEGER move, DWORD origin, ULARGE_INTEGER *new_pos) {
  if (origin != STREAM_SEEK_SET || move.QuadPart < 0) return E_INVALIDARG;
  s->pos = (size_t)move.QuadPart;
  if (new_pos) new_pos->QuadPart = (ULONGLONG)s->pos;
  return S_OK;
}

static HRESULT mock_stream_stat(IStream *s, STATSTG *stg, DWORD flag) {
  (void)flag;
  memset(stg, 0, sizeof(*stg));
  stg->cbSize.QuadPart = (ULONGLONG)s->len;
  return S_OK;
}

static const IStreamVtbl g_stream_vtbl = {
  mock_stream_release, mock_stream_read, mock_stream_seek, mock_stream_stat
};

#define IStream_Release(s) ((s)->lpVtbl->Release(s))

static IStream *SHCreateMemStream(const BYTE *init, UINT len) {
  IStream *s = (IStream *)calloc(1, sizeof(*s));
  assert(s != NULL);
  s->lpVtbl = &g_stream_vtbl;
  s->ref = 1;
  s->len = len;
  s->data = (uint8_t *)malloc(len);
  assert(s->data != NULL);
  memcpy(s->data, init, len);
  g_live_com++;
  return s;
}

static HRESULT CreateStreamOnHGlobal(void *hg, BOOL del_on_rel, IStream **out) {
  (void)hg; (void)del_on_rel;
  IStream *s = (IStream *)calloc(1, sizeof(*s));
  if (!s) return E_OUTOFMEMORY;
  s->lpVtbl = &g_stream_vtbl;
  s->ref = 1;
  g_live_com++;
  *out = s;
  return S_OK;
}

static HRESULT SHCreateStreamOnFileEx(LPCWSTR path, DWORD mode, DWORD attrs, BOOL create, IStream *tmpl, IStream **out) {
  (void)path; (void)mode; (void)attrs; (void)create; (void)tmpl; (void)out;
  return E_FAIL;
}

/* ---- WIC COM Objects ---- */
typedef struct IWICBitmapSource {
  int ref;
  uint32_t w, h;
  WICPixelFormatGUID fmt;
  uint8_t sample_bgra[4];
} IWICBitmapSource;
typedef IWICBitmapSource IWICBitmap;
typedef IWICBitmapSource IWICBitmapScaler;
typedef IWICBitmapSource IWICFormatConverter;
typedef struct { int ref; } IWICBitmapDecoder;
typedef struct { int ref; } IWICBitmapFrameDecode;
typedef struct { int ref; } IPropertyBag2;

typedef struct {
  int ref;
  IStream *stream;
  uint32_t w, h;
  uint8_t sample_bgra[4];
} IWICBitmapEncoder;

typedef struct {
  int ref;
  IWICBitmapEncoder *enc;
} IWICBitmapFrameEncode;

typedef struct { int ref; } IWICImagingFactory;

static IWICBitmapSource *mock_wic_src_new(uint32_t w, uint32_t h, const WICPixelFormatGUID *fmt,
                                          const uint8_t sample_bgra[4]) {
  IWICBitmapSource *s = (IWICBitmapSource *)calloc(1, sizeof(*s));
  assert(s != NULL);
  s->ref = 1;
  s->w = w;
  s->h = h;
  s->fmt = *fmt;
  memcpy(s->sample_bgra, sample_bgra, 4);
  g_live_com++;
  return s;
}

static ULONG IWICBitmapSource_AddRef(IWICBitmapSource *s) { return (ULONG)(++s->ref); }
static ULONG IWICBitmapSource_Release(IWICBitmapSource *s) {
  if (--s->ref == 0) {
    g_live_com--;
    free(s);
    return 0;
  }
  return (ULONG)s->ref;
}
static HRESULT IWICBitmapSource_GetSize(IWICBitmapSource *s, UINT *w, UINT *h) {
  *w = s->w;
  *h = s->h;
  return S_OK;
}
static HRESULT IWICBitmapSource_GetPixelFormat(IWICBitmapSource *s, WICPixelFormatGUID *fmt) {
  *fmt = s->fmt;
  return S_OK;
}

static ULONG IWICBitmap_Release(IWICBitmap *b) { return IWICBitmapSource_Release(b); }
static HRESULT IWICBitmap_QueryInterface(IWICBitmap *b, REFIID iid, void **out) {
  (void)iid;
  IWICBitmapSource_AddRef(b);
  *out = b;
  return S_OK;
}
static ULONG IWICBitmapScaler_Release(IWICBitmapScaler *s) { return IWICBitmapSource_Release(s); }
static HRESULT IWICBitmapScaler_Initialize(IWICBitmapScaler *s, IWICBitmapSource *src,
                                           UINT w, UINT h, WICBitmapInterpolationMode mode) {
  (void)mode;
  s->w = w;
  s->h = h;
  s->fmt = src->fmt;
  memcpy(s->sample_bgra, src->sample_bgra, 4);
  return S_OK;
}
static HRESULT IWICBitmapScaler_QueryInterface(IWICBitmapScaler *s, REFIID iid, void **out) {
  (void)iid;
  IWICBitmapSource_AddRef(s);
  *out = s;
  return S_OK;
}
static ULONG IWICFormatConverter_Release(IWICFormatConverter *c) { return IWICBitmapSource_Release(c); }
static HRESULT IWICFormatConverter_Initialize(IWICFormatConverter *c, IWICBitmapSource *src,
                                              const WICPixelFormatGUID *fmt, WICBitmapDitherType d,
                                              void *pal, double alpha, WICBitmapPaletteType pt) {
  (void)d; (void)pal; (void)alpha; (void)pt;
  c->w = src->w;
  c->h = src->h;
  c->fmt = *fmt;
  memcpy(c->sample_bgra, src->sample_bgra, 4);
  return S_OK;
}
static HRESULT IWICFormatConverter_QueryInterface(IWICFormatConverter *c, REFIID iid, void **out) {
  (void)iid;
  IWICBitmapSource_AddRef(c);
  *out = c;
  return S_OK;
}
static ULONG IWICBitmapDecoder_Release(IWICBitmapDecoder *d) {
  if (--d->ref == 0) { g_live_com--; free(d); return 0; }
  return (ULONG)d->ref;
}
static HRESULT IWICBitmapDecoder_GetFrameCount(IWICBitmapDecoder *d, UINT *n) { (void)d; *n = 0; return E_FAIL; }
static HRESULT IWICBitmapDecoder_GetFrame(IWICBitmapDecoder *d, UINT i, IWICBitmapFrameDecode **f) {
  (void)d; (void)i; *f = NULL; return E_FAIL;
}
static ULONG IWICBitmapFrameDecode_Release(IWICBitmapFrameDecode *f) {
  if (--f->ref == 0) { g_live_com--; free(f); return 0; }
  return (ULONG)f->ref;
}
static HRESULT IWICBitmapFrameDecode_QueryInterface(IWICBitmapFrameDecode *f, REFIID iid, void **out) {
  (void)f; (void)iid; *out = NULL; return E_FAIL;
}
static ULONG IPropertyBag2_Release(IPropertyBag2 *p) {
  if (--p->ref == 0) { g_live_com--; free(p); return 0; }
  return (ULONG)p->ref;
}
static HRESULT IPropertyBag2_Write(IPropertyBag2 *p, ULONG n, PROPBAG2 *opts, VARIANT *vals) {
  (void)p; (void)n; (void)opts; (void)vals;
  return S_OK;
}

static ULONG IWICBitmapEncoder_Release(IWICBitmapEncoder *e) {
  if (--e->ref == 0) {
    if (e->stream) IStream_Release(e->stream);
    g_live_com--;
    free(e);
    return 0;
  }
  return (ULONG)e->ref;
}
static HRESULT IWICBitmapEncoder_Initialize(IWICBitmapEncoder *e, IStream *s, WICBitmapEncoderCacheOption opt) {
  (void)opt;
  s->ref++;
  e->stream = s;
  return S_OK;
}
static HRESULT IWICBitmapEncoder_CreateNewFrame(IWICBitmapEncoder *e, IWICBitmapFrameEncode **f, IPropertyBag2 **p) {
  if (p) *p = NULL;
  IWICBitmapFrameEncode *fe = (IWICBitmapFrameEncode *)calloc(1, sizeof(*fe));
  if (!fe) return E_OUTOFMEMORY;
  fe->ref = 1;
  fe->enc = e;
  e->ref++;
  g_live_com++;
  *f = fe;
  return S_OK;
}
static HRESULT IWICBitmapEncoder_Commit(IWICBitmapEncoder *e) {
  /* Emit a deterministic PNG-magic payload with size + sample pixel metadata + optional padding. */
  size_t base_len = 24;
  size_t total = base_len + g_mock_png_pad_bytes;
  uint8_t *buf = (uint8_t *)calloc(1, total);
  if (!buf) return E_OUTOFMEMORY;
  static const uint8_t png_sig[8] = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
  memcpy(buf, png_sig, 8);
  buf[8] = (uint8_t)(e->w & 0xFF);
  buf[9] = (uint8_t)(e->h & 0xFF);
  memcpy(buf + 10, e->sample_bgra, 4);
  g_last_encoded_alpha = (int)e->sample_bgra[3];
  free(e->stream->data);
  e->stream->data = buf;
  e->stream->len = total;
  e->stream->pos = total;
  return S_OK;
}

static ULONG IWICBitmapFrameEncode_Release(IWICBitmapFrameEncode *f) {
  if (--f->ref == 0) {
    if (f->enc) IWICBitmapEncoder_Release(f->enc);
    g_live_com--;
    free(f);
    return 0;
  }
  return (ULONG)f->ref;
}
static HRESULT IWICBitmapFrameEncode_Initialize(IWICBitmapFrameEncode *f, IPropertyBag2 *p) { (void)f; (void)p; return S_OK; }
static HRESULT IWICBitmapFrameEncode_SetSize(IWICBitmapFrameEncode *f, UINT w, UINT h) {
  f->enc->w = w;
  f->enc->h = h;
  return S_OK;
}
static HRESULT IWICBitmapFrameEncode_SetPixelFormat(IWICBitmapFrameEncode *f, WICPixelFormatGUID *fmt) {
  (void)f; (void)fmt;
  return S_OK;
}
static HRESULT IWICBitmapFrameEncode_WriteSource(IWICBitmapFrameEncode *f, IWICBitmapSource *src, WICRect *rc) {
  (void)rc;
  f->enc->w = src->w;
  f->enc->h = src->h;
  memcpy(f->enc->sample_bgra, src->sample_bgra, 4);
  return S_OK;
}
static HRESULT IWICBitmapFrameEncode_Commit(IWICBitmapFrameEncode *f) { (void)f; return S_OK; }

static ULONG IWICImagingFactory_Release(IWICImagingFactory *f) {
  if (--f->ref == 0) { g_live_com--; free(f); return 0; }
  return (ULONG)f->ref;
}
static HRESULT IWICImagingFactory_CreateBitmapScaler(IWICImagingFactory *f, IWICBitmapScaler **out) {
  (void)f;
  uint8_t zero[4] = {0, 0, 0, 0};
  *out = mock_wic_src_new(1, 1, &GUID_WICPixelFormat32bppBGRA, zero);
  return S_OK;
}
static HRESULT IWICImagingFactory_CreateFormatConverter(IWICImagingFactory *f, IWICFormatConverter **out) {
  (void)f;
  uint8_t zero[4] = {0, 0, 0, 0};
  *out = mock_wic_src_new(1, 1, &GUID_WICPixelFormat32bppBGRA, zero);
  return S_OK;
}
static HRESULT IWICImagingFactory_CreateEncoder(IWICImagingFactory *f, const GUID *fmt, const GUID *vendor,
                                                IWICBitmapEncoder **out) {
  (void)f; (void)fmt; (void)vendor;
  IWICBitmapEncoder *e = (IWICBitmapEncoder *)calloc(1, sizeof(*e));
  if (!e) return E_OUTOFMEMORY;
  e->ref = 1;
  g_live_com++;
  *out = e;
  return S_OK;
}
static HRESULT IWICImagingFactory_CreateDecoderFromStream(IWICImagingFactory *f, IStream *s, const GUID *v,
                                                          WICDecodeOptions opt, IWICBitmapDecoder **out) {
  (void)f; (void)s; (void)v; (void)opt; *out = NULL; return E_FAIL;
}
static HRESULT IWICImagingFactory_CreateBitmapFromMemory(IWICImagingFactory *f, UINT w, UINT h,
                                                         const WICPixelFormatGUID *fmt, UINT stride,
                                                         UINT buf_sz, BYTE *buf, IWICBitmap **out) {
  (void)f; (void)stride;
  if (!buf || buf_sz < 4) return E_INVALIDARG;
  *out = mock_wic_src_new(w, h, fmt, buf);
  return S_OK;
}
static HRESULT IWICImagingFactory_CreateBitmapFromHICON(IWICImagingFactory *f, HICON hicon, IWICBitmap **out) {
  (void)f;
  if (!hicon) return E_INVALIDARG;
  *out = mock_wic_src_new(hicon->w, hicon->h, &GUID_WICPixelFormat32bppBGRA, hicon->bgra);
  return S_OK;
}

static HRESULT CoCreateInstance(REFCLSID clsid, void *outer, DWORD ctx, REFIID riid, void **out) {
  (void)clsid; (void)outer; (void)ctx; (void)riid;
  *out = NULL;
  if (FAILED(g_wic_factory_hr)) return g_wic_factory_hr;
  IWICImagingFactory *f = (IWICImagingFactory *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->ref = 1;
  g_live_com++;
  *out = f;
  return S_OK;
}

/* ---- Shell COM & Icon Extractors ---- */
typedef struct {
  int ref;
  wchar_t name[1024];
} IShellItemImageFactory;

static ULONG IShellItemImageFactory_Release(IShellItemImageFactory *f) {
  if (--f->ref == 0) { g_live_com--; free(f); return 0; }
  return (ULONG)f->ref;
}

static HRESULT SHCreateItemFromParsingName(LPCWSTR path, void *bc, REFIID riid, void **out) {
  (void)bc; (void)riid;
  g_shell_item_calls++;
  *out = NULL;
  if (!path) return E_INVALIDARG;
  wcsncpy(g_last_shell_parsing_name, path, (sizeof(g_last_shell_parsing_name) / sizeof(wchar_t)) - 1);
  g_last_shell_parsing_name[(sizeof(g_last_shell_parsing_name) / sizeof(wchar_t)) - 1] = L'\0';
  if (g_shell_item_fail) return E_FAIL;
  if (g_shell_reject_ext_prefix && wcsncmp(path, L"\\\\?\\", 4) == 0) return E_FAIL;

  int is_arc_uwp = (mock_wcsicmp(path, L"shell:AppsFolder\\TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc") == 0);
  int is_dia_uwp = (mock_wcsicmp(path, L"shell:AppsFolder\\TheBrowserCompany.Dia_ttt1ap7aakyb4!Dia") == 0);
  const MockFileEntry *fe = (is_arc_uwp || is_dia_uwp) ? NULL : mock_fs_find(path);
  if (!is_arc_uwp && !is_dia_uwp && !fe) return E_FAIL;

  IShellItemImageFactory *f = (IShellItemImageFactory *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->ref = 1;
  wcsncpy(f->name, path, (sizeof(f->name) / sizeof(wchar_t)) - 1);
  g_live_com++;
  *out = f;
  return S_OK;
}

static HRESULT IShellItemImageFactory_GetImage(IShellItemImageFactory *f, SIZE sz, SIIGBF flags, HBITMAP *out) {
  (void)flags;
  *out = NULL;
  if (mock_wcsicmp(f->name, L"shell:AppsFolder\\TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc") == 0) {
    *out = mock_bmp_create((uint32_t)sz.cx, (uint32_t)sz.cy, 32, 0x33, 0x66, 0xFF, 0xCC, 0);
    return S_OK;
  }
  if (mock_wcsicmp(f->name, L"shell:AppsFolder\\TheBrowserCompany.Dia_ttt1ap7aakyb4!Dia") == 0) {
    *out = mock_bmp_create((uint32_t)sz.cx, (uint32_t)sz.cy, 32, 0x22, 0xAA, 0x88, 0xEE, 0);
    return S_OK;
  }
  const MockFileEntry *fe = mock_fs_find(f->name);
  if (!fe) return E_FAIL;
  *out = mock_bmp_create((uint32_t)sz.cx, (uint32_t)sz.cy, fe->bm_bpp,
                         fe->pixel_r, fe->pixel_g, fe->pixel_b, fe->pixel_a, 0);
  return S_OK;
}

static DWORD_PTR SHGetFileInfoW(LPCWSTR path, DWORD attrs, SHFILEINFOW *sfi, UINT cb, UINT flags) {
  (void)attrs; (void)cb; (void)flags;
  g_shgfi_calls++;
  /* Enforce MAX_PATH / no-\\?\ invariant: SHGetFileInfoW must never receive >= MAX_PATH or \\?\ paths. */
  if (!path || wcslen(path) >= MAX_PATH || wcsncmp(path, L"\\\\?\\", 4) == 0) {
    g_shgfi_bad_path++;
    return 0;
  }
  if (g_shgfi_fail || !sfi) return 0;
  const MockFileEntry *fe = mock_fs_find(path);
  if (!fe) return 0;
  sfi->hIcon = mock_bmp_create(48, 48, 32, fe->pixel_r, fe->pixel_g, fe->pixel_b, fe->pixel_a, 1);
  return 1;
}

static HRESULT SHLoadIndirectString(LPCWSTR src, LPWSTR out, UINT out_cch, void **reserved) {
  (void)src; (void)out; (void)out_cch; (void)reserved;
  return E_FAIL;
}

static HRESULT SHDefExtractIconW(LPCWSTR path, int idx, UINT flags, HICON *large, HICON *small, UINT sz) {
  (void)idx; (void)flags; (void)small; (void)sz;
  g_shdef_icon_calls++;
  if (large) *large = NULL;
  if (g_shdef_fail || !large) return E_FAIL;
  const MockFileEntry *fe = mock_fs_find(path);
  if (!fe) return E_FAIL;
  *large = mock_bmp_create(48, 48, 32, fe->pixel_r, fe->pixel_g, fe->pixel_b, fe->pixel_a, 1);
  return S_OK;
}

static UINT ExtractIconExW(LPCWSTR path, int idx, HICON *large, HICON *small, UINT n) {
  (void)idx; (void)small; (void)n;
  g_extract_icon_calls++;
  if (!large) return 0;
  *large = NULL;
  const MockFileEntry *fe = mock_fs_find(path);
  if (!fe) return 0;
  *large = mock_bmp_create(48, 48, 32, fe->pixel_r, fe->pixel_g, fe->pixel_b, fe->pixel_a, 1);
  return 1;
}

/* Include production browser_import_native.c directly to test the exact Windows code path. */
#include "browser_import_native.c"

static void reset_mocks(void) {
  g_live_com = 0;
  g_live_hbm = 0;
  g_live_hicon = 0;
  g_live_hdc = 0;
  g_co_init_calls = 0;
  g_co_uninit_calls = 0;
  g_co_uninit_underflow = 0;
  g_co_balance = 0;
  g_shell_item_calls = 0;
  g_get_file_attr_calls = 0;
  g_shgfi_calls = 0;
  g_shgfi_bad_path = 0;
  g_shdef_icon_calls = 0;
  g_extract_icon_calls = 0;
  g_reg_get_value_calls = 0;
  g_reg_bad_flags = 0;
  g_co_init_hr = S_OK;
  g_wic_factory_hr = S_OK;
  g_mock_png_pad_bytes = 0;
  g_shell_item_fail = 0;
  g_shell_reject_ext_prefix = 0;
  g_shgfi_fail = 0;
  g_shdef_fail = 0;
  g_long_path_requires_ext_prefix = 0;
  g_expand_env_force_overflow = 0;
  g_last_encoded_alpha = -1;
  g_last_shell_parsing_name[0] = L'\0';
  mock_fs_clear();
  mock_reg_clear();
}

static void assert_zero_leaks(const char *ctx) {
  if (g_live_com != 0 || g_live_hbm != 0 || g_live_hicon != 0 || g_live_hdc != 0 ||
      g_co_balance != 0 || g_co_uninit_underflow != 0 || g_reg_bad_flags != 0 ||
      g_shgfi_bad_path != 0) {
    fprintf(stderr,
            "LEAK/INVARIANT FAILURE in %s: com=%d hbm=%d hicon=%d hdc=%d co_bal=%d co_underflow=%d reg_bad_flags=%d shgfi_bad_path=%d\n",
            ctx, g_live_com, g_live_hbm, g_live_hicon, g_live_hdc,
            g_co_balance, g_co_uninit_underflow, g_reg_bad_flags, g_shgfi_bad_path);
    abort();
  }
}

static void test_normal_exe_and_fallbacks(void) {
  reset_mocks();
  const wchar_t *chrome = L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe";
  mock_fs_add(chrome, FILE_ATTRIBUTE_NORMAL, 0xEA, 0x43, 0x35, 0x80, 32);

  /* Primary path: IShellItemImageFactory::GetImage -> 48x48 BGRA PNG preserving alpha 0x80. */
  int64_t len = -1;
  uint8_t *png = comma_browser_win_app_icon_png("C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(png[0] == 0x89 && png[1] == 0x50 && png[2] == 0x4E && png[3] == 0x47);
  assert(png[8] == 48 && png[9] == 48);
  assert(g_last_encoded_alpha == 0x80);
  assert(g_co_init_calls == 1 && g_co_uninit_calls == 1);
  assert(g_shell_item_calls == 1 && g_shgfi_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("normal_exe_primary");

  /* Fallback 1: IShellItemImageFactory fails -> SHGetFileInfoW succeeds. */
  g_shell_item_fail = 1;
  len = -1;
  png = comma_browser_win_app_icon_png("C:/Program Files/Google/Chrome/Application/chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_shgfi_calls == 1 && g_shdef_icon_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("normal_exe_shgfi_fallback");

  /* Fallback 2: IShellItemImageFactory + SHGetFileInfoW fail -> SHDefExtractIconW succeeds. */
  g_shgfi_fail = 1;
  len = -1;
  png = comma_browser_win_app_icon_png("C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_shdef_icon_calls == 1 && g_extract_icon_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("normal_exe_shdef_fallback");

  /* Fallback 3: SHDefExtractIconW also fails -> ExtractIconExW succeeds. */
  g_shdef_fail = 1;
  len = -1;
  png = comma_browser_win_app_icon_png("C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_extract_icon_calls == 1);
  comma_browser_free(png);
  assert_zero_leaks("normal_exe_extract_icon_ex_fallback");
}

static void test_uwp_appsfolder_dispatch(void) {
  reset_mocks();
  int64_t len = -1;
  /* Official Arc MSIX AUMID uses !Arc (NOT !App). */
  uint8_t *png = comma_browser_win_app_icon_png(
      "shell:AppsFolder\\TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc", &len);
  assert(png != NULL && len == 24);
  assert(png[0] == 0x89 && png[1] == 0x50 && png[2] == 0x4E && png[3] == 0x47);
  assert(g_last_encoded_alpha == 0xCC);
  assert(g_shell_item_calls == 1);
  assert(g_get_file_attr_calls == 0); /* UWP URI must dispatch to comma_win_shell_item_icon_png, never FS probe */
  assert(g_shgfi_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("uwp_arc_ok");

  /* Stale !App AUMID must fail (rejected by mock Shell representing real Arc AppxManifest.xml). */
  len = 999;
  png = comma_browser_win_app_icon_png(
      "shell:AppsFolder\\TheBrowserCompany.Arc_ttt1ap7aakyb4!App", &len);
  assert(png == NULL && len == 0);
  assert_zero_leaks("uwp_arc_stale_app_rejected");

  /* Official Dia MSIX AUMID uses !Dia. */
  len = -1;
  png = comma_browser_win_app_icon_png(
      "shell:AppsFolder\\TheBrowserCompany.Dia_ttt1ap7aakyb4!Dia", &len);
  assert(png != NULL && len == 24);
  assert(g_last_encoded_alpha == 0xEE);
  assert(g_get_file_attr_calls == 0 && g_shgfi_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("uwp_dia_ok");

  /* Case-insensitive SHELL:APPSFOLDER\ prefix also accepted. */
  len = -1;
  png = comma_browser_win_app_icon_png(
      "SHELL:APPSFOLDER\\TheBrowserCompany.Arc_ttt1ap7aakyb4!Arc", &len);
  assert(png != NULL && len == 24);
  comma_browser_free(png);
  assert_zero_leaks("uwp_arc_case");

  /* Malformed or non-AppsFolder shell: URIs must be rejected BEFORE touching COM/Shell. */
  int before_co = g_co_init_calls;
  const char *bad_uris[] = {
    "shell:AppsFolder\\",
    "shell:AppsFolder\\.",
    "shell:AppsFolder\\..",
    "shell:AppsFolder\\foo..bar",
    "shell:AppsFolder\\sub\\app",
    "shell:AppsFolder\\sub/app",
    "shell:AppsFolder\\bad*id",
    "shell:ControlPanelFolder",
    "shell:Desktop",
  };
  for (size_t i = 0; i < sizeof(bad_uris) / sizeof(bad_uris[0]); i++) {
    len = 999;
    png = comma_browser_win_app_icon_png(bad_uris[i], &len);
    assert(png == NULL && len == 0);
  }
  assert(g_co_init_calls == before_co);
  assert_zero_leaks("uwp_bad_uris");
}

static void test_non_ascii_and_long_paths(void) {
  reset_mocks();
  /* Non-ASCII user directory (UTF-8 "张伟" -> U+5F20 U+4F1F) */
  const wchar_t *cn_path = L"C:\\Users\\\u5f20\u4f1f\\AppData\\Local\\Google\\Chrome\\Application\\chrome.exe";
  mock_fs_add(cn_path, FILE_ATTRIBUTE_NORMAL, 0x10, 0x20, 0x30, 0xFF, 32);

  int64_t len = -1;
  uint8_t *png = comma_browser_win_app_icon_png(
      "C:/Users/\xe5\xbc\xa0\xe4\xbc\x9f/AppData/Local/Google/Chrome/Application/chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(mock_wcsicmp(g_last_shell_parsing_name, cn_path) == 0);
  comma_browser_free(png);
  assert_zero_leaks("non_ascii_path");

  /* Helper to build an exact-length ASCII Windows executable path `C:\Users\...\chrome.exe`. */
  struct { size_t target_len; int expect_shgfi; } boundaries[3] = {
    { 259, 1 }, /* < MAX_PATH: SHGetFileInfoW fallback allowed */
    { 260, 0 }, /* == MAX_PATH: MUST skip SHGetFileInfoW */
    { 261, 0 }, /* > MAX_PATH: MUST skip SHGetFileInfoW */
  };
  for (size_t bi = 0; bi < 3; bi++) {
    reset_mocks();
    wchar_t bw[320];
    char bu8[320];
    const char *prefix = "C:\\Users\\";
    const char *suffix = "\\chrome.exe";
    size_t plen = strlen(prefix);
    size_t slen = strlen(suffix);
    size_t pad = boundaries[bi].target_len - plen - slen;
    assert(pad > 0 && pad < 260);
    size_t pos = 0;
    for (size_t j = 0; j < plen; j++) { bw[pos] = (wchar_t)prefix[j]; bu8[pos] = prefix[j]; pos++; }
    for (size_t j = 0; j < pad; j++) {
      char c = (j % 20 == 19 && j + 1 < pad) ? '\\' : 'a';
      bw[pos] = (wchar_t)c;
      bu8[pos] = c;
      pos++;
    }
    for (size_t j = 0; j < slen; j++) { bw[pos] = (wchar_t)suffix[j]; bu8[pos] = suffix[j]; pos++; }
    bw[pos] = L'\0';
    bu8[pos] = '\0';
    assert(wcslen(bw) == boundaries[bi].target_len);
    mock_fs_add(bw, FILE_ATTRIBUTE_NORMAL, 0x44, 0x55, 0x66, 0xFF, 32);

    /* Force Shell Item failure to verify SHGetFileInfoW boundary gating! */
    g_shell_item_fail = 1;
    len = -1;
    png = comma_browser_win_app_icon_png(bu8, &len);
    assert(png != NULL && len == 24);
    if (boundaries[bi].expect_shgfi) {
      assert(g_shgfi_calls == 1);
    } else {
      assert(g_shgfi_calls == 0);
      assert(g_shdef_icon_calls >= 1);
    }
    comma_browser_free(png);
    assert_zero_leaks("max_path_boundary");
  }

  /* Long path (>260 chars) where Win32 requires \\?\ extended prefix: never calls SHGetFileInfoW. */
  reset_mocks();
  g_long_path_requires_ext_prefix = 1;
  wchar_t long_w[320];
  char long_u8[360];
  wcscpy(long_w, L"C:\\Users\\");
  strcpy(long_u8, "C:\\Users\\");
  for (int i = 0; i < 14; i++) {
    wcscat(long_w, L"very_long_segment_01\\");
    strcat(long_u8, "very_long_segment_01\\");
  }
  wcscat(long_w, L"chrome.exe");
  strcat(long_u8, "chrome.exe");
  assert(wcslen(long_w) > 260);
  mock_fs_add(long_w, FILE_ATTRIBUTE_NORMAL, 0x44, 0x55, 0x66, 0xFF, 32);

  len = -1;
  png = comma_browser_win_app_icon_png(long_u8, &len);
  assert(png != NULL && len == 24);
  assert(wcsncmp(g_last_shell_parsing_name, L"\\\\?\\", 4) == 0);
  assert(g_shgfi_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("long_path_ext_fallback");

  /* Already \\?\-prefixed path: never calls SHGetFileInfoW even when Shell Item fails. */
  reset_mocks();
  const wchar_t *short_chrome = L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe";
  mock_fs_add(short_chrome, FILE_ATTRIBUTE_NORMAL, 0x11, 0x22, 0x33, 0xFF, 32);
  g_shell_item_fail = 1;
  len = -1;
  png = comma_browser_win_app_icon_png("\\\\?\\C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_shgfi_calls == 0);
  assert(g_shdef_icon_calls >= 1);
  comma_browser_free(png);
  assert_zero_leaks("already_ext_prefix_no_shgfi");

  /* Already \\?\-prefixed path when Shell rejects \\?\ prefix: falls back to unprefixed Shell Item
   * and still never touches SHGetFileInfoW. */
  reset_mocks();
  mock_fs_add(short_chrome, FILE_ATTRIBUTE_NORMAL, 0x11, 0x22, 0x33, 0xFF, 32);
  g_shell_reject_ext_prefix = 1;
  len = -1;
  png = comma_browser_win_app_icon_png("\\\\?\\C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_shgfi_calls == 0);
  assert(mock_wcsicmp(g_last_shell_parsing_name, short_chrome) == 0);
  comma_browser_free(png);
  assert_zero_leaks("already_ext_prefix_shell_rejects_prefix");
}

static void test_rejections_and_size_cap(void) {
  reset_mocks();
  const wchar_t *exe = L"C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe";
  const wchar_t *dir = L"C:\\Program Files\\BraveSoftware";
  mock_fs_add(exe, FILE_ATTRIBUTE_NORMAL, 0xFF, 0x66, 0x00, 0xFF, 32);
  mock_fs_add(dir, FILE_ATTRIBUTE_DIRECTORY, 0, 0, 0, 0, 32);

  /* Invalid / missing / unsafe paths must fail closed with NULL & *out_len == 0 without entering COM. */
  const char *bad_inputs[] = {
    "",
    "chrome.exe",
    ".\\chrome.exe",
    "..\\chrome.exe",
    "C:chrome.exe",
    "C:\\",
    "C:\\Program Files\\..\\Windows\\notepad.exe",
    "C:\\Program Files\\.\\brave.exe",
    "C:\\Program Files\\BraveSoftware\\brave.exe:ads",
    "C:\\Program Files\\BraveSoftware\\*.exe",
    "\"C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe\"",
    "\\\\server\\share\\chrome.exe",
    "\\\\.\\C:\\chrome.exe",
    "\\\\?\\UNC\\server\\share\\chrome.exe",
    "C:\\Program Files\\BraveSoftware", /* directory */
    "C:\\Program Files\\Missing\\missing.exe", /* nonexistent */
    "C:\\Bad\nPath\\chrome.exe", /* control char */
    "C:\\Bad\xFF\xFE\\chrome.exe", /* invalid UTF-8 */
  };
  int64_t len = 123;
  assert(comma_browser_win_app_icon_png(NULL, &len) == NULL && len == 0);
  for (size_t i = 0; i < sizeof(bad_inputs) / sizeof(bad_inputs[0]); i++) {
    len = 123;
    uint8_t *p = comma_browser_win_app_icon_png(bad_inputs[i], &len);
    assert(p == NULL && len == 0);
  }
  assert(g_co_init_calls == 0); /* None of the invalid/missing inputs should touch COM/WIC */
  assert_zero_leaks("bad_inputs");

  /* Exact size cap boundary: 32768 bytes succeeds, 32769 bytes fails closed with NULL & *out_len == 0. */
  g_mock_png_pad_bytes = COMMA_WIN_ICON_MAX_BYTES - 24U;
  len = -1;
  uint8_t *exact = comma_browser_win_app_icon_png(
      "C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe", &len);
  assert(exact != NULL && len == (int64_t)COMMA_WIN_ICON_MAX_BYTES);
  comma_browser_free(exact);
  assert_zero_leaks("exact_32768_cap");

  g_mock_png_pad_bytes = (COMMA_WIN_ICON_MAX_BYTES - 24U) + 1U;
  len = 999;
  uint8_t *over = comma_browser_win_app_icon_png(
      "C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe", &len);
  assert(over == NULL && len == 0);
  assert_zero_leaks("over_32768_cap");
}

static void test_com_sta_and_wic_failures(void) {
  reset_mocks();
  const wchar_t *edge = L"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
  mock_fs_add(edge, FILE_ATTRIBUTE_NORMAL, 0x00, 0x78, 0xD7, 0xFF, 32);

  /* RPC_E_CHANGED_MODE: thread already in another apartment -> succeeds, CoUninitialize MUST NOT run. */
  g_co_init_hr = RPC_E_CHANGED_MODE;
  int64_t len = -1;
  uint8_t *png = comma_browser_win_app_icon_png(
      "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_co_init_calls == 1 && g_co_uninit_calls == 0);
  comma_browser_free(png);
  assert_zero_leaks("rpc_e_changed_mode");

  /* S_FALSE: already initialized STA -> succeeds AND pairs CoUninitialize. */
  reset_mocks();
  mock_fs_add(edge, FILE_ATTRIBUTE_NORMAL, 0x00, 0x78, 0xD7, 0xFF, 32);
  g_co_init_hr = S_FALSE;
  len = -1;
  png = comma_browser_win_app_icon_png(
      "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe", &len);
  assert(png != NULL && len == 24);
  assert(g_co_init_calls == 1 && g_co_uninit_calls == 1);
  comma_browser_free(png);
  assert_zero_leaks("s_false_sta");

  /* CoInitializeEx failure -> returns NULL, never calls CoUninitialize. */
  reset_mocks();
  mock_fs_add(edge, FILE_ATTRIBUTE_NORMAL, 0x00, 0x78, 0xD7, 0xFF, 32);
  g_co_init_hr = E_OUTOFMEMORY;
  len = 42;
  png = comma_browser_win_app_icon_png(
      "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe", &len);
  assert(png == NULL && len == 0);
  assert(g_co_init_calls == 1 && g_co_uninit_calls == 0);
  assert_zero_leaks("co_init_fail");

  /* WIC factory creation failure -> returns NULL, STILL pairs CoUninitialize cleanly. */
  reset_mocks();
  mock_fs_add(edge, FILE_ATTRIBUTE_NORMAL, 0x00, 0x78, 0xD7, 0xFF, 32);
  g_wic_factory_hr = E_FAIL;
  len = 42;
  png = comma_browser_win_app_icon_png(
      "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe", &len);
  assert(png == NULL && len == 0);
  assert(g_co_init_calls == 1 && g_co_uninit_calls == 1);
  assert_zero_leaks("wic_factory_fail");
}

static void test_app_paths_registry(void) {
  reset_mocks();
  const wchar_t *hkcu_exe = L"C:\\Users\\\u5f20\u4f1f\\AppData\\Local\\Google\\Chrome\\Application\\chrome.exe";
  const wchar_t *hklm_exe = L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe";
  const wchar_t *subkey_chrome = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\chrome.exe";
  mock_fs_add(hkcu_exe, FILE_ATTRIBUTE_NORMAL, 1, 2, 3, 255, 32);
  mock_fs_add(hklm_exe, FILE_ATTRIBUTE_NORMAL, 4, 5, 6, 255, 32);

  /* 1. HKCU REG_EXPAND_SZ takes precedence over HKLM and expands %LOCALAPPDATA% to UTF-8 non-ASCII path. */
  mock_reg_add(HKEY_CURRENT_USER, subkey_chrome, REG_EXPAND_SZ,
               L"\"%LOCALAPPDATA%\\Google\\Chrome\\Application\\chrome.exe\"", 0, ERROR_SUCCESS);
  mock_reg_add(HKEY_LOCAL_MACHINE, subkey_chrome, REG_SZ, hklm_exe, 0, ERROR_SUCCESS);

  int64_t len = -1;
  char *path = comma_browser_win_app_path_reg("chrome.exe", &len);
  const char *expect_cn = "C:\\Users\\\xe5\xbc\xa0\xe4\xbc\x9f\\AppData\\Local\\Google\\Chrome\\Application\\chrome.exe";
  assert(path != NULL && len == (int64_t)strlen(expect_cn) && strcmp(path, expect_cn) == 0);
  assert(g_reg_bad_flags == 0);
  comma_browser_free(path);
  assert_zero_leaks("reg_hkcu_expand_priority");

  /* 2. Invalid/missing HKCU value falls back cleanly to valid quoted HKLM value. */
  reset_mocks();
  mock_fs_add(hklm_exe, FILE_ATTRIBUTE_NORMAL, 4, 5, 6, 255, 32);
  mock_reg_add(HKEY_CURRENT_USER, subkey_chrome, REG_SZ,
               L"\"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe\" --profile-directory=Default",
               0, ERROR_SUCCESS);
  mock_reg_add(HKEY_LOCAL_MACHINE, subkey_chrome, REG_SZ,
               L"  \"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe\"  ", 0, ERROR_SUCCESS);

  len = -1;
  path = comma_browser_win_app_path_reg("chrome.exe", &len);
  assert(path != NULL && strcmp(path, "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe") == 0);
  comma_browser_free(path);
  assert_zero_leaks("reg_hkcu_args_fallback_hklm");

  /* 3. Reject relative, UNC, non-.exe, nonexistent, embedded NUL, ERROR_MORE_DATA, unexpanded %VAR%, overflow. */
  const wchar_t *subkey_edge = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\msedge.exe";
  const wchar_t *bad_reg_vals[] = {
    L"msedge.exe",
    L".\\msedge.exe",
    L"\\\\server\\share\\msedge.exe",
    L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.dll",
    L"C:\\Program Files\\Missing\\msedge.exe",
    L"%UNKNOWN_ENV%\\msedge.exe",
    L"\"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe\" --flag",
    L"C:\\Program Files\\Google\\Chrome\\Application\\..\\chrome.exe",
    L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe:stream",
  };
  for (size_t i = 0; i < sizeof(bad_reg_vals) / sizeof(bad_reg_vals[0]); i++) {
    reset_mocks();
    mock_fs_add(hklm_exe, FILE_ATTRIBUTE_NORMAL, 1, 2, 3, 255, 32);
    mock_reg_add(HKEY_LOCAL_MACHINE, subkey_edge, REG_SZ, bad_reg_vals[i], 0, ERROR_SUCCESS);
    len = 99;
    assert(comma_browser_win_app_path_reg("msedge.exe", &len) == NULL && len == 0);
  }

  /* Embedded NUL rejection */
  reset_mocks();
  mock_fs_add(hklm_exe, FILE_ATTRIBUTE_NORMAL, 1, 2, 3, 255, 32);
  static const wchar_t embedded_nul_val[] = L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe\0EXTRA";
  mock_reg_add(HKEY_LOCAL_MACHINE, subkey_chrome, REG_SZ, embedded_nul_val,
               (sizeof(embedded_nul_val) / sizeof(wchar_t)), ERROR_SUCCESS);
  len = 99;
  assert(comma_browser_win_app_path_reg("chrome.exe", &len) == NULL && len == 0);

  /* ERROR_MORE_DATA truncation rejection */
  reset_mocks();
  mock_reg_add(HKEY_LOCAL_MACHINE, subkey_chrome, REG_SZ, hklm_exe, 0, ERROR_MORE_DATA);
  len = 99;
  assert(comma_browser_win_app_path_reg("chrome.exe", &len) == NULL && len == 0);

  /* ExpandEnvironmentStringsW overflow rejection */
  reset_mocks();
  mock_fs_add(hkcu_exe, FILE_ATTRIBUTE_NORMAL, 1, 2, 3, 255, 32);
  mock_reg_add(HKEY_CURRENT_USER, subkey_chrome, REG_EXPAND_SZ,
               L"%LOCALAPPDATA%\\Google\\Chrome\\Application\\chrome.exe", 0, ERROR_SUCCESS);
  g_expand_env_force_overflow = 1;
  len = 99;
  assert(comma_browser_win_app_path_reg("chrome.exe", &len) == NULL && len == 0);

  /* HKCU path fits in 4096 wchar_t but expands to >4096 UTF-8 bytes -> must continue and return valid HKLM. */
  reset_mocks();
  wchar_t huge_utf8_w[1700];
  size_t hp = 0;
  const wchar_t *hpre = L"C:\\";
  for (size_t i = 0; hpre[i]; i++) huge_utf8_w[hp++] = hpre[i];
  for (size_t i = 0; i < 1500; i++) {
    huge_utf8_w[hp++] = (i > 0 && i % 20 == 0) ? L'\\' : L'\u5f20'; /* 3 UTF-8 bytes per CJK char -> ~4360 bytes */
  }
  const wchar_t *hsuf = L"\\chrome.exe";
  for (size_t i = 0; hsuf[i]; i++) huge_utf8_w[hp++] = hsuf[i];
  huge_utf8_w[hp] = L'\0';
  int64_t check_u8_len = 0;
  char *check_u8 = bi_win_utf8_from_wide(huge_utf8_w, &check_u8_len);
  assert(check_u8 != NULL && check_u8_len > (int64_t)BI_WIN_APP_PATH_MAX_UTF8);
  free(check_u8);
  mock_fs_add(huge_utf8_w, FILE_ATTRIBUTE_NORMAL, 1, 2, 3, 255, 32);
  mock_fs_add(hklm_exe, FILE_ATTRIBUTE_NORMAL, 4, 5, 6, 255, 32);
  mock_reg_add(HKEY_CURRENT_USER, subkey_chrome, REG_SZ, huge_utf8_w, 0, ERROR_SUCCESS);
  mock_reg_add(HKEY_LOCAL_MACHINE, subkey_chrome, REG_SZ, hklm_exe, 0, ERROR_SUCCESS);
  len = -1;
  path = comma_browser_win_app_path_reg("chrome.exe", &len);
  assert(path != NULL && strcmp(path, "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe") == 0);
  comma_browser_free(path);
  assert_zero_leaks("reg_hkcu_over_4096_utf8_falls_back_to_hklm");

  /* Invalid exe_name inputs must be rejected before calling RegGetValueW */
  reset_mocks();
  const char *bad_names[] = { "", "chrome", "..\\cmd.exe", "a/b.exe", "C:\\chrome.exe", "chrome.exe ", "bad*name.exe" };
  len = 99;
  assert(comma_browser_win_app_path_reg(NULL, &len) == NULL && len == 0);
  for (size_t i = 0; i < sizeof(bad_names) / sizeof(bad_names[0]); i++) {
    len = 99;
    assert(comma_browser_win_app_path_reg(bad_names[i], &len) == NULL && len == 0);
  }
  assert(g_reg_get_value_calls == 0);
  assert_zero_leaks("reg_bad_names");
}

int main(void) {
  test_normal_exe_and_fallbacks();
  test_uwp_appsfolder_dispatch();
  test_non_ascii_and_long_paths();
  test_rejections_and_size_cap();
  test_com_sta_and_wic_failures();
  test_app_paths_registry();
  printf("browser_import_win_icon_test: ALL HOST MOCK TESTS PASSED\n");
  return 0;
}

#else /* defined(_WIN32) */

/* =========================================================================
 * Real Windows SDK compile / link / live smoke test
 * ========================================================================= */
#include <windows.h>

extern uint8_t *comma_browser_win_app_icon_png(const char *path_or_aumid_utf8, int64_t *out_len);
extern char *comma_browser_win_app_path_reg(const char *exe_name_utf8, int64_t *out_len);
extern void comma_browser_free(void *p);

int main(void) {
  int64_t len = 99;
  assert(comma_browser_win_app_icon_png(NULL, &len) == NULL && len == 0);
  len = 99;
  assert(comma_browser_win_app_icon_png("", &len) == NULL && len == 0);
  len = 99;
  assert(comma_browser_win_app_icon_png("relative.exe", &len) == NULL && len == 0);
  len = 99;
  assert(comma_browser_win_app_icon_png("shell:AppsFolder\\", &len) == NULL && len == 0);
  len = 99;
  assert(comma_browser_win_app_icon_png("C:\\Nonexistent\\DefinitelyMissing\\browser.exe", &len) == NULL && len == 0);
  len = 99;
  assert(comma_browser_win_app_path_reg("..\\bad.exe", &len) == NULL && len == 0);

  /* Live smoke on guaranteed Windows system binary (`<SystemDirectory>\cmd.exe`):
   * fail loudly if icon extraction returns NULL or non-48x48 PNG. */
  wchar_t sys_dir[MAX_PATH];
  UINT sys_n = GetSystemDirectoryW(sys_dir, MAX_PATH);
  assert(sys_n > 0 && sys_n < MAX_PATH - 16);
  static const wchar_t k_cmd_suffix[] = L"\\cmd.exe";
  const size_t suffix_n = (sizeof(k_cmd_suffix) / sizeof(wchar_t)); /* includes NUL */
  wchar_t cmd_w[MAX_PATH];
  memcpy(cmd_w, sys_dir, (size_t)sys_n * sizeof(wchar_t));
  memcpy(cmd_w + sys_n, k_cmd_suffix, suffix_n * sizeof(wchar_t));
  char cmd_utf8[MAX_PATH * 3];
  int u8_n = WideCharToMultiByte(CP_UTF8, 0, cmd_w, -1, cmd_utf8, (int)sizeof(cmd_utf8), NULL, NULL);
  assert(u8_n > 1);

  len = 0;
  uint8_t *png = comma_browser_win_app_icon_png(cmd_utf8, &len);
  assert(png != NULL);
  assert(len >= 33 && len <= 32768);
  assert(png[0] == 0x89 && png[1] == 0x50 && png[2] == 0x4E && png[3] == 0x47);
  assert(png[4] == 0x0D && png[5] == 0x0A && png[6] == 0x1A && png[7] == 0x0A);
  assert(png[12] == 'I' && png[13] == 'H' && png[14] == 'D' && png[15] == 'R');
  uint32_t ihdr_w = ((uint32_t)png[16] << 24) | ((uint32_t)png[17] << 16) | ((uint32_t)png[18] << 8) | (uint32_t)png[19];
  uint32_t ihdr_h = ((uint32_t)png[20] << 24) | ((uint32_t)png[21] << 16) | ((uint32_t)png[22] << 8) | (uint32_t)png[23];
  assert(ihdr_w == 48U && ihdr_h == 48U);
  comma_browser_free(png);
  printf("browser_import_win_icon_test: WINDOWS SMOKE PASSED (%lld bytes, 48x48 PNG)\n", (long long)len);
  return 0;
}

#endif /* !defined(_WIN32) */
