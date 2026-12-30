// A camera's photo (HEIC, HEIF, whatever the system imaging API reads) as a JPEG the server takes, for
// photo_jpeg.pion: macOS's ImageIO (which `sips` runs for the Electron client,
// clients/packages/core/src/hosts/image-transcoder.ts) and Windows' WIC (windowscodecs + optional HEIF Image
// Extensions), at the same 0.9 quality and dimension/size bounds. None elsewhere.

#include <stddef.h>
#include <stdint.h>

#if defined(__APPLE__) && !defined(COMMA_PHOTO_JPEG_WIN_TEST)
#include <CoreFoundation/CoreFoundation.h>
#include <ImageIO/ImageIO.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

// (the worker's thread drains no pool of its own)
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

// The largest picture decoded at all, by its header (comma_host attachments.pion `IMAGE_DECODE_EDGE_MAX`,
// `IMAGE_DECODE_PIXELS_MAX`): scaling one down decodes all of it first, in this process.
#define PHOTO_DECODE_EDGE_MAX 32768
#define PHOTO_DECODE_PIXELS_MAX 100000000LL

static int64_t photo_number(CFDictionaryRef props, CFStringRef key) {
  int64_t n = 0;
  CFTypeRef v = props ? CFDictionaryGetValue(props, key) : NULL;
  if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &n);
  return n;
}

// Picture `at` of `src` as a JPEG, its longest edge at most `edge` (0: as it is); NULL where ImageIO makes none.
static CFMutableDataRef photo_encode(CGImageSourceRef src, size_t at, int64_t edge) {
  CFMutableDataRef out = CFDataCreateMutable(NULL, 0);
  CGImageDestinationRef to = out ? CGImageDestinationCreateWithData(out, CFSTR("public.jpeg"), 1, NULL) : NULL;
  CFMutableDictionaryRef how =
      CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  bool made = false;
  if (to && how) {
    double quality = 0.9;
    CFNumberRef q = CFNumberCreate(NULL, kCFNumberDoubleType, &quality);
    CFNumberRef e = edge > 0 ? CFNumberCreate(NULL, kCFNumberSInt64Type, &edge) : NULL;
    if (q) CFDictionarySetValue(how, kCGImageDestinationLossyCompressionQuality, q);
    if (e) CFDictionarySetValue(how, kCGImageDestinationImageMaxPixelSize, e);
    if (q && (e || edge <= 0)) {
      CGImageDestinationAddImageFromSource(to, src, at, how);
      made = CGImageDestinationFinalize(to) && CFDataGetLength(out) > 0;
    }
    if (q) CFRelease(q);
    if (e) CFRelease(e);
  }
  if (how) CFRelease(how);
  if (to) CFRelease(to);
  if (!made && out) {
    CFRelease(out);
    out = NULL;
  }
  return out;
}

int32_t comma_photo_jpeg_here(void) { return 1; }

// The first picture of `bytes` as a JPEG of at most `max_bytes`, malloc'ed (comma_browser_free, which is free), its
// length in `out_len`: as large as it is, or, where it is past `max_edge` or `max_pixels` or its JPEG is past `max_bytes`,
// with its longest edge at `fit_edge`. NULL where it cannot be read, does not fit, or is past what is decoded at all.
void *comma_photo_jpeg(const void *bytes, int64_t len, int64_t max_bytes, int64_t max_edge, int64_t max_pixels,
                       int64_t fit_edge, int64_t *out_len) {
  if (!out_len) return NULL;
  *out_len = 0;
  if (!bytes || len <= 0 || max_bytes <= 0 || max_edge <= 0 || max_pixels <= 0 || fit_edge <= 0) return NULL;
  void *pool = objc_autoreleasePoolPush();
  void *said = NULL;
  CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, (const UInt8 *)bytes, (CFIndex)len, kCFAllocatorNull);
  CGImageSourceRef src = data ? CGImageSourceCreateWithData(data, NULL) : NULL;
  if (src && CGImageSourceGetCount(src) > 0) {
    size_t at = CGImageSourceGetPrimaryImageIndex(src);
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, at, NULL);
    int64_t w = photo_number(props, kCGImagePropertyPixelWidth), h = photo_number(props, kCGImagePropertyPixelHeight);
    if (props) CFRelease(props);
    if (w > 0 && h > 0 && w <= PHOTO_DECODE_EDGE_MAX && h <= PHOTO_DECODE_EDGE_MAX &&
        w <= PHOTO_DECODE_PIXELS_MAX / h) {
      bool whole = w <= max_edge && h <= max_edge && w <= max_pixels / h;
      CFMutableDataRef jpeg = whole ? photo_encode(src, at, 0) : NULL;
      if (!whole || (jpeg && CFDataGetLength(jpeg) > max_bytes)) {
        if (jpeg) CFRelease(jpeg);
        jpeg = photo_encode(src, at, fit_edge);
      }
      if (jpeg) {
        CFIndex n = CFDataGetLength(jpeg);
        if (n <= max_bytes && (said = malloc((size_t)n))) {
          memcpy(said, CFDataGetBytePtr(jpeg), (size_t)n);
          *out_len = n;
        }
        CFRelease(jpeg);
      }
    }
  }
  if (src) CFRelease(src);
  if (data) CFRelease(data);
  objc_autoreleasePoolPop(pool);
  return said;
}
#elif defined(_WIN32) || defined(COMMA_PHOTO_JPEG_WIN_TEST)
#ifdef COMMA_PHOTO_JPEG_WIN_TEST
#define COMMA_WIN_WIC_TEST
#endif
#include "win_wic.h"

#define PHOTO_WIN_JPEG_QUALITY 0.9f

static int photo_win_query_u16(IWICMetadataQueryReader *meta, const wchar_t *query, uint16_t *out_val) {
  if (!meta || !query || !out_val) return 0;
  PROPVARIANT pv;
  PropVariantInit(&pv);
  int ok = 0;
  if (SUCCEEDED(IWICMetadataQueryReader_GetMetadataByName(meta, query, &pv))) {
    int64_t v = 0;
    if (pv.vt == VT_UI2) {
      v = (int64_t)pv.uiVal;
    } else if (pv.vt == VT_UI4) {
      v = (int64_t)pv.ulVal;
    } else if (pv.vt == VT_I2) {
      v = (int64_t)pv.iVal;
    } else if (pv.vt == VT_I4) {
      v = (int64_t)pv.lVal;
    } else if (pv.vt == VT_UI1) {
      v = (int64_t)pv.bVal;
    }
    if (v >= 1 && v <= 8) {
      *out_val = (uint16_t)v;
      ok = 1;
    }
  }
  PropVariantClear(&pv);
  return ok;
}

// Reads remaining orientation (1..8) to apply to decoded pixels.
// For HEIF/HEIC containers (`GUID_ContainerFormatHeif`), queries WIC's dedicated `/heifProps/Orientation`
// (`WICHeifOrientation`) first: any valid value 1..8 (including 1, meaning pixels are already upright)
// stops immediately without reading `System.Photo.Orientation`, preventing double rotation when a stale
// generic property conflicts with decoded pixels. Falls back to `System.Photo.Orientation` only if
// `/heifProps/Orientation` is absent/invalid, and NEVER falls back to raw EXIF IFD tags for HEIF.
// For non-HEIF containers, queries `System.Photo.Orientation` first (stopping on any valid 1..8),
// falling back to container-appropriate EXIF IFD tags for JPEG/TIFF only when absent/invalid.
static uint16_t photo_win_orientation(IWICBitmapDecoder *decoder, IWICBitmapFrameDecode *frame) {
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
    if (!photo_win_query_u16(meta, L"/heifProps/Orientation", &orient)) {
      (void)photo_win_query_u16(meta, L"System.Photo.Orientation", &orient);
    }
  } else if (!photo_win_query_u16(meta, L"System.Photo.Orientation", &orient)) {
    if (is_jpeg) {
      (void)photo_win_query_u16(meta, L"/app1/ifd/{ushort=274}", &orient);
    } else if (is_tiff) {
      (void)photo_win_query_u16(meta, L"/ifd/{ushort=274}", &orient);
    }
  }
  IWICMetadataQueryReader_Release(meta);
  return orient;
}

// Maps EXIF Orientation 1..8 to WICBitmapTransformOptions.
// In WIC (`IWICBitmapFlipRotator`), the flip is ALWAYS performed BEFORE the clockwise rotation:
//   5 (Transpose):  FlipHorizontal then Rotate270 CW (90 CCW)
//   7 (Transverse): FlipHorizontal then Rotate90 CW
static WICBitmapTransformOptions photo_win_exif_transform(uint16_t orient) {
  switch (orient) {
    case 2:
      return WICBitmapTransformFlipHorizontal;
    case 3:
      return WICBitmapTransformRotate180;
    case 4:
      return WICBitmapTransformFlipVertical;
    case 5:
      return (WICBitmapTransformOptions)(WICBitmapTransformFlipHorizontal | WICBitmapTransformRotate270);
    case 6:
      return WICBitmapTransformRotate90;
    case 7:
      return (WICBitmapTransformOptions)(WICBitmapTransformFlipHorizontal | WICBitmapTransformRotate90);
    case 8:
      return WICBitmapTransformRotate270;
    default:
      return WICBitmapTransformRotate0;
  }
}

// Computes target dimensions fitting longest edge to `fit_edge` without upscaling, matching
// ImageIO's `kCGImageDestinationImageMaxPixelSize` half-up rounding and minimum 1px short edge.
static void photo_win_fit_dims(uint32_t w, uint32_t h, int64_t fit_edge, uint32_t *out_w, uint32_t *out_h) {
  if ((int64_t)w <= fit_edge && (int64_t)h <= fit_edge) {
    *out_w = w;
    *out_h = h;
    return;
  }
  if (w >= h) {
    int64_t sh = ((int64_t)h * fit_edge + (int64_t)w / 2) / (int64_t)w;
    if (sh < 1) sh = 1;
    *out_w = (uint32_t)fit_edge;
    *out_h = (uint32_t)sh;
  } else {
    int64_t sw = ((int64_t)w * fit_edge + (int64_t)h / 2) / (int64_t)h;
    if (sw < 1) sw = 1;
    *out_w = (uint32_t)sw;
    *out_h = (uint32_t)fit_edge;
  }
}

int32_t comma_photo_jpeg_here(void) { return 1; }

void *comma_photo_jpeg(const void *bytes, int64_t len, int64_t max_bytes, int64_t max_edge, int64_t max_pixels,
                       int64_t fit_edge, int64_t *out_len) {
  if (!out_len) return NULL;
  *out_len = 0;
  if (!bytes || len <= 0 || max_bytes <= 0 || max_edge <= 0 || max_pixels <= 0 || fit_edge <= 0) return NULL;
  if ((uint64_t)len > (uint64_t)UINT_MAX) return NULL;

  comma_win_com_guard com;
  if (!comma_win_com_enter(&com)) return NULL;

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
  void *said = NULL;
  int64_t said_len = 0;

  if (FAILED(comma_win_wic_create_factory(&factory)) || !factory) goto cleanup;
  if (FAILED(comma_win_wic_mem_stream_read(bytes, (size_t)len, &in_stream)) || !in_stream) goto cleanup;
  if (FAILED(IWICImagingFactory_CreateDecoderFromStream(factory, in_stream, NULL, WICDecodeMetadataCacheOnDemand,
                                                        &decoder)) ||
      !decoder) {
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

  uint16_t orient = photo_win_orientation(decoder, frame);
  WICBitmapTransformOptions xform = photo_win_exif_transform(orient);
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

  UINT w = 0, h = 0;
  if (FAILED(IWICBitmapSource_GetSize(oriented, &w, &h))) goto cleanup;
  if (!comma_win_wic_dims_within(w, h, COMMA_WIC_DECODE_EDGE_MAX, COMMA_WIC_DECODE_PIXELS_MAX)) goto cleanup;

  size_t byte_cap = ((uint64_t)max_bytes > (uint64_t)SIZE_MAX) ? (size_t)SIZE_MAX : (size_t)max_bytes;
  int whole = comma_win_wic_dims_within(w, h, max_edge, max_pixels);
  int need_fit = !whole;

  if (whole) {
    int64_t pass1_len = 0;
    if (comma_win_wic_encode_jpeg(factory, oriented, PHOTO_WIN_JPEG_QUALITY, byte_cap, &said, &pass1_len)) {
      said_len = pass1_len;
    } else if (pass1_len > max_bytes) {
      need_fit = 1;
    }
  }

  if (need_fit) {
    uint32_t sw = 0, sh = 0;
    photo_win_fit_dims(w, h, fit_edge, &sw, &sh);
    if (sw != w || sh != h) {
      if (FAILED(IWICImagingFactory_CreateBitmapScaler(factory, &scaler)) || !scaler) goto cleanup;
      if (FAILED(IWICBitmapScaler_Initialize(scaler, oriented, sw, sh, WICBitmapInterpolationModeFant))) goto cleanup;
      if (FAILED(IWICBitmapScaler_QueryInterface(scaler, &IID_IWICBitmapSource, (void **)&scaled_src)) || !scaled_src) {
        goto cleanup;
      }
      int64_t pass2_len = 0;
      if (comma_win_wic_encode_jpeg(factory, scaled_src, PHOTO_WIN_JPEG_QUALITY, byte_cap, &said, &pass2_len)) {
        said_len = pass2_len;
      }
    } else if (!whole) {
      int64_t pass2_len = 0;
      if (comma_win_wic_encode_jpeg(factory, oriented, PHOTO_WIN_JPEG_QUALITY, byte_cap, &said, &pass2_len)) {
        said_len = pass2_len;
      }
    }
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

  if (said && said_len > 0 && said_len <= max_bytes) {
    *out_len = said_len;
    return said;
  }
  free(said);
  *out_len = 0;
  return NULL;
}
#else
int32_t comma_photo_jpeg_here(void) { return 0; }

void *comma_photo_jpeg(const void *bytes, int64_t len, int64_t max_bytes, int64_t max_edge, int64_t max_pixels,
                       int64_t fit_edge, int64_t *out_len) {
  (void)bytes, (void)len, (void)max_bytes, (void)max_edge, (void)max_pixels, (void)fit_edge;
  if (out_len) *out_len = 0;
  return NULL;
}
#endif
