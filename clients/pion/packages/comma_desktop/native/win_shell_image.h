/* Thin private Windows Shell / GDI / WIC icon-to-PNG helpers shared by comma_desktop native C
 * modules (open_with.c and future browser_import / shell icon modules).
 *
 * Reuses `win_wic.h` for WIC factory creation, stream extraction, dimension bounds, and PNG
 * encoding without duplicating WIC plumbing:
 * - COM STA apartment guard (`COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE`, RPC_E_CHANGED_MODE safe)
 * - HBITMAP (from IShellItemImageFactory::GetImage) -> 48x48 BGRA PNG, preserving valid 32bpp alpha
 *   and promoting opaque (<32bpp or all-zero-alpha 32bpp) DIBs to opaque alpha (0xFF)
 * - HICON (from SHDefExtractIconW / ExtractIconExW / SHGetFileInfoW) -> 48x48 BGRA PNG via WIC
 * - Direct image file assets (e.g. UWP/Store @{...} ms-resource PNGs) -> 48x48 BGRA PNG via WIC
 * - High-level Shell item / icon location / file icon extractors with strict handle cleanup
 *
 * Pure C (COBJMACROS) targeting MSVC + Windows SDK ABI (also MinGW-w64 UCRT64 clean).
 * Uses only standard Windows SDK libraries already linked by comma_desktop/pion.toml
 * (ole32, shell32, shlwapi, gdi32, user32, windowscodecs, uuid). */

#ifndef COMMA_WIN_SHELL_IMAGE_H
#define COMMA_WIN_SHELL_IMAGE_H

#if defined(_WIN32) || defined(COMMA_WIN_SHELL_IMAGE_TEST)

#ifdef COMMA_WIN_SHELL_IMAGE_TEST
#ifndef COMMA_WIN_WIC_TEST
#define COMMA_WIN_WIC_TEST
#endif
#endif

#include "win_wic.h"

#include <wchar.h>

#ifndef COMMA_WIN_SHELL_IMAGE_TEST
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#endif

/* Standard desktop menu icon output edge (48x48, matching macOS open_with_icon_mac.m kIconPixels)
 * and bounded PNG payload cap (32 KiB; oversized icons return empty to fall back to generic icon). */
#define COMMA_WIN_ICON_DEFAULT_SIZE 48U
#define COMMA_WIN_ICON_MAX_BYTES 32768U
#define COMMA_WIN_ICON_MAX_DIM 4096U

/* Thread-safe COM STA apartment guard for Shell COM APIs (IShellItemImageFactory, etc.).
 * `initialized == 1` only when THIS call succeeded (S_OK or S_FALSE) and owns a matching
 * CoUninitialize(). On RPC_E_CHANGED_MODE the thread already has a COM apartment: `ready == 1`
 * while `initialized == 0` so CoUninitialize() is never called on another owner's apartment.
 * Callers MUST release all COM interfaces before calling comma_win_sta_leave(). */
typedef struct {
  int initialized;
  int ready;
  HRESULT hr;
} comma_win_sta_guard;

static inline int comma_win_sta_enter(comma_win_sta_guard *g) {
  if (!g) return 0;
  g->initialized = 0;
  g->ready = 0;
  g->hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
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

static inline void comma_win_sta_leave(comma_win_sta_guard *g) {
  if (g && g->initialized) {
    CoUninitialize();
    g->initialized = 0;
  }
}

static inline int comma_win_shell_wcsicmp_ascii(const wchar_t *a, const wchar_t *b) {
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

static inline int comma_win_shell_has_image_ext(const wchar_t *path) {
  if (!path || !*path) return 0;
  const wchar_t *dot = wcsrchr(path, L'.');
  if (!dot || dot[1] == L'\0') return 0;
  const wchar_t *slash1 = wcsrchr(path, L'\\');
  const wchar_t *slash2 = wcsrchr(path, L'/');
  if ((slash1 && slash1 > dot) || (slash2 && slash2 > dot)) return 0;
  return comma_win_shell_wcsicmp_ascii(dot, L".png") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".jpg") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".jpeg") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".bmp") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".webp") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".gif") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".tif") == 0 ||
         comma_win_shell_wcsicmp_ascii(dot, L".tiff") == 0;
}

static inline int comma_win_shell_is_shell_uri(const wchar_t *path) {
  if (!path) return 0;
  static const wchar_t prefix[] = L"shell:";
  for (size_t i = 0; i < 6; i++) {
    wchar_t c = path[i];
    if (c >= L'A' && c <= L'Z') c = (wchar_t)(c - L'A' + L'a');
    if (c != prefix[i]) return 0;
  }
  return 1;
}

/* Scales `source` to `target_size x target_size` (if not already that size) and encodes it to
 * 32bpp BGRA PNG via `win_wic.h`. Enforces `max_bytes`; on any failure or cap overflow, sets
 * `*out_bytes = NULL`, `*out_len = 0`, and returns 0. */
static inline int comma_win_shell_encode_icon_source(IWICImagingFactory *factory,
                                                     IWICBitmapSource *source,
                                                     uint32_t target_size,
                                                     size_t max_bytes,
                                                     void **out_bytes,
                                                     int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !source || target_size == 0 || target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  UINT w = 0, h = 0;
  if (FAILED(IWICBitmapSource_GetSize(source, &w, &h))) return 0;
  if (!comma_win_wic_dims_within(w, h, (int64_t)COMMA_WIN_ICON_MAX_DIM,
                                 (int64_t)COMMA_WIN_ICON_MAX_DIM * (int64_t)COMMA_WIN_ICON_MAX_DIM)) {
    return 0;
  }

  IWICBitmapScaler *scaler = NULL;
  IWICBitmapSource *final_src = NULL;
  int ok = 0;

  if (w == target_size && h == target_size) {
    IWICBitmapSource_AddRef(source);
    final_src = source;
  } else {
    if (FAILED(IWICImagingFactory_CreateBitmapScaler(factory, &scaler)) || !scaler) goto cleanup;
    if (FAILED(IWICBitmapScaler_Initialize(scaler, source, (UINT)target_size, (UINT)target_size,
                                           WICBitmapInterpolationModeFant))) {
      goto cleanup;
    }
    if (FAILED(IWICBitmapScaler_QueryInterface(scaler, &IID_IWICBitmapSource, (void **)&final_src)) || !final_src) {
      goto cleanup;
    }
  }

  ok = comma_win_wic_encode_png(factory, final_src, max_bytes, out_bytes, out_len);
  if (!ok) {
    *out_bytes = NULL;
    *out_len = 0;
  }

cleanup:
  if (final_src) IWICBitmapSource_Release(final_src);
  if (scaler) IWICBitmapScaler_Release(scaler);
  return ok;
}

/* Converts a borrowed `HBITMAP` (e.g. from IShellItemImageFactory::GetImage) into a
 * `target_size x target_size` BGRA PNG. Caller retains ownership of `hbm` and must DeleteObject().
 * Preserves valid 32bpp alpha; promotes opaque (<32bpp or 32bpp with all-zero alpha) bitmaps to
 * alpha = 0xFF so they never turn fully transparent or black-backed. */
static inline int comma_win_hbitmap_to_png(IWICImagingFactory *factory, HBITMAP hbm,
                                           uint32_t target_size, size_t max_bytes,
                                           void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !hbm || target_size == 0 || target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  BITMAP bm;
  memset(&bm, 0, sizeof(bm));
  if (GetObjectW(hbm, (int)sizeof(bm), &bm) != (int)sizeof(bm)) return 0;
  if (bm.bmWidth <= 0 || bm.bmHeight <= 0) return 0;

  uint32_t w = (uint32_t)bm.bmWidth;
  uint32_t h = (uint32_t)bm.bmHeight;
  if (!comma_win_wic_dims_within(w, h, (int64_t)COMMA_WIN_ICON_MAX_DIM,
                                 (int64_t)COMMA_WIN_ICON_MAX_DIM * (int64_t)COMMA_WIN_ICON_MAX_DIM)) {
    return 0;
  }

  uint64_t stride_u64 = (uint64_t)w * 4ULL;
  uint64_t total_u64 = stride_u64 * (uint64_t)h;
  if (stride_u64 > (uint64_t)UINT_MAX || total_u64 > (uint64_t)UINT_MAX || total_u64 > (uint64_t)SIZE_MAX) {
    return 0;
  }

  size_t pixel_count = (size_t)w * (size_t)h;
  uint8_t *pixels = (uint8_t *)malloc((size_t)total_u64);
  if (!pixels) return 0;

  BITMAPINFO bi;
  memset(&bi, 0, sizeof(bi));
  bi.bmiHeader.biSize = (DWORD)sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth = (LONG)w;
  bi.bmiHeader.biHeight = -(LONG)h; /* top-down 32bpp BGRA */
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;

  HDC hdc = GetDC(NULL);
  int got_lines = 0;
  if (hdc) {
    got_lines = GetDIBits(hdc, hbm, 0, (UINT)h, pixels, &bi, DIB_RGB_COLORS);
    ReleaseDC(NULL, hdc);
  }
  if (got_lines != (int)h) {
    free(pixels);
    return 0;
  }

  int has_alpha = 0;
  if (bm.bmBitsPixel == 32) {
    for (size_t i = 0; i < pixel_count; i++) {
      if (pixels[i * 4 + 3] != 0) {
        has_alpha = 1;
        break;
      }
    }
  }
  if (!has_alpha) {
    for (size_t i = 0; i < pixel_count; i++) {
      pixels[i * 4 + 3] = 0xFF;
    }
  }

  IWICBitmap *wic_bmp = NULL;
  IWICBitmapSource *src = NULL;
  int ok = 0;
  HRESULT hr = IWICImagingFactory_CreateBitmapFromMemory(
      factory, (UINT)w, (UINT)h, &GUID_WICPixelFormat32bppBGRA,
      (UINT)stride_u64, (UINT)total_u64, pixels, &wic_bmp);
  free(pixels);

  if (SUCCEEDED(hr) && wic_bmp) {
    if (SUCCEEDED(IWICBitmap_QueryInterface(wic_bmp, &IID_IWICBitmapSource, (void **)&src)) && src) {
      ok = comma_win_shell_encode_icon_source(factory, src, target_size, max_bytes, out_bytes, out_len);
    }
  }

  if (src) IWICBitmapSource_Release(src);
  if (wic_bmp) IWICBitmap_Release(wic_bmp);
  return ok;
}

/* Converts a borrowed `HICON` (e.g. from SHDefExtractIconW / ExtractIconExW / SHGetFileInfoW)
 * into a `target_size x target_size` BGRA PNG via WIC CreateBitmapFromHICON, preserving alpha and
 * icon mask transparency. Caller retains ownership of `hicon` and must DestroyIcon(). */
static inline int comma_win_hicon_to_png(IWICImagingFactory *factory, HICON hicon,
                                         uint32_t target_size, size_t max_bytes,
                                         void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !hicon || target_size == 0 || target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  IWICBitmap *wic_bmp = NULL;
  IWICBitmapSource *src = NULL;
  int ok = 0;
  if (SUCCEEDED(IWICImagingFactory_CreateBitmapFromHICON(factory, hicon, &wic_bmp)) && wic_bmp) {
    if (SUCCEEDED(IWICBitmap_QueryInterface(wic_bmp, &IID_IWICBitmapSource, (void **)&src)) && src) {
      ok = comma_win_shell_encode_icon_source(factory, src, target_size, max_bytes, out_bytes, out_len);
    }
  }
  if (src) IWICBitmapSource_Release(src);
  if (wic_bmp) IWICBitmap_Release(wic_bmp);
  return ok;
}

/* Decodes an image file on disk (e.g. a UWP/Store PNG icon asset) and scales/encodes it to a
 * `target_size x target_size` BGRA PNG. */
static inline int comma_win_image_file_to_png(IWICImagingFactory *factory, const wchar_t *path,
                                              uint32_t target_size, size_t max_bytes,
                                              void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !path || !*path || target_size == 0 || target_size > COMMA_WIN_ICON_MAX_DIM ||
      !out_bytes || !out_len) {
    return 0;
  }

  IStream *stream = NULL;
  IWICBitmapDecoder *decoder = NULL;
  IWICBitmapFrameDecode *frame = NULL;
  IWICBitmapSource *src = NULL;
  int ok = 0;

  if (FAILED(comma_win_wic_file_stream_read(path, &stream)) || !stream) goto cleanup;
  if (FAILED(IWICImagingFactory_CreateDecoderFromStream(factory, stream, NULL, WICDecodeMetadataCacheOnDemand,
                                                        &decoder)) ||
      !decoder) {
    goto cleanup;
  }
  UINT count = 0;
  if (FAILED(IWICBitmapDecoder_GetFrameCount(decoder, &count)) || count == 0) goto cleanup;
  if (FAILED(IWICBitmapDecoder_GetFrame(decoder, 0, &frame)) || !frame) goto cleanup;
  if (FAILED(IWICBitmapFrameDecode_QueryInterface(frame, &IID_IWICBitmapSource, (void **)&src)) || !src) {
    goto cleanup;
  }

  ok = comma_win_shell_encode_icon_source(factory, src, target_size, max_bytes, out_bytes, out_len);

cleanup:
  if (src) IWICBitmapSource_Release(src);
  if (frame) IWICBitmapFrameDecode_Release(frame);
  if (decoder) IWICBitmapDecoder_Release(decoder);
  if (stream) IStream_Release(stream);
  return ok;
}

/* Extracts a Shell item's icon via `IShellItemImageFactory::GetImage(SIIGBF_ICONONLY | SIIGBF_BIGGERSIZEOK)`.
 * Works on filesystem paths (.exe, .ico, .lnk) and Shell parsing names (e.g. shell:AppsFolder\...).
 * Caller must be on a COM STA thread (comma_win_sta_enter). Always releases COM & GDI handles. */
static inline int comma_win_shell_item_icon_png(IWICImagingFactory *factory, const wchar_t *parsing_name,
                                                uint32_t target_size, size_t max_bytes,
                                                void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !parsing_name || !*parsing_name || target_size == 0 ||
      target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  IShellItemImageFactory *img_factory = NULL;
  HBITMAP hbm = NULL;
  int ok = 0;

  if (SUCCEEDED(SHCreateItemFromParsingName(parsing_name, NULL, &IID_IShellItemImageFactory,
                                            (void **)&img_factory)) &&
      img_factory) {
    SIZE sz;
    sz.cx = (LONG)target_size;
    sz.cy = (LONG)target_size;
    if (SUCCEEDED(IShellItemImageFactory_GetImage(
            img_factory, sz, SIIGBF_ICONONLY | SIIGBF_BIGGERSIZEOK, &hbm)) &&
        hbm) {
      ok = comma_win_hbitmap_to_png(factory, hbm, target_size, max_bytes, out_bytes, out_len);
    }
  }

  if (hbm) DeleteObject(hbm);
  if (img_factory) IShellItemImageFactory_Release(img_factory);
  return ok;
}

/* Extracts an icon from `(icon_path, icon_index)` (e.g. from IAssocHandler::GetIconLocation).
 * Handles indirect UWP/Store strings (`@{...}` via SHLoadIndirectString), environment variables
 * (`%SystemRoot%`), direct image assets (.png), and Win32 icon resources (SHDefExtractIconW ->
 * ExtractIconExW). Always destroys every extracted HICON. */
static inline int comma_win_icon_location_png(IWICImagingFactory *factory, const wchar_t *icon_path,
                                              int icon_index, uint32_t target_size, size_t max_bytes,
                                              void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !icon_path || !*icon_path || target_size == 0 ||
      target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  wchar_t *buf = NULL;
  const wchar_t *use_path = icon_path;

  if (icon_path[0] == L'@') {
    buf = (wchar_t *)calloc(4096, sizeof(wchar_t));
    if (!buf) return 0;
    if (FAILED(SHLoadIndirectString(icon_path, buf, 4096, NULL)) || !buf[0]) {
      free(buf);
      return 0;
    }
    use_path = buf;
    if (comma_win_shell_has_image_ext(use_path)) {
      int ok = comma_win_image_file_to_png(factory, use_path, target_size, max_bytes, out_bytes, out_len);
      free(buf);
      return ok;
    }
    if (comma_win_shell_item_icon_png(factory, use_path, target_size, max_bytes, out_bytes, out_len)) {
      free(buf);
      return 1;
    }
  } else if (wcschr(icon_path, L'%') != NULL) {
    buf = (wchar_t *)calloc(4096, sizeof(wchar_t));
    if (!buf) return 0;
    DWORD n = ExpandEnvironmentStringsW(icon_path, buf, 4096);
    if (n > 0 && n <= 4096 && buf[0]) {
      use_path = buf;
    }
  }

  if (icon_index == 0 && comma_win_shell_has_image_ext(use_path)) {
    int ok = comma_win_image_file_to_png(factory, use_path, target_size, max_bytes, out_bytes, out_len);
    free(buf);
    if (ok) return 1;
    return 0;
  }

  HICON hicon = NULL;
  int ok = 0;
  UINT req_sz = (UINT)MAKELONG((WORD)(target_size > 0xFFFFU ? 0xFFFFU : target_size), 0);
  HRESULT hr = SHDefExtractIconW(use_path, icon_index, 0, &hicon, NULL, req_sz);
  if (hr == S_OK && hicon) {
    ok = comma_win_hicon_to_png(factory, hicon, target_size, max_bytes, out_bytes, out_len);
  }
  if (hicon) {
    DestroyIcon(hicon);
    hicon = NULL;
  }

  if (!ok) {
    UINT got = ExtractIconExW(use_path, icon_index, &hicon, NULL, 1);
    if (got == 1 && hicon) {
      ok = comma_win_hicon_to_png(factory, hicon, target_size, max_bytes, out_bytes, out_len);
    }
    if (hicon) {
      DestroyIcon(hicon);
      hicon = NULL;
    }
  }

  free(buf);
  return ok;
}

/* Extracts a file/executable's icon as a `target_size x target_size` BGRA PNG:
 * 1) IShellItemImageFactory::GetImage(SIIGBF_ICONONLY | SIIGBF_BIGGERSIZEOK)
 * 2) SHGetFileInfoW(SHGFI_ICON | SHGFI_LARGEICON) for existing filesystem paths
 * 3) SHDefExtractIconW / ExtractIconExW at index 0 for existing filesystem paths
 * Reusable by Open With and browser import icon loaders. */
static inline int comma_win_file_icon_png(IWICImagingFactory *factory, const wchar_t *path,
                                          uint32_t target_size, size_t max_bytes,
                                          void **out_bytes, int64_t *out_len) {
  if (out_bytes) *out_bytes = NULL;
  if (out_len) *out_len = 0;
  if (!factory || !path || !*path || target_size == 0 ||
      target_size > COMMA_WIN_ICON_MAX_DIM || !out_bytes || !out_len) {
    return 0;
  }

  if (comma_win_shell_item_icon_png(factory, path, target_size, max_bytes, out_bytes, out_len)) {
    return 1;
  }

  /* Avoid returning Windows' generic blank-sheet fallback for nonexistent filesystem paths. */
  if (comma_win_shell_is_shell_uri(path)) return 0;
  DWORD attrs = GetFileAttributesW(path);
  if (attrs == INVALID_FILE_ATTRIBUTES) return 0;

  SHFILEINFOW sfi;
  memset(&sfi, 0, sizeof(sfi));
  int ok = 0;
  if (SHGetFileInfoW(path, 0, &sfi, (UINT)sizeof(sfi), SHGFI_ICON | SHGFI_LARGEICON) != 0 && sfi.hIcon) {
    ok = comma_win_hicon_to_png(factory, sfi.hIcon, target_size, max_bytes, out_bytes, out_len);
  }
  if (sfi.hIcon) DestroyIcon(sfi.hIcon);
  if (ok) return 1;

  return comma_win_icon_location_png(factory, path, 0, target_size, max_bytes, out_bytes, out_len);
}

#endif /* defined(_WIN32) || defined(COMMA_WIN_SHELL_IMAGE_TEST) */
#endif /* COMMA_WIN_SHELL_IMAGE_H */
