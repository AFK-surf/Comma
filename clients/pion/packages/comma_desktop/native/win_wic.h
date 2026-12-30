/* Thin private Windows Imaging Component (WIC) helpers shared by comma_desktop native C modules
 * (photo_jpeg.c, and future Open With icon / thumbnail modules):
 * - Thread-safe COM apartment guard (CoInitializeEx MTA + RPC_E_CHANGED_MODE safe)
 * - IWICImagingFactory creation
 * - Memory / file IStream helpers and exact logical-size stream byte extraction
 * - Overflow-safe image dimension upper-bound validation
 * - IWICBitmapSource encoding to PNG or JPEG byte buffers (malloc'ed for caller to free)
 *
 * Pure C (COBJMACROS) targeting MSVC + Windows SDK ABI (also MinGW-w64 UCRT64 clean).
 * Uses standard Windows SDK libraries already linked by comma_desktop/pion.toml
 * (ole32, shlwapi, windowscodecs, uuid). No business logic lives here. */

#ifndef COMMA_WIN_WIC_H
#define COMMA_WIN_WIC_H

#if defined(_WIN32) || defined(COMMA_WIN_WIC_TEST)

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef COMMA_WIN_WIC_TEST
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif
#include <windows.h>
#include <objbase.h>
#include <objidl.h>
#include <ocidl.h>
#include <oleauto.h>
#include <propidl.h>
#include <shlwapi.h>
#include <wincodec.h>
#endif

/* Largest dimensions decoded at all by header before allocating pixels (comma_host attachments.pion
 * `IMAGE_DECODE_EDGE_MAX`, `IMAGE_DECODE_PIXELS_MAX`). */
#define COMMA_WIC_DECODE_EDGE_MAX 32768
#define COMMA_WIC_DECODE_PIXELS_MAX 100000000LL

/* Thread-safe COM apartment guard.
 * `initialized == 1` only when THIS call succeeded (S_OK or S_FALSE) and therefore owns a matching
 * CoUninitialize(). On RPC_E_CHANGED_MODE the thread is already initialized in another apartment
 * (e.g. STA): COM calls remain valid (WIC factory is threading-model Both), so `ready == 1` while
 * `initialized == 0` so CoUninitialize() is never erroneously called on the caller's apartment. */
typedef struct {
  int initialized;
  int ready;
  HRESULT hr;
} comma_win_com_guard;

static inline int comma_win_com_enter(comma_win_com_guard *g) {
  if (!g) return 0;
  g->initialized = 0;
  g->ready = 0;
  g->hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
  if (g->hr == S_OK || g->hr == S_FALSE) {
    g->initialized = 1;
    g->ready = 1;
    return 1;
  }
  if (g->hr == RPC_E_CHANGED_MODE) {
    g->ready = 1;
    return 1;
  }
  return 0;
}

static inline void comma_win_com_leave(comma_win_com_guard *g) {
  if (g && g->initialized) {
    CoUninitialize();
    g->initialized = 0;
  }
}

static inline HRESULT comma_win_wic_create_factory(IWICImagingFactory **out_factory) {
  if (!out_factory) return E_POINTER;
  *out_factory = NULL;
  return CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                          &IID_IWICImagingFactory, (void **)out_factory);
}

static inline HRESULT comma_win_wic_mem_stream_read(const void *bytes, size_t len, IStream **out_stream) {
  if (!out_stream) return E_POINTER;
  *out_stream = NULL;
  if (!bytes || len == 0 || len > (size_t)UINT_MAX) return E_INVALIDARG;
  IStream *s = SHCreateMemStream((const BYTE *)bytes, (UINT)len);
  if (!s) return E_OUTOFMEMORY;
  *out_stream = s;
  return S_OK;
}

static inline HRESULT comma_win_wic_mem_stream_write(IStream **out_stream) {
  if (!out_stream) return E_POINTER;
  *out_stream = NULL;
  return CreateStreamOnHGlobal(NULL, TRUE, out_stream);
}

static inline HRESULT comma_win_wic_file_stream_read(const wchar_t *path, IStream **out_stream) {
  if (!out_stream) return E_POINTER;
  *out_stream = NULL;
  if (!path || !*path) return E_INVALIDARG;
  return SHCreateStreamOnFileEx(path, STGM_READ | STGM_SHARE_DENY_NONE, 0, FALSE, NULL, out_stream);
}

/* Reads exact logical bytes of `stream` (by IStream::Stat, never backing allocation size) into a
 * malloc'ed buffer. Returns 1 on success. When `max_bytes > 0` and logical size fits in
 * `size_t`/`int64_t` but exceeds `max_bytes`, allocates nothing, sets `*out_bytes = NULL`, sets
 * `*out_len = logical_size`, and returns 0 so callers can distinguish cap overflow from stream
 * errors. If logical size is 0 or exceeds `SIZE_MAX` (or `INT64_MAX`), or on any stream/allocation
 * error, sets `*out_bytes = NULL`, `*out_len = 0`, and returns 0. */
static inline int comma_win_wic_stream_copy_bytes(IStream *stream, size_t max_bytes,
                                                  void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!stream || !out_bytes || !out_len) return 0;

  STATSTG stg;
  memset(&stg, 0, sizeof(stg));
  if (FAILED(stream->lpVtbl->Stat(stream, &stg, STATFLAG_NONAME))) return 0;

  ULONGLONG logical_u64 = stg.cbSize.QuadPart;
  if (logical_u64 == 0 || logical_u64 > (ULONGLONG)SIZE_MAX || logical_u64 > (ULONGLONG)INT64_MAX) {
    return 0;
  }
  size_t logical = (size_t)logical_u64;
  if (max_bytes > 0 && logical > max_bytes) {
    *out_len = (int64_t)logical;
    return 0;
  }

  LARGE_INTEGER zero;
  memset(&zero, 0, sizeof(zero));
  if (FAILED(stream->lpVtbl->Seek(stream, zero, STREAM_SEEK_SET, NULL))) return 0;

  uint8_t *buf = (uint8_t *)malloc(logical);
  if (!buf) return 0;

  size_t done = 0;
  while (done < logical) {
    size_t rem = logical - done;
    ULONG chunk = rem > (size_t)0x7fffffffU ? (ULONG)0x7fffffffU : (ULONG)rem;
    ULONG got = 0;
    if (FAILED(stream->lpVtbl->Read(stream, buf + done, chunk, &got)) || got == 0) {
      free(buf);
      return 0;
    }
    done += (size_t)got;
  }

  *out_bytes = buf;
  *out_len = (int64_t)logical;
  return 1;
}

static inline int comma_win_wic_dims_within(uint32_t w, uint32_t h, int64_t max_edge, int64_t max_pixels) {
  if (w == 0 || h == 0 || max_edge <= 0 || max_pixels <= 0) return 0;
  if ((int64_t)w > max_edge || (int64_t)h > max_edge) return 0;
  if ((int64_t)w > max_pixels / (int64_t)h) return 0;
  return 1;
}

static inline int comma_win_wic_encode_source(IWICImagingFactory *factory, IWICBitmapSource *source,
                                              const GUID *container_format,
                                              const WICPixelFormatGUID *target_pixel_fmt,
                                              int set_quality, float quality,
                                              size_t max_bytes, void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !source || !container_format || !target_pixel_fmt || !out_bytes || !out_len) return 0;

  UINT w = 0, h = 0;
  if (FAILED(IWICBitmapSource_GetSize(source, &w, &h)) || w == 0 || h == 0) return 0;

  WICPixelFormatGUID src_fmt;
  memset(&src_fmt, 0, sizeof(src_fmt));
  if (FAILED(IWICBitmapSource_GetPixelFormat(source, &src_fmt))) return 0;

  IStream *stream = NULL;
  IWICBitmapEncoder *enc = NULL;
  IWICBitmapFrameEncode *frame = NULL;
  IPropertyBag2 *props = NULL;
  IWICFormatConverter *conv = NULL;
  IWICBitmapSource *write_src = NULL;
  int ok = 0;

  if (FAILED(comma_win_wic_mem_stream_write(&stream)) || !stream) goto cleanup;
  if (FAILED(IWICImagingFactory_CreateEncoder(factory, container_format, NULL, &enc)) || !enc) goto cleanup;
  if (FAILED(IWICBitmapEncoder_Initialize(enc, stream, WICBitmapEncoderNoCache))) goto cleanup;
  if (FAILED(IWICBitmapEncoder_CreateNewFrame(enc, &frame, set_quality ? &props : NULL)) || !frame) goto cleanup;

  if (set_quality && props && quality >= 0.0f && quality <= 1.0f) {
    PROPBAG2 opt;
    VARIANT val;
    wchar_t opt_name[] = L"ImageQuality";
    memset(&opt, 0, sizeof(opt));
    opt.pstrName = opt_name;
    memset(&val, 0, sizeof(val));
    V_VT(&val) = VT_R4;
    V_R4(&val) = quality;
    if (FAILED(IPropertyBag2_Write(props, 1, &opt, &val))) goto cleanup;
  }

  if (FAILED(IWICBitmapFrameEncode_Initialize(frame, set_quality ? props : NULL))) goto cleanup;
  if (FAILED(IWICBitmapFrameEncode_SetSize(frame, w, h))) goto cleanup;

  WICPixelFormatGUID fmt = *target_pixel_fmt;
  if (FAILED(IWICBitmapFrameEncode_SetPixelFormat(frame, &fmt))) goto cleanup;

  if (memcmp(&src_fmt, &fmt, sizeof(WICPixelFormatGUID)) != 0) {
    if (FAILED(IWICImagingFactory_CreateFormatConverter(factory, &conv)) || !conv) goto cleanup;
    if (FAILED(IWICFormatConverter_Initialize(conv, source, &fmt, WICBitmapDitherTypeNone, NULL,
                                              0.0, WICBitmapPaletteTypeMedianCut))) {
      goto cleanup;
    }
    if (FAILED(IWICFormatConverter_QueryInterface(conv, &IID_IWICBitmapSource, (void **)&write_src)) || !write_src) {
      goto cleanup;
    }
  } else {
    IWICBitmapSource_AddRef(source);
    write_src = source;
  }

  if (FAILED(IWICBitmapFrameEncode_WriteSource(frame, write_src, NULL))) goto cleanup;
  if (FAILED(IWICBitmapFrameEncode_Commit(frame))) goto cleanup;
  if (FAILED(IWICBitmapEncoder_Commit(enc))) goto cleanup;

  ok = comma_win_wic_stream_copy_bytes(stream, max_bytes, out_bytes, out_len);

cleanup:
  if (write_src) IWICBitmapSource_Release(write_src);
  if (conv) IWICFormatConverter_Release(conv);
  if (props) IPropertyBag2_Release(props);
  if (frame) IWICBitmapFrameEncode_Release(frame);
  if (enc) IWICBitmapEncoder_Release(enc);
  if (stream) IStream_Release(stream);
  return ok;
}

static inline int comma_win_wic_encode_png(IWICImagingFactory *factory, IWICBitmapSource *source,
                                           size_t max_bytes, void **out_bytes, int64_t *out_len) {
  return comma_win_wic_encode_source(factory, source, &GUID_ContainerFormatPng,
                                     &GUID_WICPixelFormat32bppBGRA, 0, 0.0f,
                                     max_bytes, out_bytes, out_len);
}

/* Encodes `source` to JPEG. Writes `ImageQuality` when `quality` is in `[0.0f, 1.0f]`; negative
 * values omit `ImageQuality` to use the WIC encoder default. Non-grayscale sources are converted
 * via IWICFormatConverter to `24bppBGR` without extra white/black alpha compositing. */
static inline int comma_win_wic_encode_jpeg(IWICImagingFactory *factory, IWICBitmapSource *source,
                                            float quality, size_t max_bytes,
                                            void **out_bytes, int64_t *out_len) {
  WICPixelFormatGUID src_fmt;
  const WICPixelFormatGUID *target = &GUID_WICPixelFormat24bppBGR;
  if (source && SUCCEEDED(IWICBitmapSource_GetPixelFormat(source, &src_fmt)) &&
      memcmp(&src_fmt, &GUID_WICPixelFormat8bppGray, sizeof(WICPixelFormatGUID)) == 0) {
    target = &GUID_WICPixelFormat8bppGray;
  }
  return comma_win_wic_encode_source(factory, source, &GUID_ContainerFormatJpeg,
                                     target, 1, quality,
                                     max_bytes, out_bytes, out_len);
}

#endif /* defined(_WIN32) || defined(COMMA_WIN_WIC_TEST) */
#endif /* COMMA_WIN_WIC_H */
