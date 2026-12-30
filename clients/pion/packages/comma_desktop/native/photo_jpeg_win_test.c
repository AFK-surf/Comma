/* Native regression test for photo_jpeg.c (Windows WIC path) and win_wic.h.
 *
 * Dual-mode test:
 * 1) On non-Windows hosts (Linux/macOS), compiles photo_jpeg.c + win_wic.h against a pixel-accurate
 *    in-process COM/WIC stand-in with strict COM reference-count leak tracking and runs every case:
 *      cc -std=gnu11 -Wall -Wextra -Werror photo_jpeg_win_test.c -o /tmp/photo_jpeg_win_test && /tmp/photo_jpeg_win_test
 * 2) On Windows (MSVC clang-cl / clang x86_64-pc-windows-msvc or MinGW-w64 UCRT64), compiles and links
 *    against real Windows SDK WIC (ole32, shlwapi, windowscodecs, uuid) and runs the same cases against
 *    real WIC codecs:
 *      x86_64-w64-mingw32-gcc -std=gnu11 -Wall -Wextra -Werror photo_jpeg_win_test.c -lole32 -lshlwapi -lwindowscodecs -luuid -o photo_jpeg_win_test.exe
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#if !defined(_WIN32)
/* =========================================================================
 * Host-portable COM / WIC stand-in for executing photo_jpeg.c's Windows path
 * on Linux with exact EXIF 1..8 pixel verification & COM leak tracking.
 * ========================================================================= */
#define COMMA_PHOTO_JPEG_WIN_TEST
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
typedef wchar_t *LPOLESTR;
typedef int BOOL;

#define TRUE 1
#define FALSE 0
#define S_OK ((HRESULT)0L)
#define S_FALSE ((HRESULT)1L)
#define E_FAIL ((HRESULT)0x80004005L)
#define E_POINTER ((HRESULT)0x80004003L)
#define E_INVALIDARG ((HRESULT)0x80070057L)
#define E_OUTOFMEMORY ((HRESULT)0x8007000EL)
#define E_NOINTERFACE ((HRESULT)0x80004002L)
#define RPC_E_CHANGED_MODE ((HRESULT)0x80010106L)
#define WINCODEC_ERR_COMPONENTNOTFOUND ((HRESULT)0x88982F50L)
#define WINCODEC_ERR_PROPERTYNOTFOUND ((HRESULT)0x88982F40L)
#define SUCCEEDED(hr) (((HRESULT)(hr)) >= 0)
#define FAILED(hr) (((HRESULT)(hr)) < 0)

#define COINIT_MULTITHREADED 0x0
#define COINIT_APARTMENTTHREADED 0x2
#define CLSCTX_INPROC_SERVER 0x1
#define STGM_READ 0x00000000L
#define STGM_SHARE_DENY_NONE 0x00000040L
#define STATFLAG_NONAME 1
#define STREAM_SEEK_SET 0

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
static const GUID GUID_ContainerFormatPng = {0x1b7cfaf4, 0x713f, 0x473c, {0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf}};
static const GUID GUID_ContainerFormatJpeg = {0x19e4a5aa, 0x5662, 0x4fc5, {0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57}};
static const GUID GUID_ContainerFormatTiff = {0x163bcc30, 0xe2e9, 0x4f0b, {0x96, 0x1d, 0xa3, 0xe9, 0xfd, 0xb7, 0x88, 0xa3}};
static const GUID GUID_ContainerFormatHeif = {0xe1e62521, 0x6787, 0x405b, {0xa3, 0x39, 0x50, 0x07, 0x15, 0xb5, 0x76, 0x3f}};
static const GUID GUID_ContainerFormatBmp = {0x0af1d87e, 0xfcfe, 0x4188, {0xbd, 0xeb, 0xa7, 0x90, 0x64, 0x71, 0xcb, 0xe3}};
static const WICPixelFormatGUID GUID_WICPixelFormat8bppGray = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x08}};
static const WICPixelFormatGUID GUID_WICPixelFormat24bppBGR = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c}};
static const WICPixelFormatGUID GUID_WICPixelFormat32bppBGRA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}};
static const WICPixelFormatGUID GUID_WICPixelFormat1bppIndexed = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x01}};

typedef enum {
  WICDecodeMetadataCacheOnDemand = 0,
  WICDecodeMetadataCacheOnLoad = 1
} WICDecodeOptions;

typedef enum {
  WICBitmapNoCache = 0,
  WICBitmapCacheOnDemand = 1,
  WICBitmapCacheOnLoad = 2
} WICBitmapCreateCacheOption;

typedef enum {
  WICBitmapEncoderNoCache = 2
} WICBitmapEncoderCacheOption;

typedef enum {
  WICBitmapInterpolationModeNearestNeighbor = 0,
  WICBitmapInterpolationModeLinear = 1,
  WICBitmapInterpolationModeCubic = 2,
  WICBitmapInterpolationModeFant = 3
} WICBitmapInterpolationMode;

typedef enum {
  WICBitmapDitherTypeNone = 0
} WICBitmapDitherType;

typedef enum {
  WICBitmapPaletteTypeMedianCut = 1
} WICBitmapPaletteType;

typedef enum {
  WICBitmapTransformRotate0 = 0x0,
  WICBitmapTransformRotate90 = 0x1,
  WICBitmapTransformRotate180 = 0x2,
  WICBitmapTransformRotate270 = 0x3,
  WICBitmapTransformFlipHorizontal = 0x8,
  WICBitmapTransformFlipVertical = 0x10
} WICBitmapTransformOptions;

typedef struct { LONGLONG QuadPart; } LARGE_INTEGER;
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
  union {
    uint8_t bVal;
    int16_t iVal;
    int32_t lVal;
    uint16_t uiVal;
    uint32_t ulVal;
    float fltVal;
  };
} PROPVARIANT;
typedef PROPVARIANT VARIANT;
#define V_VT(v) ((v)->vt)
#define V_R4(v) ((v)->fltVal)
static inline void PropVariantInit(PROPVARIANT *p) { memset(p, 0, sizeof(*p)); }
static inline HRESULT PropVariantClear(PROPVARIANT *p) { memset(p, 0, sizeof(*p)); return S_OK; }

typedef struct {
  LPOLESTR pstrName;
} PROPBAG2;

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

/* Mock state & leak counters */
static int g_com_mode = 0; /* 0=uninit, 1=MTA, 2=STA */
static int g_com_ref = 0;
static int g_com_fail_next = 0;
static int g_com_uninit_calls = 0;
static int g_live_com = 0;
static int g_heif_codec_installed = 0;
static int g_heif_has_props_orient = 0;
static uint16_t g_heif_props_orient = 1;
static int g_heif_has_sys_orient = 0;
static uint16_t g_heif_sys_orient = 1;
static uint16_t g_heif_raw_exif_orient = 1;
static int g_fail_cache_from_source = 0;
static float g_last_jpeg_quality = -1.0f;
static int g_jpeg_quality_written = 0;
static int g_jpeg_encode_calls = 0;
static int g_no_sys_orient_for_tiff = 0;

static HRESULT CoInitializeEx(void *reserved, DWORD coinit) {
  (void)reserved;
  if (g_com_fail_next) {
    g_com_fail_next = 0;
    return E_OUTOFMEMORY;
  }
  int req = (coinit == COINIT_APARTMENTTHREADED) ? 2 : 1;
  if (g_com_mode == 0) {
    g_com_mode = req;
    g_com_ref = 1;
    return S_OK;
  }
  if (g_com_mode == req) {
    g_com_ref++;
    return S_FALSE;
  }
  return RPC_E_CHANGED_MODE;
}

static void CoUninitialize(void) {
  g_com_uninit_calls++;
  if (g_com_ref > 0) {
    g_com_ref--;
    if (g_com_ref == 0) g_com_mode = 0;
  }
}

/* Mock IStream */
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
  int ref;
  uint8_t *data;
  size_t len;
  size_t cap;
  size_t pos;
};

#define IStream_Release(s) ((s)->lpVtbl->Release(s))

static HRESULT ms_qi(IStream *s, REFIID r, void **o) { (void)s; (void)r; *o = NULL; return E_NOINTERFACE; }
static ULONG ms_addref(IStream *s) { return (ULONG)++s->ref; }
static ULONG ms_release(IStream *s) {
  if (--s->ref == 0) {
    free(s->data);
    free(s);
    g_live_com--;
    return 0;
  }
  return (ULONG)s->ref;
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
  s->ref = 1;
  g_live_com++;
  if (init && cb > 0) {
    s->data = (uint8_t *)malloc(cb);
    if (!s->data) {
      free(s);
      g_live_com--;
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

static HRESULT SHCreateStreamOnFileEx(const wchar_t *path, DWORD mode, DWORD attrs, BOOL create, IStream *tmpl, IStream **out) {
  (void)path; (void)mode; (void)attrs; (void)create; (void)tmpl;
  *out = NULL;
  return E_FAIL;
}

/* Mock IPropertyBag2 */
typedef struct IPropertyBag2Vtbl {
  ULONG (*Release)(IPropertyBag2 *);
  HRESULT (*Write)(IPropertyBag2 *, ULONG, PROPBAG2 *, VARIANT *);
} IPropertyBag2Vtbl;
struct IPropertyBag2 {
  const IPropertyBag2Vtbl *lpVtbl;
  int ref;
  float quality;
};
#define IPropertyBag2_Release(p) ((p)->lpVtbl->Release(p))
#define IPropertyBag2_Write(p, c, b, v) ((p)->lpVtbl->Write(p, c, b, v))

static ULONG pb_release(IPropertyBag2 *p) {
  if (--p->ref == 0) {
    free(p);
    g_live_com--;
    return 0;
  }
  return (ULONG)p->ref;
}
static HRESULT pb_write(IPropertyBag2 *p, ULONG c, PROPBAG2 *b, VARIANT *v) {
  if (c == 1 && b && b->pstrName && wcscmp(b->pstrName, L"ImageQuality") == 0 && v && v->vt == VT_R4) {
    p->quality = v->fltVal;
    g_last_jpeg_quality = v->fltVal;
    g_jpeg_quality_written = 1;
    return S_OK;
  }
  return E_INVALIDARG;
}
static const IPropertyBag2Vtbl g_pb_vtbl = {pb_release, pb_write};

/* Mock pixel bitmap source (unified struct implementing IWICBitmapSource, FrameDecode, Bitmap, FlipRotator, Scaler, Converter) */
typedef struct MockImg {
  const void *lpVtbl;
  int ref;
  UINT w, h;
  WICPixelFormatGUID fmt;
  uint8_t *rgb; /* w * h * 3 (RGB), NULL for lazy 1bpp header-only BMP */
  int is_1bpp_black;
  GUID container;
  uint16_t heif_props_orient;
  uint16_t sys_orient;
  uint16_t exif_orient;
  int has_heif_props_orient;
  int has_sys_orient;
  int has_exif_orient;
} MockImg;

static uint8_t *mock_materialize_rgb(const MockImg *m) {
  if (m->rgb) {
    size_t sz = (size_t)m->w * m->h * 3;
    uint8_t *copy = (uint8_t *)malloc(sz);
    if (copy) memcpy(copy, m->rgb, sz);
    return copy;
  }
  if (m->is_1bpp_black) {
    /* For large 1bpp tests (e.g. 32768x8 or 12500x8000), avoid allocating 300MB in the mock. */
    return NULL;
  }
  return NULL;
}

typedef struct IWICMetadataQueryReaderVtbl {
  ULONG (*Release)(IWICMetadataQueryReader *);
  HRESULT (*GetMetadataByName)(IWICMetadataQueryReader *, const wchar_t *, PROPVARIANT *);
} IWICMetadataQueryReaderVtbl;
struct IWICMetadataQueryReader {
  const IWICMetadataQueryReaderVtbl *lpVtbl;
  int ref;
  int has_heif_props;
  uint16_t heif_props_val;
  int has_sys;
  uint16_t sys_val;
  int has_exif;
  uint16_t exif_val;
  GUID container;
};
#define IWICMetadataQueryReader_Release(m) ((m)->lpVtbl->Release(m))
#define IWICMetadataQueryReader_GetMetadataByName(m, n, p) ((m)->lpVtbl->GetMetadataByName(m, n, p))

static ULONG mr_release(IWICMetadataQueryReader *m) {
  if (--m->ref == 0) {
    free(m);
    g_live_com--;
    return 0;
  }
  return (ULONG)m->ref;
}
static HRESULT mr_get(IWICMetadataQueryReader *m, const wchar_t *name, PROPVARIANT *pv) {
  if (wcscmp(name, L"/heifProps/Orientation") == 0 && m->has_heif_props &&
      memcmp(&m->container, &GUID_ContainerFormatHeif, sizeof(GUID)) == 0) {
    pv->vt = VT_UI2;
    pv->uiVal = m->heif_props_val;
    return S_OK;
  }
  if (wcscmp(name, L"System.Photo.Orientation") == 0 && m->has_sys) {
    pv->vt = VT_UI2;
    pv->uiVal = m->sys_val;
    return S_OK;
  }
  if (wcscmp(name, L"/ifd/{ushort=274}") == 0 && m->has_exif &&
      (memcmp(&m->container, &GUID_ContainerFormatTiff, sizeof(GUID)) == 0 ||
       memcmp(&m->container, &GUID_ContainerFormatHeif, sizeof(GUID)) == 0)) {
    pv->vt = VT_UI2;
    pv->uiVal = m->exif_val;
    return S_OK;
  }
  if (wcscmp(name, L"/app1/ifd/{ushort=274}") == 0 && m->has_exif &&
      memcmp(&m->container, &GUID_ContainerFormatJpeg, sizeof(GUID)) == 0) {
    pv->vt = VT_UI2;
    pv->uiVal = m->exif_val;
    return S_OK;
  }
  return WINCODEC_ERR_PROPERTYNOTFOUND;
}
static const IWICMetadataQueryReaderVtbl g_mr_vtbl = {mr_release, mr_get};

/* Unified BitmapSource / FrameDecode / FlipRotator / Scaler / FormatConverter vtables */
typedef struct ImgVtbl {
  HRESULT (*QueryInterface)(void *, REFIID, void **);
  ULONG (*AddRef)(void *);
  ULONG (*Release)(void *);
  HRESULT (*GetSize)(void *, UINT *, UINT *);
  HRESULT (*GetPixelFormat)(void *, WICPixelFormatGUID *);
  HRESULT (*GetMetadataQueryReader)(void *, IWICMetadataQueryReader **);
  HRESULT (*InitFlipRot)(void *, IWICBitmapSource *, WICBitmapTransformOptions);
  HRESULT (*InitScale)(void *, IWICBitmapSource *, UINT, UINT, WICBitmapInterpolationMode);
  HRESULT (*InitConv)(void *, IWICBitmapSource *, const WICPixelFormatGUID *, WICBitmapDitherType, IWICPalette *, double, WICBitmapPaletteType);
} ImgVtbl;

static HRESULT img_qi(void *p, REFIID iid, void **out) {
  MockImg *m = (MockImg *)p;
  if (memcmp(iid, &IID_IWICBitmapSource, sizeof(GUID)) == 0) {
    m->ref++;
    *out = m;
    return S_OK;
  }
  *out = NULL;
  return E_NOINTERFACE;
}
static ULONG img_addref(void *p) { MockImg *m = (MockImg *)p; return (ULONG)++m->ref; }
static ULONG img_release(void *p) {
  MockImg *m = (MockImg *)p;
  if (--m->ref == 0) {
    free(m->rgb);
    free(m);
    g_live_com--;
    return 0;
  }
  return (ULONG)m->ref;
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
static HRESULT img_getmeta(void *p, IWICMetadataQueryReader **out) {
  MockImg *m = (MockImg *)p;
  if (!m->has_heif_props_orient && !m->has_sys_orient && !m->has_exif_orient) {
    *out = NULL;
    return WINCODEC_ERR_PROPERTYNOTFOUND;
  }
  IWICMetadataQueryReader *r = (IWICMetadataQueryReader *)calloc(1, sizeof(*r));
  if (!r) return E_OUTOFMEMORY;
  r->lpVtbl = &g_mr_vtbl;
  r->ref = 1;
  r->has_heif_props = m->has_heif_props_orient;
  r->heif_props_val = m->heif_props_orient;
  r->has_sys = m->has_sys_orient;
  r->sys_val = m->sys_orient;
  r->has_exif = m->has_exif_orient;
  r->exif_val = m->exif_orient;
  r->container = m->container;
  g_live_com++;
  *out = r;
  return S_OK;
}

/* Implements WIC's documented IWICBitmapFlipRotator order: FLIP FIRST, THEN ROTATE CLOCKWISE. */
static HRESULT img_init_fliprot(void *p, IWICBitmapSource *src_if, WICBitmapTransformOptions opts) {
  MockImg *dst = (MockImg *)p;
  MockImg *src = (MockImg *)src_if;
  UINT sw = src->w, sh = src->h;
  int rot = opts & 3;
  int flip_h = (opts & WICBitmapTransformFlipHorizontal) != 0;
  int flip_v = (opts & WICBitmapTransformFlipVertical) != 0;
  UINT dw = (rot == 1 || rot == 3) ? sh : sw;
  UINT dh = (rot == 1 || rot == 3) ? sw : sh;
  dst->w = dw;
  dst->h = dh;
  dst->fmt = src->fmt;
  dst->is_1bpp_black = src->is_1bpp_black;
  if (src->rgb) {
    dst->rgb = (uint8_t *)malloc((size_t)dw * dh * 3);
    if (!dst->rgb) return E_OUTOFMEMORY;
    for (UINT sy = 0; sy < sh; sy++) {
      for (UINT sx = 0; sx < sw; sx++) {
        /* Step 1: Flip */
        UINT fx = flip_h ? (sw - 1 - sx) : sx;
        UINT fy = flip_v ? (sh - 1 - sy) : sy;
        /* Step 2: Rotate clockwise */
        UINT dx, dy;
        if (rot == 0) {
          dx = fx; dy = fy;
        } else if (rot == 1) { /* 90 CW */
          dx = sh - 1 - fy; dy = fx;
        } else if (rot == 2) { /* 180 */
          dx = sw - 1 - fx; dy = sh - 1 - fy;
        } else { /* 270 CW (90 CCW) */
          dx = fy; dy = sw - 1 - fx;
        }
        memcpy(dst->rgb + ((size_t)dy * dw + dx) * 3,
               src->rgb + ((size_t)sy * sw + sx) * 3, 3);
      }
    }
  }
  return S_OK;
}

static HRESULT img_init_scale(void *p, IWICBitmapSource *src_if, UINT nw, UINT nh, WICBitmapInterpolationMode mode) {
  (void)mode;
  MockImg *dst = (MockImg *)p;
  MockImg *src = (MockImg *)src_if;
  if (nw == 0 || nh == 0) return E_INVALIDARG;
  dst->w = nw;
  dst->h = nh;
  dst->fmt = src->fmt;
  dst->is_1bpp_black = src->is_1bpp_black;
  if (src->rgb) {
    dst->rgb = (uint8_t *)malloc((size_t)nw * nh * 3);
    if (!dst->rgb) return E_OUTOFMEMORY;
    for (UINT y = 0; y < nh; y++) {
      UINT sy = (UINT)((uint64_t)y * src->h / nh);
      for (UINT x = 0; x < nw; x++) {
        UINT sx = (UINT)((uint64_t)x * src->w / nw);
        memcpy(dst->rgb + ((size_t)y * nw + x) * 3,
               src->rgb + ((size_t)sy * src->w + sx) * 3, 3);
      }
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
  dst->is_1bpp_black = src->is_1bpp_black;
  dst->rgb = mock_materialize_rgb(src);
  return S_OK;
}

static const ImgVtbl g_img_vtbl = {
  img_qi, img_addref, img_release, img_getsize, img_getfmt, img_getmeta,
  img_init_fliprot, img_init_scale, img_init_conv
};

static MockImg *mock_img_new(void) {
  MockImg *m = (MockImg *)calloc(1, sizeof(*m));
  if (!m) return NULL;
  m->lpVtbl = &g_img_vtbl;
  m->ref = 1;
  m->fmt = GUID_WICPixelFormat24bppBGR;
  g_live_com++;
  return m;
}

#define IWICBitmapSource_AddRef(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->AddRef(x))
#define IWICBitmapSource_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapSource_GetSize(x, w, h) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetSize(x, w, h))
#define IWICBitmapSource_GetPixelFormat(x, f) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetPixelFormat(x, f))
#define IWICBitmapFrameDecode_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapFrameDecode_GetSize(x, w, h) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetSize(x, w, h))
#define IWICBitmapFrameDecode_GetMetadataQueryReader(x, r) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->GetMetadataQueryReader(x, r))
#define IWICBitmapFrameDecode_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICBitmap_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmap_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICBitmapFlipRotator_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapFlipRotator_Initialize(x, s, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->InitFlipRot(x, s, o))
#define IWICBitmapFlipRotator_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICBitmapScaler_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICBitmapScaler_Initialize(x, s, w, h, m) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->InitScale(x, s, w, h, m))
#define IWICBitmapScaler_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))
#define IWICFormatConverter_Release(x) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->Release(x))
#define IWICFormatConverter_Initialize(x, s, f, d, p, t, pt) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->InitConv(x, s, f, d, p, t, pt))
#define IWICFormatConverter_QueryInterface(x, i, o) (((const ImgVtbl *)((MockImg *)(x))->lpVtbl)->QueryInterface(x, i, o))

/* Mock Decoder */
typedef struct IWICBitmapDecoderVtbl {
  ULONG (*Release)(IWICBitmapDecoder *);
  HRESULT (*GetContainerFormat)(IWICBitmapDecoder *, GUID *);
  HRESULT (*GetFrameCount)(IWICBitmapDecoder *, UINT *);
  HRESULT (*GetFrame)(IWICBitmapDecoder *, UINT, IWICBitmapFrameDecode **);
} IWICBitmapDecoderVtbl;
struct IWICBitmapDecoder {
  const IWICBitmapDecoderVtbl *lpVtbl;
  int ref;
  MockImg *frame;
};
#define IWICBitmapDecoder_Release(d) ((d)->lpVtbl->Release(d))
#define IWICBitmapDecoder_GetContainerFormat(d, g) ((d)->lpVtbl->GetContainerFormat(d, g))
#define IWICBitmapDecoder_GetFrameCount(d, c) ((d)->lpVtbl->GetFrameCount(d, c))
#define IWICBitmapDecoder_GetFrame(d, i, f) ((d)->lpVtbl->GetFrame(d, i, f))

static ULONG dec_release(IWICBitmapDecoder *d) {
  if (--d->ref == 0) {
    if (d->frame) img_release(d->frame);
    free(d);
    g_live_com--;
    return 0;
  }
  return (ULONG)d->ref;
}
static HRESULT dec_container(IWICBitmapDecoder *d, GUID *g) { *g = d->frame->container; return S_OK; }
static HRESULT dec_count(IWICBitmapDecoder *d, UINT *c) { *c = d->frame ? 1 : 0; return S_OK; }
static HRESULT dec_frame(IWICBitmapDecoder *d, UINT i, IWICBitmapFrameDecode **out) {
  if (i != 0 || !d->frame) return E_INVALIDARG;
  d->frame->ref++;
  *out = (IWICBitmapFrameDecode *)d->frame;
  return S_OK;
}
static const IWICBitmapDecoderVtbl g_dec_vtbl = {dec_release, dec_container, dec_count, dec_frame};

/* Mock Encoder & FrameEncode */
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
  int ref;
  IStream *stream;
  GUID container;
  UINT w, h;
  WICPixelFormatGUID fmt;
  uint8_t *written_rgb;
  int committed;
};
#define IWICBitmapFrameEncode_Release(f) ((f)->lpVtbl->Release(f))
#define IWICBitmapFrameEncode_Initialize(f, p) ((f)->lpVtbl->Initialize(f, p))
#define IWICBitmapFrameEncode_SetSize(f, w, h) ((f)->lpVtbl->SetSize(f, w, h))
#define IWICBitmapFrameEncode_SetPixelFormat(f, p) ((f)->lpVtbl->SetPixelFormat(f, p))
#define IWICBitmapFrameEncode_WriteSource(f, s, r) ((f)->lpVtbl->WriteSource(f, s, r))
#define IWICBitmapFrameEncode_Commit(f) ((f)->lpVtbl->Commit(f))

static ULONG fe_release(IWICBitmapFrameEncode *f) {
  if (--f->ref == 0) {
    if (f->stream) IStream_Release(f->stream);
    free(f->written_rgb);
    free(f);
    g_live_com--;
    return 0;
  }
  return (ULONG)f->ref;
}
static HRESULT fe_init(IWICBitmapFrameEncode *f, IPropertyBag2 *p) { (void)f; (void)p; return S_OK; }
static HRESULT fe_setsize(IWICBitmapFrameEncode *f, UINT w, UINT h) { f->w = w; f->h = h; return S_OK; }
static HRESULT fe_setfmt(IWICBitmapFrameEncode *f, WICPixelFormatGUID *p) { f->fmt = *p; return S_OK; }
static HRESULT fe_writesrc(IWICBitmapFrameEncode *f, IWICBitmapSource *s, const WICRect *r) {
  (void)r;
  MockImg *m = (MockImg *)s;
  f->w = m->w;
  f->h = m->h;
  free(f->written_rgb);
  f->written_rgb = mock_materialize_rgb(m);
  return S_OK;
}
static HRESULT fe_commit(IWICBitmapFrameEncode *f) {
  if (!f->stream || f->w == 0 || f->h == 0) return E_FAIL;
  if (memcmp(&f->container, &GUID_ContainerFormatPng, sizeof(GUID)) == 0) {
    uint8_t png[33] = {
      0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n',
      0, 0, 0, 13, 'I', 'H', 'D', 'R',
      (uint8_t)(f->w >> 24), (uint8_t)(f->w >> 16), (uint8_t)(f->w >> 8), (uint8_t)f->w,
      (uint8_t)(f->h >> 24), (uint8_t)(f->h >> 16), (uint8_t)(f->h >> 8), (uint8_t)f->h,
      8, 6, 0, 0, 0, 0, 0, 0, 0
    };
    ULONG wr = 0;
    f->stream->lpVtbl->Write(f->stream, png, (ULONG)sizeof(png), &wr);
  } else {
    g_jpeg_encode_calls++;
    /* Write valid JPEG SOI + SOF0(w, h) + COM(4 quadrant RGB samples if <= 64x64) + scaled payload + EOI */
    uint8_t hdr[21] = {
      0xFF, 0xD8,
      0xFF, 0xC0, 0x00, 0x11, 0x08,
      (uint8_t)((f->h >> 8) & 0xFF), (uint8_t)(f->h & 0xFF),
      (uint8_t)((f->w >> 8) & 0xFF), (uint8_t)(f->w & 0xFF),
      0x03, 1, 0x11, 0, 2, 0x11, 1, 3, 0x11, 1
    };
    ULONG wr = 0;
    f->stream->lpVtbl->Write(f->stream, hdr, (ULONG)sizeof(hdr), &wr);
    if (f->written_rgb && f->w >= 2 && f->h >= 2) {
      /* Embed 4 quadrant center samples in COM marker (FF FE 00 0E + 12 bytes: TL, TR, BL, BR RGB) */
      uint8_t com[16];
      com[0] = 0xFF; com[1] = 0xFE; com[2] = 0x00; com[3] = 0x0E;
      UINT qx[2] = {f->w / 4, (f->w * 3) / 4};
      UINT qy[2] = {f->h / 4, (f->h * 3) / 4};
      int idx = 4;
      for (int r = 0; r < 2; r++) {
        for (int c = 0; c < 2; c++) {
          size_t off = ((size_t)qy[r] * f->w + qx[c]) * 3;
          com[idx++] = f->written_rgb[off + 0];
          com[idx++] = f->written_rgb[off + 1];
          com[idx++] = f->written_rgb[off + 2];
        }
      }
      f->stream->lpVtbl->Write(f->stream, com, (ULONG)sizeof(com), &wr);
    }
    /* Deterministic payload length proportional to area (bounded) so max_bytes retry tests work. */
    size_t body = (size_t)f->w * f->h / 2;
    if (body < 120) body = 120;
    if (body > 8192) body = 8192;
    uint8_t *pad = (uint8_t *)calloc(1, body);
    if (!pad) return E_OUTOFMEMORY;
    f->stream->lpVtbl->Write(f->stream, pad, (ULONG)body, &wr);
    free(pad);
    uint8_t eoi[2] = {0xFF, 0xD9};
    f->stream->lpVtbl->Write(f->stream, eoi, 2, &wr);
  }
  f->committed = 1;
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
  int ref;
  GUID container;
  IStream *stream;
};
#define IWICBitmapEncoder_Release(e) ((e)->lpVtbl->Release(e))
#define IWICBitmapEncoder_Initialize(e, s, o) ((e)->lpVtbl->Initialize(e, s, o))
#define IWICBitmapEncoder_CreateNewFrame(e, f, p) ((e)->lpVtbl->CreateNewFrame(e, f, p))
#define IWICBitmapEncoder_Commit(e) ((e)->lpVtbl->Commit(e))

static ULONG enc_release(IWICBitmapEncoder *e) {
  if (--e->ref == 0) {
    if (e->stream) IStream_Release(e->stream);
    free(e);
    g_live_com--;
    return 0;
  }
  return (ULONG)e->ref;
}
static HRESULT enc_init(IWICBitmapEncoder *e, IStream *s, WICBitmapEncoderCacheOption opt) {
  (void)opt;
  s->lpVtbl->AddRef(s);
  e->stream = s;
  return S_OK;
}
static HRESULT enc_newframe(IWICBitmapEncoder *e, IWICBitmapFrameEncode **out_f, IPropertyBag2 **out_p) {
  IWICBitmapFrameEncode *f = (IWICBitmapFrameEncode *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->lpVtbl = &g_fe_vtbl;
  f->ref = 1;
  f->container = e->container;
  if (e->stream) {
    e->stream->lpVtbl->AddRef(e->stream);
    f->stream = e->stream;
  }
  g_live_com++;
  *out_f = f;
  if (out_p) {
    IPropertyBag2 *pb = (IPropertyBag2 *)calloc(1, sizeof(*pb));
    if (!pb) {
      fe_release(f);
      *out_f = NULL;
      return E_OUTOFMEMORY;
    }
    pb->lpVtbl = &g_pb_vtbl;
    pb->ref = 1;
    g_live_com++;
    *out_p = pb;
  }
  return S_OK;
}
static HRESULT enc_commit(IWICBitmapEncoder *e) { (void)e; return S_OK; }
static const IWICBitmapEncoderVtbl g_enc_vtbl = {enc_release, enc_init, enc_newframe, enc_commit};

/* Mock Factory */
typedef struct IWICImagingFactoryVtbl {
  ULONG (*Release)(IWICImagingFactory *);
  HRESULT (*CreateDecoderFromStream)(IWICImagingFactory *, IStream *, const GUID *, WICDecodeOptions, IWICBitmapDecoder **);
  HRESULT (*CreateEncoder)(IWICImagingFactory *, REFGUID, const GUID *, IWICBitmapEncoder **);
  HRESULT (*CreateBitmapFlipRotator)(IWICImagingFactory *, IWICBitmapFlipRotator **);
  HRESULT (*CreateBitmapScaler)(IWICImagingFactory *, IWICBitmapScaler **);
  HRESULT (*CreateFormatConverter)(IWICImagingFactory *, IWICFormatConverter **);
  HRESULT (*CreateBitmapFromSource)(IWICImagingFactory *, IWICBitmapSource *, WICBitmapCreateCacheOption, IWICBitmap **);
} IWICImagingFactoryVtbl;
struct IWICImagingFactory {
  const IWICImagingFactoryVtbl *lpVtbl;
  int ref;
};
#define IWICImagingFactory_Release(f) ((f)->lpVtbl->Release(f))
#define IWICImagingFactory_CreateDecoderFromStream(f, s, v, o, d) ((f)->lpVtbl->CreateDecoderFromStream(f, s, v, o, d))
#define IWICImagingFactory_CreateEncoder(f, g, v, e) ((f)->lpVtbl->CreateEncoder(f, g, v, e))
#define IWICImagingFactory_CreateBitmapFlipRotator(f, r) ((f)->lpVtbl->CreateBitmapFlipRotator(f, r))
#define IWICImagingFactory_CreateBitmapScaler(f, s) ((f)->lpVtbl->CreateBitmapScaler(f, s))
#define IWICImagingFactory_CreateFormatConverter(f, c) ((f)->lpVtbl->CreateFormatConverter(f, c))
#define IWICImagingFactory_CreateBitmapFromSource(f, s, o, b) ((f)->lpVtbl->CreateBitmapFromSource(f, s, o, b))

static uint16_t rd16le(const uint8_t *p) { return (uint16_t)(p[0] | ((uint16_t)p[1] << 8)); }
static uint32_t rd32le(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint32_t rd32be(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static HRESULT mock_parse_stream(const uint8_t *buf, size_t len, MockImg **out_img) {
  *out_img = NULL;
  if (!buf || len < 8) return WINCODEC_ERR_COMPONENTNOTFOUND;

  /* 1) BMP ("BM") */
  if (buf[0] == 'B' && buf[1] == 'M' && len >= 54) {
    uint32_t pix_off = rd32le(buf + 10);
    int32_t w = (int32_t)rd32le(buf + 18);
    int32_t h = (int32_t)rd32le(buf + 22);
    uint16_t bpp = rd16le(buf + 28);
    if (w <= 0 || h == 0) return E_FAIL;
    int top_down = h < 0;
    uint32_t ah = (uint32_t)(top_down ? -h : h);
    uint32_t aw = (uint32_t)w;
    MockImg *m = mock_img_new();
    if (!m) return E_OUTOFMEMORY;
    m->w = aw;
    m->h = ah;
    m->container = GUID_ContainerFormatBmp;
    if (bpp == 1) {
      m->fmt = GUID_WICPixelFormat1bppIndexed;
      m->is_1bpp_black = 1;
      *out_img = m;
      return S_OK;
    }
    if (bpp == 24) {
      size_t row = ((size_t)aw * 3 + 3) / 4 * 4;
      if (pix_off > len || row * ah > len - pix_off) {
        img_release(m);
        return E_FAIL;
      }
      m->fmt = GUID_WICPixelFormat24bppBGR;
      m->rgb = (uint8_t *)malloc((size_t)aw * ah * 3);
      if (!m->rgb) { img_release(m); return E_OUTOFMEMORY; }
      for (uint32_t y = 0; y < ah; y++) {
        uint32_t sy = top_down ? y : (ah - 1 - y);
        const uint8_t *sr = buf + pix_off + sy * row;
        uint8_t *dr = m->rgb + (size_t)y * aw * 3;
        for (uint32_t x = 0; x < aw; x++) {
          dr[x * 3 + 0] = sr[x * 3 + 2];
          dr[x * 3 + 1] = sr[x * 3 + 1];
          dr[x * 3 + 2] = sr[x * 3 + 0];
        }
      }
      *out_img = m;
      return S_OK;
    }
    img_release(m);
    return E_FAIL;
  }

  /* 2) PNG signature */
  static const uint8_t png_sig[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
  if (len >= 33 && memcmp(buf, png_sig, 8) == 0 && memcmp(buf + 12, "IHDR", 4) == 0) {
    uint32_t w = rd32be(buf + 16);
    uint32_t h = rd32be(buf + 20);
    if (w == 0 || h == 0) return E_FAIL;
    /* Verify IEND chunk exists so truncated PNGs fail */
    int has_iend = 0;
    for (size_t i = 8; i + 12 <= len; ) {
      uint32_t clen = rd32be(buf + i);
      if (i + 12 + clen > len) return E_FAIL;
      if (memcmp(buf + i + 4, "IEND", 4) == 0) { has_iend = 1; break; }
      i += 12 + clen;
    }
    if (!has_iend) return E_FAIL;
    MockImg *m = mock_img_new();
    if (!m) return E_OUTOFMEMORY;
    m->w = w;
    m->h = h;
    m->fmt = GUID_WICPixelFormat32bppBGRA;
    m->container = GUID_ContainerFormatPng;
    m->rgb = (uint8_t *)calloc(1, (size_t)w * h * 3);
    *out_img = m;
    return S_OK;
  }

  /* 3) Little-endian TIFF ("II", 42) with optional Orientation tag 0x0112 */
  if (len >= 16 && buf[0] == 'I' && buf[1] == 'I' && rd16le(buf + 2) == 42) {
    uint32_t ifd = rd32le(buf + 4);
    if (ifd + 2 > len) return E_FAIL;
    uint16_t cnt = rd16le(buf + ifd);
    if (ifd + 2 + (size_t)cnt * 12 > len) return E_FAIL;
    uint32_t w = 0, h = 0, strip_off = 0, strip_bytes = 0;
    uint16_t orient = 1;
    int has_orient = 0;
    for (uint16_t i = 0; i < cnt; i++) {
      const uint8_t *e = buf + ifd + 2 + (size_t)i * 12;
      uint16_t tag = rd16le(e);
      uint16_t typ = rd16le(e + 2);
      uint32_t val = (typ == 3) ? (uint32_t)rd16le(e + 8) : rd32le(e + 8);
      if (tag == 256) w = val;
      else if (tag == 257) h = val;
      else if (tag == 273) strip_off = val;
      else if (tag == 274) { orient = (uint16_t)val; has_orient = 1; }
      else if (tag == 279) strip_bytes = val;
    }
    if (w == 0 || h == 0 || strip_off + strip_bytes > len || strip_bytes < (size_t)w * h * 3) return E_FAIL;
    MockImg *m = mock_img_new();
    if (!m) return E_OUTOFMEMORY;
    m->w = w;
    m->h = h;
    m->fmt = GUID_WICPixelFormat24bppBGR;
    m->container = GUID_ContainerFormatTiff;
    m->rgb = (uint8_t *)malloc((size_t)w * h * 3);
    if (!m->rgb) { img_release(m); return E_OUTOFMEMORY; }
    memcpy(m->rgb, buf + strip_off, (size_t)w * h * 3);
    if (has_orient) {
      m->has_sys_orient = !g_no_sys_orient_for_tiff;
      m->sys_orient = orient;
      m->has_exif_orient = 1;
      m->exif_orient = orient;
    }
    *out_img = m;
    return S_OK;
  }

  /* 4) HEIC/HEIF ISO BMFF ("....ftypheic" / "....ftypmif1") */
  if (len >= 16 && memcmp(buf + 4, "ftyp", 4) == 0 &&
      (memcmp(buf + 8, "heic", 4) == 0 || memcmp(buf + 8, "heix", 4) == 0 || memcmp(buf + 8, "mif1", 4) == 0)) {
    if (!g_heif_codec_installed) return WINCODEC_ERR_COMPONENTNOTFOUND;
    /* Reject truncated synthetic HEIC (< 64 bytes for real fixture or custom test) */
    if (len < 32) return E_FAIL;
    MockImg *m = mock_img_new();
    if (!m) return E_OUTOFMEMORY;
    m->container = GUID_ContainerFormatHeif;
    m->fmt = GUID_WICPixelFormat24bppBGR;
    if (len >= 32 && memcmp(buf + 16, "MOCKHEIF", 8) == 0) {
      m->w = rd16le(buf + 24);
      m->h = rd16le(buf + 26);
      m->has_heif_props_orient = g_heif_has_props_orient;
      m->heif_props_orient = g_heif_props_orient;
      m->has_sys_orient = g_heif_has_sys_orient;
      m->sys_orient = g_heif_sys_orient;
      m->has_exif_orient = 1;
      m->exif_orient = g_heif_raw_exif_orient;
      size_t pix_sz = (size_t)m->w * m->h * 3;
      m->rgb = (uint8_t *)calloc(1, pix_sz);
      if (!m->rgb) {
        img_release(m);
        return E_OUTOFMEMORY;
      }
      if (len >= 32 + pix_sz) {
        memcpy(m->rgb, buf + 32, pix_sz);
      }
    } else {
      m->w = 1;
      m->h = 1;
      m->rgb = (uint8_t *)calloc(1, 3);
    }
    *out_img = m;
    return S_OK;
  }

  return WINCODEC_ERR_COMPONENTNOTFOUND;
}

static ULONG fac_release(IWICImagingFactory *f) {
  if (--f->ref == 0) { free(f); g_live_com--; return 0; }
  return (ULONG)f->ref;
}
static HRESULT fac_dec(IWICImagingFactory *f, IStream *s, const GUID *v, WICDecodeOptions o, IWICBitmapDecoder **out) {
  (void)f; (void)v; (void)o;
  MockImg *img = NULL;
  HRESULT hr = mock_parse_stream(s->data, s->len, &img);
  if (FAILED(hr)) return hr;
  IWICBitmapDecoder *d = (IWICBitmapDecoder *)calloc(1, sizeof(*d));
  if (!d) { img_release(img); return E_OUTOFMEMORY; }
  d->lpVtbl = &g_dec_vtbl;
  d->ref = 1;
  d->frame = img;
  g_live_com++;
  *out = d;
  return S_OK;
}
static HRESULT fac_enc(IWICImagingFactory *f, REFGUID g, const GUID *v, IWICBitmapEncoder **out) {
  (void)f; (void)v;
  IWICBitmapEncoder *e = (IWICBitmapEncoder *)calloc(1, sizeof(*e));
  if (!e) return E_OUTOFMEMORY;
  e->lpVtbl = &g_enc_vtbl;
  e->ref = 1;
  e->container = *g;
  g_live_com++;
  *out = e;
  return S_OK;
}
static HRESULT fac_rot(IWICImagingFactory *f, IWICBitmapFlipRotator **out) {
  (void)f;
  MockImg *m = mock_img_new();
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICBitmapFlipRotator *)m;
  return S_OK;
}
static HRESULT fac_scaler(IWICImagingFactory *f, IWICBitmapScaler **out) {
  (void)f;
  MockImg *m = mock_img_new();
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICBitmapScaler *)m;
  return S_OK;
}
static HRESULT fac_conv(IWICImagingFactory *f, IWICFormatConverter **out) {
  (void)f;
  MockImg *m = mock_img_new();
  if (!m) return E_OUTOFMEMORY;
  *out = (IWICFormatConverter *)m;
  return S_OK;
}
static HRESULT fac_bmp_from_src(IWICImagingFactory *f, IWICBitmapSource *src_if, WICBitmapCreateCacheOption opt, IWICBitmap **out) {
  (void)f; (void)opt;
  if (g_fail_cache_from_source) {
    g_fail_cache_from_source = 0;
    *out = NULL;
    return E_OUTOFMEMORY;
  }
  MockImg *src = (MockImg *)src_if;
  MockImg *m = mock_img_new();
  if (!m) return E_OUTOFMEMORY;
  m->w = src->w;
  m->h = src->h;
  m->fmt = src->fmt;
  m->is_1bpp_black = src->is_1bpp_black;
  m->rgb = mock_materialize_rgb(src);
  *out = (IWICBitmap *)m;
  return S_OK;
}
static const IWICImagingFactoryVtbl g_fac_vtbl = {
  fac_release, fac_dec, fac_enc, fac_rot, fac_scaler, fac_conv, fac_bmp_from_src
};

static HRESULT CoCreateInstance(REFCLSID clsid, void *outer, DWORD ctx, REFIID iid, void **out) {
  (void)outer; (void)ctx;
  if (g_com_mode == 0) return E_FAIL;
  if (memcmp(clsid, &CLSID_WICImagingFactory, sizeof(GUID)) != 0 ||
      memcmp(iid, &IID_IWICImagingFactory, sizeof(GUID)) != 0) {
    return E_NOINTERFACE;
  }
  IWICImagingFactory *f = (IWICImagingFactory *)calloc(1, sizeof(*f));
  if (!f) return E_OUTOFMEMORY;
  f->lpVtbl = &g_fac_vtbl;
  f->ref = 1;
  g_live_com++;
  *out = f;
  return S_OK;
}
#endif /* !defined(_WIN32) */

#include "photo_jpeg.c"

/* =========================================================================
 * Shared fixture builders & assertions (run identically on Linux mock & real Windows WIC)
 * ========================================================================= */
static int g_failed = 0;

static void check(int cond, const char *what) {
  if (!cond) {
    fprintf(stderr, "FAIL: %s\n", what);
    g_failed = 1;
  }
}

static void wr16le(uint8_t *p, uint16_t v) {
  p[0] = (uint8_t)(v & 0xFF);
  p[1] = (uint8_t)((v >> 8) & 0xFF);
}
static void wr32le(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v & 0xFF);
  p[1] = (uint8_t)((v >> 8) & 0xFF);
  p[2] = (uint8_t)((v >> 16) & 0xFF);
  p[3] = (uint8_t)((v >> 24) & 0xFF);
}
static void wr32be(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)((v >> 24) & 0xFF);
  p[1] = (uint8_t)((v >> 16) & 0xFF);
  p[2] = (uint8_t)((v >> 8) & 0xFF);
  p[3] = (uint8_t)(v & 0xFF);
}

static int parse_jpeg_size(const uint8_t *b, int64_t len, uint32_t *out_w, uint32_t *out_h) {
  *out_w = 0;
  *out_h = 0;
  if (!b || len < 4 || b[0] != 0xFF || b[1] != 0xD8) return 0;
  int64_t at = 2;
  while (at + 9 < len) {
    if (b[at] != 0xFF) return 0;
    while (at < len && b[at] == 0xFF) at++;
    if (at >= len) return 0;
    uint8_t marker = b[at++];
    if (marker == 0xD9 || marker == 0xDA) return 0;
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
    if (at + 2 > len) return 0;
    uint32_t seg = ((uint32_t)b[at] << 8) | b[at + 1];
    if (seg < 2 || at + (int64_t)seg > len) return 0;
    if (marker >= 0xC0 && marker <= 0xC3 && seg >= 7) {
      *out_h = ((uint32_t)b[at + 3] << 8) | b[at + 4];
      *out_w = ((uint32_t)b[at + 5] << 8) | b[at + 6];
      return (*out_w > 0 && *out_h > 0);
    }
    at += (int64_t)seg;
  }
  return 0;
}

static uint8_t *make_bmp24(uint32_t w, uint32_t h, size_t *out_len) {
  size_t row = ((size_t)w * 3 + 3) / 4 * 4;
  size_t total = 54 + row * h;
  uint8_t *b = (uint8_t *)calloc(1, total);
  if (!b) return NULL;
  b[0] = 'B'; b[1] = 'M';
  wr32le(b + 2, (uint32_t)total);
  wr32le(b + 10, 54);
  wr32le(b + 14, 40);
  wr32le(b + 18, w);
  wr32le(b + 22, h);
  wr16le(b + 26, 1);
  wr16le(b + 28, 24);
  wr32le(b + 34, (uint32_t)(row * h));
  uint32_t n = 12345;
  for (size_t i = 54; i < total; i++) {
    n = (n * 1103U + 12345U) % 1000003U;
    b[i] = (uint8_t)(n & 0xFF);
  }
  *out_len = total;
  return b;
}

static uint8_t *make_bmp1(uint32_t w, uint32_t h, int64_t body_override, size_t *out_len) {
  size_t all = ((size_t)w + 31) / 32 * 4 * h;
  size_t body = body_override >= 0 ? (size_t)body_override : all;
  size_t total = 62 + body;
  uint8_t *b = (uint8_t *)calloc(1, total);
  if (!b) return NULL;
  b[0] = 'B'; b[1] = 'M';
  wr32le(b + 2, (uint32_t)(62 + all));
  wr32le(b + 10, 62);
  wr32le(b + 14, 40);
  wr32le(b + 18, w);
  wr32le(b + 22, h);
  wr16le(b + 26, 1);
  wr16le(b + 28, 1);
  wr32le(b + 34, (uint32_t)all);
  wr32le(b + 46, 2);
  wr32le(b + 58, 0x00FFFFFFU);
  *out_len = total;
  return b;
}

static uint32_t crc32_calc(const uint8_t *data, size_t len) {
  uint32_t c = 0xFFFFFFFFU;
  for (size_t i = 0; i < len; i++) {
    c ^= data[i];
    for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320U & (0U - (c & 1U)));
  }
  return c ^ 0xFFFFFFFFU;
}

static uint32_t adler32_calc(const uint8_t *data, size_t len) {
  uint32_t a = 1, b = 0;
  for (size_t i = 0; i < len; i++) {
    a = (a + data[i]) % 65521U;
    b = (b + a) % 65521U;
  }
  return (b << 16) | a;
}

static size_t append_png_chunk(uint8_t *dst, const char type[4], const uint8_t *payload, size_t plen) {
  wr32be(dst, (uint32_t)plen);
  memcpy(dst + 4, type, 4);
  if (plen > 0) memcpy(dst + 8, payload, plen);
  uint32_t crc = crc32_calc(dst + 4, 4 + plen);
  wr32be(dst + 8 + plen, crc);
  return 12 + plen;
}

/* Builds a valid uncompressed RGBA PNG (`w` x `h`, small so raw zlib stored block fits in 1 block). */
static uint8_t *make_png_rgba(uint32_t w, uint32_t h, size_t *out_len) {
  size_t raw_len = (size_t)h * (1 + (size_t)w * 4);
  uint8_t *raw = (uint8_t *)calloc(1, raw_len);
  if (!raw) return NULL;
  for (uint32_t y = 0; y < h; y++) {
    uint8_t *row = raw + (size_t)y * (1 + (size_t)w * 4);
    row[0] = 0; /* filter None */
    for (uint32_t x = 0; x < w; x++) {
      row[1 + x * 4 + 0] = (uint8_t)(x * 16);
      row[1 + x * 4 + 1] = (uint8_t)(y * 16);
      row[1 + x * 4 + 2] = 0x80;
      row[1 + x * 4 + 3] = 0xFF;
    }
  }
  size_t zlib_len = 2 + 5 + raw_len + 4;
  uint8_t *z = (uint8_t *)malloc(zlib_len);
  if (!z) { free(raw); return NULL; }
  z[0] = 0x78; z[1] = 0x01; /* zlib header */
  z[2] = 0x01; /* BFINAL=1, BTYPE=00 (stored) */
  uint16_t rlen16 = (uint16_t)raw_len;
  wr16le(z + 3, rlen16);
  wr16le(z + 5, (uint16_t)(~rlen16));
  memcpy(z + 7, raw, raw_len);
  wr32be(z + 7 + raw_len, adler32_calc(raw, raw_len));
  free(raw);

  uint8_t ihdr[13];
  wr32be(ihdr + 0, w);
  wr32be(ihdr + 4, h);
  ihdr[8] = 8; ihdr[9] = 6; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;

  size_t total = 8 + (12 + 13) + (12 + zlib_len) + 12;
  uint8_t *png = (uint8_t *)malloc(total);
  if (!png) { free(z); return NULL; }
  static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
  memcpy(png, sig, 8);
  size_t pos = 8;
  pos += append_png_chunk(png + pos, "IHDR", ihdr, 13);
  pos += append_png_chunk(png + pos, "IDAT", z, zlib_len);
  pos += append_png_chunk(png + pos, "IEND", NULL, 0);
  free(z);
  *out_len = pos;
  return png;
}

/* Upright reference 16x32 image with 4 distinct solid-color 8x16 quadrants (zero symmetry under D4):
 *   TL = Red   (255, 0, 0)     TR = Green  (0, 255, 0)
 *   BL = Blue  (0, 0, 255)     BR = Yellow (255, 255, 0) */
static void upright_color(uint32_t ux, uint32_t uy, uint8_t rgb[3]) {
  int right = ux >= 8;
  int bottom = uy >= 16;
  if (!right && !bottom) { rgb[0] = 255; rgb[1] = 0;   rgb[2] = 0;   }
  else if (right && !bottom) { rgb[0] = 0;   rgb[1] = 255; rgb[2] = 0;   }
  else if (!right && bottom) { rgb[0] = 0;   rgb[1] = 0;   rgb[2] = 255; }
  else { rgb[0] = 255; rgb[1] = 255; rgb[2] = 0;   }
}

/* Builds an uncompressed RGB TIFF whose stored pixels are pre-transformed by the INVERSE of EXIF
 * orientation `orient` (1..8) and tagged with TIFF Orientation = `orient`. Applying EXIF `orient`
 * MUST recover the upright 16x32 image with exact quadrant colors (TL=R, TR=G, BL=B, BR=Y). */
static uint8_t *make_tiff_exif(uint16_t orient, size_t *out_len) {
  const uint32_t uw = 16, uh = 32;
  int swapped = (orient >= 5 && orient <= 8);
  uint32_t sw = swapped ? uh : uw;
  uint32_t sh = swapped ? uw : uh;
  size_t pix_bytes = (size_t)sw * sh * 3;

  /* Header(8) + IFD(2 + 10*12 + 4 = 126) + BitsPerSample(6) = 140 bytes before pixel strip */
  const uint32_t ifd_off = 8;
  const uint16_t n_entries = 10;
  const uint32_t bps_off = ifd_off + 2 + (uint32_t)n_entries * 12 + 4;
  const uint32_t pix_off = bps_off + 6;
  size_t total = pix_off + pix_bytes;
  uint8_t *t = (uint8_t *)calloc(1, total);
  if (!t) return NULL;

  t[0] = 'I'; t[1] = 'I';
  wr16le(t + 2, 42);
  wr32le(t + 4, ifd_off);
  wr16le(t + ifd_off, n_entries);

  uint8_t *e = t + ifd_off + 2;
  struct { uint16_t tag, type; uint32_t count, val; } entries[10] = {
    {256, 4, 1, sw},                    /* ImageWidth */
    {257, 4, 1, sh},                    /* ImageLength */
    {258, 3, 3, bps_off},               /* BitsPerSample = {8, 8, 8} */
    {259, 3, 1, 1},                     /* Compression = None */
    {262, 3, 1, 2},                     /* Photometric = RGB */
    {273, 4, 1, pix_off},               /* StripOffsets */
    {274, 3, 1, orient},                /* Orientation = 1..8 */
    {277, 3, 1, 3},                     /* SamplesPerPixel = 3 */
    {278, 4, 1, sh},                    /* RowsPerStrip */
    {279, 4, 1, (uint32_t)pix_bytes},   /* StripByteCounts */
  };
  for (int i = 0; i < 10; i++) {
    wr16le(e + 0, entries[i].tag);
    wr16le(e + 2, entries[i].type);
    wr32le(e + 4, entries[i].count);
    wr32le(e + 8, entries[i].val);
    e += 12;
  }
  wr32le(e, 0); /* next IFD = 0 */
  wr16le(t + bps_off + 0, 8);
  wr16le(t + bps_off + 2, 8);
  wr16le(t + bps_off + 4, 8);

  /* Populate stored pixels according to EXIF 2.32 specification for each orientation 1..8:
   *   1: Row0=Top,    Col0=Left
   *   2: Row0=Top,    Col0=Right
   *   3: Row0=Bottom, Col0=Right
   *   4: Row0=Bottom, Col0=Left
   *   5: Row0=Left,   Col0=Top
   *   6: Row0=Right,  Col0=Top
   *   7: Row0=Right,  Col0=Bottom
   *   8: Row0=Left,   Col0=Bottom */
  uint8_t *pix = t + pix_off;
  for (uint32_t sy = 0; sy < sh; sy++) {
    for (uint32_t sx = 0; sx < sw; sx++) {
      uint32_t ux = 0, uy = 0;
      switch (orient) {
        case 1: ux = sx;           uy = sy;           break;
        case 2: ux = uw - 1 - sx;  uy = sy;           break;
        case 3: ux = uw - 1 - sx;  uy = uh - 1 - sy;  break;
        case 4: ux = sx;           uy = uh - 1 - sy;  break;
        case 5: ux = sy;           uy = sx;           break;
        case 6: ux = uw - 1 - sy;  uy = sx;           break;
        case 7: ux = uw - 1 - sy;  uy = uh - 1 - sx;  break;
        case 8: ux = sy;           uy = uh - 1 - sx;  break;
      }
      upright_color(ux, uy, pix + ((size_t)sy * sw + sx) * 3);
    }
  }
  *out_len = total;
  return t;
}

static int color_near(const uint8_t got[3], uint8_t r, uint8_t g, uint8_t b) {
  int dr = (int)got[0] - (int)r;
  int dg = (int)got[1] - (int)g;
  int db = (int)got[2] - (int)b;
  if (dr < 0) dr = -dr;
  if (dg < 0) dg = -dg;
  if (db < 0) db = -db;
  return dr <= 35 && dg <= 35 && db <= 35;
}

/* Extracts 4 quadrant center RGB samples (TL, TR, BL, BR) from an output JPEG:
 * - On host mock: reads the embedded COM marker (FF FE 00 0E + 12 bytes).
 * - On real Windows: decodes the output JPEG via real WIC and samples the 4 quadrant centers. */
static int verify_upright_quadrants(const uint8_t *jpg, int64_t len) {
  uint8_t q[4][3];
  memset(q, 0, sizeof(q));
#if !defined(_WIN32)
  int found = 0;
  for (int64_t i = 2; i + 16 <= len; i++) {
    if (jpg[i] == 0xFF && jpg[i + 1] == 0xFE && jpg[i + 2] == 0x00 && jpg[i + 3] == 0x0E) {
      memcpy(q, jpg + i + 4, 12);
      found = 1;
      break;
    }
  }
  if (!found) return 0;
#else
  comma_win_com_guard com;
  if (!comma_win_com_enter(&com)) return 0;
  IWICImagingFactory *fac = NULL;
  IStream *st = NULL;
  IWICBitmapDecoder *dec = NULL;
  IWICBitmapFrameDecode *fr = NULL;
  IWICBitmapSource *src = NULL;
  IWICFormatConverter *conv = NULL;
  int ok = 0;
  if (SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac &&
      SUCCEEDED(comma_win_wic_mem_stream_read(jpg, (size_t)len, &st)) && st &&
      SUCCEEDED(IWICImagingFactory_CreateDecoderFromStream(fac, st, NULL, WICDecodeMetadataCacheOnDemand, &dec)) && dec &&
      SUCCEEDED(IWICBitmapDecoder_GetFrame(dec, 0, &fr)) && fr &&
      SUCCEEDED(IWICBitmapFrameDecode_QueryInterface(fr, &IID_IWICBitmapSource, (void **)&src)) && src &&
      SUCCEEDED(IWICImagingFactory_CreateFormatConverter(fac, &conv)) && conv &&
      SUCCEEDED(IWICFormatConverter_Initialize(conv, src, &GUID_WICPixelFormat24bppBGR,
                                               WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeMedianCut))) {
    UINT w = 0, h = 0;
    if (SUCCEEDED(IWICFormatConverter_GetSize(conv, &w, &h)) && w == 16 && h == 32) {
      uint8_t bgr[16 * 32 * 3];
      if (SUCCEEDED(IWICFormatConverter_CopyPixels(conv, NULL, 16 * 3, (UINT)sizeof(bgr), bgr))) {
        UINT qx[2] = {4, 12}, qy[2] = {8, 24};
        int qi = 0;
        for (int r = 0; r < 2; r++) {
          for (int c = 0; c < 2; c++) {
            size_t off = ((size_t)qy[r] * 16 + qx[c]) * 3;
            q[qi][0] = bgr[off + 2]; /* R */
            q[qi][1] = bgr[off + 1]; /* G */
            q[qi][2] = bgr[off + 0]; /* B */
            qi++;
          }
        }
        ok = 1;
      }
    }
  }
  if (conv) IWICFormatConverter_Release(conv);
  if (src) IWICBitmapSource_Release(src);
  if (fr) IWICBitmapFrameDecode_Release(fr);
  if (dec) IWICBitmapDecoder_Release(dec);
  if (st) IStream_Release(st);
  if (fac) IWICImagingFactory_Release(fac);
  comma_win_com_leave(&com);
  if (!ok) return 0;
#endif
  return color_near(q[0], 255, 0, 0) &&
         color_near(q[1], 0, 255, 0) &&
         color_near(q[2], 0, 0, 255) &&
         color_near(q[3], 255, 255, 0);
}

#if !defined(_WIN32)
/* Builds a 32x16 MOCKHEIF payload with 4 distinct corner colors:
 * - pre_rotate_for_exif6 == 1: pixels stored rotated for EXIF 6 so rotating 90 CW recovers upright
 *   16x32 with TL=Red, TR=Green, BL=Blue, BR=Yellow.
 * - pre_rotate_for_exif6 == 0: pixels already upright at 32x16 with TL=Red, TR=Green, BL=Blue,
 *   BR=Yellow so keeping unrotated preserves 32x16 and exact 4-quadrant colors. */
static uint8_t *make_mock_heif_32x16(int pre_rotate_for_exif6, size_t *out_len) {
  const uint32_t sw = 32, sh = 16;
  size_t total = 32 + (size_t)sw * sh * 3;
  uint8_t *b = (uint8_t *)calloc(1, total);
  if (!b) return NULL;
  wr32be(b, 16);
  memcpy(b + 4, "ftypheic", 8);
  memcpy(b + 16, "MOCKHEIF", 8);
  wr16le(b + 24, (uint16_t)sw);
  wr16le(b + 26, (uint16_t)sh);
  uint8_t *pix = b + 32;
  for (uint32_t sy = 0; sy < sh; sy++) {
    for (uint32_t sx = 0; sx < sw; sx++) {
      uint8_t *dst = pix + ((size_t)sy * sw + sx) * 3;
      if (pre_rotate_for_exif6) {
        /* EXIF 6 inverse mapping for upright 16x32 */
        uint32_t ux = 16 - 1 - sy;
        uint32_t uy = sx;
        upright_color(ux, uy, dst);
      } else {
        /* Already upright 32x16 with 4 distinct 16x8 quadrants */
        int right = sx >= 16;
        int bottom = sy >= 8;
        if (!right && !bottom) { dst[0] = 255; dst[1] = 0; dst[2] = 0; }
        else if (right && !bottom) { dst[0] = 0; dst[1] = 255; dst[2] = 0; }
        else if (!right && bottom) { dst[0] = 0; dst[1] = 0; dst[2] = 255; }
        else { dst[0] = 255; dst[1] = 255; dst[2] = 0; }
      }
    }
  }
  *out_len = total;
  return b;
}
#endif

int main(void) {
  check(comma_photo_jpeg_here() == 1, "comma_photo_jpeg_here() == 1 on Windows");

  /* 1. BMP 24-bit basic encode + scaling + rounding + max_bytes fallback */
  size_t bmp_len = 0;
  uint8_t *bmp = make_bmp24(64, 32, &bmp_len);
  check(bmp != NULL, "make_bmp24(64, 32)");
  int64_t jlen = -1;
  uint8_t *jpg = (uint8_t *)comma_photo_jpeg(bmp, (int64_t)bmp_len, 10000000, 8192, 50331648, 4096, &jlen);
  uint32_t jw = 0, jh = 0;
  check(jpg != NULL && jlen > 0 && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 64 && jh == 32, "BMP 64x32 -> JPEG 64x32");
#if !defined(_WIN32)
  check(g_last_jpeg_quality > 0.89f && g_last_jpeg_quality < 0.91f, "JPEG ImageQuality == 0.9f");
  check(g_live_com == 0, "zero COM leaks after BMP encode");
#endif
  int64_t whole_len = jlen;
  free(jpg);

  /* Exact max_bytes boundary -> keeps full size; max_bytes - 1 -> scales to fit_edge=16 (16x8); tiny -> NULL */
  jpg = (uint8_t *)comma_photo_jpeg(bmp, (int64_t)bmp_len, whole_len, 8192, 50331648, 16, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 64 && jh == 32, "at exact max_bytes: own size");
  free(jpg);

  jpg = (uint8_t *)comma_photo_jpeg(bmp, (int64_t)bmp_len, whole_len - 1, 8192, 50331648, 16, &jlen);
  check(jpg != NULL && jlen <= whole_len - 1 && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 16 && jh == 8,
        "past max_bytes: scales to fit_edge 16x8");
  free(jpg);

  jlen = 999;
  jpg = (uint8_t *)comma_photo_jpeg(bmp, (int64_t)bmp_len, 16, 8192, 50331648, 16, &jlen);
  check(jpg == NULL && jlen == 0, "impossible max_bytes returns NULL and out_len=0");
  free(bmp);

  /* Edge & pixel bounds + half-up rounding parity with macOS ImageIO */
  size_t b8194_len = 0;
  uint8_t *b8194 = make_bmp24(8194, 4, &b8194_len);
  jpg = (uint8_t *)comma_photo_jpeg(b8194, (int64_t)b8194_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 4096 && jh == 2, "8194x4 -> 4096x2 (half-up)");
  free(jpg);
  free(b8194);

  size_t b5000_len = 0;
  uint8_t *b5000 = make_bmp1(5000, 4000, -1, &b5000_len);
  jpg = (uint8_t *)comma_photo_jpeg(b5000, (int64_t)b5000_len, 10000000, 4096, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 4096 && jh == 3277, "5000x4000 -> 4096x3277 (half-up)");
  free(jpg);
  free(b5000);

  /* 2. PNG RGBA -> JPEG */
  size_t png_len = 0;
  uint8_t *png = make_png_rgba(12, 8, &png_len);
  check(png != NULL, "make_png_rgba(12, 8)");
  jpg = (uint8_t *)comma_photo_jpeg(png, (int64_t)png_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 12 && jh == 8, "PNG 12x8 -> JPEG 12x8");
  free(jpg);

  /* Stop inside IHDR, after the width and before the height. */
  jlen = 123;
  jpg = (uint8_t *)comma_photo_jpeg(png, 20, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg == NULL && jlen == 0, "incomplete PNG header returns NULL and out_len=0");
  free(jpg);

  /* WIC can recover a partial image when the input ends inside IDAT. */
  jlen = 123;
  jpg = (uint8_t *)comma_photo_jpeg(png, (int64_t)(png_len / 2), 10000000, 8192, 50331648, 4096, &jlen);
  if (jpg) {
    check(parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 12 && jh == 8, "partial PNG data yields a 12x8 JPEG");
    free(jpg);
  } else {
    check(jlen == 0, "rejected partial PNG data sets out_len=0");
  }
  free(png);

  /* 3. Corrupt / empty / invalid bounds */
  const char junk[] = "not an image at all";
  jlen = 55;
  check(comma_photo_jpeg(junk, (int64_t)sizeof(junk), 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "corrupt bytes return NULL");
  check(comma_photo_jpeg(junk, 0, 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0, "empty input returns NULL");
  check(comma_photo_jpeg(NULL, 10, 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0, "NULL bytes returns NULL");
  check(comma_photo_jpeg(junk, 10, 10000000, 8192, 50331648, 4096, NULL) == NULL, "NULL out_len returns NULL");
  check(comma_photo_jpeg(junk, 10, 0, 8192, 50331648, 4096, &jlen) == NULL, "zero max_bytes returns NULL");
  check(comma_photo_jpeg(junk, 10, 10000, 8192, 50331648, 0, &jlen) == NULL, "zero fit_edge returns NULL");

  /* 4. Over-limit dimensions (header bombs rejected before pixel allocation) */
  size_t bomb_len = 0;
  uint8_t *bomb = make_bmp1(40000, 40000, 64, &bomb_len);
  jlen = 77;
  check(comma_photo_jpeg(bomb, (int64_t)bomb_len, 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "40000x40000 header bomb rejected");
  free(bomb);

  size_t wide_over_len = 0;
  uint8_t *wide_over = make_bmp1(COMMA_WIC_DECODE_EDGE_MAX + 1, 8, -1, &wide_over_len);
  check(comma_photo_jpeg(wide_over, (int64_t)wide_over_len, 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "edge > 32768 rejected");
  free(wide_over);

  size_t pix_over_len = 0;
  uint8_t *pix_over = make_bmp1(12500, 8001, -1, &pix_over_len);
  check(comma_photo_jpeg(pix_over, (int64_t)pix_over_len, 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "12500x8001 (> 100M pixels) rejected");
  free(pix_over);

  size_t pix_exact_len = 0;
  uint8_t *pix_exact = make_bmp1(12500, 8000, -1, &pix_exact_len);
  jpg = (uint8_t *)comma_photo_jpeg(pix_exact, (int64_t)pix_exact_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 4096 && jh == 2621,
        "12500x8000 (exact 100M pixels) scales to 4096x2621");
  free(jpg);
  free(pix_exact);

  /* 5. EXIF orientations 1..8: verify upright 16x32 dimensions AND all 4 quadrant colors */
  for (uint16_t orient = 1; orient <= 8; orient++) {
    size_t tlen = 0;
    uint8_t *tiff = make_tiff_exif(orient, &tlen);
    check(tiff != NULL, "make_tiff_exif");
    jpg = (uint8_t *)comma_photo_jpeg(tiff, (int64_t)tlen, 10000000, 8192, 50331648, 4096, &jlen);
    char label[96];
    snprintf(label, sizeof(label), "EXIF orientation %u -> upright 16x32 with exact quadrant colors", orient);
    check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 16 && jh == 32 &&
          verify_upright_quadrants(jpg, jlen), label);
    free(jpg);
    free(tiff);
  }

  /* 6. HEIF/HEIC codec tests: missing extension, /heifProps/Orientation priority, and no raw EXIF fallback */
  uint8_t synth_heic[32];
  memset(synth_heic, 0, sizeof(synth_heic));
  wr32be(synth_heic, 16);
  memcpy(synth_heic + 4, "ftypheic", 8);
  memcpy(synth_heic + 16, "MOCKHEIF", 8);
  wr16le(synth_heic + 24, 16);
  wr16le(synth_heic + 26, 32);
#if !defined(_WIN32)
  g_heif_codec_installed = 0;
  jlen = 88;
  check(comma_photo_jpeg(synth_heic, (int64_t)sizeof(synth_heic), 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "missing HEIF extension fails gracefully with NULL");
  check(g_live_com == 0, "zero COM leaks on missing HEIF codec");

  size_t heif_rot6_len = 0;
  uint8_t *heif_rot6 = make_mock_heif_32x16(1, &heif_rot6_len);
  size_t heif_upright_len = 0;
  uint8_t *heif_upright = make_mock_heif_32x16(0, &heif_upright_len);
  check(heif_rot6 != NULL && heif_upright != NULL, "make_mock_heif_32x16 fixtures");

  /* HEIF Case 1 (P1): 32x16 non-square, 4 distinct corners, ONLY /heifProps/Orientation == 6
   * (System.Photo.Orientation absent) -> MUST rotate to 16x32 with exact 4-quadrant upright colors. */
  g_heif_codec_installed = 1;
  g_heif_has_props_orient = 1;
  g_heif_props_orient = 6;
  g_heif_has_sys_orient = 0;
  g_heif_sys_orient = 1;
  g_heif_raw_exif_orient = 1;
  jpg = (uint8_t *)comma_photo_jpeg(heif_rot6, (int64_t)heif_rot6_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 16 && jh == 32 &&
        verify_upright_quadrants(jpg, jlen),
        "HEIF 32x16 with only /heifProps/Orientation=6 rotates to 16x32 with exact quadrant colors");
  free(jpg);

  /* HEIF Case 2 (P1): 32x16 non-square, 4 distinct corners, /heifProps/Orientation == 1 conflicting
   * with System.Photo.Orientation == 6 (and raw EXIF == 6) -> MUST stay 32x16 without double-rotating. */
  g_heif_has_props_orient = 1;
  g_heif_props_orient = 1;
  g_heif_has_sys_orient = 1;
  g_heif_sys_orient = 6;
  g_heif_raw_exif_orient = 6;
  jpg = (uint8_t *)comma_photo_jpeg(heif_upright, (int64_t)heif_upright_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 32 && jh == 16 &&
        verify_upright_quadrants(jpg, jlen),
        "HEIF 32x16 with /heifProps/Orientation=1 ignores conflicting System.Photo.Orientation=6");
  free(jpg);

  /* HEIF installed + decoder already applied container irot (both /heifProps/Orientation and
   * System.Photo.Orientation absent, raw EXIF=6): MUST NOT fall back to raw EXIF and double-rotate! */
  g_heif_has_props_orient = 0;
  g_heif_has_sys_orient = 0;
  g_heif_raw_exif_orient = 6;
  jpg = (uint8_t *)comma_photo_jpeg(heif_upright, (int64_t)heif_upright_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 32 && jh == 16 &&
        verify_upright_quadrants(jpg, jlen),
        "HEIF without /heifProps/Orientation or System.Photo.Orientation avoids raw EXIF double rotation");
  free(jpg);

  /* HEIF fallback: /heifProps/Orientation absent, System.Photo.Orientation == 1 alongside raw EXIF=6 -> stays 32x16 */
  g_heif_has_props_orient = 0;
  g_heif_has_sys_orient = 1;
  g_heif_sys_orient = 1;
  g_heif_raw_exif_orient = 6;
  jpg = (uint8_t *)comma_photo_jpeg(heif_upright, (int64_t)heif_upright_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 32 && jh == 16 &&
        verify_upright_quadrants(jpg, jlen),
        "HEIF System.Photo.Orientation=1 fallback avoids EXIF double rotation");
  free(jpg);

  /* HEIF fallback: /heifProps/Orientation absent, System.Photo.Orientation == 6 -> rotates once to 16x32 */
  g_heif_has_props_orient = 0;
  g_heif_has_sys_orient = 1;
  g_heif_sys_orient = 6;
  g_heif_raw_exif_orient = 6;
  jpg = (uint8_t *)comma_photo_jpeg(heif_rot6, (int64_t)heif_rot6_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 16 && jh == 32 &&
        verify_upright_quadrants(jpg, jlen),
        "HEIF 32x16 with System.Photo.Orientation=6 fallback rotates once to 16x32");
  free(jpg);
  free(heif_rot6);
  free(heif_upright);

  /* Non-HEIF (TIFF) fallback to /ifd/{ushort=274} when System.Photo.Orientation is unavailable */
  g_no_sys_orient_for_tiff = 1;
  size_t t6_len = 0;
  uint8_t *t6 = make_tiff_exif(6, &t6_len);
  jpg = (uint8_t *)comma_photo_jpeg(t6, (int64_t)t6_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 16 && jh == 32 &&
        verify_upright_quadrants(jpg, jlen), "TIFF EXIF fallback /ifd/{ushort=274} works");
  free(jpg);
  g_no_sys_orient_for_tiff = 0;

  /* 6b. Rotation cache failure injection (P2): CreateBitmapFromSource(WICBitmapCacheOnLoad) failure
   * MUST fail closed (return NULL, out_len=0) without falling back to uncached frame_src, with 0 leaks. */
  int enc_before_cache_fail = g_jpeg_encode_calls;
  g_fail_cache_from_source = 1;
  jlen = 99;
  jpg = (uint8_t *)comma_photo_jpeg(t6, (int64_t)t6_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg == NULL && jlen == 0 && g_jpeg_encode_calls == enc_before_cache_fail &&
        g_live_com == 0 && g_com_mode == 0,
        "rotation WICBitmapCacheOnLoad failure fails closed with zero leaks");
  free(t6);

  /* 7. COM guard: RPC_E_CHANGED_MODE (caller initialized STA) MUST NOT call CoUninitialize */
  g_com_mode = 0;
  g_com_ref = 0;
  g_com_uninit_calls = 0;
  check(CoInitializeEx(NULL, COINIT_APARTMENTTHREADED) == S_OK, "pre-init STA");
  size_t b4_len = 0;
  uint8_t *b4 = make_bmp24(4, 4, &b4_len);
  jpg = (uint8_t *)comma_photo_jpeg(b4, (int64_t)b4_len, 10000000, 8192, 50331648, 4096, &jlen);
  check(jpg != NULL && g_com_uninit_calls == 0 && g_com_mode == 2 && g_com_ref == 1,
        "RPC_E_CHANGED_MODE succeeds without calling CoUninitialize on caller's STA");
  free(jpg);
  CoUninitialize();
  check(g_com_mode == 0 && g_com_ref == 0, "STA cleanly torn down by caller");

  /* COM guard: CoInitializeEx hard failure -> returns NULL without CoUninitialize */
  g_com_uninit_calls = 0;
  g_com_fail_next = 1;
  check(comma_photo_jpeg(b4, (int64_t)b4_len, 10000000, 8192, 50331648, 4096, &jlen) == NULL &&
        g_com_uninit_calls == 0, "CoInitializeEx failure returns NULL without CoUninitialize");

  /* 8. Shared win_wic.h PNG & JPEG encoder helper tests (for Item 4 / Item 10 reuse) */
  comma_win_com_guard g;
  check(comma_win_com_enter(&g) == 1 && g.initialized == 1, "win_wic com enter");
  IWICImagingFactory *fac = NULL;
  check(SUCCEEDED(comma_win_wic_create_factory(&fac)) && fac != NULL, "win_wic create factory");
  MockImg *src = mock_img_new();
  src->w = 24; src->h = 24;
  void *png_out = NULL;
  int64_t png_out_len = 0;
  check(comma_win_wic_encode_png(fac, (IWICBitmapSource *)src, 65536, &png_out, &png_out_len) == 1 &&
        png_out != NULL && png_out_len >= 24 && memcmp(png_out, "\x89PNG", 4) == 0,
        "win_wic_encode_png produces PNG bytes");
  free(png_out);

  /* Explicit quality == 0.0f writes ImageQuality=0.0f; negative quality omits ImageQuality (encoder default) */
  void *jq_out = NULL;
  int64_t jq_len = 0;
  g_jpeg_quality_written = 0;
  g_last_jpeg_quality = -1.0f;
  check(comma_win_wic_encode_jpeg(fac, (IWICBitmapSource *)src, 0.0f, 65536, &jq_out, &jq_len) == 1 &&
        jq_out != NULL && jq_len > 0 && g_jpeg_quality_written == 1 && g_last_jpeg_quality == 0.0f,
        "win_wic_encode_jpeg accepts explicit quality == 0.0f");
  free(jq_out);

  jq_out = NULL;
  jq_len = 0;
  g_jpeg_quality_written = 0;
  g_last_jpeg_quality = -1.0f;
  check(comma_win_wic_encode_jpeg(fac, (IWICBitmapSource *)src, -1.0f, 65536, &jq_out, &jq_len) == 1 &&
        jq_out != NULL && jq_len > 0 && g_jpeg_quality_written == 0,
        "win_wic_encode_jpeg negative quality omits ImageQuality (uses encoder default)");
  free(jq_out);

  img_release(src);
  IWICImagingFactory_Release(fac);
  comma_win_com_leave(&g);
  free(b4);
  check(g_live_com == 0, "zero COM leaks across entire suite");
#else
  /* Real Windows: synthetic non-decodable HEIC fails gracefully without crashing */
  jlen = 88;
  check(comma_photo_jpeg(synth_heic, (int64_t)sizeof(synth_heic), 10000000, 8192, 50331648, 4096, &jlen) == NULL && jlen == 0,
        "unsupported/invalid HEIC fails gracefully on Windows WIC");

  /* Real Windows STA thread: RPC_E_CHANGED_MODE must succeed and leave caller's STA alive */
  HRESULT hr_sta = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
  if (SUCCEEDED(hr_sta)) {
    size_t b4_len = 0;
    uint8_t *b4 = make_bmp24(4, 4, &b4_len);
    jpg = (uint8_t *)comma_photo_jpeg(b4, (int64_t)b4_len, 10000000, 8192, 50331648, 4096, &jlen);
    check(jpg != NULL && parse_jpeg_size(jpg, jlen, &jw, &jh) && jw == 4 && jh == 4,
          "comma_photo_jpeg succeeds on pre-initialized STA thread");
    free(jpg);
    free(b4);
    /* STA must still be intact (MTA init must still return RPC_E_CHANGED_MODE) */
    check(CoInitializeEx(NULL, COINIT_MULTITHREADED) == RPC_E_CHANGED_MODE,
          "caller's STA apartment preserved after RPC_E_CHANGED_MODE");
    CoUninitialize();
  }
#endif

  puts(g_failed ? "photo_jpeg_win_test: FAILED" : "photo_jpeg_win_test: ok");
  return g_failed;
}
